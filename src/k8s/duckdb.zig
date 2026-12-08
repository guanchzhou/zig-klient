// SPDX-License-Identifier: Apache-2.0
//
// Runs the `duckdb` CLI in-process-free as a subprocess for ad-hoc SQL analytics
// over Kubernetes resource snapshots (JSON, NDJSON, CSV, Parquet) and typed
// zig-klient slices.
//
// When to use this:
// - Aggregations, joins, and filtering across exported cluster snapshots
//   (cluster resource inventories, Gateway API / KEDA migration state,
//   cost/metrics exports, or NDJSON log dumps) without standing up a database.
//
// Why shell out instead of linking libduckdb:
// - Linking libduckdb pulls a large C++ library into every binary and slows
//   static builds. Shelling out keeps zig-klient zero-C++-dependency while
//   supporting any installed DuckDB CLI (including DuckDB 2.0+).

const std = @import("std");
const builtin = @import("builtin");

/// Upper bound on an in-memory JSON payload written to a scratch file (64 MiB).
pub const max_payload_bytes: usize = 64 * 1024 * 1024;

/// Default output cap for one `duckdb` invocation (16 MiB).
pub const default_max_output_bytes: usize = 16 * 1024 * 1024;

pub const Error = error{
    DuckDbNotFound,
    DuckDbFailed,
    PayloadTooLarge,
    OutputTooLarge,
    InvalidSql,
};

pub const OutputFormat = enum {
    table,
    json,
    csv,
    markdown,
    jsonl,

    pub fn cliFlag(self: OutputFormat) []const u8 {
        return switch (self) {
            .table => "-box",
            .json => "-json",
            .csv => "-csv",
            .markdown => "-markdown",
            .jsonl => "-jsonlines",
        };
    }

    pub fn parse(raw: []const u8) ?OutputFormat {
        if (std.mem.eql(u8, raw, "table") or std.mem.eql(u8, raw, "box")) return .table;
        if (std.mem.eql(u8, raw, "json")) return .json;
        if (std.mem.eql(u8, raw, "csv")) return .csv;
        if (std.mem.eql(u8, raw, "markdown") or std.mem.eql(u8, raw, "md")) return .markdown;
        if (std.mem.eql(u8, raw, "jsonl") or std.mem.eql(u8, raw, "jsonlines") or std.mem.eql(u8, raw, "ndjson")) return .jsonl;
        return null;
    }
};

pub const QueryOptions = struct {
    format: OutputFormat = .table,
    max_output_bytes: usize = default_max_output_bytes,
};

pub const QueryResult = struct {
    ok: bool,
    exit_code: u8,
    stdout: []u8,
    stderr: []u8,

    pub fn deinit(self: *QueryResult, allocator: std.mem.Allocator) void {
        allocator.free(self.stdout);
        allocator.free(self.stderr);
    }
};

/// Scratch files are owner-only: exported cluster snapshots may include sensitive
/// metadata or annotations, so a shared /tmp directory must not expose them.
const private_file: std.Io.Dir.Permissions = if (builtin.os.tag == .windows)
    .default_file
else
    @fromBackingInt(@intCast(0o600));

const private_dir: std.Io.Dir.Permissions = if (builtin.os.tag == .windows)
    .default_dir
else
    @fromBackingInt(@intCast(0o700));

pub const DuckDbCli = struct {
    allocator: std.mem.Allocator,
    io: std.Io,
    /// Absolute path to the `duckdb` binary, or null when it is not installed.
    binary: ?[]u8,
    /// Synchronizes lazy `workspace` creation and `sequence` allocation.
    mutex: std.Io.Mutex = .init,
    /// Private scratch directory created on first temp write and removed on deinit.
    workspace: ?[]u8 = null,
    /// Monotonic counter for temp filenames inside `workspace`.
    sequence: u32 = 0,

    pub const missing_hint =
        "duckdb not found on PATH. Install it with `brew install duckdb` " ++
        "or from https://duckdb.org/install/, then retry.";

    pub fn init(allocator: std.mem.Allocator, io: std.Io) DuckDbCli {
        return .{
            .allocator = allocator,
            .io = io,
            .binary = locate(allocator, io),
        };
    }

    pub fn deinit(self: *DuckDbCli) void {
        if (self.binary) |path| self.allocator.free(path);
        if (self.workspace) |path| {
            std.Io.Dir.cwd().deleteTree(self.io, path) catch {};
            self.allocator.free(path);
        }
    }

    pub fn available(self: *const DuckDbCli) bool {
        return self.binary != null;
    }

    /// Run a standalone SQL query against an in-memory DuckDB instance.
    /// Useful when the query itself calls `read_json_auto(...)`, `read_parquet(...)`,
    /// or `read_csv_auto(...)` on local snapshot files.
    pub fn query(self: *DuckDbCli, sql: []const u8, opts: QueryOptions) !QueryResult {
        const trimmed = std.mem.trim(u8, sql, " \t\r\n");
        if (trimmed.len == 0) return Error.InvalidSql;
        return self.runSql(trimmed, opts);
    }

    /// Run SQL against a local snapshot file (JSON, NDJSON/JSONL, CSV, or Parquet),
    /// exposing it as a temporary view named `snapshot`.
    pub fn queryFile(
        self: *DuckDbCli,
        file_path: []const u8,
        sql: []const u8,
        opts: QueryOptions,
    ) !QueryResult {
        const trimmed = std.mem.trim(u8, sql, " \t\r\n");
        if (trimmed.len == 0) return Error.InvalidSql;

        const escaped = try escapeSqlLiteral(self.allocator, file_path);
        defer self.allocator.free(escaped);

        const reader_fn = readerForPath(file_path);
        const script = try std.fmt.allocPrint(
            self.allocator,
            "CREATE TEMP VIEW snapshot AS SELECT * FROM {s}('{s}');\n{s}",
            .{ reader_fn, escaped, trimmed },
        );
        defer self.allocator.free(script);

        return self.runSql(script, opts);
    }

    /// Write a JSON payload to a private scratch file, expose it as `TEMP VIEW snapshot`,
    /// and execute `sql`.
    pub fn queryJson(
        self: *DuckDbCli,
        json_payload: []const u8,
        sql: []const u8,
        opts: QueryOptions,
    ) !QueryResult {
        const trimmed = std.mem.trim(u8, sql, " \t\r\n");
        if (trimmed.len == 0) return Error.InvalidSql;

        const temp_path = try self.writeTemp("snapshot", ".json", json_payload);
        defer self.removeTemp(temp_path);

        return self.queryFile(temp_path, trimmed, opts);
    }

    /// Write a Kubernetes List JSON payload (`{"items": [...]}`) to a private scratch
    /// file, expose both `snapshot` (raw document) and `items` (one row per K8s object
    /// in column `item`), and execute `sql`.
    ///
    /// Example SQL:
    /// `SELECT item.metadata.namespace, count(*) AS pods FROM items GROUP BY 1 ORDER BY 2 DESC`
    pub fn queryK8sListJson(
        self: *DuckDbCli,
        list_json: []const u8,
        sql: []const u8,
        opts: QueryOptions,
    ) !QueryResult {
        const trimmed = std.mem.trim(u8, sql, " \t\r\n");
        if (trimmed.len == 0) return Error.InvalidSql;

        const temp_path = try self.writeTemp("k8s-list", ".json", list_json);
        defer self.removeTemp(temp_path);

        const escaped = try escapeSqlLiteral(self.allocator, temp_path);
        defer self.allocator.free(escaped);

        const script = try std.fmt.allocPrint(
            self.allocator,
            "CREATE TEMP VIEW snapshot AS SELECT * FROM read_json_auto('{s}');\n" ++
                "CREATE TEMP VIEW items AS SELECT unnest(items, recursive := false) AS item FROM snapshot;\n" ++
                "{s}",
            .{ escaped, trimmed },
        );
        defer self.allocator.free(script);

        return self.runSql(script, opts);
    }

    /// Serialize a slice of typed Kubernetes resources (e.g. `[]const klient.Pod`) to
    /// JSON in a private scratch file, expose it as `TEMP VIEW snapshot`, and run `sql`.
    pub fn queryResources(
        self: *DuckDbCli,
        comptime T: type,
        items: []const T,
        sql: []const u8,
        opts: QueryOptions,
    ) !QueryResult {
        const json_payload = try std.json.Stringify.valueAlloc(self.allocator, items, .{
            .emit_null_optional_fields = false,
        });
        defer self.allocator.free(json_payload);

        return self.queryJson(json_payload, sql, opts);
    }

    /// Convert a JSON snapshot payload to a Parquet file on disk using DuckDB.
    pub fn exportJsonToParquet(
        self: *DuckDbCli,
        json_payload: []const u8,
        parquet_path: []const u8,
    ) !QueryResult {
        const temp_path = try self.writeTemp("export", ".json", json_payload);
        defer self.removeTemp(temp_path);

        const escaped_in = try escapeSqlLiteral(self.allocator, temp_path);
        defer self.allocator.free(escaped_in);
        const escaped_out = try escapeSqlLiteral(self.allocator, parquet_path);
        defer self.allocator.free(escaped_out);

        const script = try std.fmt.allocPrint(
            self.allocator,
            "COPY (SELECT * FROM read_json_auto('{s}')) TO '{s}' (FORMAT PARQUET);",
            .{ escaped_in, escaped_out },
        );
        defer self.allocator.free(script);

        return self.runSql(script, .{ .format = .csv });
    }

    // --- process plumbing ---

    fn runSql(self: *DuckDbCli, sql: []const u8, opts: QueryOptions) !QueryResult {
        const binary = self.binary orelse return Error.DuckDbNotFound;

        const sql_path = try self.writeTemp("query", ".sql", sql);
        defer self.removeTemp(sql_path);

        const argv = [_][]const u8{
            binary,
            ":memory:",
            "-no-init",
            "-no-stdin",
            opts.format.cliFlag(),
            "-f",
            sql_path,
        };

        const result = std.process.run(self.allocator, self.io, .{
            .argv = &argv,
            .stdout_limit = .limited(opts.max_output_bytes),
            .stderr_limit = .limited(opts.max_output_bytes),
        }) catch |err| return switch (err) {
            error.OutOfMemory => error.OutOfMemory,
            error.StreamTooLong => Error.OutputTooLarge,
            else => Error.DuckDbFailed,
        };
        errdefer self.allocator.free(result.stdout);
        errdefer self.allocator.free(result.stderr);

        const exit_code: u8 = switch (result.term) {
            .exited => |code| code,
            else => return Error.DuckDbFailed,
        };

        return .{
            .ok = exit_code == 0,
            .exit_code = exit_code,
            .stdout = result.stdout,
            .stderr = result.stderr,
        };
    }

    // --- workspace ---

    pub fn writeTemp(self: *DuckDbCli, prefix: []const u8, suffix: []const u8, content: []const u8) ![]u8 {
        if (content.len > max_payload_bytes) return Error.PayloadTooLarge;
        const name = blk: {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);

            const dir = try self.ensureWorkspaceLocked();
            self.sequence += 1;
            break :blk try std.fmt.allocPrint(
                self.allocator,
                "{s}/{s}-{d}{s}",
                .{ dir, prefix, self.sequence, suffix },
            );
        };
        errdefer self.allocator.free(name);

        try std.Io.Dir.cwd().writeFile(self.io, .{
            .sub_path = name,
            .data = content,
            .flags = .{ .permissions = private_file, .exclusive = true },
        });
        return name;
    }

    pub fn removeTemp(self: *DuckDbCli, path: []u8) void {
        std.Io.Dir.cwd().deleteFile(self.io, path) catch {};
        self.allocator.free(path);
    }

    pub fn ensureWorkspace(self: *DuckDbCli) ![]const u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.ensureWorkspaceLocked();
    }

    fn ensureWorkspaceLocked(self: *DuckDbCli) ![]const u8 {
        if (self.workspace) |dir| return dir;

        const base = getenv("TMPDIR") orelse "/tmp";

        var attempt: u8 = 0;
        while (attempt < 8) : (attempt += 1) {
            var seed: [8]u8 = undefined;
            self.io.randomSecure(&seed) catch return Error.DuckDbFailed;
            const candidate = try std.fmt.allocPrint(
                self.allocator,
                "{s}{s}klient-duckdb-{s}",
                .{
                    base,
                    if (std.mem.endsWith(u8, base, "/")) "" else "/",
                    std.fmt.bytesToHex(seed, .lower),
                },
            );
            errdefer self.allocator.free(candidate);

            std.Io.Dir.cwd().createDir(self.io, candidate, private_dir) catch |err| switch (err) {
                error.PathAlreadyExists => {
                    self.allocator.free(candidate);
                    continue;
                },
                else => return err,
            };
            self.workspace = candidate;
            return candidate;
        }
        return Error.DuckDbFailed;
    }
};

/// Escape single quotes for a DuckDB SQL string literal (`'` -> `''`).
pub fn escapeSqlLiteral(allocator: std.mem.Allocator, value: []const u8) ![]u8 {
    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);
    for (value) |ch| {
        if (ch == '\'') {
            try out.appendSlice(allocator, "''");
        } else {
            try out.append(allocator, ch);
        }
    }
    return out.toOwnedSlice(allocator);
}

/// Select the DuckDB table reader function matching a snapshot file extension.
pub fn readerForPath(path: []const u8) []const u8 {
    if (endsWithIgnoreCase(path, ".parquet")) return "read_parquet";
    if (endsWithIgnoreCase(path, ".csv") or endsWithIgnoreCase(path, ".tsv")) return "read_csv_auto";
    return "read_json_auto";
}

fn endsWithIgnoreCase(haystack: []const u8, suffix: []const u8) bool {
    if (haystack.len < suffix.len) return false;
    return std.ascii.eqlIgnoreCase(haystack[haystack.len - suffix.len ..], suffix);
}

fn getenv(name: [*:0]const u8) ?[]const u8 {
    return if (std.c.getenv(name)) |p| std.mem.span(p) else null;
}

/// Locate the `duckdb` binary on PATH, then in common macOS/Linux install locations.
fn locate(allocator: std.mem.Allocator, io: std.Io) ?[]u8 {
    if (builtin.os.tag == .windows) return null;

    if (getenv("PATH")) |path_env| {
        var entries = std.mem.splitScalar(u8, path_env, ':');
        while (entries.next()) |entry| {
            if (entry.len == 0) continue;
            if (executableAt(allocator, io, entry, "duckdb")) |found| return found;
        }
    }

    const static_fallbacks = [_][]const u8{ "/opt/homebrew/bin", "/usr/local/bin" };
    for (static_fallbacks) |dir| {
        if (executableAt(allocator, io, dir, "duckdb")) |found| return found;
    }

    if (getenv("HOME")) |home| {
        const home_fallbacks = [_][]const u8{ ".duckdb/cli/latest", ".local/bin" };
        for (home_fallbacks) |suffix| {
            const dir = std.fmt.allocPrint(allocator, "{s}/{s}", .{ home, suffix }) catch return null;
            defer allocator.free(dir);
            if (executableAt(allocator, io, dir, "duckdb")) |found| return found;
        }
    }

    return null;
}

fn executableAt(allocator: std.mem.Allocator, io: std.Io, dir: []const u8, name: []const u8) ?[]u8 {
    const path = std.fmt.allocPrint(allocator, "{s}/{s}", .{ dir, name }) catch return null;
    errdefer allocator.free(path);
    std.Io.Dir.cwd().access(io, path, .{ .execute = true }) catch {
        allocator.free(path);
        return null;
    };
    return path;
}
