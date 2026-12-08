const std = @import("std");
const klient = @import("klient");
const pb = klient.protobuf;
const testing = std.testing;

const pod_list_pb = @embedFile("fixtures/protobuf/pod_list.pb");

test "K8sClient exposes raw Protobuf requests" {
    var client = try klient.K8sClient.init(std.testing.allocator, std.testing.io, .{
        .server = "https://test.example.com",
        .token = "test-token",
    });
    defer client.deinit();

    try std.testing.expect(@hasDecl(@TypeOf(client), "requestWithProtobuf"));
}

test "Kubernetes Protobuf content types are distinct" {
    const content_type = "application/vnd.kubernetes.protobuf";
    const content_type_with_charset = "application/vnd.kubernetes.protobuf;charset=utf-8";

    try std.testing.expect(!std.mem.eql(u8, content_type, content_type_with_charset));
    try std.testing.expect(std.mem.find(u8, content_type, "protobuf") != null);
    try std.testing.expect(std.mem.find(u8, content_type_with_charset, "protobuf") != null);
}

test "Gateways Protobuf methods return ProtobufUnsupportedType without network IO" {
    var client = try klient.K8sClient.init(testing.allocator, testing.io, .{
        // Unreachable loopback port: any network attempt would fail with a transport error instead.
        .server = "http://127.0.0.1:1",
        .token = "test-token",
    });
    defer client.deinit();

    const gateways = klient.Gateways.init(&client);
    try testing.expectError(error.ProtobufUnsupportedType, gateways.client.getProtobuf("gw", "default"));
    try testing.expectError(error.ProtobufUnsupportedType, gateways.client.listProtobuf("default"));
    try testing.expectError(error.ProtobufUnsupportedType, gateways.client.listAllProtobuf());
}

const LoopbackCtx = struct {
    server: *std.Io.net.Server,
    io: std.Io,
    stop: std.atomic.Value(bool) = .init(false),
    requests_handled: std.atomic.Value(usize) = .init(0),
    server_err: ?anyerror = null,

    fn run(ctx: *LoopbackCtx) void {
        var arena_state = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer arena_state.deinit();
        const alloc = arena_state.allocator();

        for (0..4) |step| {
            var stream = ctx.server.accept(ctx.io) catch |err| {
                if (!ctx.stop.load(.acquire)) ctx.server_err = err;
                return;
            };
            defer stream.close(ctx.io);
            if (ctx.stop.load(.acquire)) return;

            ctx.handleOne(alloc, &stream, step) catch |err| {
                ctx.server_err = err;
                return;
            };
            _ = ctx.requests_handled.fetchAdd(1, .acq_rel);
        }
    }

    fn handleOne(ctx: *LoopbackCtx, alloc: std.mem.Allocator, stream: *std.Io.net.Stream, step: usize) !void {
        var read_buf: [8192]u8 = undefined;
        var write_buf: [8192]u8 = undefined;
        var sr = stream.reader(ctx.io, &read_buf);
        var sw = stream.writer(ctx.io, &write_buf);
        var http_server = std.http.Server.init(&sr.interface, &sw.interface);

        var req = try http_server.receiveHead();
        const method = req.head.method;
        const target = try alloc.dupe(u8, req.head.target);
        const has_pb_ct = if (req.head.content_type) |ct| pb.isContentType(ct) else false;

        var has_pb_accept = false;
        var hdr_it = req.iterateHeaders();
        while (hdr_it.next()) |hdr| {
            if (std.ascii.eqlIgnoreCase(hdr.name, "accept")) {
                if (std.mem.find(u8, hdr.value, pb.content_type) != null) {
                    has_pb_accept = true;
                }
            }
        }
        if (!has_pb_accept) return error.MissingProtobufAcceptHeader;

        var body_buf: [4096]u8 = undefined;
        const body_reader = try req.readerExpectContinue(&body_buf);
        const req_body = try body_reader.allocRemaining(alloc, .limited(1 << 20));

        const pb_headers = [_]std.http.Header{
            .{ .name = "content-type", .value = pb.content_type },
        };

        switch (step) {
            0 => {
                // 1. createProtobuf: POST /api/v1/namespaces/default/pods
                if (method != .POST) return error.UnexpectedMethod;
                if (!std.mem.eql(u8, target, "/api/v1/namespaces/default/pods")) return error.UnexpectedTarget;
                if (!has_pb_ct) return error.MissingProtobufContentType;

                var incoming = try pb.decodeUnknown(klient.Pod, alloc, req_body);
                if (!std.mem.eql(u8, incoming.apiVersion orelse "", "v1")) return error.BadApiVersion;
                if (!std.mem.eql(u8, incoming.kind orelse "", "Pod")) return error.BadKind;
                if (!std.mem.eql(u8, incoming.metadata.name, "demo-pod")) return error.BadPodName;

                incoming.metadata.namespace = "default";
                incoming.metadata.resourceVersion = "101";
                incoming.metadata.uid = "uid-demo-101";
                const resp_bytes = try pb.encodeUnknown(klient.Pod, alloc, incoming, .{
                    .api_version = "v1",
                    .kind = "Pod",
                });
                try req.respond(resp_bytes, .{
                    .status = .created,
                    .keep_alive = false,
                    .extra_headers = &pb_headers,
                });
            },
            1 => {
                // 2. getProtobuf: GET /api/v1/namespaces/default/pods/demo-pod
                if (method != .GET) return error.UnexpectedMethod;
                if (!std.mem.eql(u8, target, "/api/v1/namespaces/default/pods/demo-pod")) return error.UnexpectedTarget;

                var pod_labels: std.json.ObjectMap = .empty;
                try pod_labels.put(alloc, "env", .{ .string = "prod" });
                const stored_pod: klient.Pod = .{
                    .metadata = .{
                        .name = "demo-pod",
                        .namespace = "default",
                        .resourceVersion = "101",
                        .uid = "uid-demo-101",
                        .labels = .{ .object = pod_labels },
                    },
                };
                const resp_bytes = try pb.encodeUnknown(klient.Pod, alloc, stored_pod, .{
                    .api_version = "v1",
                    .kind = "Pod",
                });
                try req.respond(resp_bytes, .{
                    .status = .ok,
                    .keep_alive = false,
                    .extra_headers = &pb_headers,
                });
            },
            2 => {
                // 3. updateProtobuf: PUT /api/v1/namespaces/default/pods/demo-pod
                if (method != .PUT) return error.UnexpectedMethod;
                if (!std.mem.eql(u8, target, "/api/v1/namespaces/default/pods/demo-pod")) return error.UnexpectedTarget;
                if (!has_pb_ct) return error.MissingProtobufContentType;

                var updated = try pb.decodeUnknown(klient.Pod, alloc, req_body);
                if (!std.mem.eql(u8, updated.apiVersion orelse "", "v1")) return error.BadApiVersion;
                if (!std.mem.eql(u8, updated.kind orelse "", "Pod")) return error.BadKind;
                if (!std.mem.eql(u8, updated.metadata.resourceVersion orelse "", "101")) return error.BadResourceVersion;

                updated.metadata.resourceVersion = "102";
                const resp_bytes = try pb.encodeUnknown(klient.Pod, alloc, updated, .{
                    .api_version = "v1",
                    .kind = "Pod",
                });
                try req.respond(resp_bytes, .{
                    .status = .ok,
                    .keep_alive = false,
                    .extra_headers = &pb_headers,
                });
            },
            3 => {
                // 4. listProtobuf: GET /api/v1/namespaces/default/pods
                if (method != .GET) return error.UnexpectedMethod;
                if (!std.mem.eql(u8, target, "/api/v1/namespaces/default/pods")) return error.UnexpectedTarget;

                try req.respond(pod_list_pb, .{
                    .status = .ok,
                    .keep_alive = false,
                    .extra_headers = &pb_headers,
                });
            },
            else => unreachable,
        }
    }
};

test "Pods typed Protobuf CRUD round-trips over loopback HTTP" {
    const io = testing.io;
    const listen_addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", 0);
    var net_server = try listen_addr.listen(io, .{ .reuse_address = true });
    defer net_server.deinit(io);
    const port = net_server.socket.address.getPort();
    const connect_addr = try std.Io.net.IpAddress.parseIp4("127.0.0.1", port);

    var ctx: LoopbackCtx = .{
        .server = &net_server,
        .io = io,
    };
    var joined = false;
    const server_thread = try std.Thread.spawn(.{}, LoopbackCtx.run, .{&ctx});
    defer if (!joined) {
        ctx.stop.store(true, .release);
        if (connect_addr.connect(io, .{ .mode = .stream })) |wake| wake.close(io) else |_| {}
        server_thread.join();
    };

    const server_url = try std.fmt.allocPrint(testing.allocator, "http://127.0.0.1:{d}", .{port});
    defer testing.allocator.free(server_url);

    var client = try klient.K8sClient.init(testing.allocator, io, .{
        .server = server_url,
        .token = "test-token",
    });
    defer client.deinit();

    // Unsupported CRD does not touch the loopback server
    const gateways = klient.Gateways.init(&client);
    try testing.expectError(error.ProtobufUnsupportedType, gateways.client.getProtobuf("gw", "default"));
    try testing.expectEqual(@as(usize, 0), ctx.requests_handled.load(.acquire));

    const pods = klient.Pods.init(&client);

    // 1. createProtobuf
    var labels: std.json.ObjectMap = .empty;
    defer labels.deinit(testing.allocator);
    try labels.put(testing.allocator, "app", .{ .string = "demo" });

    const created = try pods.client.createProtobuf(.{
        .metadata = .{
            .name = "demo-pod",
            .labels = .{ .object = labels },
        },
    }, "default");
    defer created.deinit();
    try testing.expectEqualStrings("v1", created.value.apiVersion.?);
    try testing.expectEqualStrings("Pod", created.value.kind.?);
    try testing.expectEqualStrings("demo-pod", created.value.metadata.name);
    try testing.expectEqualStrings("101", created.value.metadata.resourceVersion.?);
    try testing.expectEqualStrings("demo", created.value.metadata.labels.?.object.get("app").?.string);

    // 2. getProtobuf
    const fetched = try pods.client.getProtobuf("demo-pod", "default");
    defer fetched.deinit();
    try testing.expectEqualStrings("v1", fetched.value.apiVersion.?);
    try testing.expectEqualStrings("Pod", fetched.value.kind.?);
    try testing.expectEqualStrings("demo-pod", fetched.value.metadata.name);
    try testing.expectEqualStrings("prod", fetched.value.metadata.labels.?.object.get("env").?.string);

    // 3. updateProtobuf
    var to_update = fetched.value;
    to_update.metadata.labels = .{ .object = labels };
    const updated = try pods.client.updateProtobuf(to_update, "default");
    defer updated.deinit();
    try testing.expectEqualStrings("102", updated.value.metadata.resourceVersion.?);
    try testing.expectEqualStrings("demo", updated.value.metadata.labels.?.object.get("app").?.string);

    // 4. listProtobuf
    const list = try pods.client.listProtobuf("default");
    defer list.deinit();
    try testing.expectEqual(@as(usize, 2), list.value.items.len);
    try testing.expectEqualStrings("PodList", list.value.kind);
    try testing.expectEqualStrings("Pod", list.value.items[0].kind.?);
    try testing.expectEqualStrings("web-7d9f8c6b5-x2k4p", list.value.items[0].metadata.name);

    server_thread.join();
    joined = true;

    if (ctx.server_err) |err| return err;
    try testing.expectEqual(@as(usize, 4), ctx.requests_handled.load(.acquire));
}
