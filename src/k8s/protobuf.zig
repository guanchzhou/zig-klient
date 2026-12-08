//! Kubernetes Protobuf (`application/vnd.kubernetes.protobuf`) decoding into
//! the same structs the JSON path fills.
//!
//! A body is `k8s\x00` followed by a `runtime.Unknown` envelope whose `raw`
//! field holds the object (or list) message. `ListDecoder` reads a list body
//! from a `std.Io.Reader` and returns each item as soon as its bytes have
//! arrived; `decode` turns one encoded message into a struct.
//!
//! Field numbers come from per-type tables (`protobuf_schema.zig`). The
//! Kubernetes encoder writes every non-pointer field, including empty strings,
//! zero numbers and zero timestamps, where the JSON encoder omits them; the
//! tables mark which fields follow that `omitempty` rule so both formats give
//! the same struct.

const std = @import("std");
const Allocator = std.mem.Allocator;
const schema = @import("protobuf_schema.zig");
const types = @import("types.zig");
/// Upstream message tables; `generated.roots` pairs each supported zig-klient
/// type name with its message.
pub const generated = @import("protobuf_generated.zig");

pub const magic = "k8s\x00";
pub const content_type = "application/vnd.kubernetes.protobuf";
pub const default_max_object_size: usize = 4 << 20;

/// Whether `decode`, `encode`, and `ListDecoder` support `T`.
pub fn supports(comptime T: type) bool {
    return schema.lookup(T) != null;
}

/// Whether a `Content-Type` header value names the Kubernetes Protobuf
/// encoding, ignoring parameters and case.
pub fn isContentType(value: []const u8) bool {
    const end = std.mem.findScalar(u8, value, ';') orelse value.len;
    const media_type = std.mem.trim(u8, value[0..end], " \t");
    return std.ascii.eqlIgnoreCase(media_type, content_type);
}

pub fn Parsed(comptime T: type) type {
    return struct {
        arena: *std.heap.ArenaAllocator,
        value: T,

        pub fn deinit(self: @This()) void {
            const allocator = self.arena.child_allocator;
            self.arena.deinit();
            allocator.destroy(self.arena);
        }
    };
}

pub const TypeMeta = struct {
    api_version: ?[]const u8 = null,
    kind: ?[]const u8 = null,
};

pub const Error = error{
    /// The body does not start with `k8s\x00`.
    BadMagic,
    /// The body ended inside a field.
    Truncated,
    /// A length or varint does not fit the bytes around it.
    Malformed,
    /// Groups (wire types 3 and 4) are not used by Kubernetes.
    UnsupportedWireType,
    /// A known field arrived with a different wire type than its table says.
    WireTypeMismatch,
    /// A struct field without a default was not present.
    MissingField,
    /// The envelope has no `raw` field.
    MissingRaw,
    /// The envelope names a content encoding (none is defined upstream).
    UnsupportedContentEncoding,
    /// A timestamp could not be formatted or parsed as RFC 3339.
    InvalidTime,
    /// A base64-encoded bytes field is not valid standard base64.
    InvalidBase64,
    /// A dynamic `std.json.Value` field did not match its expected Protobuf shape.
    InvalidJsonField,
    /// The target type has no Protobuf schema.
    UnsupportedType,
    /// One item, or the list metadata, is larger than `max_object_size`.
    ObjectTooLarge,
    /// Nested messages exceeded the maximum recursion depth.
    RecursionLimitExceeded,
    OutOfMemory,
};

pub const max_recursion_depth: usize = 64;

pub const WireType = enum(u3) {
    varint = 0,
    fixed64 = 1,
    len = 2,
    start_group = 3,
    end_group = 4,
    fixed32 = 5,
    _,
};

pub const Tag = struct {
    number: u32,
    wire: WireType,
};

// ---------------------------------------------------------------------------
// Field tables

/// An upstream message, as generated into `protobuf_generated.zig`.
pub const Message = struct {
    fields: []const MessageField,
};

pub const FieldType = enum {
    string,
    /// Base64 in JSON.
    bytes,
    bool,
    int32,
    int64,
    double,
    message,
    /// `metav1.Time`: RFC 3339 in UTC, whole seconds; zero is null.
    time,
    /// `metav1.MicroTime`: RFC 3339 in UTC with microseconds; zero is null.
    micro_time,
    /// `resource.Quantity`: its canonical string.
    quantity,
    /// `intstr.IntOrString`: a JSON number or string.
    int_or_string,
    /// `runtime.RawExtension` or `metav1.FieldsV1`: JSON bytes, kept as JSON.
    raw_json,
    /// A named `[]string` map value: a message repeating field 1.
    string_list,
};

pub const MessageField = struct {
    number: u32,
    /// JSON name; empty for an embedded message.
    json: []const u8,
    type: FieldType,
    message: ?*const Message = null,
    repeated: bool = false,
    /// `map<string, type>`.
    map: bool = false,
    /// A Go embedded struct whose fields belong to the outer JSON object.
    embedded: bool = false,
    /// The Go field is a value with `omitempty`, so its zero value means
    /// "unset", as in JSON. False for pointer fields, whose presence is
    /// encoded, and for fields without `omitempty`, whose JSON keeps the zero
    /// value.
    omit_zero: bool = true,
};

/// One proto field of a message, mapped to a field of the Zig struct.
pub const Field = struct {
    number: u32,
    /// Zig struct field this proto field fills. Unused for `.embedded`.
    name: []const u8 = "",
    kind: Kind = .auto,
    omit_zero: bool = true,
    /// Table of the nested message, for struct-typed Zig fields.
    message: ?[]const Field = null,
};

pub const Kind = union(enum) {
    /// Derived from the Zig field type: strings, bool, i32, i64, nested
    /// structs (with `message`), and slices of those.
    auto,
    time,
    micro_time,
    quantity,
    /// Bytes, as the base64 string JSON carries.
    base64,
    /// Any value kept as `std.json.Value`, decoded by walking its message at
    /// run time. Maps and repeated fields collect into one object or array.
    json: *const MessageField,
    /// A Go embedded struct: a nested message whose fields belong to this
    /// struct, as in the flattened JSON.
    embedded: []const Field,
};

// ---------------------------------------------------------------------------
// Wire reader over a complete message

pub const Wire = struct {
    bytes: []const u8,
    pos: usize = 0,

    pub fn atEnd(self: *const Wire) bool {
        return self.pos >= self.bytes.len;
    }

    pub fn varint(self: *Wire) Error!u64 {
        var result: u64 = 0;
        var shift: u7 = 0;
        while (true) {
            if (self.pos >= self.bytes.len) return error.Truncated;
            const byte = self.bytes[self.pos];
            self.pos += 1;
            if (shift == 63 and byte > 1) return error.Malformed;
            result |= @as(u64, byte & 0x7f) << @intCast(shift);
            if (byte & 0x80 == 0) return result;
            shift += 7;
            if (shift > 63) return error.Malformed;
        }
    }

    pub fn tag(self: *Wire) Error!Tag {
        return tagFromKey(try self.varint());
    }

    pub fn lenPrefixed(self: *Wire) Error![]const u8 {
        const len = try self.varint();
        if (len > self.bytes.len - self.pos) return error.Truncated;
        const start = self.pos;
        self.pos += @intCast(len);
        return self.bytes[start..self.pos];
    }

    pub fn skip(self: *Wire, wire: WireType) Error!void {
        switch (wire) {
            .varint => _ = try self.varint(),
            .fixed64 => try self.advance(8),
            .fixed32 => try self.advance(4),
            .len => _ = try self.lenPrefixed(),
            else => return error.UnsupportedWireType,
        }
    }

    fn advance(self: *Wire, n: usize) Error!void {
        if (n > self.bytes.len - self.pos) return error.Truncated;
        self.pos += n;
    }
};

fn tagFromKey(key: u64) Error!Tag {
    const number = key >> 3;
    if (number == 0 or number > std.math.maxInt(u29)) return error.Malformed;
    const wire: WireType = @fromBackingInt(@intCast(@as(u3, @truncate(key))));
    return .{ .number = @intCast(number), .wire = wire };
}

fn expectWire(actual: WireType, expected: WireType) Error!void {
    if (actual != expected) return error.WireTypeMismatch;
}

// ---------------------------------------------------------------------------
// Message decoding

/// Decodes one encoded message of type `T`. Strings and slices are allocated
/// from `arena`; nothing points into `bytes` afterwards.
pub fn decode(comptime T: type, arena: Allocator, bytes: []const u8) Error!T {
    return decodeMessage(T, schema.of(T), arena, bytes, 0);
}

fn decodeMessage(comptime T: type, comptime fields: []const Field, arena: Allocator, bytes: []const u8, depth: usize) Error!T {
    const info = @typeInfo(T).@"struct";
    var out: T = undefined;
    var seen: std.StaticBitSet(info.field_names.len) = .empty;
    inline for (info.field_names, info.field_types, info.field_attrs, 0..) |name, F, attrs, i| {
        if (attrs.defaultValue(F)) |default| {
            @field(out, name) = default;
            seen.set(i);
        }
    }
    try decodeFields(T, fields, arena, bytes, &out, &seen, depth);
    if (seen.count() != info.field_names.len) return error.MissingField;
    return out;
}

pub fn decodeFields(
    comptime T: type,
    comptime fields: []const Field,
    arena: Allocator,
    bytes: []const u8,
    out: *T,
    seen: anytype,
    depth: usize,
) Error!void {
    if (depth >= max_recursion_depth) return error.RecursionLimitExceeded;

    const has_repeated = comptime hasRepeated(T, fields);
    var filled: [if (has_repeated) fields.len else 0]usize = @splat(0);
    if (comptime has_repeated) {
        var counts: [fields.len]usize = @splat(0);
        var count_wire: Wire = .{ .bytes = bytes };
        while (!count_wire.atEnd()) {
            const t = try count_wire.tag();
            inline for (fields, 0..) |field, i| {
                if (comptime isRepeated(T, field)) {
                    if (t.number == field.number) counts[i] += 1;
                }
            }
            try count_wire.skip(t.wire);
        }

        inline for (fields, 0..) |field, i| {
            if (comptime isRepeated(T, field)) {
                if (counts[i] != 0) {
                    const Elem = @typeInfo(Unwrapped(@FieldType(T, field.name))).pointer.child;
                    @field(out, field.name) = try arena.alloc(Elem, counts[i]);
                    seen.set(comptime fieldIndex(T, field.name));
                }
            }
        }
    }

    var wire: Wire = .{ .bytes = bytes };
    fields: while (!wire.atEnd()) {
        const t = try wire.tag();
        inline for (fields, 0..) |field, i| {
            if (t.number == field.number) {
                switch (field.kind) {
                    .embedded => |inner| {
                        try expectWire(t.wire, .len);
                        try decodeFields(T, inner, arena, try wire.lenPrefixed(), out, seen, depth + 1);
                    },
                    else => {
                        const field_idx = comptime fieldIndex(T, field.name);
                        if (comptime isRepeated(T, field)) {
                            const F = @FieldType(T, field.name);
                            const Elem = @typeInfo(Unwrapped(F)).pointer.child;
                            const items = @constCast(if (comptime @typeInfo(F) == .optional) @field(out, field.name).? else @field(out, field.name));
                            const element = comptime blk: {
                                var f = field;
                                f.omit_zero = false;
                                break :blk f;
                            };
                            items[filled[i]] = (try decodeValue(Elem, element, arena, &wire, t.wire, depth)) orelse zeroOf(Elem);
                            filled[i] += 1;
                        } else {
                            try decodeInto(T, field, arena, &wire, t.wire, out, seen.isSet(field_idx), depth);
                        }
                        seen.set(field_idx);
                    },
                }
                continue :fields;
            }
        }
        try wire.skip(t.wire);
    }
}

fn decodeInto(
    comptime T: type,
    comptime field: Field,
    arena: Allocator,
    wire: *Wire,
    wire_type: WireType,
    out: *T,
    is_seen: bool,
    depth: usize,
) Error!void {
    const F = @FieldType(T, field.name);
    const optional = @typeInfo(F) == .optional;
    const V = Unwrapped(F);
    if (comptime field.kind == .json and (field.kind.json.map or field.kind.json.repeated)) {
        const current: ?std.json.Value = if (is_seen) @field(out, field.name) else null;
        @field(out, field.name) = try collectJson(current, field.kind.json, arena, wire, wire_type, depth);
    } else if (try decodeValue(V, field, arena, wire, wire_type, depth)) |value| {
        @field(out, field.name) = value;
    } else if (comptime optional) {
        @field(out, field.name) = null;
    } else {
        @field(out, field.name) = zeroOf(V);
    }
}

/// Decodes one value of Zig type `V`. Null means "unset": a zero value under
/// `omit_zero`, or a zero timestamp.
fn decodeValue(comptime V: type, comptime field: Field, arena: Allocator, wire: *Wire, wire_type: WireType, depth: usize) Error!?V {
    switch (field.kind) {
        .time, .micro_time => {
            comptime assertString(V, field);
            try expectWire(wire_type, .len);
            return decodeTime(arena, try wire.lenPrefixed(), field.kind == .micro_time);
        },
        .quantity => {
            comptime assertString(V, field);
            try expectWire(wire_type, .len);
            return try decodeQuantity(arena, try wire.lenPrefixed());
        },
        .base64 => {
            comptime assertString(V, field);
            try expectWire(wire_type, .len);
            const bytes = try wire.lenPrefixed();
            if (field.omit_zero and bytes.len == 0) return null;
            return try encodeBase64(arena, bytes);
        },
        .json => |message_field| {
            if (V != std.json.Value) @compileError(field.name ++ ": .json needs a std.json.Value field");
            return decodeJsonValue(message_field, field.omit_zero, arena, wire, wire_type, depth);
        },
        .auto => {},
        else => @compileError(field.name ++ ": unsupported kind for this position"),
    }

    if (V == []const u8) {
        try expectWire(wire_type, .len);
        const bytes = try wire.lenPrefixed();
        if (field.omit_zero and bytes.len == 0) return null;
        return try arena.dupe(u8, bytes);
    }
    switch (@typeInfo(V)) {
        .bool => {
            try expectWire(wire_type, .varint);
            const value = try wire.varint() != 0;
            if (field.omit_zero and !value) return null;
            return value;
        },
        .int => |info| {
            try expectWire(wire_type, .varint);
            const raw = try wire.varint();
            const value: V = switch (info.bits) {
                32 => @bitCast(@as(u32, @truncate(raw))),
                64 => @bitCast(raw),
                else => @compileError(field.name ++ ": only i32 and i64 are supported"),
            };
            if (field.omit_zero and value == 0) return null;
            return value;
        },
        .@"struct" => {
            if (V == std.json.Value) @compileError(field.name ++ ": std.json.Value needs an explicit kind");
            const fields = field.message orelse @compileError(field.name ++ ": struct field without a message table");
            try expectWire(wire_type, .len);
            return try decodeMessage(V, fields, arena, try wire.lenPrefixed(), depth + 1);
        },
        else => @compileError(field.name ++ ": unsupported field type " ++ @typeName(V)),
    }
}

fn zeroOf(comptime V: type) V {
    if (V == []const u8) return "";
    if (V == std.json.Value) return .null;
    return switch (@typeInfo(V)) {
        .bool => false,
        .int => 0,
        else => unreachable,
    };
}

fn quantityString(bytes: []const u8) Error![]const u8 {
    var result: []const u8 = "";
    var wire: Wire = .{ .bytes = bytes };
    while (!wire.atEnd()) {
        const t = try wire.tag();
        if (t.number == 1) {
            try expectWire(t.wire, .len);
            result = try wire.lenPrefixed();
        } else try wire.skip(t.wire);
    }
    return result;
}

fn decodeQuantity(arena: Allocator, bytes: []const u8) Error![]const u8 {
    return arena.dupe(u8, try quantityString(bytes));
}

fn decodeTime(arena: Allocator, bytes: []const u8, micro: bool) Error!?[]const u8 {
    var seconds: i64 = 0;
    var nanos: i32 = 0;
    var wire: Wire = .{ .bytes = bytes };
    while (!wire.atEnd()) {
        const t = try wire.tag();
        switch (t.number) {
            1 => {
                try expectWire(t.wire, .varint);
                seconds = @bitCast(try wire.varint());
            },
            2 => {
                try expectWire(t.wire, .varint);
                nanos = @bitCast(@as(u32, @truncate(try wire.varint())));
            },
            else => try wire.skip(t.wire),
        }
    }
    if (seconds == 0 and nanos == 0) return null;
    return try formatTime(arena, seconds, nanos, micro);
}

const min_unix_seconds: i64 = -62167219200; // 0000-01-01T00:00:00Z
const max_unix_seconds: i64 = 253402300799; // 9999-12-31T23:59:59Z

pub fn formatTime(arena: Allocator, seconds: i64, nanos: i32, micro: bool) Error![]const u8 {
    if (seconds < min_unix_seconds or seconds > max_unix_seconds or nanos < 0 or nanos >= std.time.ns_per_s)
        return error.InvalidTime;
    const days = @divFloor(seconds, 86400);
    const day_secs: u64 = @intCast(@mod(seconds, 86400));
    const civil = civilFromDays(days);
    const date = .{
        civil.year,
        civil.month,
        civil.day,
        @as(u8, @intCast(day_secs / 3600)),
        @as(u8, @intCast((day_secs % 3600) / 60)),
        @as(u8, @intCast(day_secs % 60)),
    };
    if (micro) {
        return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}.{d:0>6}Z", date ++ .{@as(u32, @intCast(@divTrunc(nanos, 1000)))});
    }
    return std.fmt.allocPrint(arena, "{d:0>4}-{d:0>2}-{d:0>2}T{d:0>2}:{d:0>2}:{d:0>2}Z", date);
}

pub fn parseTime(text: []const u8) Error!struct { seconds: i64, nanos: i32 } {
    if (text.len < 20) return error.InvalidTime;
    if (text[4] != '-' or text[7] != '-' or (text[10] != 'T' and text[10] != 't') or text[13] != ':' or text[16] != ':')
        return error.InvalidTime;

    const year = try parseDigits(i32, text[0..4]);
    const month = try parseDigits(u8, text[5..7]);
    const day = try parseDigits(u8, text[8..10]);
    const hour = try parseDigits(u8, text[11..13]);
    const minute = try parseDigits(u8, text[14..16]);
    const second_raw = try parseDigits(u8, text[17..19]);

    if (month < 1 or month > 12) return error.InvalidTime;
    if (day < 1 or day > daysInMonth(year, month)) return error.InvalidTime;
    if (hour > 23 or minute > 59 or second_raw > 60) return error.InvalidTime;
    const second: u8 = if (second_raw == 60) 59 else second_raw;

    var pos: usize = 19;
    var nanos: i32 = 0;
    if (pos < text.len and text[pos] == '.') {
        pos += 1;
        const frac_start = pos;
        while (pos < text.len and text[pos] >= '0' and text[pos] <= '9') : (pos += 1) {}
        const frac = text[frac_start..pos];
        if (frac.len == 0 or frac.len > 9) return error.InvalidTime;
        var ns: i32 = 0;
        for (frac) |c| ns = ns * 10 + @as(i32, c - '0');
        for (frac.len..9) |_| ns *= 10;
        nanos = ns;
    }

    const tz = text[pos..];
    var offset_secs: i64 = 0;
    if (tz.len == 1 and (tz[0] == 'Z' or tz[0] == 'z')) {
        offset_secs = 0;
    } else if (tz.len == 6 and (tz[0] == '+' or tz[0] == '-') and tz[3] == ':') {
        const off_h = try parseDigits(u8, tz[1..3]);
        const off_m = try parseDigits(u8, tz[4..6]);
        if (off_h > 23 or off_m > 59) return error.InvalidTime;
        const mag: i64 = @as(i64, off_h) * 3600 + @as(i64, off_m) * 60;
        offset_secs = if (tz[0] == '+') mag else -mag;
    } else {
        return error.InvalidTime;
    }

    const days = daysFromCivil(year, month, day);
    const day_secs: i64 = @as(i64, hour) * 3600 + @as(i64, minute) * 60 + @as(i64, second);
    const seconds = days * 86400 + day_secs - offset_secs;
    if (seconds < min_unix_seconds or seconds > max_unix_seconds) return error.InvalidTime;
    return .{ .seconds = seconds, .nanos = nanos };
}

fn parseDigits(comptime T: type, slice: []const u8) Error!T {
    if (slice.len == 0) return error.InvalidTime;
    var acc: T = 0;
    for (slice) |c| {
        if (c < '0' or c > '9') return error.InvalidTime;
        acc = acc * 10 + @as(T, @intCast(c - '0'));
    }
    return acc;
}

fn daysInMonth(year: i32, month: u8) u8 {
    return switch (month) {
        1, 3, 5, 7, 8, 10, 12 => 31,
        4, 6, 9, 11 => 30,
        2 => if ((@mod(year, 4) == 0 and @mod(year, 100) != 0) or @mod(year, 400) == 0) 29 else 28,
        else => 0,
    };
}

/// Howard Hinnant's `civil_from_days` (days since 1970-01-01 -> proleptic Gregorian date).
fn civilFromDays(z_in: i64) struct { year: u16, month: u8, day: u8 } {
    const z = z_in + 719468;
    const era = @divFloor(z, 146097);
    const doe: u64 = @intCast(z - era * 146097);
    const yoe: u64 = (doe - doe / 1460 + doe / 36524 - doe / 146096) / 365;
    const y: i64 = @as(i64, @intCast(yoe)) + era * 400;
    const doy: u64 = doe - (365 * yoe + yoe / 4 - yoe / 100);
    const mp: u64 = (5 * doy + 2) / 153;
    const d: u8 = @intCast(doy - (153 * mp + 2) / 5 + 1);
    const m: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
    const year: i64 = y + @intFromBool(m <= 2);
    return .{
        .year = @intCast(year),
        .month = m,
        .day = d,
    };
}

/// Howard Hinnant's `days_from_civil` (proleptic Gregorian date -> days since 1970-01-01).
fn daysFromCivil(year_in: i32, month: u8, day: u8) i64 {
    const y: i64 = @as(i64, year_in) - @intFromBool(month <= 2);
    const era = @divFloor(y, 400);
    const yoe: u64 = @intCast(y - era * 400);
    const m: u64 = month;
    const d: u64 = day;
    const mp: u64 = if (m > 2) m - 3 else m + 9;
    const doy: u64 = (153 * mp + 2) / 5 + d - 1;
    const doe: u64 = yoe * 365 + yoe / 4 - yoe / 100 + doy;
    return era * 146097 + @as(i64, @intCast(doe)) - 719468;
}

// ---------------------------------------------------------------------------
// Messages kept as JSON, decoded by walking their generated table

/// Adds one wire occurrence of a map or repeated field to `current`, the
/// object or array collected so far.
fn collectJson(
    current: ?std.json.Value,
    field: *const MessageField,
    arena: Allocator,
    wire: *Wire,
    wire_type: WireType,
    depth: usize,
) Error!std.json.Value {
    if (field.map) {
        var object: std.json.ObjectMap = if (current) |value| switch (value) {
            .object => |o| o,
            else => .empty,
        } else .empty;
        try expectWire(wire_type, .len);
        try putMapEntry(&object, field, arena, try wire.lenPrefixed(), depth);
        return .{ .object = object };
    }
    var array: std.json.Array = if (current) |value| switch (value) {
        .array => |a| a,
        else => .init(arena),
    } else .init(arena);
    try array.append((try decodeJsonValue(field, false, arena, wire, wire_type, depth)) orelse .null);
    return .{ .array = array };
}

/// Decodes one encoded `message` into the JSON object the API server would
/// send for it, without type meta.
pub fn decodeJson(message: *const Message, arena: Allocator, bytes: []const u8) Error!std.json.Value {
    return .{ .object = try decodeJsonObject(message, arena, bytes, 0) };
}

fn decodeJsonObject(message: *const Message, arena: Allocator, bytes: []const u8, depth: usize) Error!std.json.ObjectMap {
    var object: std.json.ObjectMap = .empty;
    try decodeJsonFields(message, arena, bytes, &object, depth);
    return object;
}

fn decodeJsonFields(message: *const Message, arena: Allocator, bytes: []const u8, object: *std.json.ObjectMap, depth: usize) Error!void {
    if (depth >= max_recursion_depth) return error.RecursionLimitExceeded;
    var wire: Wire = .{ .bytes = bytes };
    while (!wire.atEnd()) {
        const t = try wire.tag();
        const field = findField(message, t.number) orelse {
            try wire.skip(t.wire);
            continue;
        };
        if (field.embedded) {
            try expectWire(t.wire, .len);
            try decodeJsonFields(field.message.?, arena, try wire.lenPrefixed(), object, depth + 1);
        } else if (field.map or field.repeated) {
            const slot = try object.getOrPut(arena, field.json);
            slot.value_ptr.* = try collectJson(if (slot.found_existing) slot.value_ptr.* else null, field, arena, &wire, t.wire, depth);
        } else if (try decodeJsonValue(field, field.omit_zero, arena, &wire, t.wire, depth)) |value| {
            try object.put(arena, field.json, value);
        }
    }
}

fn findField(message: *const Message, number: u32) ?*const MessageField {
    for (message.fields) |*field| {
        if (field.number == number) return field;
    }
    return null;
}

fn putMapEntry(object: *std.json.ObjectMap, field: *const MessageField, arena: Allocator, bytes: []const u8, depth: usize) Error!void {
    var key: []const u8 = "";
    var value: ?std.json.Value = null;
    var wire: Wire = .{ .bytes = bytes };
    while (!wire.atEnd()) {
        const t = try wire.tag();
        switch (t.number) {
            1 => {
                try expectWire(t.wire, .len);
                key = try wire.lenPrefixed();
            },
            2 => value = try decodeJsonValue(field, false, arena, &wire, t.wire, depth),
            else => try wire.skip(t.wire),
        }
    }
    try object.put(arena, try arena.dupe(u8, key), value orelse try zeroJson(field, arena, depth));
}

/// The JSON of a map value whose entry left the value out.
fn zeroJson(field: *const MessageField, arena: Allocator, depth: usize) Error!std.json.Value {
    var empty: Wire = .{ .bytes = "" };
    return switch (field.type) {
        .string, .bytes => .{ .string = "" },
        .bool => .{ .bool = false },
        .int32, .int64 => .{ .integer = 0 },
        .double => .{ .float = 0 },
        .quantity => .{ .string = "0" },
        .string_list => .{ .array = .init(arena) },
        .message => .{ .object = .empty },
        else => (try decodeJsonValue(field, false, arena, &empty, .len, depth)) orelse .null,
    };
}

/// One value of `field`, ignoring `repeated` and `map`. Null means "unset":
/// a zero value under `omit_zero`, a zero timestamp, or empty raw JSON.
fn decodeJsonValue(field: *const MessageField, omit_zero: bool, arena: Allocator, wire: *Wire, wire_type: WireType, depth: usize) Error!?std.json.Value {
    if (depth >= max_recursion_depth) return error.RecursionLimitExceeded;
    switch (field.type) {
        .bool => {
            try expectWire(wire_type, .varint);
            const value = try wire.varint() != 0;
            if (omit_zero and !value) return null;
            return .{ .bool = value };
        },
        .int32, .int64 => {
            try expectWire(wire_type, .varint);
            const raw = try wire.varint();
            const value: i64 = if (field.type == .int32) @as(i32, @bitCast(@as(u32, @truncate(raw)))) else @bitCast(raw);
            if (omit_zero and value == 0) return null;
            return .{ .integer = value };
        },
        .double => {
            try expectWire(wire_type, .fixed64);
            const start = wire.pos;
            try wire.skip(.fixed64);
            const value: f64 = @bitCast(std.mem.readInt(u64, wire.bytes[start..][0..8], .little));
            if (omit_zero and value == 0) return null;
            return .{ .float = value };
        },
        else => {},
    }
    try expectWire(wire_type, .len);
    const bytes = try wire.lenPrefixed();
    switch (field.type) {
        .string => {
            if (omit_zero and bytes.len == 0) return null;
            return .{ .string = try arena.dupe(u8, bytes) };
        },
        .bytes => {
            if (omit_zero and bytes.len == 0) return null;
            return .{ .string = try encodeBase64(arena, bytes) };
        },
        .message => {
            const object = try decodeJsonObject(field.message.?, arena, bytes, depth + 1);
            if (omit_zero and object.count() == 0) return null;
            return .{ .object = object };
        },
        .time, .micro_time => {
            const text = try decodeTime(arena, bytes, field.type == .micro_time) orelse return null;
            return .{ .string = text };
        },
        .quantity => return .{ .string = try decodeQuantity(arena, bytes) },
        .int_or_string => return try decodeIntOrString(arena, bytes),
        .raw_json => return try decodeRawJson(arena, bytes),
        .string_list => {
            var array: std.json.Array = .init(arena);
            var inner: Wire = .{ .bytes = bytes };
            while (!inner.atEnd()) {
                const t = try inner.tag();
                if (t.number != 1) {
                    try inner.skip(t.wire);
                    continue;
                }
                try expectWire(t.wire, .len);
                try array.append(.{ .string = try arena.dupe(u8, try inner.lenPrefixed()) });
            }
            return .{ .array = array };
        },
        .bool, .int32, .int64, .double => unreachable,
    }
}

fn encodeBase64(arena: Allocator, bytes: []const u8) Error![]const u8 {
    const encoder = std.base64.standard.Encoder;
    return encoder.encode(try arena.alloc(u8, encoder.calcSize(bytes.len)), bytes);
}

fn decodeIntOrString(arena: Allocator, bytes: []const u8) Error!std.json.Value {
    var is_string = false;
    var int_value: i32 = 0;
    var string_value: []const u8 = "";
    var wire: Wire = .{ .bytes = bytes };
    while (!wire.atEnd()) {
        const t = try wire.tag();
        switch (t.number) {
            1 => {
                try expectWire(t.wire, .varint);
                is_string = try wire.varint() == 1;
            },
            2 => {
                try expectWire(t.wire, .varint);
                int_value = @bitCast(@as(u32, @truncate(try wire.varint())));
            },
            3 => {
                try expectWire(t.wire, .len);
                string_value = try wire.lenPrefixed();
            },
            else => try wire.skip(t.wire),
        }
    }
    if (is_string) return .{ .string = try arena.dupe(u8, string_value) };
    return .{ .integer = int_value };
}

/// `runtime.RawExtension` and `metav1.FieldsV1` both carry JSON in field 1.
fn decodeRawJson(arena: Allocator, bytes: []const u8) Error!?std.json.Value {
    var raw: []const u8 = "";
    var wire: Wire = .{ .bytes = bytes };
    while (!wire.atEnd()) {
        const t = try wire.tag();
        if (t.number == 1) {
            try expectWire(t.wire, .len);
            raw = try wire.lenPrefixed();
        } else try wire.skip(t.wire);
    }
    if (raw.len == 0) return null;
    return std.json.parseFromSliceLeaky(std.json.Value, arena, raw, .{ .allocate = .alloc_always }) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Malformed,
    };
}

// ---------------------------------------------------------------------------
// Comptime table checks

fn Unwrapped(comptime F: type) type {
    return switch (@typeInfo(F)) {
        .optional => |o| o.child,
        else => F,
    };
}

fn isRepeated(comptime T: type, comptime field: Field) bool {
    if (field.kind != .auto and field.kind != .json) return false;
    const V = Unwrapped(@FieldType(T, field.name));
    if (V == []const u8) return false;
    return @typeInfo(V) == .pointer and @typeInfo(V).pointer.size == .slice;
}

fn hasRepeated(comptime T: type, comptime fields: []const Field) bool {
    inline for (fields) |field| {
        if (isRepeated(T, field)) return true;
    }
    return false;
}

fn fieldIndex(comptime T: type, comptime name: []const u8) usize {
    for (@typeInfo(T).@"struct".field_names, 0..) |field_name, i| {
        if (std.mem.eql(u8, field_name, name)) return i;
    }
    @compileError(@typeName(T) ++ " has no field " ++ name);
}

fn assertString(comptime V: type, comptime field: Field) void {
    if (V != []const u8) @compileError(field.name ++ ": this kind needs a []const u8 field");
}

fn hasZeroDefault(comptime T: type, comptime name: []const u8) bool {
    const idx = fieldIndex(T, name);
    const F = @FieldType(T, name);
    const default = @typeInfo(T).@"struct".field_attrs[idx].defaultValue(F) orelse return false;
    if (F == []const u8) return default.len == 0;
    if (F == std.json.Value) return switch (default) {
        .null => true,
        else => false,
    };
    return switch (@typeInfo(F)) {
        .optional => default == null,
        .bool => !default,
        .int => default == 0,
        .pointer => |p| p.size == .slice and default.len == 0,
        else => false,
    };
}

// ---------------------------------------------------------------------------
// Wire writers and message encoding

pub fn appendVarint(out: *std.ArrayList(u8), gpa: Allocator, value: u64) Error!void {
    var v = value;
    while (v >= 0x80) {
        try out.append(gpa, @as(u8, @intCast((v & 0x7f) | 0x80)));
        v >>= 7;
    }
    try out.append(gpa, @as(u8, @intCast(v)));
}

pub fn appendTag(out: *std.ArrayList(u8), gpa: Allocator, number: u32, wire: WireType) Error!void {
    const key: u64 = (@as(u64, number) << 3) | @backingInt(wire);
    try appendVarint(out, gpa, key);
}

pub fn appendBytesField(out: *std.ArrayList(u8), gpa: Allocator, number: u32, bytes: []const u8) Error!void {
    try appendTag(out, gpa, number, .len);
    try appendVarint(out, gpa, bytes.len);
    try out.appendSlice(gpa, bytes);
}

fn appendFixed64Field(out: *std.ArrayList(u8), gpa: Allocator, number: u32, bits: u64) Error!void {
    try appendTag(out, gpa, number, .fixed64);
    var buf: [8]u8 = undefined;
    std.mem.writeInt(u64, &buf, bits, .little);
    try out.appendSlice(gpa, &buf);
}

fn decodeBase64(gpa: Allocator, text: []const u8) Error![]u8 {
    const decoder = std.base64.standard.Decoder;
    const n = decoder.calcSizeForSlice(text) catch return error.InvalidBase64;
    const buf = try gpa.alloc(u8, n);
    errdefer gpa.free(buf);
    decoder.decode(buf, text) catch return error.InvalidBase64;
    return buf;
}

/// Encodes `value` into Protobuf message bytes (without the `runtime.Unknown` envelope).
/// Caller owns the returned slice.
pub fn encode(comptime T: type, gpa: Allocator, value: T) Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try encodeFields(T, schema.of(T), &out, gpa, value, 0);
    return out.toOwnedSlice(gpa);
}

fn encodeFields(
    comptime T: type,
    comptime fields: []const Field,
    out: *std.ArrayList(u8),
    gpa: Allocator,
    value: T,
    depth: usize,
) Error!void {
    if (depth >= max_recursion_depth) return error.RecursionLimitExceeded;

    inline for (fields) |field| {
        switch (field.kind) {
            .embedded => |inner| {
                var sub: std.ArrayList(u8) = .empty;
                defer sub.deinit(gpa);
                try encodeFields(T, inner, &sub, gpa, value, depth + 1);
                if (sub.items.len > 0) {
                    try appendBytesField(out, gpa, field.number, sub.items);
                }
            },
            else => {
                try encodeStructField(T, field, out, gpa, value, depth);
            },
        }
    }
}

fn encodeStructField(
    comptime T: type,
    comptime field: Field,
    out: *std.ArrayList(u8),
    gpa: Allocator,
    parent: T,
    depth: usize,
) Error!void {
    const F = @FieldType(T, field.name);
    const is_optional = comptime (@typeInfo(F) == .optional);
    const V = Unwrapped(F);
    const raw_field_val = @field(parent, field.name);
    const val: V = if (comptime is_optional) (raw_field_val orelse return) else raw_field_val;

    if (comptime isRepeated(T, field)) {
        const Elem = @typeInfo(V).pointer.child;
        if (comptime field.kind == .json) {
            const mf = field.kind.json;
            for (val) |elem| {
                if (elem == .null) {
                    if (mf.type == .time or mf.type == .micro_time or mf.type == .raw_json) {
                        try appendBytesField(out, gpa, field.number, &.{});
                    }
                } else {
                    try encodeJsonScalar(out, gpa, mf, field.number, false, elem, depth);
                }
            }
            return;
        }
        const element_field = comptime blk: {
            var ef = field;
            ef.omit_zero = false;
            break :blk ef;
        };
        for (val) |elem| {
            try encodeTypedValue(Elem, element_field, true, false, out, gpa, elem, depth);
        }
        return;
    }

    const has_zero_default = comptime hasZeroDefault(T, field.name);
    try encodeTypedValue(V, field, is_optional, has_zero_default, out, gpa, val, depth);
}

fn encodeTypedValue(
    comptime V: type,
    comptime field: Field,
    comptime is_optional: bool,
    comptime has_zero_default: bool,
    out: *std.ArrayList(u8),
    gpa: Allocator,
    val: V,
    depth: usize,
) Error!void {
    switch (field.kind) {
        .time, .micro_time => {
            comptime assertString(V, field);
            if (!is_optional and val.len == 0) {
                if (field.omit_zero and has_zero_default) return;
                try appendBytesField(out, gpa, field.number, &.{});
                return;
            }
            try encodeTimeField(out, gpa, field.number, val);
            return;
        },
        .quantity => {
            comptime assertString(V, field);
            if (!is_optional and val.len == 0 and field.omit_zero and has_zero_default) return;
            try encodeQuantityField(out, gpa, field.number, val);
            return;
        },
        .base64 => {
            comptime assertString(V, field);
            const decoded = try decodeBase64(gpa, val);
            defer gpa.free(decoded);
            if (decoded.len == 0 and field.omit_zero and (is_optional or has_zero_default)) {
                if (!is_optional) return;
            }
            try appendBytesField(out, gpa, field.number, decoded);
            return;
        },
        .json => |message_field| {
            if (V != std.json.Value) @compileError(field.name ++ ": .json needs a std.json.Value field");
            if (val == .null) {
                if (!is_optional and !has_zero_default) {
                    try appendBytesField(out, gpa, field.number, &.{});
                }
                return;
            }
            try encodeJsonField(out, gpa, message_field, val, depth);
            return;
        },
        .auto => {},
        else => @compileError(field.name ++ ": unsupported kind for this position"),
    }

    const can_omit = field.omit_zero and (is_optional or has_zero_default);

    if (V == []const u8) {
        if (can_omit and val.len == 0) return;
        try appendBytesField(out, gpa, field.number, val);
        return;
    }

    switch (@typeInfo(V)) {
        .bool => {
            if (can_omit and !val) return;
            try appendTag(out, gpa, field.number, .varint);
            try appendVarint(out, gpa, @intFromBool(val));
        },
        .int => |info| {
            if (info.bits != 32 and info.bits != 64) {
                @compileError(field.name ++ ": only i32 and i64 are supported");
            }
            if (can_omit and val == 0) return;
            try appendTag(out, gpa, field.number, .varint);
            try appendVarint(out, gpa, @bitCast(@as(i64, val)));
        },
        .@"struct" => {
            if (V == std.json.Value) @compileError(field.name ++ ": std.json.Value needs an explicit kind");
            const sub_fields = field.message orelse @compileError(field.name ++ ": struct field without a message table");
            var sub: std.ArrayList(u8) = .empty;
            defer sub.deinit(gpa);
            try encodeFields(V, sub_fields, &sub, gpa, val, depth + 1);
            if (is_optional or sub.items.len > 0 or !field.omit_zero or !has_zero_default) {
                try appendBytesField(out, gpa, field.number, sub.items);
            }
        },
        else => @compileError(field.name ++ ": unsupported field type " ++ @typeName(V)),
    }
}

fn encodeTimeField(out: *std.ArrayList(u8), gpa: Allocator, number: u32, text: []const u8) Error!void {
    const ts = try parseTime(text);
    var sub: std.ArrayList(u8) = .empty;
    defer sub.deinit(gpa);
    if (ts.seconds != 0) {
        try appendTag(&sub, gpa, 1, .varint);
        try appendVarint(&sub, gpa, @bitCast(ts.seconds));
    }
    if (ts.nanos != 0) {
        try appendTag(&sub, gpa, 2, .varint);
        try appendVarint(&sub, gpa, @bitCast(@as(i64, ts.nanos)));
    }
    try appendBytesField(out, gpa, number, sub.items);
}

fn encodeQuantityField(out: *std.ArrayList(u8), gpa: Allocator, number: u32, text: []const u8) Error!void {
    var sub: std.ArrayList(u8) = .empty;
    defer sub.deinit(gpa);
    if (text.len > 0) {
        try appendBytesField(&sub, gpa, 1, text);
    }
    try appendBytesField(out, gpa, number, sub.items);
}

/// Encodes a JSON object into `message` Protobuf bytes (without type meta).
pub fn encodeJson(message: *const Message, gpa: Allocator, value: std.json.Value) Error![]u8 {
    const obj = switch (value) {
        .object => |o| o,
        else => return error.InvalidJsonField,
    };
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try encodeJsonObject(message, &out, gpa, obj, 0);
    return out.toOwnedSlice(gpa);
}

fn encodeJsonObject(
    message: *const Message,
    out: *std.ArrayList(u8),
    gpa: Allocator,
    obj: std.json.ObjectMap,
    depth: usize,
) Error!void {
    if (depth >= max_recursion_depth) return error.RecursionLimitExceeded;
    for (message.fields) |*field| {
        if (field.embedded) {
            var sub: std.ArrayList(u8) = .empty;
            defer sub.deinit(gpa);
            try encodeJsonObject(field.message orelse return error.InvalidJsonField, &sub, gpa, obj, depth + 1);
            if (sub.items.len > 0) {
                try appendBytesField(out, gpa, field.number, sub.items);
            }
        } else {
            const val = obj.get(field.json) orelse continue;
            if (val == .null) continue;
            try encodeJsonField(out, gpa, field, val, depth);
        }
    }
}

fn encodeJsonField(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    field: *const MessageField,
    val: std.json.Value,
    depth: usize,
) Error!void {
    if (depth >= max_recursion_depth) return error.RecursionLimitExceeded;
    if (val == .null) return;

    if (field.map) {
        const map_obj = switch (val) {
            .object => |o| o,
            else => return error.InvalidJsonField,
        };
        const keys = map_obj.keys();
        const indices = try gpa.alloc(usize, keys.len);
        defer gpa.free(indices);
        for (indices, 0..) |*slot, idx| slot.* = idx;
        const SortCtx = struct {
            keys: []const []const u8,
            pub fn lessThan(ctx: @This(), a: usize, b: usize) bool {
                return std.mem.order(u8, ctx.keys[a], ctx.keys[b]) == .lt;
            }
        };
        std.mem.sort(usize, indices, SortCtx{ .keys = keys }, SortCtx.lessThan);
        const vals = map_obj.values();
        for (indices) |idx| {
            const k = keys[idx];
            const v = vals[idx];
            if (v == .null) continue;
            var entry: std.ArrayList(u8) = .empty;
            defer entry.deinit(gpa);
            try appendBytesField(&entry, gpa, 1, k);
            try encodeJsonScalar(&entry, gpa, field, 2, false, v, depth + 1);
            try appendBytesField(out, gpa, field.number, entry.items);
        }
        return;
    }

    if (field.repeated) {
        const arr = switch (val) {
            .array => |a| a,
            else => return error.InvalidJsonField,
        };
        for (arr.items) |elem| {
            if (elem == .null) {
                if (field.type == .time or field.type == .micro_time or field.type == .raw_json) {
                    try appendBytesField(out, gpa, field.number, &.{});
                }
                continue;
            }
            try encodeJsonScalar(out, gpa, field, field.number, false, elem, depth);
        }
        return;
    }

    try encodeJsonScalar(out, gpa, field, field.number, field.omit_zero, val, depth);
}

fn encodeJsonScalar(
    out: *std.ArrayList(u8),
    gpa: Allocator,
    field: *const MessageField,
    number: u32,
    omit_zero: bool,
    val: std.json.Value,
    depth: usize,
) Error!void {
    if (depth >= max_recursion_depth) return error.RecursionLimitExceeded;
    switch (field.type) {
        .string => {
            const s = switch (val) {
                .string => |str| str,
                else => return error.InvalidJsonField,
            };
            if (omit_zero and s.len == 0) return;
            try appendBytesField(out, gpa, number, s);
        },
        .bytes => {
            const s = switch (val) {
                .string => |str| str,
                else => return error.InvalidJsonField,
            };
            const raw = try decodeBase64(gpa, s);
            defer gpa.free(raw);
            if (omit_zero and raw.len == 0) return;
            try appendBytesField(out, gpa, number, raw);
        },
        .bool => {
            const b = switch (val) {
                .bool => |bv| bv,
                else => return error.InvalidJsonField,
            };
            if (omit_zero and !b) return;
            try appendTag(out, gpa, number, .varint);
            try appendVarint(out, gpa, @intFromBool(b));
        },
        .int32 => {
            const iv: i32 = switch (val) {
                .integer => |i| std.math.cast(i32, i) orelse return error.InvalidJsonField,
                .number_string => |s| std.fmt.parseInt(i32, s, 10) catch return error.InvalidJsonField,
                else => return error.InvalidJsonField,
            };
            if (omit_zero and iv == 0) return;
            try appendTag(out, gpa, number, .varint);
            try appendVarint(out, gpa, @bitCast(@as(i64, iv)));
        },
        .int64 => {
            const iv: i64 = switch (val) {
                .integer => |i| i,
                .number_string => |s| std.fmt.parseInt(i64, s, 10) catch return error.InvalidJsonField,
                else => return error.InvalidJsonField,
            };
            if (omit_zero and iv == 0) return;
            try appendTag(out, gpa, number, .varint);
            try appendVarint(out, gpa, @bitCast(iv));
        },
        .double => {
            const fv: f64 = switch (val) {
                .float => |f| f,
                .integer => |i| @floatFromInt(i),
                .number_string => |s| std.fmt.parseFloat(f64, s) catch return error.InvalidJsonField,
                else => return error.InvalidJsonField,
            };
            if (omit_zero and fv == 0) return;
            try appendFixed64Field(out, gpa, number, @bitCast(fv));
        },
        .message => {
            const child_obj = switch (val) {
                .object => |o| o,
                else => return error.InvalidJsonField,
            };
            const child_msg = field.message orelse return error.InvalidJsonField;
            var sub: std.ArrayList(u8) = .empty;
            defer sub.deinit(gpa);
            try encodeJsonObject(child_msg, &sub, gpa, child_obj, depth + 1);
            if (omit_zero and sub.items.len == 0) return;
            try appendBytesField(out, gpa, number, sub.items);
        },
        .time, .micro_time => {
            const s = switch (val) {
                .string => |str| str,
                else => return error.InvalidJsonField,
            };
            try encodeTimeField(out, gpa, number, s);
        },
        .quantity => {
            const s = switch (val) {
                .string => |str| str,
                else => return error.InvalidJsonField,
            };
            try encodeQuantityField(out, gpa, number, s);
        },
        .int_or_string => {
            var sub: std.ArrayList(u8) = .empty;
            defer sub.deinit(gpa);
            switch (val) {
                .integer => |i| {
                    const iv = std.math.cast(i32, i) orelse return error.InvalidJsonField;
                    try appendTag(&sub, gpa, 1, .varint);
                    try appendVarint(&sub, gpa, 0);
                    try appendTag(&sub, gpa, 2, .varint);
                    try appendVarint(&sub, gpa, @bitCast(@as(i64, iv)));
                },
                .string => |s| {
                    try appendTag(&sub, gpa, 1, .varint);
                    try appendVarint(&sub, gpa, 1);
                    try appendBytesField(&sub, gpa, 3, s);
                },
                else => return error.InvalidJsonField,
            }
            try appendBytesField(out, gpa, number, sub.items);
        },
        .raw_json => {
            const raw = try std.json.Stringify.valueAlloc(gpa, val, .{});
            defer gpa.free(raw);
            var sub: std.ArrayList(u8) = .empty;
            defer sub.deinit(gpa);
            try appendBytesField(&sub, gpa, 1, raw);
            try appendBytesField(out, gpa, number, sub.items);
        },
        .string_list => {
            const arr = switch (val) {
                .array => |a| a,
                else => return error.InvalidJsonField,
            };
            var sub: std.ArrayList(u8) = .empty;
            defer sub.deinit(gpa);
            for (arr.items) |elem| {
                const s = switch (elem) {
                    .string => |str| str,
                    else => return error.InvalidJsonField,
                };
                try appendBytesField(&sub, gpa, 1, s);
            }
            try appendBytesField(out, gpa, number, sub.items);
        },
    }
}

// ---------------------------------------------------------------------------
// runtime.Unknown envelope encoding & decoding

fn nonEmptyOrNull(s: ?[]const u8) ?[]const u8 {
    const v = s orelse return null;
    return if (v.len > 0) v else null;
}

fn readMetaField(value: anytype, comptime field_name: []const u8) ?[]const u8 {
    const T = @TypeOf(value);
    if (comptime !@hasField(T, field_name)) return null;
    const F = @FieldType(T, field_name);
    if (comptime F == []const u8) return nonEmptyOrNull(@field(value, field_name));
    if (comptime F == ?[]const u8) return nonEmptyOrNull(@field(value, field_name));
    return null;
}

fn setMetaField(comptime T: type, arena: Allocator, out: *T, comptime field_name: []const u8, val: []const u8) Error!void {
    if (comptime !@hasField(T, field_name)) return;
    if (val.len == 0) return;
    const F = @FieldType(T, field_name);
    if (comptime (F == ?[]const u8 or F == []const u8)) {
        @field(out.*, field_name) = try arena.dupe(u8, val);
    }
}

const DecodedTypeMeta = struct {
    api_version: []const u8 = "",
    kind: []const u8 = "",
};

fn decodeTypeMeta(bytes: []const u8) Error!DecodedTypeMeta {
    var api_version: []const u8 = "";
    var kind: []const u8 = "";
    var wire: Wire = .{ .bytes = bytes };
    while (!wire.atEnd()) {
        const t = try wire.tag();
        switch (t.number) {
            1 => {
                try expectWire(t.wire, .len);
                api_version = try wire.lenPrefixed();
            },
            2 => {
                try expectWire(t.wire, .len);
                kind = try wire.lenPrefixed();
            },
            else => try wire.skip(t.wire),
        }
    }
    return .{ .api_version = api_version, .kind = kind };
}

/// Encodes `value` inside a Kubernetes `k8s\x00` + `runtime.Unknown` envelope.
/// Caller owns the returned slice.
pub fn encodeUnknown(comptime T: type, gpa: Allocator, value: T, type_meta: TypeMeta) Error![]u8 {
    const api_version = nonEmptyOrNull(type_meta.api_version) orelse readMetaField(value, "apiVersion") orelse "";
    const kind = nonEmptyOrNull(type_meta.kind) orelse readMetaField(value, "kind") orelse (comptime schema.kindOf(T) orelse "");

    const raw = try encode(T, gpa, value);
    defer gpa.free(raw);

    var tm: std.ArrayList(u8) = .empty;
    defer tm.deinit(gpa);
    if (api_version.len > 0) try appendBytesField(&tm, gpa, 1, api_version);
    if (kind.len > 0) try appendBytesField(&tm, gpa, 2, kind);

    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    try out.appendSlice(gpa, magic);
    try appendBytesField(&out, gpa, type_meta_field, tm.items);
    try appendBytesField(&out, gpa, raw_field, raw);
    try appendBytesField(&out, gpa, content_encoding_field, "");
    try appendBytesField(&out, gpa, content_type_field, "");
    return out.toOwnedSlice(gpa);
}

/// Decodes a single Kubernetes object from a `k8s\x00` + `runtime.Unknown` body into `arena`.
pub fn decodeUnknown(comptime T: type, arena: Allocator, body: []const u8) Error!T {
    if (body.len < magic.len or !std.mem.eql(u8, body[0..magic.len], magic)) return error.BadMagic;

    var tm: DecodedTypeMeta = .{};
    var raw: ?[]const u8 = null;
    var wire: Wire = .{ .bytes = body, .pos = magic.len };
    while (!wire.atEnd()) {
        const t = try wire.tag();
        switch (t.number) {
            type_meta_field => {
                try expectWire(t.wire, .len);
                tm = try decodeTypeMeta(try wire.lenPrefixed());
            },
            raw_field => {
                try expectWire(t.wire, .len);
                raw = try wire.lenPrefixed();
            },
            content_encoding_field => {
                try expectWire(t.wire, .len);
                const enc = try wire.lenPrefixed();
                if (enc.len != 0) return error.UnsupportedContentEncoding;
            },
            content_type_field => {
                try expectWire(t.wire, .len);
                _ = try wire.lenPrefixed();
            },
            else => try wire.skip(t.wire),
        }
    }

    var value = try decode(T, arena, raw orelse "");
    try setMetaField(T, arena, &value, "apiVersion", tm.api_version);
    try setMetaField(T, arena, &value, "kind", tm.kind);
    return value;
}

/// Decodes a single Kubernetes object from a `k8s\x00` + `runtime.Unknown` body into a self-owned `Parsed(T)`.
pub fn decodeUnknownOwned(comptime T: type, gpa: Allocator, body: []const u8) Error!Parsed(T) {
    const arena = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();

    const value = try decodeUnknown(T, arena.allocator(), body);
    return .{ .arena = arena, .value = value };
}

/// Decodes a Kubernetes list from a `k8s\x00` + `runtime.Unknown` body into a self-owned `Parsed(types.List(T))`.
pub fn decodeListOwned(comptime T: type, gpa: Allocator, body: []const u8, options: ListOptions) ListError!Parsed(types.List(T)) {
    const arena = try gpa.create(std.heap.ArenaAllocator);
    errdefer gpa.destroy(arena);
    arena.* = std.heap.ArenaAllocator.init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();

    var reader: std.Io.Reader = .fixed(body);
    var decoder = try ListDecoder(T).init(gpa, &reader, options);
    defer decoder.deinit();

    var items: std.ArrayList(T) = .empty;
    while (try decoder.next(a)) |item| {
        try items.append(a, item);
    }

    const tm = decoder.typeMeta();
    const lm = decoder.listMeta();

    const list_api_version: []const u8 = if (tm.api_version) |v| try a.dupe(u8, v) else "";
    const default_list_kind: []const u8 = comptime if (schema.kindOf(T)) |k| k ++ "List" else "";
    const list_kind: []const u8 = if (tm.kind) |k| try a.dupe(u8, k) else default_list_kind;

    const default_item_kind: []const u8 = comptime (schema.kindOf(T) orelse "");
    const raw_item_kind: []const u8 = if (tm.kind) |k|
        (if (std.mem.endsWith(u8, k, "List") and k.len > "List".len) k[0 .. k.len - "List".len] else default_item_kind)
    else
        default_item_kind;
    const item_kind: []const u8 = if (raw_item_kind.len > 0) try a.dupe(u8, raw_item_kind) else "";

    for (items.items) |*item| {
        if (comptime @hasField(T, "apiVersion")) {
            if (list_api_version.len > 0) {
                const F = @FieldType(T, "apiVersion");
                if (comptime (F == ?[]const u8 or F == []const u8)) {
                    @field(item.*, "apiVersion") = list_api_version;
                }
            }
        }
        if (comptime @hasField(T, "kind")) {
            if (item_kind.len > 0) {
                const F = @FieldType(T, "kind");
                if (comptime (F == ?[]const u8 or F == []const u8)) {
                    @field(item.*, "kind") = item_kind;
                }
            }
        }
    }

    return .{
        .arena = arena,
        .value = .{
            .apiVersion = list_api_version,
            .kind = list_kind,
            .items = try items.toOwnedSlice(a),
            .metadata = .{
                .resourceVersion = if (lm.resource_version) |v| try a.dupe(u8, v) else null,
                .@"continue" = if (lm.continue_token) |v| try a.dupe(u8, v) else null,
            },
        },
    };
}

// ---------------------------------------------------------------------------
// Streaming list decoding

pub const ListMeta = struct {
    resource_version: ?[]const u8 = null,
    continue_token: ?[]const u8 = null,
    remaining_item_count: ?i64 = null,
};

pub const ListOptions = struct {
    max_object_size: usize = default_max_object_size,
};

/// Errors from `ListDecoder`: decode errors plus `error.ReadFailed` from the
/// underlying reader, which the caller can inspect for the transport cause.
pub const ListError = Error || error{ReadFailed};

const type_meta_field = 1;
const raw_field = 2;
const content_encoding_field = 3;
const content_type_field = 4;
const list_meta_field = 1;
const list_items_field = 2;
const max_envelope_field: usize = 64 << 10;

/// Reads a Protobuf list body (`k8s\x00` + `runtime.Unknown` around a
/// `<Kind>List`) and returns its items one at a time. Each item is read in
/// full before it is decoded, so at most one item (`max_object_size`) is
/// buffered; the list itself is never held in memory.
pub fn ListDecoder(comptime T: type) type {
    return struct {
        const Self = @This();

        gpa: Allocator,
        reader: *std.Io.Reader,
        options: ListOptions,
        buffer: std.ArrayList(u8) = .empty,
        raw_left: u64 = 0,
        type_meta: TypeMeta = .{},
        meta: ListMeta = .{},
        meta_arena: std.heap.ArenaAllocator,
        finished: bool = false,

        /// Reads the magic prefix and the envelope up to the start of the list.
        pub fn init(gpa: Allocator, reader: *std.Io.Reader, options: ListOptions) ListError!Self {
            var self: Self = .{
                .gpa = gpa,
                .reader = reader,
                .options = options,
                .meta_arena = .init(gpa),
            };
            errdefer self.deinit();

            var prefix: [magic.len]u8 = undefined;
            reader.readSliceAll(&prefix) catch |err| return switch (err) {
                error.EndOfStream => error.BadMagic,
                error.ReadFailed => error.ReadFailed,
            };
            if (!std.mem.eql(u8, &prefix, magic)) return error.BadMagic;

            while (true) {
                const t = (try self.envelopeTag()) orelse return error.MissingRaw;
                if (t.number == raw_field) {
                    try expectWire(t.wire, .len);
                    self.raw_left = try self.streamVarint(null);
                    return self;
                }
                try self.envelopeField(t);
            }
        }

        pub fn deinit(self: *Self) void {
            self.buffer.deinit(self.gpa);
            self.meta_arena.deinit();
            self.* = undefined;
        }

        /// The next item, decoded into `arena`, or null after the last one.
        /// List metadata is available from `listMeta` once this returns null.
        pub fn next(self: *Self, arena: Allocator) ListError!?T {
            while (self.raw_left != 0) {
                const t = try tagFromKey(try self.streamVarint(&self.raw_left));
                switch (t.number) {
                    list_items_field => {
                        try expectWire(t.wire, .len);
                        return try decode(T, arena, try self.block(&self.raw_left));
                    },
                    list_meta_field => {
                        try expectWire(t.wire, .len);
                        self.meta = try decodeListMeta(self.meta_arena.allocator(), try self.block(&self.raw_left));
                    },
                    else => try self.skipStream(t.wire, &self.raw_left),
                }
            }
            if (!self.finished) {
                while (try self.envelopeTag()) |t| {
                    if (t.number == raw_field) return error.Malformed;
                    try self.envelopeField(t);
                }
                self.finished = true;
            }
            return null;
        }

        pub fn listMeta(self: *const Self) ListMeta {
            return self.meta;
        }

        pub fn typeMeta(self: *const Self) TypeMeta {
            return self.type_meta;
        }

        /// Null at a clean end of the body (between envelope fields).
        fn envelopeTag(self: *Self) ListError!?Tag {
            _ = self.reader.peekByte() catch |err| return switch (err) {
                error.EndOfStream => null,
                error.ReadFailed => error.ReadFailed,
            };
            return try tagFromKey(try self.streamVarint(null));
        }

        fn envelopeField(self: *Self, t: Tag) ListError!void {
            if (t.number == type_meta_field) {
                try expectWire(t.wire, .len);
                const len = try self.streamVarint(null);
                if (len > max_envelope_field) return error.Malformed;
                const n: usize = @intCast(len);
                try self.buffer.resize(self.gpa, n);
                self.reader.readSliceAll(self.buffer.items) catch |err| return mapRead(err);
                const tm = try decodeTypeMeta(self.buffer.items);
                const ma = self.meta_arena.allocator();
                self.type_meta = .{
                    .api_version = if (tm.api_version.len == 0) null else try ma.dupe(u8, tm.api_version),
                    .kind = if (tm.kind.len == 0) null else try ma.dupe(u8, tm.kind),
                };
                return;
            }
            if (t.number == content_encoding_field) {
                try expectWire(t.wire, .len);
                const len = try self.streamVarint(null);
                if (len != 0) return error.UnsupportedContentEncoding;
                return;
            }
            if (t.wire == .len) {
                const len = try self.streamVarint(null);
                if (len > max_envelope_field) return error.Malformed;
                try self.discard(len);
                return;
            }
            try self.skipStream(t.wire, null);
        }

        fn block(self: *Self, budget: *u64) ListError![]const u8 {
            const len = try self.streamVarint(budget);
            if (len > budget.*) return error.Malformed;
            if (len > self.options.max_object_size) return error.ObjectTooLarge;
            const n: usize = @intCast(len);
            try self.buffer.resize(self.gpa, n);
            self.reader.readSliceAll(self.buffer.items) catch |err| return mapRead(err);
            budget.* -= len;
            return self.buffer.items;
        }

        fn skipStream(self: *Self, wire: WireType, budget: ?*u64) ListError!void {
            const n: u64 = switch (wire) {
                .varint => {
                    _ = try self.streamVarint(budget);
                    return;
                },
                .fixed64 => 8,
                .fixed32 => 4,
                .len => try self.streamVarint(budget),
                else => return error.UnsupportedWireType,
            };
            if (budget) |left| {
                if (n > left.*) return error.Malformed;
                left.* -= n;
            }
            try self.discard(n);
        }

        fn discard(self: *Self, n: u64) ListError!void {
            self.reader.discardAll64(n) catch |err| return mapRead(err);
        }

        fn streamVarint(self: *Self, budget: ?*u64) ListError!u64 {
            var result: u64 = 0;
            var shift: u7 = 0;
            while (true) {
                if (budget) |left| {
                    if (left.* == 0) return error.Malformed;
                    left.* -= 1;
                }
                const byte = self.reader.takeByte() catch |err| return mapRead(err);
                if (shift == 63 and byte > 1) return error.Malformed;
                result |= @as(u64, byte & 0x7f) << @intCast(shift);
                if (byte & 0x80 == 0) return result;
                shift += 7;
                if (shift > 63) return error.Malformed;
            }
        }
    };
}

fn mapRead(err: std.Io.Reader.Error) ListError {
    return switch (err) {
        error.EndOfStream => error.Truncated,
        error.ReadFailed => error.ReadFailed,
    };
}

fn decodeListMeta(arena: Allocator, bytes: []const u8) Error!ListMeta {
    var meta: ListMeta = .{};
    var wire: Wire = .{ .bytes = bytes };
    while (!wire.atEnd()) {
        const t = try wire.tag();
        switch (t.number) {
            2, 3 => {
                try expectWire(t.wire, .len);
                const value = try wire.lenPrefixed();
                const copy: ?[]const u8 = if (value.len == 0) null else try arena.dupe(u8, value);
                if (t.number == 2) meta.resource_version = copy else meta.continue_token = copy;
            },
            4 => {
                try expectWire(t.wire, .varint);
                meta.remaining_item_count = @bitCast(try wire.varint());
            },
            else => try wire.skip(t.wire),
        }
    }
    return meta;
}
