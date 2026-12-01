const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const klient = @import("klient");
const duckdb = klient.duckdb;

test "escapeSqlLiteral doubles single quotes" {
    const a = testing.allocator;
    const escaped = try duckdb.escapeSqlLiteral(a, "/tmp/it's/a'b.json");
    defer a.free(escaped);
    try testing.expectEqualStrings("/tmp/it''s/a''b.json", escaped);
}

test "readerForPath selects reader by file extension" {
    try testing.expectEqualStrings("read_parquet", duckdb.readerForPath("/tmp/metrics.parquet"));
    try testing.expectEqualStrings("read_parquet", duckdb.readerForPath("/tmp/METRICS.PARQUET"));
    try testing.expectEqualStrings("read_csv_auto", duckdb.readerForPath("/tmp/inventory.csv"));
    try testing.expectEqualStrings("read_csv_auto", duckdb.readerForPath("/tmp/inventory.tsv"));
    try testing.expectEqualStrings("read_json_auto", duckdb.readerForPath("/tmp/pods.json"));
    try testing.expectEqualStrings("read_json_auto", duckdb.readerForPath("/tmp/logs.ndjson"));
}

test "OutputFormat parses aliases and maps to DuckDB CLI flags" {
    try testing.expectEqual(duckdb.OutputFormat.table, duckdb.OutputFormat.parse("table").?);
    try testing.expectEqual(duckdb.OutputFormat.table, duckdb.OutputFormat.parse("box").?);
    try testing.expectEqual(duckdb.OutputFormat.json, duckdb.OutputFormat.parse("json").?);
    try testing.expectEqual(duckdb.OutputFormat.csv, duckdb.OutputFormat.parse("csv").?);
    try testing.expectEqual(duckdb.OutputFormat.markdown, duckdb.OutputFormat.parse("md").?);
    try testing.expectEqual(duckdb.OutputFormat.jsonl, duckdb.OutputFormat.parse("ndjson").?);
    try testing.expect(duckdb.OutputFormat.parse("xml") == null);

    try testing.expectEqualStrings("-box", duckdb.OutputFormat.table.cliFlag());
    try testing.expectEqualStrings("-json", duckdb.OutputFormat.json.cliFlag());
    try testing.expectEqualStrings("-csv", duckdb.OutputFormat.csv.cliFlag());
    try testing.expectEqualStrings("-markdown", duckdb.OutputFormat.markdown.cliFlag());
    try testing.expectEqualStrings("-jsonlines", duckdb.OutputFormat.jsonl.cliFlag());
}

test "missing binary reports DuckDbNotFound and rejects empty SQL" {
    const a = testing.allocator;
    var cli = duckdb.DuckDbCli{
        .allocator = a,
        .io = testing.io,
        .binary = null,
    };
    defer cli.deinit();

    try testing.expect(!cli.available());
    try testing.expectError(duckdb.Error.InvalidSql, cli.query("   \n\t ", .{}));
    try testing.expectError(duckdb.Error.DuckDbNotFound, cli.query("SELECT 1", .{}));
}

test "workspace is private (0700) and scratch files are owner-only (0600)" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;

    var cli = duckdb.DuckDbCli{
        .allocator = a,
        .io = testing.io,
        .binary = null,
    };
    defer cli.deinit();

    const path = try cli.writeTemp("snapshot", ".json", "{\"items\":[]}");
    defer cli.removeTemp(path);

    try testing.expectEqual(@as(u32, 0o600), try fileMode(testing.io, path));
    try testing.expectEqual(@as(u32, 0o700), try dirMode(testing.io, cli.workspace.?));
}

test "stub binary verifies argv assembly, JSON snapshot view, and exit status" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;

    var cli = duckdb.DuckDbCli{
        .allocator = a,
        .io = testing.io,
        .binary = null,
    };
    defer cli.deinit();

    const dir = try cli.ensureWorkspace();
    const stub_path = try std.fmt.allocPrint(a, "{s}/duckdb-stub", .{dir});
    defer a.free(stub_path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = stub_path,
        .data =
        \\#!/bin/sh
        \\printf 'argv=%s|%s|%s|%s|%s\n' "$1" "$2" "$3" "$4" "$5"
        \\exit 0
        \\
        ,
        .flags = .{ .permissions = @fromBackingInt(@intCast(0o700)) },
    });
    cli.binary = try a.dupe(u8, stub_path);

    {
        var res = try cli.query("SELECT 42", .{ .format = .json });
        defer res.deinit(a);
        try testing.expect(res.ok);
        try testing.expectEqual(@as(u8, 0), res.exit_code);
        try testing.expectEqualStrings("argv=:memory:|-no-stdin|-json|-c|SELECT 42\n", res.stdout);
    }

    {
        var res = try cli.queryK8sListJson(
            "{\"items\":[{\"metadata\":{\"name\":\"p1\",\"namespace\":\"default\"}}]}",
            "SELECT count(*) FROM items",
            .{ .format = .csv },
        );
        defer res.deinit(a);
        try testing.expect(res.ok);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "CREATE TEMP VIEW items AS SELECT unnest(items") != null);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "SELECT count(*) FROM items") != null);
    }

    {
        const Sample = struct { name: []const u8, replicas: u32 };
        const items = [_]Sample{
            .{ .name = "api", .replicas = 3 },
            .{ .name = "worker", .replicas = 2 },
        };
        var res = try cli.queryResources(Sample, &items, "SELECT sum(replicas) FROM snapshot", .{ .format = .jsonl });
        defer res.deinit(a);
        try testing.expect(res.ok);
        try testing.expect(std.mem.indexOf(u8, res.stdout, "|-jsonlines|-c|CREATE TEMP VIEW snapshot") != null);
    }
}

test "real duckdb binary executes SQL over K8s list JSON when installed" {
    const a = testing.allocator;
    var cli = duckdb.DuckDbCli.init(a, testing.io);
    defer cli.deinit();
    if (!cli.available()) return error.SkipZigTest;

    const list_json =
        \\{"items":[
        \\  {"metadata":{"name":"a","namespace":"prod"}},
        \\  {"metadata":{"name":"b","namespace":"prod"}},
        \\  {"metadata":{"name":"c","namespace":"dev"}}
        \\]}
    ;
    var res = try cli.queryK8sListJson(
        list_json,
        "SELECT item.metadata.namespace AS ns, count(*) AS cnt FROM items GROUP BY 1 ORDER BY 2 DESC",
        .{ .format = .csv },
    );
    defer res.deinit(a);
    try testing.expect(res.ok);
    try testing.expect(std.mem.indexOf(u8, res.stdout, "prod,2") != null);
    try testing.expect(std.mem.indexOf(u8, res.stdout, "dev,1") != null);
}

fn fileMode(io: std.Io, path: []const u8) !u32 {
    var file = try std.Io.Dir.cwd().openFile(io, path, .{});
    defer file.close(io);
    const stat = try file.stat(io);
    return @as(u32, @backingInt(stat.permissions)) & 0o777;
}

fn dirMode(io: std.Io, path: []const u8) !u32 {
    var dir = try std.Io.Dir.cwd().openDir(io, path, .{});
    defer dir.close(io);
    const stat = try dir.stat(io);
    return @as(u32, @backingInt(stat.permissions)) & 0o777;
}
