// Forces compilation of code paths that are lazy-evaluated by the rest of the
// test suite, so 0.16 regressions in rarely-reached functions surface here
// instead of in downstream consumers.
//
// 0.16 note: std.testing.refAllDeclsRecursive was removed. We walk the module
// tree manually by importing each sub-namespace and calling refAllDecls on it.
const std = @import("std");
const klient = @import("klient");

test "probe: entire klient surface compiles" {
    std.testing.refAllDecls(klient);
    std.testing.refAllDecls(klient.types);
    std.testing.refAllDecls(klient.resources);
    std.testing.refAllDecls(klient.retry);
    std.testing.refAllDecls(klient.watch);
    std.testing.refAllDecls(klient.tls);
    std.testing.refAllDecls(klient.crd);
    std.testing.refAllDecls(klient.exec_credential);
    std.testing.refAllDecls(klient.incluster);
    std.testing.refAllDecls(klient.list_options);
    std.testing.refAllDecls(klient.delete_options);
    std.testing.refAllDecls(klient.apply);
    std.testing.refAllDecls(klient.websocket);
    std.testing.refAllDecls(klient.exec_mod);
    std.testing.refAllDecls(klient.attach_mod);
    std.testing.refAllDecls(klient.port_forward_mod);
    std.testing.refAllDecls(klient.metrics);
    std.testing.refAllDecls(klient.auth);
    std.testing.refAllDecls(klient.proxy_fallback);
    std.testing.refAllDecls(klient.duckdb);
    std.testing.refAllDecls(klient.discovery);
    std.testing.refAllDecls(klient.protobuf);
    std.testing.refAllDecls(klient.curl_transport);
    std.testing.refAllDecls(klient.byte_queue);
    std.testing.refAllDecls(klient.list_policy);
    std.testing.refAllDecls(klient.path);
    _ = klient.tls_c_enabled;
}

test "probe: generic Informer(T) and Watcher(T) instantiate" {
    const InformerT = klient.Informer(klient.types.Pod);
    std.testing.refAllDecls(InformerT);
    _ = &InformerT.init;
    _ = &InformerT.deinit;
    _ = &InformerT.start;
    _ = &InformerT.stop;

    const WatcherT = klient.Watcher(klient.types.Pod);
    std.testing.refAllDecls(WatcherT);
    _ = &WatcherT.watchOutcome;

    const StreamingProbe = struct {
        fn streamCallback(
            _: *u8,
            _: klient.StreamResponseMeta,
            _: *std.Io.Reader,
        ) anyerror!void {}

        fn watchCallback(
            _: *u8,
            _: *klient.watch.WatchEvent(klient.types.Pod),
        ) anyerror!void {}

        fn force(
            client: *klient.K8sClient,
            watcher: *WatcherT,
            io: std.Io,
            context: *u8,
        ) anyerror!void {
            try client.streamGet(io, "/", .{}, context, streamCallback);
            _ = try watcher.watchWithContextOutcome(*u8, context, watchCallback);
        }
    };
    _ = &StreamingProbe.force;
}

test "probe: ResourceClient(T) instantiates" {
    const RC = klient.ResourceClient(klient.types.Pod);
    std.testing.refAllDecls(RC);

    const PodsRC = @FieldType(klient.Pods, "client");
    _ = &PodsRC.getProtobuf;
    _ = &PodsRC.listProtobuf;
    _ = &PodsRC.listWithOptionsProtobuf;
    _ = &PodsRC.listAllProtobuf;
    _ = &PodsRC.listAllWithOptionsProtobuf;
    _ = &PodsRC.createProtobuf;
    _ = &PodsRC.createWithOptionsProtobuf;
    _ = &PodsRC.updateProtobuf;
    _ = &PodsRC.updateWithOptionsProtobuf;
}

// refAllDecls is SHALLOW — it references a namespace's top-level decls (types/consts)
// but does NOT analyze method BODIES, which Zig compiles lazily. The streaming
// subsystem (websocket/exec/attach/port-forward) once compiled "green" while its
// method bodies used removed 0.16 APIs, because nothing forced their analysis.
// Taking the address of each public method (`_ = &T.method`) forces full semantic
// analysis of its body, so a future API break fails the build here instead of in a
// downstream consumer. See brain: zig-refalldecls-false-confidence.
test "probe: streaming subsystem method bodies compile on 0.16" {
    const ws = klient.websocket;
    _ = &ws.WebSocketClient.init;
    _ = &ws.WebSocketClient.initWithTls;
    _ = &klient.WebSocketClient.initWithTls;
    _ = &ws.WebSocketClient.deinit;
    _ = &ws.WebSocketClient.connect;
    _ = &ws.WebSocketConnection.deinit;
    _ = &ws.WebSocketConnection.sendChannel;
    _ = &ws.WebSocketConnection.receive;
    _ = &ws.WebSocketConnection.close;
    _ = &ws.buildExecPath;
    _ = &ws.buildAttachPath;
    _ = &ws.buildPortForwardPath;

    _ = &klient.exec_mod.ExecClient.exec;
    _ = &klient.exec_mod.ExecClient.execSimple;
    _ = &klient.exec_mod.ExecResult.init;
    _ = &klient.exec_mod.ExecResult.deinit;
    _ = &klient.exec_mod.ExecSession.writeStdin;
    _ = &klient.exec_mod.ExecSession.read;
    _ = &klient.exec_mod.ExecSession.resize;

    _ = &klient.attach_mod.AttachClient.attach;
    _ = &klient.attach_mod.AttachSession.deinit;
    _ = &klient.attach_mod.AttachSession.writeStdin;
    _ = &klient.attach_mod.AttachSession.read;
    _ = &klient.attach_mod.AttachSession.resize;

    _ = &klient.port_forward_mod.PortForwarder.forward;
}

// JSON serialization paths that are lazily compiled and were also using removed
// 0.16 APIs (std.json.stringify free fn, ArrayList.writer) until fixed. Force them.
test "probe: JSON serialization paths compile on 0.16" {
    _ = &klient.auth.AccessReview.canI;
    _ = &klient.apply.StrategicMergePatch.build;
    _ = &klient.apply.JsonPatch.build;
    _ = &klient.apply.ApplyHelper.apply;
    _ = &klient.crd.DynamicClient.create;
    _ = &klient.crd.DynamicClient.update;
}

// Remaining public method bodies not exercised by other tests — force them so any
// further masked 0.16/0.17 breakage fails the build here.
test "probe: remaining module method bodies compile on 0.16" {
    _ = &klient.metrics.MetricsClient.initFromDiscovery;
    _ = &klient.metrics.MetricsClient.getNodeMetrics;
    _ = &klient.metrics.MetricsClient.getNodeMetricsByName;
    _ = &klient.metrics.MetricsClient.getAllPodMetrics;
    _ = &klient.metrics.MetricsClient.getPodMetrics;
    _ = &klient.metrics.MetricsClient.getPodMetricsByName;
    _ = &klient.exec_credential.ExecConfig.deinit;
    _ = &klient.exec_credential.executeCredentialPlugin;
    _ = &klient.exec_credential.awsEksConfig;
    _ = &klient.exec_credential.azureAksConfig;
    _ = &klient.exec_credential.oidcConfig;
    _ = &klient.incluster.loadInClusterConfig;
    _ = &klient.incluster.getServiceAccountToken;
    _ = &klient.incluster.getDefaultServer;
    _ = &klient.KubeconfigParser.load;
    _ = &klient.KubeconfigParser.loadFromPaths;
    _ = &klient.DuckDbCli.init;
    _ = &klient.DuckDbCli.deinit;
    _ = &klient.DuckDbCli.query;
    _ = &klient.DuckDbCli.queryFile;
    _ = &klient.DuckDbCli.queryJson;
    _ = &klient.DuckDbCli.queryK8sListJson;
    _ = &klient.DuckDbCli.exportJsonToParquet;
}

test "probe: typed Protobuf encode/decode and parseTime" {
    const allocator = std.testing.allocator;
    _ = &klient.protobuf.parseTime;
    _ = try klient.protobuf.parseTime("2026-12-08T00:00:00Z");

    var containers = [_]klient.types.Container{
        .{
            .name = "app",
            .image = "nginx:1.27",
        },
    };
    const pod: klient.types.Pod = .{
        .metadata = .{
            .name = "probe-pod",
            .namespace = "default",
        },
        .spec = .{
            .containers = &containers,
        },
    };

    const raw = try klient.protobuf.encode(klient.types.Pod, allocator, pod);
    defer allocator.free(raw);
    try std.testing.expect(raw.len > 0);

    const type_meta: klient.protobuf.TypeMeta = if (@hasField(klient.protobuf.TypeMeta, "api_version"))
        .{ .api_version = "v1", .kind = "Pod" }
    else
        .{ .apiVersion = "v1", .kind = "Pod" };

    const unknown = try klient.protobuf.encodeUnknown(klient.types.Pod, allocator, pod, type_meta);
    defer allocator.free(unknown);
    try std.testing.expect(std.mem.startsWith(u8, unknown, "k8s\x00"));

    var decoded = try klient.protobuf.decodeUnknownOwned(klient.types.Pod, allocator, unknown);
    defer decoded.deinit();
    try std.testing.expectEqualStrings("probe-pod", decoded.value.metadata.name);
}
