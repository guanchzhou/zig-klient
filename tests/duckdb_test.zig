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
    try testing.expect(cli.workspace == null);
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
        \\[ "$#" -eq 6 ] || exit 2
        \\printf 'argv=%s|%s|%s|%s|%s|%s\nsql=' "$1" "$2" "$3" "$4" "$5" "$6"
        \\cat "$6"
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

        const split_idx = std.mem.indexOf(u8, res.stdout, "\nsql=").?;
        const argv_line = res.stdout[0..split_idx];
        const sql_body = res.stdout[split_idx + "\nsql=".len ..];
        const expected_prefix = "argv=:memory:|-no-init|-no-stdin|-json|-f|";

        try testing.expect(std.mem.startsWith(u8, argv_line, expected_prefix));
        try testing.expect(std.mem.endsWith(u8, argv_line, ".sql"));
        try testing.expect(std.mem.indexOf(u8, argv_line, "SELECT 42") == null);
        try testing.expectEqualStrings("SELECT 42", sql_body);

        const sql_path = argv_line[expected_prefix.len..];
        try testing.expectError(error.FileNotFound, std.Io.Dir.cwd().access(testing.io, sql_path, .{}));
    }

    {
        var res = try cli.queryK8sListJson(
            "{\"items\":[{\"metadata\":{\"name\":\"p1\",\"namespace\":\"default\"}}]}",
            "SELECT count(*) FROM items",
            .{ .format = .csv },
        );
        defer res.deinit(a);
        try testing.expect(res.ok);

        const split_idx = std.mem.indexOf(u8, res.stdout, "\nsql=").?;
        const argv_line = res.stdout[0..split_idx];
        const sql_body = res.stdout[split_idx + "\nsql=".len ..];

        try testing.expect(std.mem.startsWith(u8, argv_line, "argv=:memory:|-no-init|-no-stdin|-csv|-f|"));
        try testing.expect(std.mem.indexOf(u8, argv_line, "SELECT") == null);
        try testing.expect(std.mem.indexOf(u8, sql_body, "CREATE TEMP VIEW items AS SELECT unnest(items") != null);
        try testing.expect(std.mem.indexOf(u8, sql_body, "SELECT count(*) FROM items") != null);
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

        const split_idx = std.mem.indexOf(u8, res.stdout, "\nsql=").?;
        const argv_line = res.stdout[0..split_idx];
        const sql_body = res.stdout[split_idx + "\nsql=".len ..];

        try testing.expect(std.mem.startsWith(u8, argv_line, "argv=:memory:|-no-init|-no-stdin|-jsonlines|-f|"));
        try testing.expect(std.mem.indexOf(u8, argv_line, "CREATE TEMP VIEW") == null);
        try testing.expect(std.mem.indexOf(u8, sql_body, "CREATE TEMP VIEW snapshot") != null);
        try testing.expect(std.mem.indexOf(u8, sql_body, "SELECT sum(replicas) FROM snapshot") != null);
    }
}

test "stub exceeding max_output_bytes returns OutputTooLarge" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;

    var cli = duckdb.DuckDbCli{
        .allocator = a,
        .io = testing.io,
        .binary = null,
    };
    defer cli.deinit();

    const dir = try cli.ensureWorkspace();
    const stub_path = try std.fmt.allocPrint(a, "{s}/duckdb-large-stub", .{dir});
    defer a.free(stub_path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = stub_path,
        .data =
        \\#!/bin/sh
        \\printf '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef'
        \\exit 0
        \\
        ,
        .flags = .{ .permissions = @fromBackingInt(@intCast(0o700)) },
    });
    cli.binary = try a.dupe(u8, stub_path);

    try testing.expectError(
        duckdb.Error.OutputTooLarge,
        cli.query("SELECT 1", .{ .max_output_bytes = 16 }),
    );
}

test "stub killed by signal frees stdout and stderr once and returns DuckDbFailed" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const a = testing.allocator;

    var cli = duckdb.DuckDbCli{
        .allocator = a,
        .io = testing.io,
        .binary = null,
    };
    defer cli.deinit();

    const dir = try cli.ensureWorkspace();
    const stub_path = try std.fmt.allocPrint(a, "{s}/duckdb-signal-stub", .{dir});
    defer a.free(stub_path);
    try std.Io.Dir.cwd().writeFile(testing.io, .{
        .sub_path = stub_path,
        .data =
        \\#!/bin/sh
        \\printf 'partial-stdout\n'
        \\printf 'partial-stderr\n' >&2
        \\kill -9 $$
        \\
        ,
        .flags = .{ .permissions = @fromBackingInt(@intCast(0o700)) },
    });
    cli.binary = try a.dupe(u8, stub_path);

    try testing.expectError(duckdb.Error.DuckDbFailed, cli.query("SELECT 1", .{}));
}

test "concurrent writeTemp and removeTemp across 4 threads has no workspace or sequence races" {
    if (builtin.single_threaded) return error.SkipZigTest;
    const a = testing.allocator;

    var cli = duckdb.DuckDbCli{
        .allocator = a,
        .io = testing.io,
        .binary = null,
    };
    defer cli.deinit();

    const thread_count = 4;
    const iters_per_thread = 16;

    const Context = struct {
        cli: *duckdb.DuckDbCli,
        start: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),
        failed: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

        fn worker(ctx: *@This(), thread_id: usize) void {
            while (!ctx.start.load(.acquire)) {
                std.Thread.yield() catch {};
            }

            var write_buf: [32]u8 = undefined;
            var read_buf: [64]u8 = undefined;
            var i: usize = 0;
            while (i < iters_per_thread) : (i += 1) {
                const payload = std.fmt.bufPrint(&write_buf, "{{\"t\":{d},\"i\":{d}}}", .{ thread_id, i }) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                const path = ctx.cli.writeTemp("concurrent", ".json", payload) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                defer ctx.cli.removeTemp(path);

                const read_back = std.Io.Dir.cwd().readFile(ctx.cli.io, path, &read_buf) catch {
                    ctx.failed.store(true, .release);
                    return;
                };
                if (!std.mem.eql(u8, payload, read_back)) {
                    ctx.failed.store(true, .release);
                    return;
                }
            }
        }
    };

    var ctx = Context{ .cli = &cli };
    var threads: [thread_count]std.Thread = undefined;
    var spawned: usize = 0;
    errdefer {
        ctx.start.store(true, .release);
        for (threads[0..spawned]) |t| t.join();
    }

    while (spawned < thread_count) : (spawned += 1) {
        threads[spawned] = try std.Thread.spawn(.{}, Context.worker, .{ &ctx, spawned });
    }
    ctx.start.store(true, .release);
    for (threads) |t| t.join();

    try testing.expect(!ctx.failed.load(.acquire));
    try testing.expect(cli.workspace != null);
    try testing.expectEqual(@as(u32, thread_count * iters_per_thread), cli.sequence);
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
