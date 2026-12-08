const std = @import("std");
const K8sClient = @import("client.zig").K8sClient;
const types = @import("types.zig");
const list_opts = @import("list_options.zig");
const apply_mod = @import("apply.zig");
const delete_opts = @import("delete_options.zig");
const registry = @import("resource_registry.zig");
const protobuf = @import("protobuf.zig");
const protobuf_schema = @import("protobuf_schema.zig");
const QueryWriter = @import("query.zig").QueryWriter;
const validatePathSegment = @import("path.zig").validatePathSegment;

/// Scope-aware generic resource operations for any Kubernetes resource.
///
/// Path building respects cluster-scoped vs namespaced resources automatically
/// via the `is_cluster_scoped` field. For registered types, use
/// `SimpleResource(T)` or the `initFromRegistry` constructor which sets this
/// automatically from the resource registry.
pub fn ResourceClient(comptime T: type) type {
    return struct {
        client: *K8sClient,
        api_path: []const u8, // e.g., "/api/v1" or "/apis/apps/v1"
        resource: []const u8, // e.g., "pods", "deployments"
        is_cluster_scoped: bool = false,
        api_version: []const u8 = "",
        kind: []const u8 = "",

        /// Optional caller-owned storage for the Kubernetes `Status` behind an
        /// `error.K8sApiError`. Left null, failures carry no detail.
        ///
        /// It holds the detail of the most recent call made through it, or null:
        /// each call frees what the previous one left there, so a sink may be reused
        /// and a success does not leave a stale error behind. Copy anything you need
        /// to outlive the next call.
        ///
        /// A `ResourceClient` is a value, so this lives at the call site rather than
        /// on the shared `K8sClient` — two threads can drive the same client through
        /// their own `ResourceClient` and their own sinks.
        ///
        /// The strings are allocated with `client.allocator`; you own them:
        ///
        ///     var api_err: ?K8sClient.ApiError = null;
        ///     defer if (api_err) |*e| e.deinit(allocator);
        ///     var pods = klient.Pods.init(&client);
        ///     pods.client.error_sink = &api_err;
        ///     _ = pods.client.get("missing", "default") catch {
        ///         if (api_err) |e| std.debug.print("{?d}\n", .{e.code});
        ///     };
        error_sink: ?*?K8sClient.ApiError = null,

        const Self = @This();

        /// Initialize from the resource registry (auto-configures api_path, resource, scope).
        pub fn initFromRegistry(k8s_client: *K8sClient) Self {
            const meta = comptime registry.metaFor(T);
            return .{
                .client = k8s_client,
                .api_path = meta.api_path,
                .resource = meta.resource_name,
                .is_cluster_scoped = meta.scope == .cluster,
                .api_version = comptime meta.apiVersion(),
                .kind = meta.kind,
            };
        }

        // --- Internal helpers ---

        /// Parse a K8s API JSON response into a typed Parsed(R).
        /// Uses .ignore_unknown_fields for forward compatibility with
        /// newer K8s API versions that may add fields.
        fn parseResponse(comptime R: type, allocator: std.mem.Allocator, body: []const u8) !std.json.Parsed(R) {
            return std.json.parseFromSlice(R, allocator, body, .{
                .ignore_unknown_fields = true,
                .allocate = .alloc_always,
            });
        }

        /// All requests this client makes funnel through here so a configured
        /// `error_sink` applies uniformly.
        fn send(
            self: Self,
            method: std.http.Method,
            path: []const u8,
            body: ?[]const u8,
            content_type: []const u8,
        ) ![]u8 {
            if (self.error_sink) |sink| {
                return self.client.requestCapturingWithContentType(method, path, body, content_type, sink);
            }
            return self.client.requestWithContentType(method, path, body, content_type);
        }

        fn sendProtobuf(
            self: Self,
            method: std.http.Method,
            path: []const u8,
            body: ?[]const u8,
        ) ![]u8 {
            if (self.error_sink) |sink| {
                return self.client.requestWithProtobufCapturing(method, path, body, sink);
            }
            return self.client.requestWithProtobuf(method, path, body);
        }

        fn effectiveTypeMeta(self: Self) protobuf.TypeMeta {
            const api_ver: []const u8 = if (self.api_version.len > 0)
                self.api_version
            else if (std.mem.eql(u8, self.api_path, "/api/v1"))
                "v1"
            else if (std.mem.startsWith(u8, self.api_path, "/apis/"))
                self.api_path["/apis/".len..]
            else
                "";
            const k: []const u8 = if (self.kind.len > 0)
                self.kind
            else
                comptime (protobuf_schema.kindOf(T) orelse "");
            return .{
                .api_version = if (api_ver.len > 0) api_ver else null,
                .kind = if (k.len > 0) k else null,
            };
        }

        /// Serialize a Zig value to a JSON byte slice. Caller must free the result.
        fn serializeJson(allocator: std.mem.Allocator, value: anytype) ![]const u8 {
            // Every Kubernetes field is `?T = null`, so with the default
            // emit_null_optional_fields the body is mostly nulls -- e.g.
            // `"containers":null`, which the server rejects with a confusing
            // validation error instead of a clear one.
            return try std.json.Stringify.valueAlloc(allocator, value, .{ .emit_null_optional_fields = false });
        }

        fn buildCollectionPath(self: Self, namespace: ?[]const u8) ![]const u8 {
            const allocator = self.client.allocator;
            try validatePathSegment(self.resource);
            if (self.is_cluster_scoped) {
                return std.fmt.allocPrint(allocator, "{s}/{s}", .{
                    self.api_path,
                    self.resource,
                });
            }
            const ns = namespace orelse self.client.namespace;
            try validatePathSegment(ns);
            return std.fmt.allocPrint(allocator, "{s}/namespaces/{s}/{s}", .{
                self.api_path,
                ns,
                self.resource,
            });
        }

        fn buildResourcePath(self: Self, name: []const u8, namespace: ?[]const u8) ![]const u8 {
            try validatePathSegment(name);
            const collection = try self.buildCollectionPath(namespace);
            defer self.client.allocator.free(collection);
            return std.fmt.allocPrint(self.client.allocator, "{s}/{s}", .{ collection, name });
        }

        /// Path of a named subresource such as `log` or `eviction`.
        fn buildSubresourcePath(self: Self, name: []const u8, namespace: ?[]const u8, subresource: []const u8) ![]const u8 {
            const resource_path = try self.buildResourcePath(name, namespace);
            defer self.client.allocator.free(resource_path);
            return std.fmt.allocPrint(self.client.allocator, "{s}/{s}", .{ resource_path, subresource });
        }

        fn appendQueryString(allocator: std.mem.Allocator, base_path: []const u8, query_string: []const u8) ![]const u8 {
            if (query_string.len > 0) {
                return std.fmt.allocPrint(allocator, "{s}?{s}", .{ base_path, query_string });
            }
            return allocator.dupe(u8, base_path);
        }

        // --- List operations ---

        /// The cross-namespace collection path: no `/namespaces/<ns>` segment.
        fn buildAllNamespacesPath(self: Self) ![]const u8 {
            try validatePathSegment(self.resource);
            return std.fmt.allocPrint(self.client.allocator, "{s}/{s}", .{
                self.api_path,
                self.resource,
            });
        }

        /// The one place a collection is fetched and parsed. The four public list
        /// entry points differ only in which base path they hand over.
        fn listFrom(
            self: Self,
            base_path: []const u8,
            options: list_opts.ListOptions,
        ) !std.json.Parsed(types.List(T)) {
            const allocator = self.client.allocator;

            const qs = try options.buildQueryString(allocator);
            defer allocator.free(qs);

            const path = try appendQueryString(allocator, base_path, qs);
            defer allocator.free(path);

            const body = try self.send(.GET, path, null, "application/json");
            defer allocator.free(body);

            return parseResponse(types.List(T), allocator, body);
        }

        /// List resources in a namespace (or cluster-wide for cluster-scoped resources).
        /// NOTE: Caller must call deinit() on the returned Parsed object
        pub fn list(self: Self, namespace: ?[]const u8) !std.json.Parsed(types.List(T)) {
            return self.listWithOptions(namespace, .{});
        }

        /// List all resources across all namespaces
        /// NOTE: Caller must call deinit() on the returned Parsed object
        pub fn listAll(self: Self) !std.json.Parsed(types.List(T)) {
            return self.listAllWithOptions(.{});
        }

        /// List resources with options (field/label selectors, pagination, etc.)
        /// NOTE: Caller must call deinit() on the returned Parsed object
        pub fn listWithOptions(self: Self, namespace: ?[]const u8, options: list_opts.ListOptions) !std.json.Parsed(types.List(T)) {
            const base_path = try self.buildCollectionPath(namespace);
            defer self.client.allocator.free(base_path);
            return self.listFrom(base_path, options);
        }

        /// List all resources across all namespaces with options
        /// NOTE: Caller must call deinit() on the returned Parsed object
        pub fn listAllWithOptions(self: Self, options: list_opts.ListOptions) !std.json.Parsed(types.List(T)) {
            const base_path = try self.buildAllNamespacesPath();
            defer self.client.allocator.free(base_path);
            return self.listFrom(base_path, options);
        }

        /// Walk a collection page by page, following `continue` tokens.
        ///
        /// `list()` fetches the whole collection in one response, so both the
        /// response buffer and the parsed arena scale with the cluster — and past
        /// `client.max_response_size` (16 MB by default, roughly 3k pods) it fails
        /// outright. This keeps both O(page).
        ///
        /// The callback sees one page at a time; that page's memory is released as
        /// soon as it returns, so copy anything that must outlive the call. Return
        /// an error from the callback to stop early.
        ///
        /// Pass `namespace = null` with a cluster-scoped resource, or use
        /// `listAllPages` to span namespaces.
        pub fn listPages(
            self: Self,
            namespace: ?[]const u8,
            page_size: i64,
            comptime Ctx: type,
            context: Ctx,
            callback: *const fn (Ctx, []T) anyerror!void,
        ) !void {
            const allocator = self.client.allocator;
            var next_token: ?[]const u8 = null;
            defer if (next_token) |tok| allocator.free(tok);

            while (true) {
                var page = try self.listWithOptions(namespace, .{
                    .limit = page_size,
                    .continue_token = next_token,
                });
                defer page.deinit();

                try callback(context, page.value.items);

                // The token lives in the page's arena, which dies at the end of
                // this iteration — copy it out before that happens.
                if (next_token) |tok| allocator.free(tok);
                next_token = null;

                const cont = page.value.metadata.@"continue" orelse return;
                if (cont.len == 0) return;
                next_token = try allocator.dupe(u8, cont);
            }
        }

        // --- Single-resource operations ---

        /// Get a specific resource by name
        /// NOTE: Caller must call deinit() on the returned Parsed object
        pub fn get(self: Self, name: []const u8, namespace: ?[]const u8) !std.json.Parsed(T) {
            const allocator = self.client.allocator;
            const path = try self.buildResourcePath(name, namespace);
            defer allocator.free(path);

            const body = try self.send(.GET, path, null, "application/json");
            defer allocator.free(body);

            return parseResponse(T, allocator, body);
        }

        /// Create a new resource
        /// NOTE: Caller must call deinit() on the returned Parsed object
        pub fn create(self: Self, resource: T, namespace: ?[]const u8) !std.json.Parsed(T) {
            const allocator = self.client.allocator;
            const path = try self.buildCollectionPath(namespace);
            defer allocator.free(path);

            const json_body = try serializeJson(allocator, resource);
            defer allocator.free(json_body);

            const body = try self.send(.POST, path, json_body, "application/json");
            defer allocator.free(body);

            return parseResponse(T, allocator, body);
        }

        /// Create a new resource with options (field manager, field validation, dry-run)
        /// NOTE: Caller must call deinit() on the returned Parsed object
        pub fn createWithOptions(
            self: Self,
            resource: T,
            namespace: ?[]const u8,
            options: delete_opts.CreateOptions,
        ) !std.json.Parsed(T) {
            const allocator = self.client.allocator;

            const base_path = try self.buildCollectionPath(namespace);
            defer allocator.free(base_path);

            const qs = try options.buildQueryString(allocator);
            defer allocator.free(qs);

            const path = try appendQueryString(allocator, base_path, qs);
            defer allocator.free(path);

            const json_body = try serializeJson(allocator, resource);
            defer allocator.free(json_body);

            const body = try self.send(.POST, path, json_body, "application/json");
            defer allocator.free(body);

            return parseResponse(T, allocator, body);
        }

        /// Update an existing resource (replace)
        /// NOTE: Caller must call deinit() on the returned Parsed object
        pub fn update(self: Self, resource: T, namespace: ?[]const u8) !std.json.Parsed(T) {
            const allocator = self.client.allocator;
            const path = try self.buildResourcePath(resource.metadata.name, namespace);
            defer allocator.free(path);

            const json_body = try serializeJson(allocator, resource);
            defer allocator.free(json_body);

            const body = try self.send(.PUT, path, json_body, "application/json");
            defer allocator.free(body);

            return parseResponse(T, allocator, body);
        }

        /// Update an existing resource with options (field manager, field validation, dry-run)
        /// NOTE: Caller must call deinit() on the returned Parsed object
        pub fn updateWithOptions(
            self: Self,
            resource: T,
            namespace: ?[]const u8,
            options: delete_opts.UpdateOptions,
        ) !std.json.Parsed(T) {
            const allocator = self.client.allocator;

            const base_path = try self.buildResourcePath(resource.metadata.name, namespace);
            defer allocator.free(base_path);

            const qs = try options.buildQueryString(allocator);
            defer allocator.free(qs);

            const path = try appendQueryString(allocator, base_path, qs);
            defer allocator.free(path);

            const json_body = try serializeJson(allocator, resource);
            defer allocator.free(json_body);

            const body = try self.send(.PUT, path, json_body, "application/json");
            defer allocator.free(body);

            return parseResponse(T, allocator, body);
        }

        /// Delete a resource
        pub fn delete(self: Self, name: []const u8, namespace: ?[]const u8) !void {
            const allocator = self.client.allocator;
            const path = try self.buildResourcePath(name, namespace);
            defer allocator.free(path);

            const body = try self.send(.DELETE, path, null, "application/json");
            defer allocator.free(body);
        }

        /// Delete a resource with options (grace period, propagation policy, etc.)
        pub fn deleteWithOptions(
            self: Self,
            name: []const u8,
            namespace: ?[]const u8,
            options: delete_opts.DeleteOptions,
        ) !void {
            const allocator = self.client.allocator;

            const base_path = try self.buildResourcePath(name, namespace);
            defer allocator.free(base_path);

            const qs = try options.buildQueryString(allocator);
            defer allocator.free(qs);

            const path = try appendQueryString(allocator, base_path, qs);
            defer allocator.free(path);

            const delete_body = if (options.preconditions != null)
                try options.buildBody(allocator)
            else
                null;
            defer if (delete_body) |b| allocator.free(b);

            const response = try self.send(.DELETE, path, delete_body, "application/json");
            defer allocator.free(response);
        }

        /// Delete collection of resources matching label/field selectors
        pub fn deleteCollection(
            self: Self,
            namespace: ?[]const u8,
            list_options: list_opts.ListOptions,
            delete_options: delete_opts.DeleteOptions,
        ) !void {
            const allocator = self.client.allocator;

            const list_query = try list_options.buildQueryString(allocator);
            defer allocator.free(list_query);

            const delete_query = try delete_options.buildQueryString(allocator);
            defer allocator.free(delete_query);

            // Combine query strings
            var combined = try std.ArrayList(u8).initCapacity(allocator, 0);
            defer combined.deinit(allocator);

            if (list_query.len > 0) {
                try combined.appendSlice(allocator, list_query);
            }
            if (delete_query.len > 0) {
                if (combined.items.len > 0) {
                    try combined.append(allocator, '&');
                }
                try combined.appendSlice(allocator, delete_query);
            }

            const qs = try combined.toOwnedSlice(allocator);
            defer allocator.free(qs);

            const base_path = try self.buildCollectionPath(namespace);
            defer allocator.free(base_path);

            const path = try appendQueryString(allocator, base_path, qs);
            defer allocator.free(path);

            const response = try self.send(.DELETE, path, null, "application/json");
            defer allocator.free(response);
        }

        // --- Patch operations ---

        /// Patch a resource (strategic merge patch)
        /// NOTE: Caller must call deinit() on the returned Parsed object
        pub fn patch(self: Self, name: []const u8, patch_data: []const u8, namespace: ?[]const u8) !std.json.Parsed(T) {
            const allocator = self.client.allocator;
            const path = try self.buildResourcePath(name, namespace);
            defer allocator.free(path);

            const body = try self.send(
                .PATCH,
                path,
                patch_data,
                "application/strategic-merge-patch+json",
            );
            defer allocator.free(body);

            return parseResponse(T, allocator, body);
        }

        /// Patch a resource with custom content type
        /// NOTE: Caller must call deinit() on the returned Parsed object
        pub fn patchWithType(
            self: Self,
            name: []const u8,
            patch_data: []const u8,
            namespace: ?[]const u8,
            patch_type: apply_mod.PatchType,
        ) !std.json.Parsed(T) {
            const allocator = self.client.allocator;
            const path = try self.buildResourcePath(name, namespace);
            defer allocator.free(path);

            const body = try self.send(
                .PATCH,
                path,
                patch_data,
                patch_type.contentType(),
            );
            defer allocator.free(body);

            return parseResponse(T, allocator, body);
        }

        /// Server-side apply a resource
        /// NOTE: Caller must call deinit() on the returned Parsed object
        pub fn apply(
            self: Self,
            name: []const u8,
            resource_json: []const u8,
            namespace: ?[]const u8,
            options: apply_mod.ApplyOptions,
        ) !std.json.Parsed(T) {
            const allocator = self.client.allocator;

            const base_path = try self.buildResourcePath(name, namespace);
            defer allocator.free(base_path);

            const qs = try options.buildQueryString(allocator);
            defer allocator.free(qs);

            const path = try std.fmt.allocPrint(allocator, "{s}?{s}", .{ base_path, qs });
            defer allocator.free(path);

            const body = try self.send(
                .PATCH,
                path,
                resource_json,
                apply_mod.PatchType.apply.contentType(),
            );
            defer allocator.free(body);

            return parseResponse(T, allocator, body);
        }

        // --- Protobuf operations (`application/vnd.kubernetes.protobuf`) ---

        fn listFromProtobuf(
            self: Self,
            base_path: []const u8,
            options: list_opts.ListOptions,
        ) !protobuf.Parsed(types.List(T)) {
            if (comptime !protobuf.supports(T)) {
                return error.ProtobufUnsupportedType;
            } else {
                const allocator = self.client.allocator;

                const qs = try options.buildQueryString(allocator);
                defer allocator.free(qs);

                const path = try appendQueryString(allocator, base_path, qs);
                defer allocator.free(path);

                const body = try self.sendProtobuf(.GET, path, null);
                defer allocator.free(body);

                return protobuf.decodeListOwned(T, allocator, body, .{});
            }
        }

        /// Get a specific resource by name using Kubernetes Protobuf wire encoding.
        /// NOTE: Caller must call deinit() on the returned Parsed object.
        pub fn getProtobuf(self: Self, name: []const u8, namespace: ?[]const u8) !protobuf.Parsed(T) {
            if (comptime !protobuf.supports(T)) {
                return error.ProtobufUnsupportedType;
            } else {
                const allocator = self.client.allocator;
                const path = try self.buildResourcePath(name, namespace);
                defer allocator.free(path);

                const body = try self.sendProtobuf(.GET, path, null);
                defer allocator.free(body);

                return protobuf.decodeUnknownOwned(T, allocator, body);
            }
        }

        /// List resources in a namespace (or cluster-wide for cluster-scoped resources) using Protobuf.
        /// NOTE: Caller must call deinit() on the returned Parsed object.
        pub fn listProtobuf(self: Self, namespace: ?[]const u8) !protobuf.Parsed(types.List(T)) {
            if (comptime !protobuf.supports(T)) {
                return error.ProtobufUnsupportedType;
            } else {
                return self.listWithOptionsProtobuf(namespace, .{});
            }
        }

        /// List resources with options using Protobuf.
        /// NOTE: Caller must call deinit() on the returned Parsed object.
        pub fn listWithOptionsProtobuf(self: Self, namespace: ?[]const u8, options: list_opts.ListOptions) !protobuf.Parsed(types.List(T)) {
            if (comptime !protobuf.supports(T)) {
                return error.ProtobufUnsupportedType;
            } else {
                const base_path = try self.buildCollectionPath(namespace);
                defer self.client.allocator.free(base_path);
                return self.listFromProtobuf(base_path, options);
            }
        }

        /// List all resources across all namespaces using Protobuf.
        /// NOTE: Caller must call deinit() on the returned Parsed object.
        pub fn listAllProtobuf(self: Self) !protobuf.Parsed(types.List(T)) {
            if (comptime !protobuf.supports(T)) {
                return error.ProtobufUnsupportedType;
            } else {
                return self.listAllWithOptionsProtobuf(.{});
            }
        }

        /// List all resources across all namespaces with options using Protobuf.
        /// NOTE: Caller must call deinit() on the returned Parsed object.
        pub fn listAllWithOptionsProtobuf(self: Self, options: list_opts.ListOptions) !protobuf.Parsed(types.List(T)) {
            if (comptime !protobuf.supports(T)) {
                return error.ProtobufUnsupportedType;
            } else {
                const base_path = try self.buildAllNamespacesPath();
                defer self.client.allocator.free(base_path);
                return self.listFromProtobuf(base_path, options);
            }
        }

        /// Create a new resource using Kubernetes Protobuf wire encoding.
        /// NOTE: Caller must call deinit() on the returned Parsed object.
        pub fn createProtobuf(self: Self, resource: T, namespace: ?[]const u8) !protobuf.Parsed(T) {
            if (comptime !protobuf.supports(T)) {
                return error.ProtobufUnsupportedType;
            } else {
                const allocator = self.client.allocator;
                const path = try self.buildCollectionPath(namespace);
                defer allocator.free(path);

                const pb_body = try protobuf.encodeUnknown(T, allocator, resource, self.effectiveTypeMeta());
                defer allocator.free(pb_body);

                const body = try self.sendProtobuf(.POST, path, pb_body);
                defer allocator.free(body);

                return protobuf.decodeUnknownOwned(T, allocator, body);
            }
        }

        /// Create a new resource with options using Kubernetes Protobuf wire encoding.
        /// NOTE: Caller must call deinit() on the returned Parsed object.
        pub fn createWithOptionsProtobuf(
            self: Self,
            resource: T,
            namespace: ?[]const u8,
            options: delete_opts.CreateOptions,
        ) !protobuf.Parsed(T) {
            if (comptime !protobuf.supports(T)) {
                return error.ProtobufUnsupportedType;
            } else {
                const allocator = self.client.allocator;

                const base_path = try self.buildCollectionPath(namespace);
                defer allocator.free(base_path);

                const qs = try options.buildQueryString(allocator);
                defer allocator.free(qs);

                const path = try appendQueryString(allocator, base_path, qs);
                defer allocator.free(path);

                const pb_body = try protobuf.encodeUnknown(T, allocator, resource, self.effectiveTypeMeta());
                defer allocator.free(pb_body);

                const body = try self.sendProtobuf(.POST, path, pb_body);
                defer allocator.free(body);

                return protobuf.decodeUnknownOwned(T, allocator, body);
            }
        }

        /// Update an existing resource using Kubernetes Protobuf wire encoding.
        /// NOTE: Caller must call deinit() on the returned Parsed object.
        pub fn updateProtobuf(self: Self, resource: T, namespace: ?[]const u8) !protobuf.Parsed(T) {
            if (comptime !protobuf.supports(T)) {
                return error.ProtobufUnsupportedType;
            } else {
                const allocator = self.client.allocator;
                const path = try self.buildResourcePath(resource.metadata.name, namespace);
                defer allocator.free(path);

                const pb_body = try protobuf.encodeUnknown(T, allocator, resource, self.effectiveTypeMeta());
                defer allocator.free(pb_body);

                const body = try self.sendProtobuf(.PUT, path, pb_body);
                defer allocator.free(body);

                return protobuf.decodeUnknownOwned(T, allocator, body);
            }
        }

        /// Update an existing resource with options using Kubernetes Protobuf wire encoding.
        /// NOTE: Caller must call deinit() on the returned Parsed object.
        pub fn updateWithOptionsProtobuf(
            self: Self,
            resource: T,
            namespace: ?[]const u8,
            options: delete_opts.UpdateOptions,
        ) !protobuf.Parsed(T) {
            if (comptime !protobuf.supports(T)) {
                return error.ProtobufUnsupportedType;
            } else {
                const allocator = self.client.allocator;

                const base_path = try self.buildResourcePath(resource.metadata.name, namespace);
                defer allocator.free(base_path);

                const qs = try options.buildQueryString(allocator);
                defer allocator.free(qs);

                const path = try appendQueryString(allocator, base_path, qs);
                defer allocator.free(path);

                const pb_body = try protobuf.encodeUnknown(T, allocator, resource, self.effectiveTypeMeta());
                defer allocator.free(pb_body);

                const body = try self.sendProtobuf(.PUT, path, pb_body);
                defer allocator.free(body);

                return protobuf.decodeUnknownOwned(T, allocator, body);
            }
        }
    };
}

// =============================================================================
// Comptime wrapper generator
// =============================================================================

/// Generates a simple wrapper struct for a registered K8s resource type.
/// The generated struct has a `.client` field (preserving the existing API)
/// and an `init()` constructor that auto-configures from the resource registry.
pub fn SimpleResource(comptime T: type) type {
    return struct {
        client: ResourceClient(T),

        pub fn init(k8s_client: *K8sClient) @This() {
            return .{ .client = ResourceClient(T).initFromRegistry(k8s_client) };
        }
    };
}

// =============================================================================
// Simple resource wrappers (no custom methods — generated from registry)
// =============================================================================

pub const Services = SimpleResource(types.Service);
pub const ConfigMaps = SimpleResource(types.ConfigMap);
pub const Secrets = SimpleResource(types.Secret);
pub const Namespaces = SimpleResource(types.Namespace);
pub const PersistentVolumes = SimpleResource(types.PersistentVolume);
pub const PersistentVolumeClaims = SimpleResource(types.PersistentVolumeClaim);
pub const Ingresses = SimpleResource(types.Ingress);
pub const ServiceAccounts = SimpleResource(types.ServiceAccount);
pub const Roles = SimpleResource(types.Role);
pub const RoleBindings = SimpleResource(types.RoleBinding);
pub const ClusterRoles = SimpleResource(types.ClusterRole);
pub const ClusterRoleBindings = SimpleResource(types.ClusterRoleBinding);
pub const NetworkPolicies = SimpleResource(types.NetworkPolicy);
pub const IPAddresses = SimpleResource(types.IPAddress);
pub const ServiceCIDRs = SimpleResource(types.ServiceCIDR);
pub const HorizontalPodAutoscalers = SimpleResource(types.HorizontalPodAutoscaler);
pub const StorageClasses = SimpleResource(types.StorageClass);
pub const ResourceQuotas = SimpleResource(types.ResourceQuota);
pub const LimitRanges = SimpleResource(types.LimitRange);
pub const PodDisruptionBudgets = SimpleResource(types.PodDisruptionBudget);
pub const IngressClasses = SimpleResource(types.IngressClass);
pub const EndpointsClient = SimpleResource(types.Endpoints);
pub const EndpointSlices = SimpleResource(types.EndpointSlice);
pub const Events = SimpleResource(types.Event);
pub const ReplicationControllers = SimpleResource(types.ReplicationController);
pub const PodTemplates = SimpleResource(types.PodTemplate);
pub const ControllerRevisions = SimpleResource(types.ControllerRevision);
pub const Leases = SimpleResource(types.Lease);
pub const PriorityClasses = SimpleResource(types.PriorityClass);
pub const Bindings = SimpleResource(types.Binding);
pub const ComponentStatuses = SimpleResource(types.ComponentStatus);
pub const VolumeAttachments = SimpleResource(types.VolumeAttachment);
pub const CSIDrivers = SimpleResource(types.CSIDriver);
pub const CSINodes = SimpleResource(types.CSINode);
pub const CSIStorageCapacities = SimpleResource(types.CSIStorageCapacity);
pub const Jobs = SimpleResource(types.Job);

// Gateway API
pub const GatewayClasses = SimpleResource(types.GatewayClass);
pub const Gateways = SimpleResource(types.Gateway);
pub const HTTPRoutes = SimpleResource(types.HTTPRoute);
pub const GRPCRoutes = SimpleResource(types.GRPCRoute);
pub const ReferenceGrants = SimpleResource(types.ReferenceGrant);
pub const TCPRoutes = SimpleResource(types.TCPRoute);
pub const TLSRoutes = SimpleResource(types.TLSRoute);
pub const UDPRoutes = SimpleResource(types.UDPRoute);
pub const BackendTLSPolicies = SimpleResource(types.BackendTLSPolicy);
pub const ListenerSets = SimpleResource(types.ListenerSet);

// Dynamic Resource Allocation
pub const ResourceClaims = SimpleResource(types.ResourceClaim);
pub const ResourceClaimTemplates = SimpleResource(types.ResourceClaimTemplate);
pub const ResourceSlices = SimpleResource(types.ResourceSlice);
pub const DeviceClasses = SimpleResource(types.DeviceClass);
pub const DeviceTaintRules = SimpleResource(types.DeviceTaintRule);
pub const VolumeAttributesClasses = SimpleResource(types.VolumeAttributesClass);

// Previously in final_resources.zig — now unified here
pub const CertificateSigningRequests = SimpleResource(types.CertificateSigningRequest);
pub const ClusterTrustBundles = SimpleResource(types.ClusterTrustBundle);
pub const PodCertificateRequests = SimpleResource(types.PodCertificateRequest);
pub const ValidatingWebhookConfigurations = SimpleResource(types.ValidatingWebhookConfiguration);
pub const MutatingWebhookConfigurations = SimpleResource(types.MutatingWebhookConfiguration);
pub const ValidatingAdmissionPolicies = SimpleResource(types.ValidatingAdmissionPolicy);
pub const ValidatingAdmissionPolicyBindings = SimpleResource(types.ValidatingAdmissionPolicyBinding);
pub const MutatingAdmissionPolicies = SimpleResource(types.MutatingAdmissionPolicy);
pub const MutatingAdmissionPolicyBindings = SimpleResource(types.MutatingAdmissionPolicyBinding);
pub const APIServices = SimpleResource(types.APIService);
pub const FlowSchemas = SimpleResource(types.FlowSchema);
pub const PriorityLevelConfigurations = SimpleResource(types.PriorityLevelConfiguration);
pub const RuntimeClasses = SimpleResource(types.RuntimeClass);
pub const StorageVersionMigrations = SimpleResource(types.StorageVersionMigration);

// =============================================================================
// Resources with custom methods
// =============================================================================

// --- Shared operations (eliminates duplication across Deployment/StatefulSet/etc.) ---

fn scalePatch(allocator: std.mem.Allocator, rc: anytype, name: []const u8, replicas: i32, namespace: ?[]const u8) !void {
    const patch_json = try std.fmt.allocPrint(
        allocator,
        "{{\"spec\":{{\"replicas\":{d}}}}}",
        .{replicas},
    );
    defer allocator.free(patch_json);

    const result = try rc.patch(name, patch_json, namespace);
    result.deinit();
}

fn rolloutRestartPatch(allocator: std.mem.Allocator, rc: anytype, name: []const u8, namespace: ?[]const u8) !void {
    // std.time.timestamp() was removed in Zig 0.16; use std.c.clock_gettime instead.
    var ts: std.c.timespec = .{ .sec = 0, .nsec = 0 };
    _ = std.c.clock_gettime(std.c.CLOCK.REALTIME, &ts);
    const now: i64 = ts.sec;
    const patch_json = try std.fmt.allocPrint(
        allocator,
        "{{\"spec\":{{\"template\":{{\"metadata\":{{\"annotations\":{{\"kubectl.kubernetes.io/restartedAt\":\"{d}\"}}}}}}}}}}",
        .{now},
    );
    defer allocator.free(patch_json);

    const result = try rc.patch(name, patch_json, namespace);
    result.deinit();
}

// --- Pods ---

pub const Pods = struct {
    client: ResourceClient(types.Pod),

    pub fn init(k8s_client: *K8sClient) Pods {
        return .{ .client = ResourceClient(types.Pod).initFromRegistry(k8s_client) };
    }

    pub const LogOptions = struct {
        container: ?[]const u8 = null,
        previous: bool = false,
        tail_lines: ?i64 = null,
        since_seconds: ?i64 = null,
        timestamps: bool = false,
        limit_bytes: ?i64 = null,
    };

    pub fn logs(self: Pods, name: []const u8, namespace: ?[]const u8) ![]const u8 {
        return self.logsWithOptions(name, namespace, .{});
    }

    pub fn logsWithOptions(self: Pods, name: []const u8, namespace: ?[]const u8, options: LogOptions) ![]const u8 {
        const allocator = self.client.client.allocator;

        var qw = try QueryWriter.init(allocator);
        defer qw.deinit();

        try qw.addOptionalString("container", options.container);
        try qw.addBoolFlag("previous", options.previous);
        try qw.addOptionalInt("tailLines", options.tail_lines);
        try qw.addOptionalInt("sinceSeconds", options.since_seconds);
        try qw.addBoolFlag("timestamps", options.timestamps);
        try qw.addOptionalInt("limitBytes", options.limit_bytes);

        const qs = try qw.toOwnedSlice();
        defer allocator.free(qs);

        const base_path = try self.client.buildSubresourcePath(name, namespace, "log");
        defer allocator.free(base_path);

        const path = if (qs.len > 0)
            try std.fmt.allocPrint(allocator, "{s}?{s}", .{ base_path, qs })
        else
            try allocator.dupe(u8, base_path);
        defer allocator.free(path);

        return try self.client.send(.GET, path, null, "application/json");
    }

    pub fn evict(self: Pods, name: []const u8, namespace: ?[]const u8) !void {
        const ns = namespace orelse self.client.client.namespace;
        const allocator = self.client.client.allocator;

        const path = try self.client.buildSubresourcePath(name, ns, "eviction");
        defer allocator.free(path);

        const body = try ResourceClient(types.Pod).serializeJson(allocator, .{
            .apiVersion = "policy/v1",
            .kind = "Eviction",
            .metadata = .{
                .name = name,
                .namespace = ns,
            },
        });
        defer allocator.free(body);

        const response = try self.client.send(.POST, path, body, "application/json");
        allocator.free(response);
    }
};

// --- Deployments ---

pub const Deployments = struct {
    client: ResourceClient(types.Deployment),

    pub fn init(k8s_client: *K8sClient) Deployments {
        return .{ .client = ResourceClient(types.Deployment).initFromRegistry(k8s_client) };
    }

    pub fn scale(self: Deployments, name: []const u8, replicas: i32, namespace: ?[]const u8) !void {
        return scalePatch(self.client.client.allocator, self.client, name, replicas, namespace);
    }

    pub fn rolloutRestart(self: Deployments, name: []const u8, namespace: ?[]const u8) !void {
        return rolloutRestartPatch(self.client.client.allocator, self.client, name, namespace);
    }

    pub fn setImage(self: Deployments, name: []const u8, container_name: []const u8, image: []const u8, namespace: ?[]const u8) !void {
        const allocator = self.client.client.allocator;
        const ContainerImagePatch = struct {
            name: []const u8,
            image: []const u8,
        };
        const patch_json = try ResourceClient(types.Deployment).serializeJson(allocator, .{
            .spec = .{
                .template = .{
                    .spec = .{
                        .containers = &[_]ContainerImagePatch{.{
                            .name = container_name,
                            .image = image,
                        }},
                    },
                },
            },
        });
        defer allocator.free(patch_json);

        const result = try self.client.patch(name, patch_json, namespace);
        result.deinit();
    }
};

// --- ReplicaSets ---

pub const ReplicaSets = struct {
    client: ResourceClient(types.ReplicaSet),

    pub fn init(k8s_client: *K8sClient) ReplicaSets {
        return .{ .client = ResourceClient(types.ReplicaSet).initFromRegistry(k8s_client) };
    }

    pub fn scale(self: ReplicaSets, name: []const u8, replicas: i32, namespace: ?[]const u8) !void {
        return scalePatch(self.client.client.allocator, self.client, name, replicas, namespace);
    }
};

// --- Nodes ---

pub const Nodes = struct {
    client: ResourceClient(types.Node),

    pub fn init(k8s_client: *K8sClient) Nodes {
        return .{ .client = ResourceClient(types.Node).initFromRegistry(k8s_client) };
    }

    pub fn cordon(self: Nodes, name: []const u8) !void {
        return self.setSchedulable(name, false);
    }

    pub fn uncordon(self: Nodes, name: []const u8) !void {
        return self.setSchedulable(name, true);
    }

    fn setSchedulable(self: Nodes, name: []const u8, schedulable: bool) !void {
        const allocator = self.client.client.allocator;
        const path = try self.client.buildResourcePath(name, null);
        defer allocator.free(path);

        const patch_json = if (schedulable)
            "{\"spec\":{\"unschedulable\":false}}"
        else
            "{\"spec\":{\"unschedulable\":true}}";

        const response = try self.client.send(
            .PATCH,
            path,
            patch_json,
            "application/strategic-merge-patch+json",
        );
        allocator.free(response);
    }
};

// --- StatefulSets ---

pub const StatefulSets = struct {
    client: ResourceClient(types.StatefulSet),

    pub fn init(k8s_client: *K8sClient) StatefulSets {
        return .{ .client = ResourceClient(types.StatefulSet).initFromRegistry(k8s_client) };
    }

    pub fn scale(self: StatefulSets, name: []const u8, replicas: i32, namespace: ?[]const u8) !void {
        return scalePatch(self.client.client.allocator, self.client, name, replicas, namespace);
    }

    pub fn rolloutRestart(self: StatefulSets, name: []const u8, namespace: ?[]const u8) !void {
        return rolloutRestartPatch(self.client.client.allocator, self.client, name, namespace);
    }
};

// --- DaemonSets ---

pub const DaemonSets = struct {
    client: ResourceClient(types.DaemonSet),

    pub fn init(k8s_client: *K8sClient) DaemonSets {
        return .{ .client = ResourceClient(types.DaemonSet).initFromRegistry(k8s_client) };
    }

    pub fn rolloutRestart(self: DaemonSets, name: []const u8, namespace: ?[]const u8) !void {
        return rolloutRestartPatch(self.client.client.allocator, self.client, name, namespace);
    }
};

// --- CronJobs ---

pub const CronJobs = struct {
    client: ResourceClient(types.CronJob),

    pub fn init(k8s_client: *K8sClient) CronJobs {
        return .{ .client = ResourceClient(types.CronJob).initFromRegistry(k8s_client) };
    }

    pub fn setSuspend(self: CronJobs, name: []const u8, should_suspend: bool, namespace: ?[]const u8) !void {
        const allocator = self.client.client.allocator;
        const patch_json = try std.fmt.allocPrint(
            allocator,
            "{{\"spec\":{{\"suspend\":{s}}}}}",
            .{if (should_suspend) "true" else "false"},
        );
        defer allocator.free(patch_json);

        const result = try self.client.patch(name, patch_json, namespace);
        result.deinit();
    }
};
