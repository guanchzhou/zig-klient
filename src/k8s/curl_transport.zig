//! libcurl + mbedTLS transport for HTTPS requests (`K8sClient`) and `wss://`
//! upgrades (`WebSocketClient`) when built with `-Dh2=true`.
//!
//! When `enabled` is `false`, no C symbols are referenced and all public types
//! remain valid so callers compile cleanly in pure-Zig builds.

const std = @import("std");
const Io = std.Io;
const tls_mod = @import("tls.zig");
const path_mod = @import("path.zig");
const client_mod = @import("client.zig");

pub const enabled: bool = @import("klient_options").enable_curl;
const c = if (enabled) @import("curl_c") else struct {};

const pause_high_water_bytes: usize = 256 * 1024;
const resume_low_water_bytes: usize = 64 * 1024;
const reader_buf_len: usize = 16 * 1024;
const writer_buf_len: usize = 16 * 1024;

// 0 = uninitialized, 1 = initializing, 2 = ready, 3 = failed
var global_init_state: std.atomic.Value(u8) = .init(0);

/// Process-wide idempotent `curl_global_init(CURL_GLOBAL_DEFAULT)`.
pub fn ensureGlobalInit() error{CurlInitFailed}!void {
    if (enabled) {
        while (true) {
            switch (global_init_state.load(.acquire)) {
                2 => return,
                3 => return error.CurlInitFailed,
                0 => {
                    if (global_init_state.cmpxchgWeak(0, 1, .acquire, .monotonic) == null) {
                        if (c.curl_global_init(c.CURL_GLOBAL_DEFAULT) != c.CURLE_OK) {
                            global_init_state.store(3, .release);
                            return error.CurlInitFailed;
                        }
                        global_init_state.store(2, .release);
                        return;
                    }
                },
                else => std.atomic.spinLoopHint(),
            }
        }
    } else {
        return error.CurlInitFailed;
    }
}

/// Validate a TLS SNI `server_name` override. Rejects empty names (caller maps
/// empty to null) and characters that could inject URL authority/path/slist
/// delimiters (`:`, `/`, `\r`, `\n`, NUL, whitespace, `?`, `#`, `@`).
pub fn validateServerName(sni: []const u8) error{InvalidTlsServerName}!void {
    if (sni.len == 0) return error.InvalidTlsServerName;
    for (sni) |ch| {
        if (ch == ':' or ch == '/' or ch == '\r' or ch == '\n' or ch == 0 or
            ch <= ' ' or ch == '?' or ch == '#' or ch == '@' or ch == 0x7f)
        {
            return error.InvalidTlsServerName;
        }
    }
}

fn validateNoNul(value: []const u8) error{InvalidTlsConfig}!void {
    if (std.mem.indexOfScalar(u8, value, 0) != null) return error.InvalidTlsConfig;
}

/// Owned, validated TLS material prepared once per client and shared across
/// requests. When `client_key_data` is supplied in memory, it is staged into a
/// `0600` file inside a `0700` directory because libcurl's mbedTLS backend only
/// loads PEM private keys via `CURLOPT_SSLKEY` file path.
pub const PreparedTls = struct {
    ca_cert_data: ?[]u8 = null,
    ca_cert_path: ?[:0]u8 = null,
    client_cert_data: ?[]u8 = null,
    client_cert_path: ?[:0]u8 = null,
    client_key_path: ?[:0]u8 = null,
    server_name: ?[]u8 = null,
    insecure_skip_verify: bool = false,
    staged_dir_path: ?[]u8 = null,
    staged_key_path: ?[:0]u8 = null,

    pub fn init(allocator: std.mem.Allocator, io: Io, cfg: tls_mod.TlsConfig) !PreparedTls {
        const has_cert = cfg.client_cert_data != null or cfg.client_cert_path != null;
        const has_key = cfg.client_key_data != null or cfg.client_key_path != null;
        if (has_cert != has_key) return error.IncompleteClientCertificateConfig;

        if (cfg.ca_cert_path) |p| try validateNoNul(p);
        if (cfg.client_cert_path) |p| try validateNoNul(p);
        if (cfg.client_key_path) |p| try validateNoNul(p);

        const sni_opt: ?[]const u8 = if (cfg.server_name) |sni|
            (if (sni.len > 0) blk: {
                try validateServerName(sni);
                break :blk sni;
            } else null)
        else
            null;

        var prepared: PreparedTls = .{
            .insecure_skip_verify = cfg.insecure_skip_verify,
        };
        errdefer prepared.deinit(allocator, io);

        if (cfg.ca_cert_data) |v| prepared.ca_cert_data = try allocator.dupe(u8, v);
        if (cfg.ca_cert_path) |v| prepared.ca_cert_path = try std.fmt.allocPrintSentinel(allocator, "{s}", .{v}, 0);
        if (cfg.client_cert_data) |v| prepared.client_cert_data = try allocator.dupe(u8, v);
        if (cfg.client_cert_path) |v| prepared.client_cert_path = try std.fmt.allocPrintSentinel(allocator, "{s}", .{v}, 0);
        if (cfg.client_key_path) |v| prepared.client_key_path = try std.fmt.allocPrintSentinel(allocator, "{s}", .{v}, 0);
        if (sni_opt) |v| prepared.server_name = try allocator.dupe(u8, v);

        if (cfg.client_key_data) |key_pem| {
            var random: [16]u8 = undefined;
            try io.randomSecure(&random);
            const hex = std.fmt.bytesToHex(random, .lower);
            const dir_path = try std.fmt.allocPrint(allocator, "/tmp/klient-tls-{s}", .{&hex});
            errdefer allocator.free(dir_path);
            try Io.Dir.createDirAbsolute(io, dir_path, Io.File.Permissions.fromMode(0o700));
            errdefer Io.Dir.deleteDirAbsolute(io, dir_path) catch {};

            const key_path = try std.fmt.allocPrintSentinel(allocator, "{s}/client.key", .{dir_path}, 0);
            errdefer allocator.free(key_path);

            const file = try Io.Dir.createFileAbsolute(io, key_path, .{
                .exclusive = true,
                .permissions = Io.File.Permissions.fromMode(0o600),
            });
            defer file.close(io);
            errdefer Io.Dir.deleteFileAbsolute(io, key_path) catch {};

            var buffer: [4096]u8 = undefined;
            defer std.crypto.secureZero(u8, &buffer);
            var writer = file.writerStreaming(io, &buffer);
            try writer.interface.writeAll(key_pem);
            try writer.flush();

            prepared.staged_dir_path = dir_path;
            prepared.staged_key_path = key_path;
        }

        return prepared;
    }

    pub fn deinit(self: *PreparedTls, allocator: std.mem.Allocator, io: Io) void {
        if (self.staged_key_path) |key_path| {
            Io.Dir.deleteFileAbsolute(io, key_path) catch {};
            std.crypto.secureZero(u8, key_path);
            allocator.free(key_path);
        }
        if (self.staged_dir_path) |dir_path| {
            Io.Dir.deleteDirAbsolute(io, dir_path) catch {};
            allocator.free(dir_path);
        }
        if (self.ca_cert_data) |v| {
            std.crypto.secureZero(u8, v);
            allocator.free(v);
        }
        if (self.ca_cert_path) |v| allocator.free(v);
        if (self.client_cert_data) |v| {
            std.crypto.secureZero(u8, v);
            allocator.free(v);
        }
        if (self.client_cert_path) |v| allocator.free(v);
        if (self.client_key_path) |v| allocator.free(v);
        if (self.server_name) |v| allocator.free(v);
        self.* = .{};
    }
};

/// Rewritten request URL and `CURLOPT_CONNECT_TO` mapping when `server_name`
/// overrides TLS SNI + X.509 hostname verification while keeping TCP routing to
/// the original host and port.
pub const EffectiveTarget = struct {
    url: [:0]u8,
    connect_to: ?[:0]u8 = null,

    pub fn resolve(
        allocator: std.mem.Allocator,
        url: []const u8,
        server_name: ?[]const u8,
    ) !EffectiveTarget {
        try path_mod.validateRequestUrl(url);
        const sni = server_name orelse {
            return .{
                .url = try std.fmt.allocPrintSentinel(allocator, "{s}", .{url}, 0),
                .connect_to = null,
            };
        };
        if (sni.len == 0) {
            return .{
                .url = try std.fmt.allocPrintSentinel(allocator, "{s}", .{url}, 0),
                .connect_to = null,
            };
        }
        try validateServerName(sni);

        const uri = try std.Uri.parse(url);
        if (uri.user != null or uri.password != null) return error.InvalidRequestUrl;
        const prefix_len = uri.scheme.len + "://".len;
        if (url.len < prefix_len or !std.mem.eql(u8, url[uri.scheme.len..prefix_len], "://")) {
            return error.InvalidRequestUrl;
        }
        const after_scheme = url[prefix_len..];
        const auth_end = std.mem.indexOfAny(u8, after_scheme, "/?#") orelse after_scheme.len;
        const authority = after_scheme[0..auth_end];
        const path_and_query = after_scheme[auth_end..];
        const hostport = if (std.mem.lastIndexOfScalar(u8, authority, '@')) |at|
            authority[at + 1 ..]
        else
            authority;

        const connect_host: []const u8 = if (std.mem.startsWith(u8, hostport, "[")) blk: {
            const close_bracket = std.mem.indexOfScalar(u8, hostport, ']') orelse
                return error.InvalidRequestUrl;
            break :blk hostport[0 .. close_bracket + 1];
        } else blk: {
            const colon = std.mem.indexOfScalar(u8, hostport, ':');
            break :blk if (colon) |idx| hostport[0..idx] else hostport;
        };
        if (connect_host.len == 0) return error.InvalidRequestUrl;

        const default_port: u16 = if (std.ascii.eqlIgnoreCase(uri.scheme, "https") or
            std.ascii.eqlIgnoreCase(uri.scheme, "wss"))
            443
        else
            80;
        const port: u16 = uri.port orelse default_port;

        const rewritten_url = try std.fmt.allocPrintSentinel(
            allocator,
            "{s}://{s}:{d}{s}",
            .{ uri.scheme, sni, port, path_and_query },
            0,
        );
        errdefer allocator.free(rewritten_url);

        const connect_to = try std.fmt.allocPrintSentinel(
            allocator,
            "{s}:{d}:{s}:{d}",
            .{ sni, port, connect_host, port },
            0,
        );

        return .{
            .url = rewritten_url,
            .connect_to = connect_to,
        };
    }

    pub fn deinit(self: *EffectiveTarget, allocator: std.mem.Allocator) void {
        allocator.free(self.url);
        if (self.connect_to) |ct| allocator.free(ct);
        self.* = undefined;
    }
};

/// Result of one non-redirect-following HTTP attempt via `requestScoped`.
pub const ScopedOutcome = union(enum) {
    handled,
    redirect: struct {
        status: std.http.Status,
        location: ?[]u8,
    },
};

const curl_impl = struct {
    fn setopt(easy: *c.CURL, option: c.CURLoption, value: anytype) error{CurlSetoptFailed}!void {
        if (c.curl_easy_setopt(easy, option, value) != c.CURLE_OK) return error.CurlSetoptFailed;
    }

    fn systemCaBundle() ?[:0]const u8 {
        const candidates = [_][:0]const u8{
            "/etc/ssl/cert.pem",
            "/etc/ssl/certs/ca-certificates.crt",
            "/etc/pki/tls/certs/ca-bundle.crt",
        };
        for (candidates) |p| {
            if (std.c.access(p, std.c.F_OK) == 0) return p;
        }
        return null;
    }

    fn appendHeader(list: *?*c.struct_curl_slist, line: [:0]const u8) error{OutOfMemory}!void {
        list.* = c.curl_slist_append(list.*, line.ptr) orelse return error.OutOfMemory;
    }

    fn configureTls(
        easy: *c.CURL,
        prepared_tls: ?*const PreparedTls,
        same_origin: bool,
    ) !void {
        if (!same_origin or prepared_tls == null) {
            try setopt(easy, c.CURLOPT_SSL_VERIFYPEER, @as(c_long, 1));
            try setopt(easy, c.CURLOPT_SSL_VERIFYHOST, @as(c_long, 2));
            if (systemCaBundle()) |bundle| {
                try setopt(easy, c.CURLOPT_CAINFO, bundle.ptr);
            }
            return;
        }

        const tls = prepared_tls.?;
        if (tls.insecure_skip_verify) {
            try setopt(easy, c.CURLOPT_SSL_VERIFYPEER, @as(c_long, 0));
            try setopt(easy, c.CURLOPT_SSL_VERIFYHOST, @as(c_long, 0));
        } else {
            try setopt(easy, c.CURLOPT_SSL_VERIFYPEER, @as(c_long, 1));
            try setopt(easy, c.CURLOPT_SSL_VERIFYHOST, @as(c_long, 2));
            if (tls.ca_cert_data) |ca_pem| {
                try setopt(easy, c.CURLOPT_CAINFO, @as(?[*:0]const u8, null));
                var blob: c.struct_curl_blob = .{
                    .data = @constCast(ca_pem.ptr),
                    .len = ca_pem.len,
                    .flags = c.CURL_BLOB_COPY,
                };
                try setopt(easy, c.CURLOPT_CAINFO_BLOB, &blob);
            } else if (tls.ca_cert_path) |ca_path| {
                try setopt(easy, c.CURLOPT_CAINFO, ca_path.ptr);
            } else if (systemCaBundle()) |bundle| {
                try setopt(easy, c.CURLOPT_CAINFO, bundle.ptr);
            }
        }

        if (tls.client_cert_data) |cert_pem| {
            var cert_blob: c.struct_curl_blob = .{
                .data = @constCast(cert_pem.ptr),
                .len = cert_pem.len,
                .flags = c.CURL_BLOB_COPY,
            };
            try setopt(easy, c.CURLOPT_SSLCERT_BLOB, &cert_blob);
            try setopt(easy, c.CURLOPT_SSLCERTTYPE, "PEM");
        } else if (tls.client_cert_path) |cert_path| {
            try setopt(easy, c.CURLOPT_SSLCERT, cert_path.ptr);
            try setopt(easy, c.CURLOPT_SSLCERTTYPE, "PEM");
        }

        if (tls.staged_key_path orelse tls.client_key_path) |key_path| {
            try setopt(easy, c.CURLOPT_SSLKEY, key_path.ptr);
            try setopt(easy, c.CURLOPT_SSLKEYTYPE, "PEM");
        }
    }

    fn errorBufferIndicatesTls(err_buf: *const [c.CURL_ERROR_SIZE]u8) bool {
        const end = std.mem.indexOfScalar(u8, err_buf, 0) orelse err_buf.len;
        const msg = err_buf[0..end];
        if (msg.len == 0) return false;
        return std.mem.indexOf(u8, msg, "SSL") != null or
            std.mem.indexOf(u8, msg, "TLS") != null or
            std.mem.indexOf(u8, msg, "mbedTLS") != null or
            std.mem.indexOf(u8, msg, "certificate") != null or
            std.mem.indexOf(u8, msg, "cert") != null;
    }

    fn mapCommonCurlCode(
        code: c.CURLcode,
        err_buf: *const [c.CURL_ERROR_SIZE]u8,
        before_headers: bool,
    ) anyerror {
        return switch (code) {
            c.CURLE_COULDNT_CONNECT => error.ConnectionRefused,
            c.CURLE_COULDNT_RESOLVE_HOST, c.CURLE_COULDNT_RESOLVE_PROXY => error.UnknownHostName,
            c.CURLE_OPERATION_TIMEDOUT => error.ConnectionTimedOut,
            c.CURLE_OUT_OF_MEMORY => error.OutOfMemory,
            c.CURLE_URL_MALFORMAT => error.InvalidRequestUrl,
            c.CURLE_SSL_CONNECT_ERROR,
            c.CURLE_PEER_FAILED_VERIFICATION,
            c.CURLE_SSL_CERTPROBLEM,
            c.CURLE_SSL_CIPHER,
            c.CURLE_SSL_CACERT_BADFILE,
            c.CURLE_SSL_CRL_BADFILE,
            c.CURLE_SSL_ISSUER_ERROR,
            c.CURLE_SSL_PINNEDPUBKEYNOTMATCH,
            c.CURLE_SSL_INVALIDCERTSTATUS,
            c.CURLE_SSL_CLIENTCERT,
            c.CURLE_USE_SSL_FAILED,
            => error.TlsFailure,
            c.CURLE_RECV_ERROR, c.CURLE_SEND_ERROR, c.CURLE_GOT_NOTHING => blk: {
                if (before_headers and errorBufferIndicatesTls(err_buf)) {
                    break :blk error.TlsFailure;
                }
                break :blk error.ConnectionResetByPeer;
            },
            c.CURLE_HTTP2, c.CURLE_HTTP2_STREAM => error.ConnectionResetByPeer,
            c.CURLE_PARTIAL_FILE => error.UnexpectedEndOfStream,
            else => error.CurlFailed,
        };
    }

    const TransferState = struct {
        allocator: std.mem.Allocator,
        max_header_bytes: usize,
        header_bytes: usize = 0,
        headers_oversize: bool = false,
        header_oom: bool = false,
        body_oom: bool = false,
        status_code: u16 = 0,
        in_final_headers: bool = false,
        headers_complete: bool = false,
        retry_after_seconds: ?u32 = null,
        has_content_type: bool = false,
        has_location: bool = false,
        content_type: std.ArrayList(u8) = .empty,
        location: std.ArrayList(u8) = .empty,
        pending: std.ArrayList(u8) = .empty,
        pending_pos: usize = 0,
        paused: bool = false,
        error_buffer: [c.CURL_ERROR_SIZE]u8 = @splat(0),

        fn deinit(self: *TransferState) void {
            self.content_type.deinit(self.allocator);
            self.location.deinit(self.allocator);
            self.pending.deinit(self.allocator);
        }

        fn unreadLen(self: *const TransferState) usize {
            return self.pending.items.len - self.pending_pos;
        }

        fn compactIfNeeded(self: *TransferState) void {
            if (self.pending_pos == 0) return;
            if (self.pending_pos == self.pending.items.len) {
                self.pending_pos = 0;
                self.pending.clearRetainingCapacity();
                return;
            }
            if (self.pending_pos >= resume_low_water_bytes) {
                const rem = self.pending.items.len - self.pending_pos;
                @memmove(self.pending.items[0..rem], self.pending.items[self.pending_pos..]);
                self.pending.items.len = rem;
                self.pending_pos = 0;
            }
        }

        fn onHeader(data: [*c]u8, size: usize, count: usize, user: ?*anyopaque) callconv(.c) usize {
            const self: *TransferState = @ptrCast(@alignCast(user.?));
            const n = size * count;
            if (self.headers_complete) return n;

            self.header_bytes = std.math.add(usize, self.header_bytes, n) catch {
                self.headers_oversize = true;
                return 0;
            };
            if (self.header_bytes > self.max_header_bytes) {
                self.headers_oversize = true;
                return 0;
            }

            const line = std.mem.trimEnd(u8, data[0..n], "\r\n");
            if (std.mem.startsWith(u8, line, "HTTP/")) {
                var fields = std.mem.tokenizeScalar(u8, line, ' ');
                _ = fields.next();
                const parsed = std.fmt.parseInt(u16, fields.next() orelse "0", 10) catch 0;
                self.status_code = if (parsed >= 100 and parsed <= 599) parsed else 0;
                self.retry_after_seconds = null;
                self.content_type.clearRetainingCapacity();
                self.location.clearRetainingCapacity();
                self.has_content_type = false;
                self.has_location = false;
                self.in_final_headers = self.status_code >= 200;
                return n;
            }
            if (line.len == 0) {
                if (self.in_final_headers) {
                    self.in_final_headers = false;
                    self.headers_complete = true;
                }
                return n;
            }
            if (!self.in_final_headers) return n;

            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return n;
            const name = line[0..colon];
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "retry-after")) {
                self.retry_after_seconds = std.fmt.parseInt(u32, value, 10) catch null;
            } else if (std.ascii.eqlIgnoreCase(name, "content-type")) {
                self.content_type.clearRetainingCapacity();
                self.content_type.appendSlice(self.allocator, value) catch {
                    self.header_oom = true;
                    return 0;
                };
                self.has_content_type = true;
            } else if (std.ascii.eqlIgnoreCase(name, "location")) {
                self.location.clearRetainingCapacity();
                self.location.appendSlice(self.allocator, value) catch {
                    self.header_oom = true;
                    return 0;
                };
                self.has_location = true;
            }
            return n;
        }

        fn onWrite(data: [*c]u8, size: usize, count: usize, user: ?*anyopaque) callconv(.c) usize {
            const self: *TransferState = @ptrCast(@alignCast(user.?));
            const n = size * count;
            self.headers_complete = true;
            if (n == 0) return 0;

            if (self.unreadLen() >= pause_high_water_bytes) {
                self.paused = true;
                return @intCast(c.CURL_WRITEFUNC_PAUSE);
            }
            self.compactIfNeeded();
            self.pending.appendSlice(self.allocator, data[0..n]) catch {
                self.body_oom = true;
                return 0;
            };
            return n;
        }
    };

    fn mapTransferError(code: c.CURLcode, state: *const TransferState, before_headers: bool) anyerror {
        if (state.headers_oversize) return error.HttpHeadersOversize;
        if (state.header_oom or state.body_oom) return error.OutOfMemory;
        return mapCommonCurlCode(code, &state.error_buffer, before_headers);
    }

    const PullReader = struct {
        io: Io,
        multi: *c.CURLM,
        easy: *c.CURL,
        state: *TransferState,
        running: c_int,
        done_code: ?c.CURLcode,
        read_err: ?anyerror = null,
        read_buf: [reader_buf_len]u8 = undefined,
        interface: Io.Reader = undefined,

        fn initInPlace(
            self: *PullReader,
            io: Io,
            multi: *c.CURLM,
            easy: *c.CURL,
            state: *TransferState,
            running: c_int,
            done_code: ?c.CURLcode,
        ) void {
            self.io = io;
            self.multi = multi;
            self.easy = easy;
            self.state = state;
            self.running = running;
            self.done_code = done_code;
            self.read_err = null;
            self.interface = .{
                .vtable = &.{ .stream = stream, .readVec = readVec },
                .buffer = &self.read_buf,
                .seek = 0,
                .end = 0,
            };
        }

        fn readError(self: *const PullReader) ?anyerror {
            return self.read_err;
        }

        fn stream(r: *Io.Reader, _: *Io.Writer, _: Io.Limit) Io.Reader.StreamError!usize {
            try fill(r);
            return 0;
        }

        fn readVec(r: *Io.Reader, _: [][]u8) Io.Reader.Error!usize {
            try fill(r);
            return 0;
        }

        fn drainPendingIntoReader(self: *PullReader, r: *Io.Reader) bool {
            const avail = self.state.unreadLen();
            if (avail == 0) return false;
            const space = r.buffer.len - r.end;
            const n = @min(avail, space);
            @memcpy(
                r.buffer[r.end..][0..n],
                self.state.pending.items[self.state.pending_pos..][0..n],
            );
            r.end += n;
            self.state.pending_pos += n;
            self.state.compactIfNeeded();

            if (self.state.paused and self.state.unreadLen() < resume_low_water_bytes and self.done_code == null) {
                self.state.paused = false;
                _ = c.curl_easy_pause(self.easy, c.CURLPAUSE_CONT);
            }
            return true;
        }

        fn fill(r: *Io.Reader) Io.Reader.Error!void {
            const self: *PullReader = @alignCast(@fieldParentPtr("interface", r));
            if (r.seek > 0) {
                const kept = r.end - r.seek;
                @memmove(r.buffer[0..kept], r.buffer[r.seek..r.end]);
                r.seek = 0;
                r.end = kept;
            }
            if (r.end == r.buffer.len) return;

            if (self.drainPendingIntoReader(r)) {
                if (self.state.body_oom) {
                    self.read_err = error.OutOfMemory;
                    return error.ReadFailed;
                }
                return;
            }

            while (true) {
                self.io.checkCancel() catch |err| {
                    self.read_err = err;
                    return error.ReadFailed;
                };
                if (self.state.body_oom) {
                    self.read_err = error.OutOfMemory;
                    return error.ReadFailed;
                }
                if (self.done_code) |code| {
                    if (code == c.CURLE_OK) return error.EndOfStream;
                    self.read_err = mapTransferError(code, self.state, false);
                    return error.ReadFailed;
                }
                if (self.running == 0) {
                    return error.EndOfStream;
                }

                if (self.state.paused) {
                    self.state.paused = false;
                    _ = c.curl_easy_pause(self.easy, c.CURLPAUSE_CONT);
                    if (self.state.body_oom) {
                        self.read_err = error.OutOfMemory;
                        return error.ReadFailed;
                    }
                    if (self.drainPendingIntoReader(r)) return;
                }

                if (c.curl_multi_perform(self.multi, &self.running) != c.CURLM_OK) {
                    self.read_err = error.CurlFailed;
                    return error.ReadFailed;
                }

                var msgs: c_int = 0;
                while (c.curl_multi_info_read(self.multi, &msgs)) |msg| {
                    if (msg.*.msg == c.CURLMSG_DONE and msg.*.easy_handle == self.easy) {
                        self.done_code = msg.*.data.result;
                    }
                }

                if (self.state.body_oom) {
                    self.read_err = error.OutOfMemory;
                    return error.ReadFailed;
                }
                if (self.drainPendingIntoReader(r)) return;
                if (self.done_code != null or self.running == 0) continue;

                self.io.checkCancel() catch |err| {
                    self.read_err = err;
                    return error.ReadFailed;
                };
                if (c.curl_multi_poll(self.multi, null, 0, 100, null) != c.CURLM_OK) {
                    self.read_err = error.CurlFailed;
                    return error.ReadFailed;
                }
            }
        }
    };

    fn pollSocket(easy: *c.CURL, wait_multi: *c.CURLM, events: c_int) error{PollFailed}!void {
        var sock: c.curl_socket_t = c.CURL_SOCKET_BAD;
        if (c.curl_easy_getinfo(easy, c.CURLINFO_ACTIVESOCKET, &sock) != c.CURLE_OK or
            sock == c.CURL_SOCKET_BAD)
        {
            return error.PollFailed;
        }
        var waitfd = [1]c.struct_curl_waitfd{.{
            .fd = sock,
            .events = @intCast(events),
            .revents = 0,
        }};
        if (c.curl_multi_poll(wait_multi, &waitfd, 1, 1000, null) != c.CURLM_OK) {
            return error.PollFailed;
        }
    }

    const WsHeaderState = struct {
        allocator: std.mem.Allocator,
        status_code: u16 = 0,
        in_101: bool = false,
        headers_done: bool = false,
        header_oom: bool = false,
        has_protocol: bool = false,
        protocol: std.ArrayList(u8) = .empty,
        error_buffer: [c.CURL_ERROR_SIZE]u8 = @splat(0),

        fn deinit(self: *WsHeaderState) void {
            self.protocol.deinit(self.allocator);
        }

        fn onHeader(data: [*c]u8, size: usize, count: usize, user: ?*anyopaque) callconv(.c) usize {
            const self: *WsHeaderState = @ptrCast(@alignCast(user.?));
            const n = size * count;
            if (self.headers_done) return n;

            const line = std.mem.trimEnd(u8, data[0..n], "\r\n");
            if (std.mem.startsWith(u8, line, "HTTP/")) {
                var fields = std.mem.tokenizeScalar(u8, line, ' ');
                _ = fields.next();
                const parsed = std.fmt.parseInt(u16, fields.next() orelse "0", 10) catch 0;
                self.status_code = if (parsed >= 100 and parsed <= 599) parsed else 0;
                self.protocol.clearRetainingCapacity();
                self.has_protocol = false;
                self.in_101 = self.status_code == 101;
                return n;
            }
            if (line.len == 0) {
                if (self.status_code >= 101) {
                    self.headers_done = true;
                }
                return n;
            }
            if (!self.in_101) return n;

            const colon = std.mem.indexOfScalar(u8, line, ':') orelse return n;
            const name = line[0..colon];
            const value = std.mem.trim(u8, line[colon + 1 ..], " \t");
            if (std.ascii.eqlIgnoreCase(name, "sec-websocket-protocol")) {
                self.protocol.clearRetainingCapacity();
                self.protocol.appendSlice(self.allocator, value) catch {
                    self.header_oom = true;
                    return 0;
                };
                self.has_protocol = true;
            }
            return n;
        }
    };

    const WsHandleState = struct {
        easy: *c.CURL,
        wait_multi: *c.CURLM,
    };
};

/// Execute a single non-redirect-following HTTP/HTTPS attempt and either return
/// `.redirect` metadata or stream the response body to `callback`.
pub fn requestScoped(
    allocator: std.mem.Allocator,
    io: Io,
    method: std.http.Method,
    url: []const u8,
    request_body: ?[]const u8,
    content_type: []const u8,
    accept: ?[]const u8,
    auth_header: ?[]const u8,
    accept_compression: bool,
    max_header_bytes: usize,
    prepared_tls: ?*const PreparedTls,
    same_origin: bool,
    context: anytype,
    callback: anytype,
) !ScopedOutcome {
    if (enabled) {
        try io.checkCancel();
        try path_mod.validateRequestUrl(url);
        try path_mod.validateHeaderValue(content_type);
        if (accept) |acc| try path_mod.validateHeaderValue(acc);
        if (auth_header) |auth| try path_mod.validateHeaderValue(auth);

        try ensureGlobalInit();

        const effective_sni: ?[]const u8 = if (same_origin and prepared_tls != null)
            prepared_tls.?.server_name
        else
            null;
        var target = try EffectiveTarget.resolve(allocator, url, effective_sni);
        defer target.deinit(allocator);

        // Declare slists and callback state BEFORE multi/easy so LIFO defers
        // remove and destroy the curl handles before freeing referenced memory.
        var headers: ?*c.struct_curl_slist = null;
        defer if (headers) |h| c.curl_slist_free_all(h);

        var connect_to_list: ?*c.struct_curl_slist = null;
        defer if (connect_to_list) |ct| c.curl_slist_free_all(ct);

        var state: curl_impl.TransferState = .{
            .allocator = allocator,
            .max_header_bytes = max_header_bytes,
        };
        defer state.deinit();

        const multi = c.curl_multi_init() orelse return error.CurlInitFailed;
        defer _ = c.curl_multi_cleanup(multi);

        const easy = c.curl_easy_init() orelse return error.CurlInitFailed;
        defer {
            _ = c.curl_easy_setopt(easy, c.CURLOPT_HTTPHEADER, @as(?*c.struct_curl_slist, null));
            _ = c.curl_easy_setopt(easy, c.CURLOPT_CONNECT_TO, @as(?*c.struct_curl_slist, null));
            _ = c.curl_easy_setopt(easy, c.CURLOPT_HEADERDATA, @as(?*anyopaque, null));
            _ = c.curl_easy_setopt(easy, c.CURLOPT_WRITEDATA, @as(?*anyopaque, null));
            _ = c.curl_easy_setopt(easy, c.CURLOPT_ERRORBUFFER, @as(?[*]u8, null));
            c.curl_easy_cleanup(easy);
        }

        try curl_impl.setopt(easy, c.CURLOPT_URL, target.url.ptr);
        try curl_impl.setopt(easy, c.CURLOPT_PROTOCOLS_STR, "http,https");
        try curl_impl.setopt(easy, c.CURLOPT_FOLLOWLOCATION, @as(c_long, 0));
        try curl_impl.setopt(easy, c.CURLOPT_NOSIGNAL, @as(c_long, 1));
        try curl_impl.setopt(easy, c.CURLOPT_NOPROXY, "*");
        try curl_impl.setopt(easy, c.CURLOPT_HTTP_VERSION, c.CURL_HTTP_VERSION_2TLS);
        try curl_impl.setopt(easy, c.CURLOPT_ERRORBUFFER, &state.error_buffer);
        try curl_impl.setopt(easy, c.CURLOPT_HEADERFUNCTION, &curl_impl.TransferState.onHeader);
        try curl_impl.setopt(easy, c.CURLOPT_HEADERDATA, &state);
        try curl_impl.setopt(easy, c.CURLOPT_WRITEFUNCTION, &curl_impl.TransferState.onWrite);
        try curl_impl.setopt(easy, c.CURLOPT_WRITEDATA, &state);

        if (target.connect_to) |ct| {
            try curl_impl.appendHeader(&connect_to_list, ct);
            try curl_impl.setopt(easy, c.CURLOPT_CONNECT_TO, connect_to_list);
        }

        if (accept_compression) {
            try curl_impl.setopt(easy, c.CURLOPT_ACCEPT_ENCODING, "");
        } else {
            try curl_impl.setopt(easy, c.CURLOPT_ACCEPT_ENCODING, "identity");
        }

        switch (method) {
            .GET => {
                if (request_body) |body| {
                    const ptr: *const anyopaque = if (body.len > 0) body.ptr else "";
                    try curl_impl.setopt(easy, c.CURLOPT_POSTFIELDS, ptr);
                    try curl_impl.setopt(easy, c.CURLOPT_POSTFIELDSIZE_LARGE, @as(c.curl_off_t, @intCast(body.len)));
                    try curl_impl.setopt(easy, c.CURLOPT_CUSTOMREQUEST, "GET");
                    try curl_impl.appendHeader(&headers, "Expect:");
                } else {
                    try curl_impl.setopt(easy, c.CURLOPT_HTTPGET, @as(c_long, 1));
                }
            },
            .HEAD => {
                try curl_impl.setopt(easy, c.CURLOPT_NOBODY, @as(c_long, 1));
            },
            .POST => {
                const body = request_body orelse "";
                const ptr: *const anyopaque = if (body.len > 0) body.ptr else "";
                try curl_impl.setopt(easy, c.CURLOPT_POST, @as(c_long, 1));
                try curl_impl.setopt(easy, c.CURLOPT_POSTFIELDS, ptr);
                try curl_impl.setopt(easy, c.CURLOPT_POSTFIELDSIZE_LARGE, @as(c.curl_off_t, @intCast(body.len)));
                try curl_impl.appendHeader(&headers, "Expect:");
            },
            else => {
                if (request_body) |body| {
                    const ptr: *const anyopaque = if (body.len > 0) body.ptr else "";
                    try curl_impl.setopt(easy, c.CURLOPT_POSTFIELDS, ptr);
                    try curl_impl.setopt(easy, c.CURLOPT_POSTFIELDSIZE_LARGE, @as(c.curl_off_t, @intCast(body.len)));
                    try curl_impl.appendHeader(&headers, "Expect:");
                }
                try curl_impl.setopt(easy, c.CURLOPT_CUSTOMREQUEST, @tagName(method).ptr);
            },
        }

        if (request_body != null or method == .POST) {
            const ct_line = try std.fmt.allocPrintSentinel(allocator, "Content-Type: {s}", .{content_type}, 0);
            defer allocator.free(ct_line);
            try curl_impl.appendHeader(&headers, ct_line);
        }

        if (accept) |acc| {
            const acc_line = try std.fmt.allocPrintSentinel(allocator, "Accept: {s}", .{acc}, 0);
            defer allocator.free(acc_line);
            try curl_impl.appendHeader(&headers, acc_line);
        }

        if (same_origin) {
            if (auth_header) |auth| {
                const auth_line = try std.fmt.allocPrintSentinel(allocator, "Authorization: {s}", .{auth}, 0);
                defer {
                    std.crypto.secureZero(u8, auth_line);
                    allocator.free(auth_line);
                }
                try curl_impl.appendHeader(&headers, auth_line);
            }
        }

        if (headers != null) {
            try curl_impl.setopt(easy, c.CURLOPT_HTTPHEADER, headers);
        }

        if (std.ascii.startsWithIgnoreCase(url, "https://")) {
            try curl_impl.configureTls(easy, prepared_tls, same_origin);
        }

        if (c.curl_multi_add_handle(multi, easy) != c.CURLM_OK) {
            return error.CurlFailed;
        }
        defer _ = c.curl_multi_remove_handle(multi, easy);

        var running: c_int = 0;
        var done_code: ?c.CURLcode = null;
        while (!state.headers_complete) {
            try io.checkCancel();
            if (c.curl_multi_perform(multi, &running) != c.CURLM_OK) {
                return error.CurlFailed;
            }
            var msgs: c_int = 0;
            while (c.curl_multi_info_read(multi, &msgs)) |msg| {
                if (msg.*.msg == c.CURLMSG_DONE and msg.*.easy_handle == easy) {
                    done_code = msg.*.data.result;
                }
            }

            if (state.headers_oversize) return error.HttpHeadersOversize;
            if (state.header_oom or state.body_oom) return error.OutOfMemory;
            if (state.headers_complete) break;
            if (done_code != null or running == 0) break;

            try io.checkCancel();
            if (c.curl_multi_poll(multi, null, 0, 100, null) != c.CURLM_OK) {
                return error.CurlFailed;
            }
        }

        if (state.headers_oversize) return error.HttpHeadersOversize;
        if (state.header_oom or state.body_oom) return error.OutOfMemory;

        if (!state.headers_complete) {
            if (done_code) |code| {
                if (code != c.CURLE_OK) return curl_impl.mapTransferError(code, &state, true);
            }
            return error.ConnectionResetByPeer;
        }

        var resp_code: c_long = 0;
        _ = c.curl_easy_getinfo(easy, c.CURLINFO_RESPONSE_CODE, &resp_code);
        const code_u16: u16 = if (resp_code >= 100 and resp_code <= 599)
            @intCast(resp_code)
        else if (state.status_code >= 100 and state.status_code <= 599)
            state.status_code
        else
            return error.CurlFailed;

        const status: std.http.Status = @fromBackingInt(@as(u10, @intCast(code_u16)));
        if (status.class() == .redirect) {
            const loc_owned: ?[]u8 = if (state.has_location)
                try state.location.toOwnedSlice(allocator)
            else
                null;
            return .{ .redirect = .{ .status = status, .location = loc_owned } };
        }

        var pull_reader: curl_impl.PullReader = undefined;
        pull_reader.initInPlace(io, multi, easy, &state, running, done_code);

        const ct_slice: ?[]const u8 = if (state.has_content_type) state.content_type.items else null;
        callback(context, client_mod.StreamResponseMeta{
            .status = status,
            .retry_after_seconds = state.retry_after_seconds,
            .content_type = ct_slice,
        }, &pull_reader.interface) catch |err| {
            if (err == error.ReadFailed) {
                return pull_reader.readError() orelse error.ReadFailed;
            }
            return err;
        };
        return .handled;
    } else {
        unreachable;
    }
}

fn subprotocolListContains(offered_list: []const u8, candidate: []const u8) bool {
    var it = std.mem.splitScalar(u8, offered_list, ',');
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len > 0 and std.mem.eql(u8, trimmed, candidate)) return true;
    }
    return false;
}

fn firstSubprotocolToken(offered_list: []const u8) []const u8 {
    var it = std.mem.splitScalar(u8, offered_list, ',');
    while (it.next()) |part| {
        const trimmed = std.mem.trim(u8, part, " \t");
        if (trimmed.len > 0) return trimmed;
    }
    return offered_list;
}

fn toWebSocketSchemeUrl(allocator: std.mem.Allocator, url: []const u8) ![]u8 {
    if (std.ascii.startsWithIgnoreCase(url, "https://")) {
        return std.fmt.allocPrint(allocator, "wss://{s}", .{url["https://".len..]});
    }
    if (std.ascii.startsWithIgnoreCase(url, "http://")) {
        return std.fmt.allocPrint(allocator, "ws://{s}", .{url["http://".len..]});
    }
    return allocator.dupe(u8, url);
}

/// Raw WebSocket byte stream backed by libcurl `CURLOPT_CONNECT_ONLY = 2` with
/// `curl_easy_recv` / `curl_easy_send` over the upgraded TLS connection so
/// `WebSocketConnection` uses its RFC 6455 framing over mTLS, custom CAs,
/// `insecure_skip_verify`, and `server_name`.
pub const WsStream = struct {
    io: Io,
    handles: if (enabled) curl_impl.WsHandleState else void,
    negotiated_protocol: []u8,
    read_buf: [reader_buf_len]u8 = undefined,
    write_buf: [writer_buf_len]u8 = undefined,
    reader_iface: Io.Reader = undefined,
    writer_iface: Io.Writer = undefined,

    pub fn connect(
        allocator: std.mem.Allocator,
        io: Io,
        raw_url: []const u8,
        subprotocol: []const u8,
        token: ?[]const u8,
        prepared_tls: ?*const PreparedTls,
    ) !*WsStream {
        if (enabled) {
            try io.checkCancel();
            try path_mod.validateRequestUrl(raw_url);
            try path_mod.validateHeaderValue(subprotocol);
            if (token) |t| try path_mod.validateBearerToken(t);

            try ensureGlobalInit();

            const ws_scheme_url = try toWebSocketSchemeUrl(allocator, raw_url);
            defer allocator.free(ws_scheme_url);

            const sni: ?[]const u8 = if (prepared_tls) |tls| tls.server_name else null;
            var target = try EffectiveTarget.resolve(allocator, ws_scheme_url, sni);
            defer target.deinit(allocator);

            var headers: ?*c.struct_curl_slist = null;
            defer if (headers) |h| c.curl_slist_free_all(h);

            var connect_to_list: ?*c.struct_curl_slist = null;
            defer if (connect_to_list) |ct| c.curl_slist_free_all(ct);

            var hdr_state: curl_impl.WsHeaderState = .{ .allocator = allocator };
            defer hdr_state.deinit();

            const wait_multi = c.curl_multi_init() orelse return error.CurlInitFailed;
            errdefer _ = c.curl_multi_cleanup(wait_multi);

            const easy = c.curl_easy_init() orelse return error.CurlInitFailed;
            errdefer {
                _ = c.curl_easy_setopt(easy, c.CURLOPT_HTTPHEADER, @as(?*c.struct_curl_slist, null));
                _ = c.curl_easy_setopt(easy, c.CURLOPT_CONNECT_TO, @as(?*c.struct_curl_slist, null));
                _ = c.curl_easy_setopt(easy, c.CURLOPT_HEADERFUNCTION, @as(?*const anyopaque, null));
                _ = c.curl_easy_setopt(easy, c.CURLOPT_HEADERDATA, @as(?*anyopaque, null));
                _ = c.curl_easy_setopt(easy, c.CURLOPT_ERRORBUFFER, @as(?[*]u8, null));
                c.curl_easy_cleanup(easy);
            }

            try curl_impl.setopt(easy, c.CURLOPT_URL, target.url.ptr);
            try curl_impl.setopt(easy, c.CURLOPT_PROTOCOLS_STR, "ws,wss");
            try curl_impl.setopt(easy, c.CURLOPT_HTTP_VERSION, c.CURL_HTTP_VERSION_1_1);
            try curl_impl.setopt(easy, c.CURLOPT_CONNECT_ONLY, @as(c_long, 2));
            try curl_impl.setopt(easy, c.CURLOPT_WS_OPTIONS, c.CURLWS_RAW_MODE);
            try curl_impl.setopt(easy, c.CURLOPT_NOSIGNAL, @as(c_long, 1));
            try curl_impl.setopt(easy, c.CURLOPT_NOPROXY, "*");
            try curl_impl.setopt(easy, c.CURLOPT_FOLLOWLOCATION, @as(c_long, 0));
            try curl_impl.setopt(easy, c.CURLOPT_ERRORBUFFER, &hdr_state.error_buffer);
            try curl_impl.setopt(easy, c.CURLOPT_HEADERFUNCTION, &curl_impl.WsHeaderState.onHeader);
            try curl_impl.setopt(easy, c.CURLOPT_HEADERDATA, &hdr_state);

            if (target.connect_to) |ct| {
                try curl_impl.appendHeader(&connect_to_list, ct);
                try curl_impl.setopt(easy, c.CURLOPT_CONNECT_TO, connect_to_list);
            }

            const proto_line = try std.fmt.allocPrintSentinel(
                allocator,
                "Sec-WebSocket-Protocol: {s}",
                .{subprotocol},
                0,
            );
            defer allocator.free(proto_line);
            try curl_impl.appendHeader(&headers, proto_line);

            if (token) |tok| {
                const auth_line = try std.fmt.allocPrintSentinel(
                    allocator,
                    "Authorization: Bearer {s}",
                    .{tok},
                    0,
                );
                defer {
                    std.crypto.secureZero(u8, auth_line);
                    allocator.free(auth_line);
                }
                try curl_impl.appendHeader(&headers, auth_line);
            }
            try curl_impl.setopt(easy, c.CURLOPT_HTTPHEADER, headers);

            if (std.ascii.startsWithIgnoreCase(ws_scheme_url, "wss://")) {
                try curl_impl.configureTls(easy, prepared_tls, true);
            }

            const rc = c.curl_easy_perform(easy);
            if (hdr_state.header_oom) return error.OutOfMemory;

            // Detach stack-scoped slists and callback pointers now that handshake completed.
            _ = c.curl_easy_setopt(easy, c.CURLOPT_HTTPHEADER, @as(?*c.struct_curl_slist, null));
            _ = c.curl_easy_setopt(easy, c.CURLOPT_CONNECT_TO, @as(?*c.struct_curl_slist, null));
            _ = c.curl_easy_setopt(easy, c.CURLOPT_HEADERFUNCTION, @as(?*const anyopaque, null));
            _ = c.curl_easy_setopt(easy, c.CURLOPT_HEADERDATA, @as(?*anyopaque, null));
            _ = c.curl_easy_setopt(easy, c.CURLOPT_ERRORBUFFER, @as(?[*]u8, null));

            var resp_code: c_long = 0;
            _ = c.curl_easy_getinfo(easy, c.CURLINFO_RESPONSE_CODE, &resp_code);
            if (rc != c.CURLE_OK) {
                if (resp_code > 0 and resp_code != 101) return error.UpgradeFailed;
                if (rc == c.CURLE_WEIRD_SERVER_REPLY or rc == c.CURLE_HTTP_RETURNED_ERROR) {
                    return error.UpgradeFailed;
                }
                return curl_impl.mapCommonCurlCode(rc, &hdr_state.error_buffer, true);
            }
            if (resp_code != 101) return error.UpgradeFailed;

            const chosen_proto: []const u8 = if (hdr_state.has_protocol) blk: {
                if (hdr_state.protocol.items.len == 0 or
                    !subprotocolListContains(subprotocol, hdr_state.protocol.items))
                {
                    return error.UnsupportedSubprotocol;
                }
                break :blk hdr_state.protocol.items;
            } else firstSubprotocolToken(subprotocol);

            const negotiated = try allocator.dupe(u8, chosen_proto);
            errdefer allocator.free(negotiated);

            const self = try allocator.create(WsStream);
            self.* = .{
                .io = io,
                .handles = .{ .easy = easy, .wait_multi = wait_multi },
                .negotiated_protocol = negotiated,
            };
            self.reader_iface = .{
                .vtable = &.{ .stream = readerStream, .readVec = readerReadVec },
                .buffer = &self.read_buf,
                .seek = 0,
                .end = 0,
            };
            self.writer_iface = .{
                .vtable = &.{ .drain = writerDrain },
                .buffer = &self.write_buf,
                .end = 0,
            };
            return self;
        } else {
            unreachable;
        }
    }

    pub fn negotiatedSubprotocol(self: *const WsStream) []const u8 {
        return self.negotiated_protocol;
    }

    pub fn reader(self: *WsStream) *Io.Reader {
        return &self.reader_iface;
    }

    pub fn writer(self: *WsStream) *Io.Writer {
        return &self.writer_iface;
    }

    pub fn deinit(self: *WsStream, allocator: std.mem.Allocator) void {
        if (enabled) {
            c.curl_easy_cleanup(self.handles.easy);
            _ = c.curl_multi_cleanup(self.handles.wait_multi);
        }
        allocator.free(self.negotiated_protocol);
        allocator.destroy(self);
    }

    fn readerStream(r: *Io.Reader, _: *Io.Writer, _: Io.Limit) Io.Reader.StreamError!usize {
        try readerFill(r);
        return 0;
    }

    fn readerReadVec(r: *Io.Reader, _: [][]u8) Io.Reader.Error!usize {
        try readerFill(r);
        return 0;
    }

    fn readerFill(r: *Io.Reader) Io.Reader.Error!void {
        if (enabled) {
            const self: *WsStream = @alignCast(@fieldParentPtr("reader_iface", r));
            if (r.seek > 0) {
                const kept = r.end - r.seek;
                @memmove(r.buffer[0..kept], r.buffer[r.seek..r.end]);
                r.seek = 0;
                r.end = kept;
            }
            if (r.end == r.buffer.len) return;
            const dst = r.buffer[r.end..];

            while (true) {
                self.io.checkCancel() catch return error.ReadFailed;
                var nread: usize = 0;
                const rc = c.curl_easy_recv(self.handles.easy, dst.ptr, dst.len, &nread);
                if (rc == c.CURLE_OK) {
                    if (nread == 0) return error.EndOfStream;
                    r.end += nread;
                    return;
                }
                if (rc == c.CURLE_AGAIN) {
                    self.io.checkCancel() catch return error.ReadFailed;
                    curl_impl.pollSocket(
                        self.handles.easy,
                        self.handles.wait_multi,
                        c.CURL_WAIT_POLLIN,
                    ) catch return error.ReadFailed;
                    continue;
                }
                if (rc == c.CURLE_GOT_NOTHING) return error.EndOfStream;
                return error.ReadFailed;
            }
        } else {
            unreachable;
        }
    }

    fn sendAllRaw(self: *WsStream, bytes: []const u8) Io.Writer.Error!void {
        if (enabled) {
            var offset: usize = 0;
            while (offset < bytes.len) {
                self.io.checkCancel() catch return error.WriteFailed;
                var nsent: usize = 0;
                const rem = bytes[offset..];
                const rc = c.curl_easy_send(self.handles.easy, rem.ptr, rem.len, &nsent);
                if (rc == c.CURLE_OK) {
                    if (nsent == 0) return error.WriteFailed;
                    offset += nsent;
                    continue;
                }
                if (rc == c.CURLE_AGAIN) {
                    self.io.checkCancel() catch return error.WriteFailed;
                    curl_impl.pollSocket(
                        self.handles.easy,
                        self.handles.wait_multi,
                        c.CURL_WAIT_POLLOUT,
                    ) catch return error.WriteFailed;
                    continue;
                }
                return error.WriteFailed;
            }
        } else {
            unreachable;
        }
    }

    fn writerDrain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *WsStream = @alignCast(@fieldParentPtr("writer_iface", w));
        if (w.end > 0) {
            try self.sendAllRaw(w.buffer[0..w.end]);
            w.end = 0;
        }
        if (data.len == 0) return 0;

        var total_from_data: usize = 0;
        for (data[0 .. data.len - 1]) |slice| {
            if (slice.len > 0) {
                try self.sendAllRaw(slice);
                total_from_data += slice.len;
            }
        }
        const pattern = data[data.len - 1];
        if (pattern.len > 0 and splat > 0) {
            for (0..splat) |_| {
                try self.sendAllRaw(pattern);
                total_from_data += pattern.len;
            }
        }
        return total_from_data;
    }
};

const testing = std.testing;

test "PreparedTls rejects incomplete client certificate configuration" {
    try testing.expectError(
        error.IncompleteClientCertificateConfig,
        PreparedTls.init(testing.allocator, testing.io, .{ .client_cert_data = "CERT" }),
    );
    try testing.expectError(
        error.IncompleteClientCertificateConfig,
        PreparedTls.init(testing.allocator, testing.io, .{ .client_key_path = "/tmp/k.pem" }),
    );
}

test "PreparedTls stages client key in memory and removes staged files on deinit" {
    var prepared = try PreparedTls.init(testing.allocator, testing.io, .{
        .client_cert_data = "CERT-PEM",
        .client_key_data = "KEY-PEM",
        .ca_cert_data = "CA-PEM",
    });
    const dir_copy = try testing.allocator.dupe(u8, prepared.staged_dir_path.?);
    defer testing.allocator.free(dir_copy);
    const key_copy = try testing.allocator.dupe(u8, prepared.staged_key_path.?);
    defer testing.allocator.free(key_copy);

    {
        const f = try Io.Dir.openFileAbsolute(testing.io, key_copy, .{});
        f.close(testing.io);
    }

    prepared.deinit(testing.allocator, testing.io);

    try testing.expectError(error.FileNotFound, Io.Dir.openFileAbsolute(testing.io, key_copy, .{}));
    try testing.expectError(error.FileNotFound, Io.Dir.openDirAbsolute(testing.io, dir_copy, .{}));
}

test "EffectiveTarget rewrites host and builds connect_to for IPv4, IPv6, and default ports" {
    {
        var t = try EffectiveTarget.resolve(
            testing.allocator,
            "https://127.0.0.1:54321/api/v1/pods?limit=1",
            "kubernetes.default.svc",
        );
        defer t.deinit(testing.allocator);
        try testing.expectEqualStrings("https://kubernetes.default.svc:54321/api/v1/pods?limit=1", t.url);
        try testing.expectEqualStrings("kubernetes.default.svc:54321:127.0.0.1:54321", t.connect_to.?);
    }
    {
        var t = try EffectiveTarget.resolve(
            testing.allocator,
            "wss://[::1]:6443/api/v1/namespaces/default/pods/p/exec?stdout=true",
            "api.cluster.local",
        );
        defer t.deinit(testing.allocator);
        try testing.expectEqualStrings("wss://api.cluster.local:6443/api/v1/namespaces/default/pods/p/exec?stdout=true", t.url);
        try testing.expectEqualStrings("api.cluster.local:6443:[::1]:6443", t.connect_to.?);
    }
    {
        var t = try EffectiveTarget.resolve(
            testing.allocator,
            "https://10.0.0.1/version",
            "kubernetes",
        );
        defer t.deinit(testing.allocator);
        try testing.expectEqualStrings("https://kubernetes:443/version", t.url);
        try testing.expectEqualStrings("kubernetes:443:10.0.0.1:443", t.connect_to.?);
    }
    try testing.expectError(
        error.InvalidTlsServerName,
        EffectiveTarget.resolve(testing.allocator, "https://127.0.0.1:6443/version", "bad:port"),
    );
    try testing.expectError(
        error.InvalidTlsServerName,
        EffectiveTarget.resolve(testing.allocator, "https://127.0.0.1:6443/version", "bad/path"),
    );
}
