const std = @import("std");
const klient = @import("klient");

const MtlsFixture = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    child: std.process.Child,
    port: u16,
    base_url: []u8,
    temp_dir: ?[]u8,
    ca_path: []u8,
    cert_path: []u8,
    key_path: []u8,
    ca_pem: []u8,
    cert_pem: []u8,
    key_pem: []u8,

    fn start(allocator: std.mem.Allocator, io: std.Io) !MtlsFixture {
        var child = try std.process.spawn(io, .{
            .argv = &.{ "python3", "tests/entrypoints/mtls_fixture_server.py" },
            .stdin = .ignore,
            .stdout = .pipe,
            .stderr = .inherit,
        });
        errdefer child.kill(io);

        var stdout_buf: [4096]u8 = undefined;
        var stdout_reader = child.stdout.?.readerStreaming(io, &stdout_buf);
        const raw_line = (try stdout_reader.interface.takeDelimiter('\n')) orelse return error.FixtureStartupFailed;
        const line = std.mem.trimEnd(u8, raw_line, "\r");

        var tok = std.mem.tokenizeScalar(u8, line, ' ');
        const tag = tok.next() orelse return error.InvalidFixtureReadyLine;
        if (!std.mem.eql(u8, tag, "READY")) return error.InvalidFixtureReadyLine;

        const port_str = tok.next() orelse return error.InvalidFixtureReadyLine;
        const port = try std.fmt.parseInt(u16, port_str, 10);

        const ca_tok = tok.next() orelse return error.InvalidFixtureReadyLine;
        const cert_tok = tok.next() orelse return error.InvalidFixtureReadyLine;
        const key_tok = tok.next() orelse return error.InvalidFixtureReadyLine;

        const ca_path = try allocator.dupe(u8, ca_tok);
        errdefer allocator.free(ca_path);
        const cert_path = try allocator.dupe(u8, cert_tok);
        errdefer allocator.free(cert_path);
        const key_path = try allocator.dupe(u8, key_tok);
        errdefer allocator.free(key_path);

        const temp_dir = if (std.Io.Dir.path.dirname(ca_path)) |d|
            try allocator.dupe(u8, d)
        else
            null;
        errdefer if (temp_dir) |d| allocator.free(d);

        const base_url = try std.fmt.allocPrint(allocator, "https://127.0.0.1:{d}", .{port});
        errdefer allocator.free(base_url);

        const cwd = std.Io.Dir.cwd();
        const ca_pem = try cwd.readFileAlloc(io, ca_path, allocator, .limited(64 * 1024));
        errdefer allocator.free(ca_pem);
        const cert_pem = try cwd.readFileAlloc(io, cert_path, allocator, .limited(64 * 1024));
        errdefer allocator.free(cert_pem);
        const key_pem = try cwd.readFileAlloc(io, key_path, allocator, .limited(64 * 1024));
        errdefer allocator.free(key_pem);

        return .{
            .allocator = allocator,
            .io = io,
            .child = child,
            .port = port,
            .base_url = base_url,
            .temp_dir = temp_dir,
            .ca_path = ca_path,
            .cert_path = cert_path,
            .key_path = key_path,
            .ca_pem = ca_pem,
            .cert_pem = cert_pem,
            .key_pem = key_pem,
        };
    }

    fn deinit(self: *MtlsFixture) void {
        self.child.kill(self.io);
        if (self.temp_dir) |d| {
            std.Io.Dir.cwd().deleteTree(self.io, d) catch {};
            self.allocator.free(d);
        }
        self.allocator.free(self.key_pem);
        self.allocator.free(self.cert_pem);
        self.allocator.free(self.ca_pem);
        self.allocator.free(self.base_url);
        self.allocator.free(self.key_path);
        self.allocator.free(self.cert_path);
        self.allocator.free(self.ca_path);
    }
};

test "mTLS: K8sClient.init rejects incomplete client certificate configuration" {
    try std.testing.expect(klient.tls_c_enabled);
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    try std.testing.expectError(error.IncompleteClientCertificateConfig, klient.K8sClient.init(allocator, io, .{
        .server = "https://127.0.0.1:6443",
        .tls_config = .{
            .client_cert_data = "-----BEGIN CERTIFICATE-----\n",
        },
    }));

    try std.testing.expectError(error.IncompleteClientCertificateConfig, klient.K8sClient.init(allocator, io, .{
        .server = "https://127.0.0.1:6443",
        .tls_config = .{
            .client_key_data = "-----BEGIN PRIVATE KEY-----\n",
        },
    }));

    try std.testing.expectError(error.IncompleteClientCertificateConfig, klient.K8sClient.init(allocator, io, .{
        .server = "https://127.0.0.1:6443",
        .tls_config = .{
            .client_cert_path = "/tmp/cert.pem",
        },
    }));

    try std.testing.expectError(error.IncompleteClientCertificateConfig, klient.K8sClient.init(allocator, io, .{
        .server = "https://127.0.0.1:6443",
        .tls_config = .{
            .client_key_path = "/tmp/key.pem",
        },
    }));
}

test "mTLS: handshake verification, typed Protobuf CRUD, streaming, file certs, and WebSocket" {
    try std.testing.expect(klient.tls_c_enabled);
    const allocator = std.testing.allocator;
    const io = std.testing.io;

    var fixture = try MtlsFixture.start(allocator, io);
    defer fixture.deinit();

    // 2. Client WITHOUT client certificate is rejected by CERT_REQUIRED mTLS server.
    {
        var no_cert_client = try klient.K8sClient.init(allocator, io, .{
            .server = fixture.base_url,
            .tls_config = .{
                .ca_cert_data = fixture.ca_pem,
                .server_name = "kubernetes.default.svc",
            },
            .retry_config = .{ .max_attempts = 0 },
        });
        defer no_cert_client.deinit();

        if (no_cert_client.request(.GET, "/healthz", null)) |body| {
            allocator.free(body);
            return error.ExpectedMtlsRejection;
        } else |err| {
            try std.testing.expect(err != error.K8sApiError);
        }
    }

    // 3. Client WITH certs but WITHOUT server_name fails SAN verification against 127.0.0.1.
    {
        var missing_sni_client = try klient.K8sClient.init(allocator, io, .{
            .server = fixture.base_url,
            .tls_config = .{
                .ca_cert_data = fixture.ca_pem,
                .client_cert_data = fixture.cert_pem,
                .client_key_data = fixture.key_pem,
            },
            .retry_config = .{ .max_attempts = 0 },
        });
        defer missing_sni_client.deinit();

        try std.testing.expectError(
            error.TlsFailure,
            missing_sni_client.request(.GET, "/healthz", null),
        );
    }

    // 4. Full mTLS + SNI override: healthz, typed Protobuf CRUD + Status error_sink, and streamGet.
    {
        var client = try klient.K8sClient.init(allocator, io, .{
            .server = fixture.base_url,
            .tls_config = .{
                .ca_cert_data = fixture.ca_pem,
                .client_cert_data = fixture.cert_pem,
                .client_key_data = fixture.key_pem,
                .server_name = "kubernetes.default.svc",
            },
            .retry_config = .{ .max_attempts = 0 },
        });
        defer client.deinit();

        const health = try client.request(.GET, "/healthz", null);
        defer allocator.free(health);
        try std.testing.expectEqualStrings("ok", health);

        var pods = klient.Pods.init(&client);

        var containers = [_]klient.types.Container{
            .{
                .name = "app",
                .image = "nginx:1.27",
            },
        };
        const desired_pod: klient.Pod = .{
            .metadata = .{
                .name = "echo-pod",
                .namespace = "default",
            },
            .spec = .{
                .containers = &containers,
            },
        };

        var created = try pods.client.createProtobuf(desired_pod, "default");
        defer created.deinit();
        try std.testing.expectEqualStrings("echo-pod", created.value.metadata.name);
        try std.testing.expectEqual(@as(usize, 1), created.value.spec.?.containers.?.len);
        try std.testing.expectEqualStrings("app", created.value.spec.?.containers.?[0].name.?);
        try std.testing.expectEqualStrings("nginx:1.27", created.value.spec.?.containers.?[0].image.?);

        var fetched = try pods.client.getProtobuf("echo-pod", "default");
        defer fetched.deinit();
        try std.testing.expectEqualStrings("echo-pod", fetched.value.metadata.name);
        try std.testing.expectEqual(@as(usize, 1), fetched.value.spec.?.containers.?.len);
        try std.testing.expectEqualStrings("app", fetched.value.spec.?.containers.?[0].name.?);
        try std.testing.expectEqualStrings("nginx:1.27", fetched.value.spec.?.containers.?[0].image.?);

        var updated_containers = [_]klient.types.Container{
            .{
                .name = "app",
                .image = "nginx:1.27-alpine",
            },
        };
        const updated_pod: klient.Pod = .{
            .metadata = .{
                .name = "echo-pod",
                .namespace = "default",
            },
            .spec = .{
                .containers = &updated_containers,
            },
        };
        var updated = try pods.client.updateProtobuf(updated_pod, "default");
        defer updated.deinit();
        try std.testing.expectEqualStrings("nginx:1.27-alpine", updated.value.spec.?.containers.?[0].image.?);

        var api_err: ?klient.K8sClient.ApiError = null;
        defer if (api_err) |*e| e.deinit(allocator);
        pods.client.error_sink = &api_err;

        try std.testing.expectError(error.K8sApiError, pods.client.getProtobuf("missing", "default"));
        try std.testing.expect(api_err != null);
        const status_err = api_err.?;
        try std.testing.expectEqual(404, status_err.code.?);
        try std.testing.expectEqualStrings("NotFound", status_err.reason.?);
        try std.testing.expectEqualStrings("pods \"missing\" not found", status_err.message.?);

        const StreamCollector = struct {
            alloc: std.mem.Allocator,
            collected: ?[]u8 = null,

            fn callback(
                ctx: *@This(),
                meta: klient.StreamResponseMeta,
                reader: *std.Io.Reader,
            ) anyerror!void {
                const status_code: u16 = switch (@typeInfo(@TypeOf(meta.status))) {
                    .@"enum" => @backingInt(meta.status),
                    else => @intCast(meta.status),
                };
                try std.testing.expectEqual(@as(u16, 200), status_code);
                ctx.collected = try reader.allocRemaining(ctx.alloc, .limited(64 * 1024));
            }
        };

        var collector: StreamCollector = .{ .alloc = allocator };
        defer if (collector.collected) |buf| allocator.free(buf);
        try client.streamGet(io, "/stream", .{}, &collector, StreamCollector.callback);
        try std.testing.expect(collector.collected != null);
        try std.testing.expectEqualStrings("chunk-1\nchunk-2\nchunk-3\n", collector.collected.?);
    }

    // 5. File-path client credentials + insecure_skip_verify = true (no CA, no server_name).
    {
        var file_cert_client = try klient.K8sClient.init(allocator, io, .{
            .server = fixture.base_url,
            .tls_config = .{
                .client_cert_path = fixture.cert_path,
                .client_key_path = fixture.key_path,
                .insecure_skip_verify = true,
            },
            .retry_config = .{ .max_attempts = 0 },
        });
        defer file_cert_client.deinit();

        const health = try file_cert_client.request(.GET, "/healthz", null);
        defer allocator.free(health);
        try std.testing.expectEqualStrings("ok", health);
    }

    // 6. WebSocketClient.initWithTls over mTLS + SNI override on /ws-exec.
    {
        var ws_client = try klient.WebSocketClient.initWithTls(
            allocator,
            io,
            fixture.base_url,
            null,
            .{
                .ca_cert_data = fixture.ca_pem,
                .client_cert_data = fixture.cert_pem,
                .client_key_data = fixture.key_pem,
                .server_name = "kubernetes.default.svc",
            },
        );
        defer ws_client.deinit();

        var conn = try ws_client.connect("/ws-exec", "v5.channel.k8s.io");
        defer conn.deinit();

        try conn.sendChannel(0, "ping");

        const msg = try conn.receive();
        defer msg.deinit(allocator);
        try std.testing.expectEqual(@as(u8, 1), msg.channel);
        try std.testing.expectEqualStrings("mtls-ws:ping", msg.data);
    }
}
