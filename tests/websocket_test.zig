const std = @import("std");
const klient = @import("klient");
const ws = klient.websocket;

test "WebSocket - Channel enum values" {
    try std.testing.expectEqual(0, ws.Channel.stdin.toInt());
    try std.testing.expectEqual(1, ws.Channel.stdout.toInt());
    try std.testing.expectEqual(2, ws.Channel.stderr.toInt());
    try std.testing.expectEqual(3, ws.Channel.error_stream.toInt());
    try std.testing.expectEqual(4, ws.Channel.resize.toInt());
}

test "WebSocket - Subprotocol strings" {
    try std.testing.expectEqualStrings("v4.channel.k8s.io", ws.Subprotocol.v4_channel.toString());
    try std.testing.expectEqualStrings("v4.base64.channel.k8s.io", ws.Subprotocol.v4_base64_channel.toString());
    try std.testing.expectEqualStrings("v5.channel.k8s.io", ws.Subprotocol.v5_channel.toString());
}

test "WebSocket - Build exec path with simple command" {
    const allocator = std.testing.allocator;

    const command = [_][]const u8{ "ls", "-la" };
    const path = try ws.buildExecPath(allocator, "default", "my-pod", &command, .{
        .stdout = true,
        .stderr = true,
    });
    defer allocator.free(path);

    // Verify path contains expected components
    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "/api/v1/namespaces/default/pods/my-pod/exec"));
    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "command=ls"));
    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "command=-la"));
    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "stdout=true"));
    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "stderr=true"));
}

test "WebSocket - Build exec path with stdin and container" {
    const allocator = std.testing.allocator;

    const command = [_][]const u8{"sh"};
    const path = try ws.buildExecPath(allocator, "production", "app-pod", &command, .{
        .stdin = true,
        .stdout = true,
        .tty = true,
        .container = "nginx",
    });
    defer allocator.free(path);

    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "/api/v1/namespaces/production/pods/app-pod/exec"));
    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "stdin=true"));
    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "tty=true"));
    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "container=nginx"));
}

test "WebSocket - Build attach path" {
    const allocator = std.testing.allocator;

    const path = try ws.buildAttachPath(allocator, "default", "my-pod", .{
        .stdin = true,
        .stdout = true,
        .stderr = true,
        .tty = false,
    });
    defer allocator.free(path);

    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "/api/v1/namespaces/default/pods/my-pod/attach"));
    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "stdin=true"));
    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "stdout=true"));
    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "stderr=true"));
}

test "WebSocket - Build port-forward path with single port" {
    const allocator = std.testing.allocator;

    const ports = [_]u16{8080};
    const path = try ws.buildPortForwardPath(allocator, "default", "my-pod", &ports);
    defer allocator.free(path);

    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "/api/v1/namespaces/default/pods/my-pod/portforward"));
    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "ports=8080"));
}

test "WebSocket - Build port-forward path with multiple ports" {
    const allocator = std.testing.allocator;

    const ports = [_]u16{ 8080, 5432, 3306 };
    const path = try ws.buildPortForwardPath(allocator, "production", "db-pod", &ports);
    defer allocator.free(path);

    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "/api/v1/namespaces/production/pods/db-pod/portforward"));
    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "ports=8080"));
    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "ports=5432"));
    try std.testing.expect(std.mem.containsAtLeast(u8, path, 1, "ports=3306"));
}

test "WebSocket - ExecOptions structure" {
    const command = [_][]const u8{ "echo", "hello" };
    const options = klient.ExecOptions{
        .command = &command,
        .stdin = false,
        .stdout = true,
        .stderr = true,
        .tty = false,
        .container = "nginx",
        .stdin_data = null,
    };

    try std.testing.expectEqual(false, options.stdin);
    try std.testing.expectEqual(true, options.stdout);
    try std.testing.expectEqualStrings("nginx", options.container.?);
}

test "WebSocket - AttachOptions structure" {
    const options = klient.AttachOptions{
        .stdin = true,
        .stdout = true,
        .stderr = true,
        .tty = true,
        .container = "app",
    };

    try std.testing.expectEqual(true, options.stdin);
    try std.testing.expectEqual(true, options.tty);
    try std.testing.expectEqualStrings("app", options.container.?);
}

test "WebSocket - PortMapping structure" {
    const mapping = klient.PortMapping{
        .local = 8080,
        .remote = 80,
    };

    try std.testing.expectEqual(@as(u16, 8080), mapping.local);
    try std.testing.expectEqual(@as(u16, 80), mapping.remote);
}

test "WebSocket - PortForwardOptions with multiple mappings" {
    const mappings = [_]klient.PortMapping{
        .{ .local = 8080, .remote = 80 },
        .{ .local = 5432, .remote = 5432 },
        .{ .local = 3306, .remote = 3306 },
    };

    const options = klient.PortForwardOptions{
        .ports = &mappings,
    };

    try std.testing.expectEqual(@as(usize, 3), options.ports.len);
    try std.testing.expectEqual(@as(u16, 8080), options.ports[0].local);
    try std.testing.expectEqual(@as(u16, 80), options.ports[0].remote);
}

// --- Regression guards for query encoding (2026-08-21) ----------------------

test "buildExecPath: percent-encodes argv instead of interpolating it raw" {
    const allocator = std.testing.allocator;

    // A perfectly ordinary shell invocation. Interpolated raw this produced spaces
    // (which terminate the HTTP request target) and a literal `&`.
    const path = try ws.buildExecPath(
        allocator,
        "default",
        "my-pod",
        &.{ "sh", "-c", "echo a && echo b" },
        .{},
    );
    defer allocator.free(path);

    try std.testing.expectEqualStrings(
        "/api/v1/namespaces/default/pods/my-pod/exec" ++
            "?command=sh&command=-c&command=echo%20a%20%26%26%20echo%20b" ++
            "&stdout=true&stderr=true",
        path,
    );
    // A raw space terminates the HTTP request target outright.
    try std.testing.expect(std.mem.indexOfScalar(u8, path, ' ') == null);
}

test "buildExecPath: a crafted command cannot inject a query parameter" {
    const allocator = std.testing.allocator;

    // Without encoding, this smuggles `stdin=true` into the request even though
    // options.stdin is false.
    const path = try ws.buildExecPath(
        allocator,
        "default",
        "my-pod",
        &.{"ls&stdin=true"},
        .{ .stdin = false },
    );
    defer allocator.free(path);

    try std.testing.expect(std.mem.indexOf(u8, path, "ls%26stdin%3Dtrue") != null);
    try std.testing.expect(std.mem.indexOf(u8, path, "&stdin=true") == null);
}

test "buildPortForwardPath: emits one encoded ports param per port" {
    const allocator = std.testing.allocator;
    const path = try ws.buildPortForwardPath(allocator, "default", "my-pod", &.{ 8080, 9090 });
    defer allocator.free(path);

    try std.testing.expectEqualStrings(
        "/api/v1/namespaces/default/pods/my-pod/portforward?ports=8080&ports=9090",
        path,
    );
}

fn expectFrameError(expected: anyerror, bytes: []const u8) !void {
    var reader: std.Io.Reader = .fixed(bytes);
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(std.testing.allocator);
    try std.testing.expectError(expected, ws.readFrame(std.testing.allocator, &reader, &buffer));
}

test "WebSocket - readFrame rejects every reserved opcode" {
    for ([_]u8{ 0x3, 0x4, 0x5, 0x6, 0x7, 0xB, 0xC, 0xD, 0xE, 0xF }) |opcode| {
        try expectFrameError(error.ReservedOpcode, &.{ 0x80 | opcode, 0x00 });
    }
}

test "WebSocket - readFrame rejects RSV bits and oversized or fragmented control frames" {
    try expectFrameError(error.ReservedBitsSet, &.{ 0xC2, 0x00 });
    try expectFrameError(error.ReservedBitsSet, &.{ 0x92, 0x00 });

    var big_ping: [4 + 126]u8 = @splat(0);
    big_ping[0] = 0x89;
    big_ping[1] = 126;
    big_ping[2] = 0;
    big_ping[3] = 126;
    try expectFrameError(error.ControlFrameTooLarge, &big_ping);

    try expectFrameError(error.FragmentedControlFrame, &.{ 0x09, 0x00 });
    try expectFrameError(error.FragmentedFramesNotSupported, &.{ 0x02, 0x00 });
}

test "WebSocket - readFrame accepts a 125-byte ping" {
    var ping: [2 + 125]u8 = @splat('x');
    ping[0] = 0x89;
    ping[1] = 125;
    var reader: std.Io.Reader = .fixed(&ping);
    var buffer: std.ArrayList(u8) = .empty;
    defer buffer.deinit(std.testing.allocator);
    const frame = try ws.readFrame(std.testing.allocator, &reader, &buffer);
    try std.testing.expectEqual(ws.OpCode.ping, frame.opcode);
    try std.testing.expectEqual(@as(usize, 125), frame.payload.len);
}

test "WebSocket - a ping flood up to the cap is answered without recursion" {
    const allocator = std.testing.allocator;
    const ping_count = ws.max_consecutive_control_frames;

    const data_frame = [_]u8{ 0x82, 0x03, 0x01, 'h', 'i' };
    const input = try allocator.alloc(u8, ping_count * 2 + data_frame.len);
    defer allocator.free(input);
    for (0..ping_count) |i| {
        input[i * 2] = 0x89;
        input[i * 2 + 1] = 0x00;
    }
    @memcpy(input[ping_count * 2 ..], &data_frame);

    var reader: std.Io.Reader = .fixed(input);
    var pongs: std.Io.Writer.Allocating = .init(allocator);
    defer pongs.deinit();

    const msg = try ws.receiveFromStream(allocator, std.testing.io, &reader, &pongs.writer);
    defer msg.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 1), msg.channel);
    try std.testing.expectEqualStrings("hi", msg.data);
    // Each pong is a masked, empty frame: two header bytes plus a four-byte mask.
    const written = pongs.written();
    try std.testing.expectEqual(@as(usize, ping_count * 6), written.len);
    try std.testing.expectEqual(@as(u8, 0x8A), written[0]);
    try std.testing.expectEqual(@as(u8, 0x80), written[1]);
}

test "WebSocket - excessive consecutive ping or pong frames return TooManyControlFrames" {
    const allocator = std.testing.allocator;
    const over_cap = ws.max_consecutive_control_frames + 1;

    for ([_]u8{ 0x89, 0x8A }) |opcode_byte| {
        const input = try allocator.alloc(u8, over_cap * 2);
        defer allocator.free(input);
        for (0..over_cap) |i| {
            input[i * 2] = opcode_byte;
            input[i * 2 + 1] = 0x00;
        }
        var reader: std.Io.Reader = .fixed(input);
        var pongs: std.Io.Writer.Allocating = .init(allocator);
        defer pongs.deinit();

        try std.testing.expectError(
            error.TooManyControlFrames,
            ws.receiveFromStream(allocator, std.testing.io, &reader, &pongs.writer),
        );
    }
}

test "WebSocket - handshake response validates Upgrade, Connection, and Sec-WebSocket-Accept" {
    const ws_key = "dGhlIHNhbXBsZSBub25jZQ==";
    const expected = "s3pPLMBiTxaQ9kYGzzhZRbK+xOo=";

    try std.testing.expect(ws.headerContainsToken("keep-alive, Upgrade", "upgrade"));
    try std.testing.expect(ws.headerContainsToken("WebSocket", "websocket"));
    try std.testing.expect(!ws.headerContainsToken("keep-alive", "upgrade"));
    try std.testing.expect(!ws.headerContainsToken("h2c", "websocket"));

    // Valid
    try ws.validateHandshakeHeaders(true, true, expected, ws_key);

    // Missing/invalid Upgrade
    try std.testing.expectError(
        error.InvalidUpgradeHeader,
        ws.validateHandshakeHeaders(false, true, expected, ws_key),
    );

    // Missing/invalid Connection
    try std.testing.expectError(
        error.InvalidConnectionHeader,
        ws.validateHandshakeHeaders(true, false, expected, ws_key),
    );

    // Missing Sec-WebSocket-Accept
    try std.testing.expectError(
        error.MissingAcceptHeader,
        ws.validateHandshakeHeaders(true, true, null, ws_key),
    );

    // Wrong Sec-WebSocket-Accept
    try std.testing.expectError(
        error.InvalidAcceptHeader,
        ws.validateHandshakeHeaders(true, true, "wrong==", ws_key),
    );
}

test "PortForwarder rejects > 127 ports and invalid port index" {
    var ws_client = try ws.WebSocketClient.init(std.testing.allocator, std.testing.io, "http://127.0.0.1:8080", null, null);
    defer ws_client.deinit();
    var pf = klient.PortForwarder.init(std.testing.allocator, &ws_client);

    var too_many: [128]klient.PortMapping = undefined;
    for (&too_many, 0..) |*m, i| {
        m.* = .{ .local = @intCast(10000 + i), .remote = @intCast(8000 + i) };
    }
    try std.testing.expectError(error.TooManyPorts, pf.forward("p", "default", .{
        .ports = &too_many,
    }));

    var session = klient.ForwardSession{
        .conn = undefined,
        .ports = &.{.{ .local = 8080, .remote = 80 }},
        .allocator = std.testing.allocator,
        .active = true,
    };
    try std.testing.expectError(error.InvalidPortIndex, session.forwardToRemote(1, "hi"));
    try std.testing.expectError(error.InvalidPortIndex, session.forwardToRemote(128, "hi"));
}

test "WebSocket - receiveFromStream reports a close frame" {
    var reader: std.Io.Reader = .fixed(&.{ 0x88, 0x00 });
    var sink: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer sink.deinit();
    try std.testing.expectError(
        error.ConnectionClosed,
        ws.receiveFromStream(std.testing.allocator, std.testing.io, &reader, &sink.writer),
    );
}

test "WebSocket - receiveFromStream reassembles multi-fragment binary SPDY message" {
    const allocator = std.testing.allocator;
    // Fragment 1: .binary (FIN=0) carrying only the channel byte [0x01]
    // Fragment 2: .continuation (FIN=0) carrying "hel"
    // Fragment 3: .continuation (FIN=1) carrying "lo"
    const frames = [_]u8{
        0x02, 0x01, 0x01,
        0x00, 0x03, 'h',
        'e',  'l',  0x80,
        0x02, 'l',  'o',
    };
    var reader: std.Io.Reader = .fixed(&frames);
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();

    const msg = try ws.receiveFromStream(allocator, std.testing.io, &reader, &sink.writer);
    defer msg.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 1), msg.channel);
    try std.testing.expectEqualStrings("hello", msg.data);
    try std.testing.expectEqual(@as(usize, 0), sink.written().len);
}

test "WebSocket - receiveFromStream answers interleaved ping mid-fragmentation without clobbering payload" {
    const allocator = std.testing.allocator;
    // Fragment 1: .binary (FIN=0) channel 2 + "err"
    // Interleaved: .ping (FIN=1) payload "ping"
    // Fragment 2: .continuation (FIN=1) "or"
    const frames = [_]u8{
        0x02, 0x04, 0x02, 'e', 'r', 'r',
        0x89, 0x04, 'p',  'i', 'n', 'g',
        0x80, 0x02, 'o',  'r',
    };
    var reader: std.Io.Reader = .fixed(&frames);
    var pongs: std.Io.Writer.Allocating = .init(allocator);
    defer pongs.deinit();

    const msg = try ws.receiveFromStream(allocator, std.testing.io, &reader, &pongs.writer);
    defer msg.deinit(allocator);

    try std.testing.expectEqual(@as(u8, 2), msg.channel);
    try std.testing.expectEqualStrings("error", msg.data);

    // Verify masked pong frame carries echoed "ping" payload (2 header + 4 mask + 4 payload).
    const written = pongs.written();
    try std.testing.expectEqual(@as(usize, 10), written.len);
    try std.testing.expectEqual(@as(u8, 0x8A), written[0]);
    try std.testing.expectEqual(@as(u8, 0x84), written[1]);
    var unmasked: [4]u8 = undefined;
    for (0..4) |i| {
        unmasked[i] = written[6 + i] ^ written[2 + (i % 4)];
    }
    try std.testing.expectEqualStrings("ping", &unmasked);
}

test "WebSocket - receiveFromStream rejects fragmentation protocol violations" {
    const allocator = std.testing.allocator;

    // .continuation without an initial data frame (FIN=0 and FIN=1)
    for ([_][]const u8{
        &.{ 0x00, 0x02, 0x01, 'a' },
        &.{ 0x80, 0x02, 0x01, 'a' },
    }) |orphan_continuation| {
        var reader: std.Io.Reader = .fixed(orphan_continuation);
        var sink: std.Io.Writer.Allocating = .init(allocator);
        defer sink.deinit();
        try std.testing.expectError(
            error.UnexpectedFrameType,
            ws.receiveFromStream(allocator, std.testing.io, &reader, &sink.writer),
        );
    }

    // New .binary or .text data frame started before FIN=1 on current message
    for ([_][]const u8{
        &.{ 0x02, 0x02, 0x01, 'a', 0x82, 0x02, 0x01, 'b' },
        &.{ 0x02, 0x02, 0x01, 'a', 0x81, 0x02, 0x01, 'b' },
    }) |interleaved_data| {
        var reader: std.Io.Reader = .fixed(interleaved_data);
        var sink: std.Io.Writer.Allocating = .init(allocator);
        defer sink.deinit();
        try std.testing.expectError(
            error.UnexpectedFrameType,
            ws.receiveFromStream(allocator, std.testing.io, &reader, &sink.writer),
        );
    }

    // Empty reassembled SPDY payload (0 bytes across fragments)
    {
        var reader: std.Io.Reader = .fixed(&.{ 0x02, 0x00, 0x80, 0x00 });
        var sink: std.Io.Writer.Allocating = .init(allocator);
        defer sink.deinit();
        try std.testing.expectError(
            error.InvalidSPDYFrame,
            ws.receiveFromStream(allocator, std.testing.io, &reader, &sink.writer),
        );
    }
}

test "WebSocket - receiveFromStream enforces max_frame_payload across fragments" {
    const allocator = std.testing.allocator;
    const chunk_len = 9 * 1024 * 1024;
    const header_len = 10; // 2 base header bytes + 8-byte extended length
    const input = try allocator.alloc(u8, 2 * (header_len + chunk_len));
    defer allocator.free(input);
    @memset(input, 0x01);

    // Fragment 1: .binary (FIN=0), 9 MiB
    input[0] = 0x02;
    input[1] = 127;
    std.mem.writeInt(u64, input[2..][0..8], chunk_len, .big);

    // Fragment 2: .continuation (FIN=1), 9 MiB (cumulative 18 MiB > 16 MiB cap)
    const second = header_len + chunk_len;
    input[second] = 0x80;
    input[second + 1] = 127;
    std.mem.writeInt(u64, input[second + 2 ..][0..8], chunk_len, .big);

    var reader: std.Io.Reader = .fixed(input);
    var sink: std.Io.Writer.Allocating = .init(allocator);
    defer sink.deinit();

    try std.testing.expectError(
        error.FrameTooLarge,
        ws.receiveFromStream(allocator, std.testing.io, &reader, &sink.writer),
    );
}
