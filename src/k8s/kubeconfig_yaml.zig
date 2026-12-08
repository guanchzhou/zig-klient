const std = @import("std");
const yaml = @import("yaml");

/// Portable getenv wrapper (std.posix.getenv removed in 0.16)
fn getenv(name: [*:0]const u8) ?[]const u8 {
    return if (std.c.getenv(name)) |p| std.mem.span(p) else null;
}

/// Cluster configuration from kubeconfig
pub const Cluster = struct {
    name: []const u8,
    server: []const u8,
    certificate_authority: ?[]const u8 = null,
    certificate_authority_data: ?[]const u8 = null,
    insecure_skip_tls_verify: ?bool = null,
};

/// Context configuration from kubeconfig
pub const Context = struct {
    name: []const u8,
    cluster: []const u8,
    user: []const u8,
    namespace: ?[]const u8 = null,
};

/// Environment variable entry inside a kubeconfig `exec` block.
pub const ExecEnvVar = struct {
    name: []const u8,
    value: []const u8,
};

/// Exec credential-plugin configuration attached to a user.
pub const ExecConfig = struct {
    command: ?[]const u8 = null,
    args: ?[][]const u8 = null,
    api_version: ?[]const u8 = null,
    env: ?[]const ExecEnvVar = null,
    interactive_mode: ?[]const u8 = null,
    provide_cluster_info: ?bool = null,
};

pub const User = struct {
    name: []const u8,
    token: ?[]const u8 = null,
    token_file: ?[]const u8 = null,
    client_certificate: ?[]const u8 = null,
    client_certificate_data: ?[]const u8 = null,
    client_key: ?[]const u8 = null,
    client_key_data: ?[]const u8 = null,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    exec: ?ExecConfig = null,
};

// --- YAML wire types --------------------------------------------------------
// These mirror the kubeconfig file layout exactly (`clusters[].cluster.server`),
// which is NOT the flat shape the public structs above expose. Decoding into
// these and then projecting keeps the public API unchanged.
//
// Unknown keys are IGNORED on purpose: real kubeconfigs carry plenty we do not
// model (apiVersion, kind, preferences, extensions, proxy-url, tls-server-name,
// impersonate...). This library rejects unknown fields by default, so without
// this every real config would fail to parse.
const decode_options = yaml.ParseOptions{ .ignore_unknown_fields = true };

const WireClusterBody = struct {
    server: []const u8,
    certificate_authority: ?[]const u8 = null,
    certificate_authority_data: ?[]const u8 = null,
    insecure_skip_tls_verify: ?bool = null,

    pub const yaml_rename = .{
        .certificate_authority = "certificate-authority",
        .certificate_authority_data = "certificate-authority-data",
        .insecure_skip_tls_verify = "insecure-skip-tls-verify",
    };
};

const WireExec = struct {
    command: ?[]const u8 = null,
    args: ?[][]const u8 = null,
    api_version: ?[]const u8 = null,
    env: ?[]const ExecEnvVar = null,
    interactive_mode: ?[]const u8 = null,
    provide_cluster_info: ?bool = null,

    // Exec keys are camelCase here while sibling kubeconfig keys are kebab-case.
    pub const yaml_rename = .{
        .api_version = "apiVersion",
        .interactive_mode = "interactiveMode",
        .provide_cluster_info = "provideClusterInfo",
    };
};

const WireUserBody = struct {
    token: ?[]const u8 = null,
    token_file: ?[]const u8 = null,
    client_certificate: ?[]const u8 = null,
    client_certificate_data: ?[]const u8 = null,
    client_key: ?[]const u8 = null,
    client_key_data: ?[]const u8 = null,
    username: ?[]const u8 = null,
    password: ?[]const u8 = null,
    exec: ?WireExec = null,

    pub const yaml_rename = .{
        .token_file = "tokenFile",
        .client_certificate = "client-certificate",
        .client_certificate_data = "client-certificate-data",
        .client_key = "client-key",
        .client_key_data = "client-key-data",
    };
};

const WireContextBody = struct {
    cluster: []const u8,
    user: []const u8,
    namespace: ?[]const u8 = null,
};

const WireRoot = struct {
    current_context: ?[]const u8 = null,
    clusters: []const struct { name: []const u8, cluster: WireClusterBody } = &.{},
    contexts: []const struct { name: []const u8, context: WireContextBody } = &.{},
    users: []const struct { name: []const u8, user: WireUserBody = .{} } = &.{},

    pub const yaml_rename = .{ .current_context = "current-context" };
};

/// Parsed kubeconfig structure.
///
/// Every string and slice reachable from here is owned by `arena`; `deinit`
/// frees the whole graph in one shot. The arena is heap-allocated so that
/// returning a Kubeconfig by value never moves it.
pub const Kubeconfig = struct {
    current_context: []const u8,
    clusters: []Cluster,
    contexts: []Context,
    users: []User,
    arena: *std.heap.ArenaAllocator,

    /// `allocator` is accepted for API compatibility and intentionally unused:
    /// the arena already knows the allocator it was created from, so passing a
    /// mismatched one cannot corrupt the free.
    pub fn deinit(self: *Kubeconfig, allocator: std.mem.Allocator) void {
        _ = allocator;
        const arena = self.arena;
        const child = arena.child_allocator;
        arena.deinit();
        child.destroy(arena);
    }

    pub fn getCurrentContext(self: *const Kubeconfig) ?Context {
        return self.getContextByName(self.current_context);
    }

    pub fn getContextByName(self: *const Kubeconfig, name: []const u8) ?Context {
        for (self.contexts) |context| {
            if (std.mem.eql(u8, context.name, name)) return context;
        }
        return null;
    }

    pub fn getClusterByName(self: *const Kubeconfig, name: []const u8) ?Cluster {
        for (self.clusters) |cluster| {
            if (std.mem.eql(u8, cluster.name, name)) return cluster;
        }
        return null;
    }

    pub fn getUserByName(self: *const Kubeconfig, name: []const u8) ?User {
        for (self.users) |user| {
            if (std.mem.eql(u8, user.name, name)) return user;
        }
        return null;
    }
};

/// Kubeconfig parser that reads directly from ~/.kube/config YAML file
pub const KubeconfigParser = struct {
    allocator: std.mem.Allocator,
    io: std.Io,

    pub fn init(allocator: std.mem.Allocator, io: std.Io) KubeconfigParser {
        return .{ .allocator = allocator, .io = io };
    }

    /// Load kubeconfig from KUBECONFIG env var or default location (~/.kube/config)
    pub fn load(self: *KubeconfigParser) !Kubeconfig {
        // Respect KUBECONFIG environment variable (used by kubectl, kubectx, kubeswitch, etc.)
        if (getenv("KUBECONFIG")) |kc| {
            if (kc.len > 0) {
                const list_sep: u8 = if (@import("builtin").os.tag == .windows) ';' else ':';
                var segments = std.ArrayList([]const u8).empty;
                defer segments.deinit(self.allocator);

                var it = std.mem.splitScalar(u8, kc, list_sep);
                while (it.next()) |seg| {
                    if (seg.len > 0) {
                        try segments.append(self.allocator, seg);
                    }
                }

                if (segments.items.len > 0) {
                    return self.loadFromPaths(segments.items);
                }
            }
        }

        const home = getenv("HOME") orelse return error.HomeNotFound;
        const config_path = try std.fmt.allocPrint(self.allocator, "{s}/.kube/config", .{home});
        defer self.allocator.free(config_path);

        return self.loadFromPath(config_path);
    }

    pub const max_file_bytes: usize = 10 * 1024 * 1024;

    /// Load kubeconfig from specific path
    pub fn loadFromPath(self: *KubeconfigParser, path: []const u8) !Kubeconfig {
        return self.loadFromPathLimited(path, max_file_bytes);
    }

    /// Load kubeconfig from `path`, rejecting files larger than `max_bytes`.
    pub fn loadFromPathLimited(self: *KubeconfigParser, path: []const u8, max_bytes: usize) !Kubeconfig {
        const file = try std.Io.Dir.cwd().openFile(self.io, path, .{});
        defer file.close(self.io);

        var buf: [4096]u8 = undefined;
        var reader = file.reader(self.io, &buf);
        if (reader.getSize()) |size| {
            if (size > max_bytes) return error.FileTooBig;
        } else |_| {}
        const content = reader.interface.allocRemaining(self.allocator, .limited(max_bytes)) catch |err| switch (err) {
            error.StreamTooLong => return error.FileTooBig,
            else => |e| return e,
        };
        defer self.allocator.free(content);

        return self.parseYaml(content);
    }

    /// Load and merge multiple kubeconfig files with `kubectl` / `client-go`
    /// first-seen precedence. Empty path entries are skipped; missing files in
    /// a multi-file list are ignored as long as at least one file loads.
    pub fn loadFromPaths(self: *KubeconfigParser, paths: []const []const u8) !Kubeconfig {
        return self.loadFromPathsLimited(paths, max_file_bytes);
    }

    /// Load and merge multiple kubeconfig files, rejecting any file larger than `max_bytes`.
    pub fn loadFromPathsLimited(self: *KubeconfigParser, paths: []const []const u8, max_bytes: usize) !Kubeconfig {
        var non_empty_count: usize = 0;
        for (paths) |p| {
            if (p.len > 0) non_empty_count += 1;
        }
        if (non_empty_count == 0) return error.FileNotFound;

        const arena = try self.allocator.create(std.heap.ArenaAllocator);
        errdefer self.allocator.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();

        const a = arena.allocator();

        var loaded_any = false;
        var current_context: []const u8 = "";
        var clusters = std.ArrayList(Cluster).empty;
        var contexts = std.ArrayList(Context).empty;
        var users = std.ArrayList(User).empty;

        for (paths) |path| {
            if (path.len == 0) continue;

            const file = std.Io.Dir.cwd().openFile(self.io, path, .{}) catch |err| switch (err) {
                error.FileNotFound => if (non_empty_count > 1) continue else return err,
                else => return err,
            };
            defer file.close(self.io);

            var buf: [4096]u8 = undefined;
            var reader = file.reader(self.io, &buf);
            if (reader.getSize()) |size| {
                if (size > max_bytes) return error.FileTooBig;
            } else |_| {}
            const content = reader.interface.allocRemaining(self.allocator, .limited(max_bytes)) catch |err| switch (err) {
                error.StreamTooLong => return error.FileTooBig,
                else => |e| return e,
            };
            defer self.allocator.free(content);

            const owned_content = try a.dupe(u8, content);
            const root = try yaml.parseInto(WireRoot, a, owned_content, decode_options);

            loaded_any = true;
            try mergeWireRoot(a, root, &current_context, &clusters, &contexts, &users);
        }

        if (!loaded_any) return error.FileNotFound;

        return Kubeconfig{
            .current_context = current_context,
            .clusters = try clusters.toOwnedSlice(a),
            .contexts = try contexts.toOwnedSlice(a),
            .users = try users.toOwnedSlice(a),
            .arena = arena,
        };
    }

    /// Parse YAML kubeconfig content
    pub fn parseYaml(self: *KubeconfigParser, content: []const u8) !Kubeconfig {
        const arena = try self.allocator.create(std.heap.ArenaAllocator);
        errdefer self.allocator.destroy(arena);
        arena.* = std.heap.ArenaAllocator.init(self.allocator);
        errdefer arena.deinit();

        const a = arena.allocator();

        // This parser is zero-copy: decoded scalars borrow from the source
        // buffer rather than being duplicated. `content` is owned by the caller
        // (loadFromPath frees it on return; the fuzz harness passes a stack
        // buffer), so it must be copied into the arena first or every string in
        // the returned Kubeconfig dangles.
        const owned_content = try a.dupe(u8, content);
        const root = try yaml.parseInto(WireRoot, a, owned_content, decode_options);

        var current_context: []const u8 = "";
        var clusters = std.ArrayList(Cluster).empty;
        var contexts = std.ArrayList(Context).empty;
        var users = std.ArrayList(User).empty;
        try mergeWireRoot(a, root, &current_context, &clusters, &contexts, &users);

        return Kubeconfig{
            .current_context = current_context,
            .clusters = try clusters.toOwnedSlice(a),
            .contexts = try contexts.toOwnedSlice(a),
            .users = try users.toOwnedSlice(a),
            .arena = arena,
        };
    }
};

fn hasClusterName(items: []const Cluster, name: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item.name, name)) return true;
    }
    return false;
}

fn hasContextName(items: []const Context, name: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item.name, name)) return true;
    }
    return false;
}

fn hasUserName(items: []const User, name: []const u8) bool {
    for (items) |item| {
        if (std.mem.eql(u8, item.name, name)) return true;
    }
    return false;
}

fn mergeWireRoot(
    a: std.mem.Allocator,
    root: WireRoot,
    current_context: *[]const u8,
    clusters: *std.ArrayList(Cluster),
    contexts: *std.ArrayList(Context),
    users: *std.ArrayList(User),
) !void {
    if (current_context.*.len == 0) {
        if (root.current_context) |cc| {
            if (cc.len > 0) current_context.* = cc;
        }
    }

    for (root.clusters) |src| {
        if (hasClusterName(clusters.items, src.name)) continue;
        try clusters.append(a, .{
            .name = src.name,
            .server = src.cluster.server,
            .certificate_authority = src.cluster.certificate_authority,
            .certificate_authority_data = src.cluster.certificate_authority_data,
            .insecure_skip_tls_verify = src.cluster.insecure_skip_tls_verify,
        });
    }

    for (root.contexts) |src| {
        if (hasContextName(contexts.items, src.name)) continue;
        try contexts.append(a, .{
            .name = src.name,
            .cluster = src.context.cluster,
            .user = src.context.user,
            .namespace = src.context.namespace,
        });
    }

    for (root.users) |src| {
        if (hasUserName(users.items, src.name)) continue;
        try users.append(a, .{
            .name = src.name,
            .token = src.user.token,
            .token_file = src.user.token_file,
            .client_certificate = src.user.client_certificate,
            .client_certificate_data = src.user.client_certificate_data,
            .client_key = src.user.client_key,
            .client_key_data = src.user.client_key_data,
            .username = src.user.username,
            .password = src.user.password,
            .exec = if (src.user.exec) |e| ExecConfig{
                .command = e.command,
                .args = e.args,
                .api_version = e.api_version,
                .env = e.env,
                .interactive_mode = e.interactive_mode,
                .provide_cluster_info = e.provide_cluster_info,
            } else null,
        });
    }
}
