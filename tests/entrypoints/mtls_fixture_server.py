#!/usr/bin/env python3
"""Zero-dependency HTTP/1.1 + WebSocket mTLS fixture server for zig-klient.

Generates ephemeral RSA-2048 certificates via `openssl` CLI (server SAN has
`DNS:kubernetes.default.svc` only, with no `127.0.0.1` IP SAN), listens on
`127.0.0.1:0` with `ssl.CERT_REQUIRED`, prints one line:

    READY <port> <ca.pem> <client.pem> <client.key>

and serves concurrent connections until terminated.
"""

import atexit
import base64
import hashlib
import os
import shutil
import socket
import ssl
import subprocess
import sys
import tempfile
import threading

WS_GUID = "258EAFA5-E914-47DA-95CA-C5AB0DC85B11"

STATE_LOCK = threading.Lock()
LAST_POD_BODY = b'{"apiVersion":"v1","kind":"Pod","metadata":{"name":"echo-pod","namespace":"default"}}'
LAST_POD_CONTENT_TYPE = "application/json"


def openssl(*args):
    result = subprocess.run(
        ["openssl", *args],
        stdout=subprocess.DEVNULL,
        stderr=subprocess.PIPE,
        text=True,
    )
    if result.returncode != 0:
        detail = result.stderr.strip() or "openssl failed"
        raise RuntimeError(detail)


def write_certs(directory):
    ca_pem = os.path.join(directory, "ca.pem")
    ca_key = os.path.join(directory, "ca.key")
    server_key = os.path.join(directory, "server.key")
    server_csr = os.path.join(directory, "server.csr")
    server_pem = os.path.join(directory, "server.pem")
    client_key = os.path.join(directory, "client.key")
    client_csr = os.path.join(directory, "client.csr")
    client_pem = os.path.join(directory, "client.pem")
    san_cnf = os.path.join(directory, "san.cnf")

    openssl(
        "req", "-x509", "-newkey", "rsa:2048", "-nodes",
        "-keyout", ca_key, "-out", ca_pem, "-days", "1",
        "-subj", "/CN=fixture-mtls-ca",
    )
    openssl(
        "req", "-newkey", "rsa:2048", "-nodes",
        "-keyout", server_key, "-out", server_csr,
        "-subj", "/CN=kubernetes.default.svc",
    )
    with open(san_cnf, "w", encoding="utf-8") as handle:
        handle.write("subjectAltName=DNS:kubernetes.default.svc\n")
    openssl(
        "x509", "-req", "-in", server_csr,
        "-CA", ca_pem, "-CAkey", ca_key, "-CAcreateserial",
        "-out", server_pem, "-days", "1",
        "-extfile", san_cnf,
    )
    openssl(
        "req", "-newkey", "rsa:2048", "-nodes",
        "-keyout", client_key, "-out", client_csr,
        "-subj", "/CN=system:masters",
    )
    openssl(
        "x509", "-req", "-in", client_csr,
        "-CA", ca_pem, "-CAkey", ca_key, "-CAcreateserial",
        "-out", client_pem, "-days", "1",
    )
    return ca_pem, server_pem, server_key, client_pem, client_key


def encode_varint(value):
    out = bytearray()
    while value > 0x7F:
        out.append((value & 0x7F) | 0x80)
        value >>= 7
    out.append(value & 0x7F)
    return bytes(out)


def pb_bytes(field_num, data):
    tag = (field_num << 3) | 2
    return encode_varint(tag) + encode_varint(len(data)) + data


def pb_str(field_num, text):
    return pb_bytes(field_num, text.encode("utf-8"))


def pb_varint(field_num, value):
    tag = (field_num << 3) | 0
    return encode_varint(tag) + encode_varint(value)


def build_not_found_status_protobuf(message='pods "missing" not found'):
    type_meta = pb_str(1, "v1") + pb_str(2, "Status")
    status_raw = (
        pb_str(2, "Failure")
        + pb_str(3, message)
        + pb_str(4, "NotFound")
        + pb_varint(6, 404)
    )
    unknown = pb_bytes(1, type_meta) + pb_bytes(2, status_raw)
    return b"k8s\x00" + unknown


def send_http_response(tls, status, reason, content_type, body, close_conn=False):
    conn_hdr = "close" if close_conn else "keep-alive"
    head = (
        f"HTTP/1.1 {status} {reason}\r\n"
        f"Content-Type: {content_type}\r\n"
        f"Content-Length: {len(body)}\r\n"
        f"Connection: {conn_hdr}\r\n"
        "\r\n"
    ).encode("latin1")
    tls.sendall(head + body)


def read_exact(tls, buf, count):
    while len(buf) < count:
        chunk = tls.recv(max(4096, count - len(buf)))
        if not chunk:
            raise EOFError("unexpected EOF on WebSocket stream")
        buf += chunk
    return bytes(buf[:count]), buf[count:]


def encode_ws_binary_frame(payload):
    length = len(payload)
    if length < 126:
        header = bytes([0x82, length])
    elif length < 65536:
        header = bytes([0x82, 126]) + length.to_bytes(2, "big")
    else:
        header = bytes([0x82, 127]) + length.to_bytes(8, "big")
    return header + payload


def serve_ws_exec(tls, headers, buf):
    ws_key = headers.get("sec-websocket-key", "").strip()
    accept = base64.b64encode(
        hashlib.sha1((ws_key + WS_GUID).encode("ascii")).digest()
    ).decode("ascii")
    offered = headers.get("sec-websocket-protocol", "v5.channel.k8s.io")
    chosen_proto = offered.split(",", 1)[0].strip() or "v5.channel.k8s.io"

    handshake = (
        "HTTP/1.1 101 Switching Protocols\r\n"
        "Upgrade: websocket\r\n"
        "Connection: Upgrade\r\n"
        f"Sec-WebSocket-Accept: {accept}\r\n"
        f"Sec-WebSocket-Protocol: {chosen_proto}\r\n"
        "\r\n"
    ).encode("ascii")
    tls.sendall(handshake)

    hdr2, buf = read_exact(tls, buf, 2)
    masked = (hdr2[1] & 0x80) != 0
    length = hdr2[1] & 0x7F
    if length == 126:
        ext, buf = read_exact(tls, buf, 2)
        length = int.from_bytes(ext, "big")
    elif length == 127:
        ext, buf = read_exact(tls, buf, 8)
        length = int.from_bytes(ext, "big")

    mask_key = b""
    if masked:
        mask_key, buf = read_exact(tls, buf, 4)

    raw_payload, buf = read_exact(tls, buf, length)
    if masked:
        payload = bytes(b ^ mask_key[i % 4] for i, b in enumerate(raw_payload))
    else:
        payload = raw_payload

    stdin_bytes = payload[1:] if len(payload) >= 1 else b""
    reply_payload = b"\x01mtls-ws:" + stdin_bytes
    close_frame = b"\x88\x00"
    tls.sendall(encode_ws_binary_frame(reply_payload) + close_frame)

    tls.settimeout(1.0)
    try:
        tls.recv(256)
    except (TimeoutError, socket.timeout, ssl.SSLError, OSError):
        pass


def serve_connection(tls):
    global LAST_POD_BODY, LAST_POD_CONTENT_TYPE
    buf = bytearray()

    while True:
        while b"\r\n\r\n" not in buf:
            chunk = tls.recv(4096)
            if not chunk:
                return
            buf.extend(chunk)
            if len(buf) > 1048576:
                return

        sep = buf.index(b"\r\n\r\n")
        head_bytes = bytes(buf[:sep])
        del buf[: sep + 4]

        lines = head_bytes.decode("latin1").split("\r\n")
        parts = lines[0].split(" ")
        if len(parts) < 2:
            return
        method = parts[0].upper()
        target = parts[1]
        base_path = target.split("?", 1)[0]

        headers = {}
        for line in lines[1:]:
            if ":" in line:
                name, value = line.split(":", 1)
                headers[name.lower().strip()] = value.strip()

        if base_path == "/ws-exec" and "websocket" in headers.get("upgrade", "").lower():
            serve_ws_exec(tls, headers, buf)
            return

        content_length = int(headers.get("content-length", "0"))
        if headers.get("expect", "").lower() == "100-continue" and len(buf) < content_length:
            tls.sendall(b"HTTP/1.1 100 Continue\r\n\r\n")

        while len(buf) < content_length:
            chunk = tls.recv(min(65536, content_length - len(buf)))
            if not chunk:
                return
            buf.extend(chunk)

        req_body = bytes(buf[:content_length])
        del buf[:content_length]

        want_close = "close" in headers.get("connection", "").lower()

        if method == "GET" and base_path == "/healthz":
            send_http_response(tls, 200, "OK", "text/plain", b"ok", close_conn=want_close)
        elif method == "POST" and base_path == "/api/v1/namespaces/default/pods":
            req_ct = headers.get("content-type", "")
            resp_ct = (
                "application/vnd.kubernetes.protobuf"
                if "application/vnd.kubernetes.protobuf" in req_ct
                else "application/json"
            )
            with STATE_LOCK:
                LAST_POD_BODY = req_body
                LAST_POD_CONTENT_TYPE = resp_ct
            send_http_response(tls, 201, "Created", resp_ct, req_body, close_conn=want_close)
        elif method == "PUT" and base_path.startswith("/api/v1/namespaces/default/pods/"):
            req_ct = headers.get("content-type", "")
            resp_ct = (
                "application/vnd.kubernetes.protobuf"
                if "application/vnd.kubernetes.protobuf" in req_ct
                else "application/json"
            )
            with STATE_LOCK:
                LAST_POD_BODY = req_body
                LAST_POD_CONTENT_TYPE = resp_ct
            send_http_response(tls, 200, "OK", resp_ct, req_body, close_conn=want_close)
        elif method == "GET" and base_path == "/api/v1/namespaces/default/pods/echo-pod":
            with STATE_LOCK:
                body = LAST_POD_BODY
                resp_ct = LAST_POD_CONTENT_TYPE
            send_http_response(tls, 200, "OK", resp_ct, body, close_conn=want_close)
        elif method == "GET" and base_path == "/api/v1/namespaces/default/pods/missing":
            accept = headers.get("accept", "")
            if "application/vnd.kubernetes.protobuf" in accept:
                err_body = build_not_found_status_protobuf('pods "missing" not found')
                send_http_response(
                    tls,
                    404,
                    "Not Found",
                    "application/vnd.kubernetes.protobuf",
                    err_body,
                    close_conn=want_close,
                )
            else:
                json_err = (
                    b'{"apiVersion":"v1","kind":"Status","status":"Failure",'
                    b'"message":"pods \\"missing\\" not found","reason":"NotFound","code":404}'
                )
                send_http_response(
                    tls,
                    404,
                    "Not Found",
                    "application/json",
                    json_err,
                    close_conn=want_close,
                )
        elif method == "GET" and base_path == "/stream":
            tls.sendall(
                b"HTTP/1.1 200 OK\r\n"
                b"Content-Type: text/plain\r\n"
                b"Transfer-Encoding: chunked\r\n"
                b"Connection: close\r\n"
                b"\r\n"
            )
            for chunk_str in (b"chunk-1\n", b"chunk-2\n", b"chunk-3\n"):
                frame = f"{len(chunk_str):x}\r\n".encode("ascii") + chunk_str + b"\r\n"
                tls.sendall(frame)
            tls.sendall(b"0\r\n\r\n")
            return
        else:
            send_http_response(tls, 404, "Not Found", "text/plain", b"not found", close_conn=True)
            return

        if want_close:
            return


def handle_client(context, client_sock):
    tls = None
    try:
        tls = context.wrap_socket(client_sock, server_side=True)
        tls.settimeout(30.0)
        serve_connection(tls)
    except ssl.SSLError:
        pass
    except (EOFError, ConnectionError, BrokenPipeError, TimeoutError, socket.timeout, OSError):
        pass
    finally:
        if tls is not None:
            try:
                tls.shutdown(socket.SHUT_RDWR)
            except OSError:
                pass
            tls.close()
        else:
            client_sock.close()


def main():
    directory = tempfile.mkdtemp(prefix="klient-mtls-")
    atexit.register(shutil.rmtree, directory, True)
    ca_pem, server_pem, server_key, client_pem, client_key = write_certs(directory)

    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(certfile=server_pem, keyfile=server_key)
    context.load_verify_locations(cafile=ca_pem)
    context.verify_mode = ssl.CERT_REQUIRED

    server = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
    server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
    server.bind(("127.0.0.1", 0))
    server.listen(64)
    port = server.getsockname()[1]

    sys.stdout.write(f"READY {port} {ca_pem} {client_pem} {client_key}\n")
    sys.stdout.flush()

    while True:
        client_sock, _ = server.accept()
        threading.Thread(
            target=handle_client,
            args=(context, client_sock),
            daemon=True,
        ).start()


if __name__ == "__main__":
    try:
        main()
    except (BrokenPipeError, KeyboardInterrupt):
        sys.exit(0)
