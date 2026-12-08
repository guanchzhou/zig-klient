//! Protobuf decoder tests. The fixtures are written by the upstream Kubernetes
//! encoders (tools/protobuf-gen): each `.pb` body must decode into the
//! same structs as the `.json` body next to it.

const std = @import("std");
const klient = @import("klient");
const pb = klient.protobuf;
const testing = std.testing;

const pod_list_pb = @embedFile("fixtures/protobuf/pod_list.pb");
const pod_list_json = @embedFile("fixtures/protobuf/pod_list.json");
const page_pb = @embedFile("fixtures/protobuf/pod_list_page.pb");
const page_json = @embedFile("fixtures/protobuf/pod_list_page.json");
const empty_pb = @embedFile("fixtures/protobuf/pod_list_empty.pb");
const empty_json = @embedFile("fixtures/protobuf/pod_list_empty.json");

const Decoded = struct {
    arena: std.heap.ArenaAllocator,
    items: []klient.Pod,
    meta: pb.ListMeta,

    fn deinit(self: *Decoded) void {
        self.arena.deinit();
    }
};

fn decodeAll(reader: *std.Io.Reader, options: pb.ListOptions) !Decoded {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    errdefer arena.deinit();
    var decoder = try pb.ListDecoder(klient.Pod).init(testing.allocator, reader, options);
    defer decoder.deinit();
    var items: std.ArrayList(klient.Pod) = .empty;
    while (try decoder.next(arena.allocator())) |pod| try items.append(arena.allocator(), pod);
    const meta = decoder.listMeta();
    const copied: pb.ListMeta = .{
        .resource_version = if (meta.resource_version) |v| try arena.allocator().dupe(u8, v) else null,
        .continue_token = if (meta.continue_token) |v| try arena.allocator().dupe(u8, v) else null,
        .remaining_item_count = meta.remaining_item_count,
    };
    return .{ .arena = arena, .items = items.items, .meta = copied };
}

fn decodeBody(body: []const u8) !Decoded {
    var reader: std.Io.Reader = .fixed(body);
    return decodeAll(&reader, .{});
}

const JsonList = struct {
    metadata: struct {
        resourceVersion: ?[]const u8 = null,
        @"continue": ?[]const u8 = null,
        remainingItemCount: ?i64 = null,
    },
    items: ?[]klient.Pod = null,
};

fn expectSameAsJson(decoded: Decoded, json_body: []const u8) !void {
    const parsed = try std.json.parseFromSlice(JsonList, testing.allocator, json_body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();
    const json_items = parsed.value.items orelse &.{};
    try testing.expectEqual(json_items.len, decoded.items.len);
    for (json_items, decoded.items) |from_json, from_pb| {
        const want = try std.json.Stringify.valueAlloc(testing.allocator, from_json, .{});
        defer testing.allocator.free(want);
        const got = try std.json.Stringify.valueAlloc(testing.allocator, from_pb, .{});
        defer testing.allocator.free(got);
        try testing.expectEqualStrings(want, got);
    }
    const meta = parsed.value.metadata;
    try expectOptionalString(meta.resourceVersion, decoded.meta.resource_version);
    try expectOptionalString(meta.@"continue", decoded.meta.continue_token);
    try testing.expectEqual(meta.remainingItemCount, decoded.meta.remaining_item_count);
}

fn expectOptionalString(want: ?[]const u8, got: ?[]const u8) !void {
    if (want) |w| {
        try testing.expectEqualStrings(w, got orelse return error.TestExpectedEqual);
    } else try testing.expectEqual(@as(?[]const u8, null), got);
}

test "Pod list decodes into the same structs as its JSON body" {
    var decoded = try decodeBody(pod_list_pb);
    defer decoded.deinit();
    try testing.expectEqual(@as(usize, 2), decoded.items.len);
    try expectSameAsJson(decoded, pod_list_json);

    const rich = decoded.items[0];
    try testing.expectEqualStrings("web-7d9f8c6b5-x2k4p", rich.metadata.name);
    try testing.expectEqualStrings("2026-10-26T12:00:00Z", rich.metadata.creationTimestamp.?);
    try testing.expectEqualStrings("web", rich.metadata.labels.?.object.get("app").?.string);
    try testing.expectEqual(false, rich.spec.?.hostUsers.?);
    try testing.expectEqualStrings("500m", rich.spec.?.containers.?[0].resources.?.limits.?.object.get("cpu").?.string);
    try testing.expectEqualStrings("Memory", rich.spec.?.volumes.?[3].emptyDir.?.object.get("medium").?.string);
    try testing.expectEqual(@as(i32, 137), rich.status.?.containerStatuses.?[0].lastState.?.terminated.?.exitCode);
}

test "paged and empty lists carry their list metadata" {
    var page = try decodeBody(page_pb);
    defer page.deinit();
    try expectSameAsJson(page, page_json);
    try testing.expectEqual(@as(?i64, 3), page.meta.remaining_item_count);

    var empty = try decodeBody(empty_pb);
    defer empty.deinit();
    try testing.expectEqual(@as(usize, 0), empty.items.len);
    try expectSameAsJson(empty, empty_json);
}

test "a body delivered one byte at a time decodes the same" {
    var buffer: [8]u8 = undefined;
    var source = std.testing.Reader.init(&buffer, &.{.{ .buffer = pod_list_pb }});
    source.artificial_limit = .limited(1);
    var decoded = try decodeAll(&source.interface, .{});
    defer decoded.deinit();
    try expectSameAsJson(decoded, pod_list_json);
}

test "items are returned before the rest of the body arrives" {
    const second_item_start = try itemOffset(pod_list_pb, 1);
    var reader: std.Io.Reader = .fixed(pod_list_pb[0 .. second_item_start + 3]);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var decoder = try pb.ListDecoder(klient.Pod).init(testing.allocator, &reader, .{});
    defer decoder.deinit();
    const first = (try decoder.next(arena.allocator())).?;
    try testing.expectEqualStrings("web-7d9f8c6b5-x2k4p", first.metadata.name);
    try testing.expectError(error.Truncated, decoder.next(arena.allocator()));
}

test "every body cut inside the list is an error" {
    // Past the list, the envelope only has optional trailing fields, so a
    // cut there can still be a complete message.
    const list_end = try rawEnd(pod_list_pb);
    for (0..pod_list_pb.len) |n| {
        var reader: std.Io.Reader = .fixed(pod_list_pb[0..n]);
        if (decodeAll(&reader, .{})) |decoded| {
            var d = decoded;
            d.deinit();
            if (n >= list_end) continue;
            std.debug.print("prefix of {d} bytes decoded\n", .{n});
            return error.TestUnexpectedResult;
        } else |err| switch (err) {
            error.BadMagic, error.Truncated, error.Malformed, error.MissingRaw => {},
            else => return err,
        }
    }
}

test "a JSON body or a wrong prefix is a magic mismatch" {
    var json_reader: std.Io.Reader = .fixed(pod_list_json);
    try testing.expectError(error.BadMagic, pb.ListDecoder(klient.Pod).init(testing.allocator, &json_reader, .{}));
    var short: std.Io.Reader = .fixed("k8s");
    try testing.expectError(error.BadMagic, pb.ListDecoder(klient.Pod).init(testing.allocator, &short, .{}));
}

test "an item larger than max_object_size is rejected" {
    var reader: std.Io.Reader = .fixed(pod_list_pb);
    try testing.expectError(error.ObjectTooLarge, decodeAll(&reader, .{ .max_object_size = 256 }));
}

test "unknown fields of every wire type are skipped" {
    const item = try itemBytes(pod_list_pb, 1);
    const extra = [_]u8{
        0xa0, 0x38, 0x2a, // field 900, varint
        0xa9, 0x38, 1, 2, 3, 4, 5, 6, 7, 8, // field 901, fixed64
        0xb2, 0x38, 0x03, 'a', 'b', 'c', // field 902, length-delimited
        0xbd, 0x38, 1, 2, 3, 4, // field 903, fixed32
    };
    const with_extra = try std.mem.concat(testing.allocator, u8, &.{ item, &extra });
    defer testing.allocator.free(with_extra);

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const plain = try pb.decode(klient.Pod, arena.allocator(), item);
    const extended = try pb.decode(klient.Pod, arena.allocator(), with_extra);
    const want = try std.json.Stringify.valueAlloc(arena.allocator(), plain, .{});
    const got = try std.json.Stringify.valueAlloc(arena.allocator(), extended, .{});
    try testing.expectEqualStrings(want, got);
}

test "groups, wire type mismatches and missing required fields are errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const metadata = [_]u8{ 0x0a, 0x03, 0x0a, 0x01, 'p' };
    try testing.expectError(error.UnsupportedWireType, pb.decode(klient.Pod, a, &metadata ++ [_]u8{0x2b}));
    try testing.expectError(error.WireTypeMismatch, pb.decode(klient.Pod, a, &.{ 0x08, 0x01 }));
    try testing.expectError(error.MissingField, pb.decode(klient.Pod, a, &.{}));
    const pod = try pb.decode(klient.Pod, a, &metadata);
    try testing.expectEqualStrings("p", pod.metadata.name);
}

test "varint edge cases" {
    var ok: pb.Wire = .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x01 } };
    try testing.expectEqual(std.math.maxInt(u64), try ok.varint());
    var overflow: pb.Wire = .{ .bytes = &.{ 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0x02 } };
    try testing.expectError(error.Malformed, overflow.varint());
    var short: pb.Wire = .{ .bytes = &.{0x80} };
    try testing.expectError(error.Truncated, short.varint());
}

test "formatTime matches metav1 RFC 3339 output" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expectEqualStrings("2026-10-26T12:00:00Z", try pb.formatTime(a, 1793016000, 123456789, false));
    try testing.expectEqualStrings("2026-10-26T12:00:00.123456Z", try pb.formatTime(a, 1793016000, 123456789, true));
    try testing.expectEqualStrings("2000-02-29T23:59:59Z", try pb.formatTime(a, 951868799, 0, false));
    try testing.expectEqualStrings("1969-12-31T23:59:59Z", try pb.formatTime(a, -1, 0, false));
    try testing.expectError(error.InvalidTime, pb.formatTime(a, -62167219201, 0, false));
    try testing.expectError(error.InvalidTime, pb.formatTime(a, 253402300800, 0, false));
}

test "parseTime and formatTime round-trip across epochs, leap years, and offsets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Unix epoch
    const epoch = try pb.parseTime("1970-01-01T00:00:00Z");
    try testing.expectEqual(@as(i64, 0), epoch.seconds);
    try testing.expectEqual(@as(i32, 0), epoch.nanos);
    try testing.expectEqualStrings("1970-01-01T00:00:00Z", try pb.formatTime(a, epoch.seconds, epoch.nanos, false));

    // Leap day with 9 fractional nanosecond digits
    const leap = try pb.parseTime("2024-02-29T23:59:59.123456789Z");
    try testing.expectEqual(@as(i64, 1709251199), leap.seconds);
    try testing.expectEqual(@as(i32, 123456789), leap.nanos);
    try testing.expectEqualStrings("2024-02-29T23:59:59Z", try pb.formatTime(a, leap.seconds, leap.nanos, false));
    try testing.expectEqualStrings("2024-02-29T23:59:59.123456Z", try pb.formatTime(a, leap.seconds, leap.nanos, true));
    const leap_rt = try pb.parseTime(try pb.formatTime(a, leap.seconds, leap.nanos, true));
    try testing.expectEqual(leap.seconds, leap_rt.seconds);
    try testing.expectEqual(@as(i32, 123456000), leap_rt.nanos);

    // Pre-1970 negative timestamp
    const pre_epoch = try pb.parseTime("1969-12-31T23:59:59Z");
    try testing.expectEqual(@as(i64, -1), pre_epoch.seconds);
    try testing.expectEqual(@as(i32, 0), pre_epoch.nanos);
    try testing.expectEqualStrings("1969-12-31T23:59:59Z", try pb.formatTime(a, pre_epoch.seconds, pre_epoch.nanos, false));

    // Positive and negative timezone offsets (plus lowercase t/z)
    const plus_tz = try pb.parseTime("2026-10-26T14:30:00.5+02:30");
    try testing.expectEqual(@as(i64, 1793016000), plus_tz.seconds);
    try testing.expectEqual(@as(i32, 500000000), plus_tz.nanos);
    try testing.expectEqualStrings("2026-10-26T12:00:00Z", try pb.formatTime(a, plus_tz.seconds, plus_tz.nanos, false));

    const minus_tz = try pb.parseTime("2026-10-26t07:00:00-05:00");
    try testing.expectEqual(@as(i64, 1793016000), minus_tz.seconds);
    try testing.expectEqual(@as(i32, 0), minus_tz.nanos);

    const lower_z = try pb.parseTime("2000-02-29t23:59:59z");
    try testing.expectEqual(@as(i64, 951868799), lower_z.seconds);

    // Invalid inputs
    const invalid_cases = [_][]const u8{
        "",
        "2026-10-26",
        "2026-10-26 12:00:00Z",
        "2023-02-29T00:00:00Z",
        "1900-02-29T00:00:00Z",
        "2026-00-01T00:00:00Z",
        "2026-13-01T00:00:00Z",
        "2026-04-31T00:00:00Z",
        "2026-10-00T00:00:00Z",
        "2026-10-26T24:00:00Z",
        "2026-10-26T12:60:00Z",
        "2026-10-26T12:00:61Z",
        "2026-10-26T12:00:00.Z",
        "2026-10-26T12:00:00.1234567890Z",
        "2026-10-26T12:00:00+24:00",
        "2026-10-26T12:00:00-00:60",
        "2026-10-26T12:00:00",
        "0000-01-01T00:00:00+01:00",
        "9999-12-31T23:59:59-01:00",
    };
    for (invalid_cases) |bad| {
        try testing.expectError(error.InvalidTime, pb.parseTime(bad));
    }
}

test "encodeUnknown and decodeUnknownOwned round-trip Pod and Secret" {
    var decoded = try decodeBody(pod_list_pb);
    defer decoded.deinit();

    const source_pod = decoded.items[0];
    const encoded_pod = try pb.encodeUnknown(klient.Pod, testing.allocator, source_pod, .{
        .api_version = "v1",
        .kind = "Pod",
    });
    defer testing.allocator.free(encoded_pod);

    const parsed_pod = try pb.decodeUnknownOwned(klient.Pod, testing.allocator, encoded_pod);
    defer parsed_pod.deinit();

    try testing.expectEqualStrings("v1", parsed_pod.value.apiVersion.?);
    try testing.expectEqualStrings("Pod", parsed_pod.value.kind.?);
    try testing.expectEqualStrings("web-7d9f8c6b5-x2k4p", parsed_pod.value.metadata.name);
    try testing.expectEqualStrings("2026-10-26T12:00:00Z", parsed_pod.value.metadata.creationTimestamp.?);
    try testing.expectEqualStrings("web", parsed_pod.value.metadata.labels.?.object.get("app").?.string);
    try testing.expectEqual(false, parsed_pod.value.spec.?.hostUsers.?);
    try testing.expect(parsed_pod.value.spec.?.containers.?[0].env != null);
    try testing.expect(parsed_pod.value.spec.?.containers.?[0].ports != null);
    try testing.expectEqualStrings("500m", parsed_pod.value.spec.?.containers.?[0].resources.?.limits.?.object.get("cpu").?.string);
    try testing.expectEqual(@as(i32, 137), parsed_pod.value.status.?.containerStatuses.?[0].lastState.?.terminated.?.exitCode);

    var expected_pod = source_pod;
    expected_pod.apiVersion = "v1";
    expected_pod.kind = "Pod";
    const want_pod_json = try canonicalPodJsonAlloc(testing.allocator, expected_pod);
    defer testing.allocator.free(want_pod_json);
    const got_pod_json = try canonicalPodJsonAlloc(testing.allocator, parsed_pod.value);
    defer testing.allocator.free(got_pod_json);
    try testing.expectEqualStrings(want_pod_json, got_pod_json);

    // Re-encoding the decoded Pod yields byte-for-byte identical Unknown wire output
    const reencoded_pod = try pb.encodeUnknown(klient.Pod, testing.allocator, parsed_pod.value, .{});
    defer testing.allocator.free(reencoded_pod);
    try testing.expectEqualSlices(u8, encoded_pod, reencoded_pod);

    // Secret with base64 data map (and inferred kind from schema.kindOf)
    var secret_data: std.json.ObjectMap = .empty;
    defer secret_data.deinit(testing.allocator);
    try secret_data.put(testing.allocator, "api-key", .{ .string = "c3VwZXJzZWNyZXQ=" });
    try secret_data.put(testing.allocator, "empty", .{ .string = "" });

    const secret: klient.types.Secret = .{
        .metadata = .{ .name = "my-secret", .namespace = "default" },
        .data = .{ .object = secret_data },
        .type = "Opaque",
    };
    const encoded_secret = try pb.encodeUnknown(klient.types.Secret, testing.allocator, secret, .{
        .api_version = "v1",
    });
    defer testing.allocator.free(encoded_secret);

    const parsed_secret = try pb.decodeUnknownOwned(klient.types.Secret, testing.allocator, encoded_secret);
    defer parsed_secret.deinit();

    try testing.expectEqualStrings("v1", parsed_secret.value.apiVersion.?);
    try testing.expectEqualStrings("Secret", parsed_secret.value.kind.?);
    try testing.expectEqualStrings("my-secret", parsed_secret.value.metadata.name);
    try testing.expectEqualStrings("c3VwZXJzZWNyZXQ=", parsed_secret.value.data.?.object.get("api-key").?.string);
    try testing.expectEqualStrings("", parsed_secret.value.data.?.object.get("empty").?.string);

    // Invalid base64 in Secret.data returns error.InvalidBase64
    var bad_data: std.json.ObjectMap = .empty;
    defer bad_data.deinit(testing.allocator);
    try bad_data.put(testing.allocator, "broken", .{ .string = "%%%invalid%%%" });
    const bad_secret: klient.types.Secret = .{
        .metadata = .{ .name = "bad-secret" },
        .data = .{ .object = bad_data },
    };
    try testing.expectError(error.InvalidBase64, pb.encode(klient.types.Secret, testing.allocator, bad_secret));
}

test "decodeListOwned decodes populated, paged, and empty lists without leaks" {
    const list = try pb.decodeListOwned(klient.Pod, testing.allocator, pod_list_pb, .{});
    defer list.deinit();

    try testing.expectEqual(@as(usize, 2), list.value.items.len);
    try testing.expectEqualStrings("PodList", list.value.kind);
    try testing.expectEqualStrings("Pod", list.value.items[0].kind.?);
    try testing.expectEqualStrings("web-7d9f8c6b5-x2k4p", list.value.items[0].metadata.name);
    if (list.value.apiVersion.len > 0) {
        try testing.expectEqualStrings(list.value.apiVersion, list.value.items[0].apiVersion.?);
    }

    const paged = try pb.decodeListOwned(klient.Pod, testing.allocator, page_pb, .{});
    defer paged.deinit();
    try testing.expect(paged.value.metadata.@"continue" != null);
    try testing.expect(paged.value.metadata.resourceVersion != null);

    const empty = try pb.decodeListOwned(klient.Pod, testing.allocator, empty_pb, .{});
    defer empty.deinit();
    try testing.expectEqual(@as(usize, 0), empty.value.items.len);
    try testing.expectEqualStrings("PodList", empty.value.kind);
}

test "content type and table support checks" {
    try testing.expect(pb.isContentType("application/vnd.kubernetes.protobuf"));
    try testing.expect(pb.isContentType("Application/VND.Kubernetes.Protobuf; charset=utf-8"));
    try testing.expect(!pb.isContentType("application/json"));
    try testing.expect(!pb.isContentType("application/vnd.kubernetes.protobuf.extra"));
    try testing.expect(pb.supports(klient.Pod));
    try testing.expect(pb.supports(klient.Service));
    try testing.expect(!pb.supports(klient.Gateway));
}

test "decodeJson enforces recursion limit at depth 64" {
    const SelfMsg = struct {
        const fields = [_]pb.MessageField{
            .{ .number = 1, .json = "child", .type = .message, .message = &msg },
        };
        const msg: pb.Message = .{ .fields = &fields };
    };

    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    // Build nested protobuf bytes of depth `d`: tag 0x0a (field 1, len-delimited) wrapping inner bytes.
    const buildNested = struct {
        fn build(alloc: std.mem.Allocator, depth: usize) ![]u8 {
            var cur = try alloc.dupe(u8, &.{});
            for (0..depth) |_| {
                var next: std.ArrayList(u8) = .empty;
                try next.append(alloc, 0x0a);
                // encode varint length of `cur`
                var len = cur.len;
                while (len >= 0x80) {
                    try next.append(alloc, @as(u8, @intCast((len & 0x7f) | 0x80)));
                    len >>= 7;
                }
                try next.append(alloc, @as(u8, @intCast(len)));
                try next.appendSlice(alloc, cur);
                alloc.free(cur);
                cur = try next.toOwnedSlice(alloc);
            }
            return cur;
        }
    }.build;

    const ok_bytes = try buildNested(testing.allocator, 10);
    defer testing.allocator.free(ok_bytes);
    const val = try pb.decodeJson(&SelfMsg.msg, a, ok_bytes);
    try testing.expect(val == .object);

    const deep_bytes = try buildNested(testing.allocator, pb.max_recursion_depth + 1);
    defer testing.allocator.free(deep_bytes);
    try testing.expectError(error.RecursionLimitExceeded, pb.decodeJson(&SelfMsg.msg, a, deep_bytes));
}

test "decode single-pass fast path works for structs with no repeated fields" {
    const Flat = struct {
        name: []const u8 = "",
        count: i32 = 0,
    };
    const fields = [_]pb.Field{
        .{ .name = "name", .number = 1 },
        .{ .name = "count", .number = 2 },
    };
    const wire_bytes = [_]u8{
        0x0a, 0x05, 'h', 'e', 'l', 'l', 'o',
        0x10, 0x2a,
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var flat: Flat = .{};
    var seen: std.StaticBitSet(2) = .empty;
    try pb.decodeFields(Flat, &fields, arena.allocator(), &wire_bytes, &flat, &seen, 0);
    try testing.expectEqualStrings("hello", flat.name);
    try testing.expectEqual(@as(i32, 42), flat.count);
    try testing.expectError(
        error.RecursionLimitExceeded,
        pb.decodeFields(Flat, &fields, arena.allocator(), &wire_bytes, &flat, &seen, pb.max_recursion_depth),
    );

    // Non-defaulted and defaulted std.json.Value map fields on uninitialized struct accumulate safely
    const WithMaps = struct {
        labels: std.json.Value,
        annotations: ?std.json.Value = null,
    };
    const labels_mf: pb.MessageField = .{
        .number = 1,
        .json = "labels",
        .type = .string,
        .map = true,
    };
    const annotations_mf: pb.MessageField = .{
        .number = 2,
        .json = "annotations",
        .type = .string,
        .map = true,
    };
    const map_fields = [_]pb.Field{
        .{ .name = "labels", .number = 1, .kind = .{ .json = &labels_mf } },
        .{ .name = "annotations", .number = 2, .kind = .{ .json = &annotations_mf } },
    };
    const map_wire = [_]u8{
        0x0a, 0x06, 0x0a, 0x01, 'a', 0x12, 0x01, '1',
        0x0a, 0x06, 0x0a, 0x01, 'b', 0x12, 0x01, '2',
        0x12, 0x06, 0x0a, 0x01, 'k', 0x12, 0x01, 'v',
    };
    var uninit_holder: WithMaps = undefined;
    var map_seen: std.StaticBitSet(2) = .empty;
    try pb.decodeFields(WithMaps, &map_fields, arena.allocator(), &map_wire, &uninit_holder, &map_seen, 0);
    try testing.expect(map_seen.isSet(0));
    try testing.expect(map_seen.isSet(1));
    try testing.expectEqualStrings("1", uninit_holder.labels.object.get("a").?.string);
    try testing.expectEqualStrings("2", uninit_holder.labels.object.get("b").?.string);
    try testing.expectEqualStrings("v", uninit_holder.annotations.?.object.get("k").?.string);
}

/// Bytes of item `index` inside a list body, found with the wire reader.
fn itemBytes(body: []const u8, index: usize) ![]const u8 {
    const start = try itemOffset(body, index);
    var wire: pb.Wire = .{ .bytes = body, .pos = start };
    _ = try wire.tag();
    return wire.lenPrefixed();
}

fn rawField(body: []const u8) ![]const u8 {
    var envelope: pb.Wire = .{ .bytes = body, .pos = pb.magic.len };
    while (!envelope.atEnd()) {
        const t = try envelope.tag();
        if (t.number == 2) return envelope.lenPrefixed();
        try envelope.skip(t.wire);
    }
    return error.MissingRaw;
}

fn rawEnd(body: []const u8) !usize {
    const raw = try rawField(body);
    return @intFromPtr(raw.ptr) - @intFromPtr(body.ptr) + raw.len;
}

fn canonicalPodJsonAlloc(allocator: std.mem.Allocator, value: anytype) ![]u8 {
    var arena_state = std.heap.ArenaAllocator.init(allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    const text = try std.json.Stringify.valueAlloc(arena, value, .{});
    const parsed = try std.json.parseFromSliceLeaky(std.json.Value, arena, text, .{});
    const sorted = try sortJsonValue(arena, parsed);
    return std.json.Stringify.valueAlloc(allocator, sorted, .{});
}

fn sortJsonValue(arena: std.mem.Allocator, v: std.json.Value) !std.json.Value {
    switch (v) {
        .object => |o| {
            const keys = o.keys();
            const vals = o.values();
            const indices = try arena.alloc(usize, keys.len);
            for (indices, 0..) |*slot, idx| slot.* = idx;
            const SortCtx = struct {
                keys: []const []const u8,
                pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                    return std.mem.order(u8, ctx.keys[a], ctx.keys[b]) == .lt;
                }
            };
            std.mem.sort(usize, indices, SortCtx{ .keys = keys }, SortCtx.lessThan);
            var out: std.json.ObjectMap = .empty;
            for (indices) |idx| {
                if (vals[idx] == .null) continue;
                try out.put(arena, keys[idx], try sortJsonValue(arena, vals[idx]));
            }
            return .{ .object = out };
        },
        .array => |a| {
            var arr: std.json.Array = .init(arena);
            for (a.items) |elem| {
                try arr.append(try sortJsonValue(arena, elem));
            }
            return .{ .array = arr };
        },
        else => return v,
    }
}

fn itemOffset(body: []const u8, index: usize) !usize {
    const raw = try rawField(body);
    const raw_start = @intFromPtr(raw.ptr) - @intFromPtr(body.ptr);

    var list: pb.Wire = .{ .bytes = raw };
    var seen: usize = 0;
    while (!list.atEnd()) {
        const at = list.pos;
        const t = try list.tag();
        if (t.number == 2) {
            if (seen == index) return raw_start + at;
            seen += 1;
        }
        try list.skip(t.wire);
    }
    return error.ItemNotFound;
}
