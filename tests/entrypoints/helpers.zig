const std = @import("std");
const klient = @import("klient");

/// Zig 0.16: executables need a concrete std.Io to pass into HTTP/TLS/file APIs.
/// Callers own the returned Threaded and must call deinit() before exiting.
pub fn initIo(allocator: std.mem.Allocator) std.Io.Threaded {
    return std.Io.Threaded.init(allocator, .{});
}

/// Initialize K8sClient from default kubeconfig (~/.kube/config)
pub fn initClientFromKubeconfig(allocator: std.mem.Allocator, io: std.Io) !klient.K8sClient {
    // Parse kubeconfig
    var parser = klient.KubeconfigParser.init(allocator, io);
    var config = try parser.load();
    defer config.deinit(allocator);

    // Get current context
    const context = config.getCurrentContext() orelse return error.NoCurrentContext;
    const cluster = config.getClusterByName(context.cluster) orelse return error.ClusterNotFound;
    const user = config.getUserByName(context.user) orelse return error.UserNotFound;

    const ClusterT = switch (@typeInfo(@TypeOf(cluster))) {
        .pointer => |p| p.child,
        else => @TypeOf(cluster),
    };

    var ca_pem: ?[]u8 = null;
    defer if (ca_pem) |b| allocator.free(b);
    if (cluster.certificate_authority_data) |ca_b64| {
        ca_pem = try klient.tls.decodeBase64Cert(allocator, ca_b64);
    }

    var cert_pem: ?[]u8 = null;
    defer if (cert_pem) |b| allocator.free(b);
    var key_pem: ?[]u8 = null;
    defer if (key_pem) |b| {
        std.crypto.secureZero(u8, b);
        allocator.free(b);
    };

    var tls_config: ?klient.TlsConfig = null;
    if (klient.tls_c_enabled) {
        if (user.client_certificate_data) |cert_b64| {
            cert_pem = try klient.tls.decodeBase64Cert(allocator, cert_b64);
        }
        if (user.client_key_data) |key_b64| {
            key_pem = try klient.tls.decodeBase64Cert(allocator, key_b64);
        }

        const skip_verify: bool = if (@TypeOf(cluster.insecure_skip_tls_verify) == bool)
            cluster.insecure_skip_tls_verify
        else
            (cluster.insecure_skip_tls_verify orelse false);
        const server_name: ?[]const u8 = if (@hasField(ClusterT, "tls_server_name"))
            cluster.tls_server_name
        else
            null;

        const ca_path: ?[]const u8 = if (ca_pem == null) cluster.certificate_authority else null;
        const cert_path: ?[]const u8 = if (cert_pem == null) user.client_certificate else null;
        const key_path: ?[]const u8 = if (key_pem == null) user.client_key else null;

        if (ca_pem != null or ca_path != null or
            cert_pem != null or cert_path != null or
            key_pem != null or key_path != null or
            skip_verify or server_name != null)
        {
            tls_config = .{
                .ca_cert_data = ca_pem,
                .ca_cert_path = ca_path,
                .client_cert_data = cert_pem,
                .client_cert_path = cert_path,
                .client_key_data = key_pem,
                .client_key_path = key_path,
                .insecure_skip_verify = skip_verify,
                .server_name = server_name,
            };
        }
    } else {
        // Pure-Zig std.crypto.tls cannot present client certificates or skip
        // verification; pass only the cluster CA here.
        if (ca_pem) |pem| {
            tls_config = .{ .ca_cert_data = pem };
        } else if (cluster.certificate_authority) |ca_path| {
            tls_config = .{ .ca_cert_path = ca_path };
        }
    }

    // Create client config
    const client_config = klient.K8sClient.Config{
        .server = cluster.server,
        .token = user.token,
        .namespace = context.namespace orelse "default",
        .tls_config = tls_config,
    };

    return try klient.K8sClient.init(allocator, io, client_config);
}
