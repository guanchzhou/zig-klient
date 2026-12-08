/// Zig Kubernetes Client Library
///
/// A Kubernetes client library for Zig, providing:
/// - Typed CRUD on 73 Kubernetes resource types across 19 API groups (through 1.37)
/// - Bearer token and exec credential authentication (plus mTLS, insecure_skip_verify, and server_name when built with -Dh2=true)
/// - Retry logic with exponential backoff
/// - Watch API for real-time resource updates
/// - Thread-safe connection pooling
/// - Custom Resource Definitions (CRD) support
/// - WebSocket operations (exec, attach, port-forward)
///
/// Example usage:
/// ```zig
/// const klient = @import("klient");
///
/// var client = try klient.K8sClient.init(allocator, io, .{
///     .server = "https://api.k8s.example.com",
///     .token = "your-bearer-token",
/// });
/// defer client.deinit();
///
/// // List all pods
/// var pods = klient.Pods.init(&client);
/// const pods = try pods.client.listAll();
/// ```
const std = @import("std");

/// Configure standard library options
/// Keep library log output quiet by default; callers that want klient's logs
/// can override std_options in their own root module.
pub const std_options = .{
    .log_level = .err,
};

// Core K8s client
const client = @import("k8s/client.zig");
pub const K8sClient = client.K8sClient;
pub const StreamGetOptions = client.StreamGetOptions;
pub const StreamResponseMeta = client.StreamResponseMeta;
pub const resource_registry = @import("k8s/resource_registry.zig");

// Request-path and header validation applied by every path builder
pub const path = @import("k8s/path.zig");
pub const validatePathSegment = path.validatePathSegment;

// Proxy fallback for TLS limitations
pub const proxy_fallback = @import("k8s/proxy_fallback.zig");
pub const connectWithFallback = proxy_fallback.connectWithFallback;
pub const isProxyRunning = proxy_fallback.isProxyRunning;
pub const getProxyUrl = proxy_fallback.getProxyUrl;

// Type definitions — re-exported at top level for convenience (klient.Pod, klient.Service, etc.)
// For organized access by API group, use klient.types.core, klient.types.apps, etc.
pub const types = @import("k8s/types.zig");
pub const ObjectMeta = types.ObjectMeta;
pub const Pod = types.Pod;
pub const Deployment = types.Deployment;
pub const Service = types.Service;
pub const ConfigMap = types.ConfigMap;
pub const Secret = types.Secret;
pub const Namespace = types.Namespace;
pub const Node = types.Node;
pub const ReplicaSet = types.ReplicaSet;
pub const StatefulSet = types.StatefulSet;
pub const DaemonSet = types.DaemonSet;
pub const Job = types.Job;
pub const CronJob = types.CronJob;
pub const PersistentVolume = types.PersistentVolume;
pub const PersistentVolumeClaim = types.PersistentVolumeClaim;
pub const ServiceAccount = types.ServiceAccount;
pub const Role = types.Role;
pub const RoleBinding = types.RoleBinding;
pub const ClusterRole = types.ClusterRole;
pub const ClusterRoleBinding = types.ClusterRoleBinding;
pub const NetworkPolicy = types.NetworkPolicy;
pub const IPAddress = types.IPAddress;
pub const ServiceCIDR = types.ServiceCIDR;
pub const HorizontalPodAutoscaler = types.HorizontalPodAutoscaler;
pub const StorageClass = types.StorageClass;
pub const ResourceQuota = types.ResourceQuota;
pub const LimitRange = types.LimitRange;
pub const PodDisruptionBudget = types.PodDisruptionBudget;
pub const IngressClass = types.IngressClass;
pub const Endpoints = types.Endpoints;
pub const EndpointSlice = types.EndpointSlice;
pub const Event = types.Event;
pub const ReplicationController = types.ReplicationController;
pub const PodTemplate = types.PodTemplate;
pub const ControllerRevision = types.ControllerRevision;
pub const Lease = types.Lease;
pub const PriorityClass = types.PriorityClass;
pub const Binding = types.Binding;
pub const ComponentStatus = types.ComponentStatus;
pub const VolumeAttachment = types.VolumeAttachment;
pub const CSIDriver = types.CSIDriver;
pub const CSINode = types.CSINode;
pub const CSIStorageCapacity = types.CSIStorageCapacity;
pub const CertificateSigningRequest = types.CertificateSigningRequest;
pub const ClusterTrustBundle = types.ClusterTrustBundle;
pub const PodCertificateRequest = types.PodCertificateRequest;
pub const ValidatingWebhookConfiguration = types.ValidatingWebhookConfiguration;
pub const MutatingWebhookConfiguration = types.MutatingWebhookConfiguration;
pub const ValidatingAdmissionPolicy = types.ValidatingAdmissionPolicy;
pub const ValidatingAdmissionPolicyBinding = types.ValidatingAdmissionPolicyBinding;
pub const MutatingAdmissionPolicy = types.MutatingAdmissionPolicy;
pub const MutatingAdmissionPolicyBinding = types.MutatingAdmissionPolicyBinding;
pub const APIService = types.APIService;
pub const FlowSchema = types.FlowSchema;
pub const PriorityLevelConfiguration = types.PriorityLevelConfiguration;
pub const RuntimeClass = types.RuntimeClass;
pub const GatewayClass = types.GatewayClass;
pub const Gateway = types.Gateway;
pub const HTTPRoute = types.HTTPRoute;
pub const GRPCRoute = types.GRPCRoute;
pub const ReferenceGrant = types.ReferenceGrant;
pub const TCPRoute = types.TCPRoute;
pub const TLSRoute = types.TLSRoute;
pub const UDPRoute = types.UDPRoute;
pub const BackendTLSPolicy = types.BackendTLSPolicy;
pub const ListenerSet = types.ListenerSet;
pub const ResourceClaim = types.ResourceClaim;
pub const ResourceClaimTemplate = types.ResourceClaimTemplate;
pub const ResourceSlice = types.ResourceSlice;
pub const DeviceClass = types.DeviceClass;
pub const DeviceTaint = types.DeviceTaint;
pub const DeviceTaintSelector = types.DeviceTaintSelector;
pub const DeviceTaintRule = types.DeviceTaintRule;
pub const VolumeAttributesClass = types.VolumeAttributesClass;
pub const StorageVersionMigration = types.StorageVersionMigration;

// RBAC helper types
pub const PolicyRule = types.PolicyRule;
pub const RoleRef = types.RoleRef;
pub const Subject = types.Subject;

// Resource clients — all unified in resources.zig (no more final_resources.zig)
pub const resources = @import("k8s/resources.zig");
pub const ResourceClient = resources.ResourceClient;
pub const SimpleResource = resources.SimpleResource;
pub const Pods = resources.Pods;
pub const LogOptions = resources.Pods.LogOptions;
pub const Deployments = resources.Deployments;
pub const Services = resources.Services;
pub const ConfigMaps = resources.ConfigMaps;
pub const Secrets = resources.Secrets;
pub const Namespaces = resources.Namespaces;
pub const Nodes = resources.Nodes;
pub const ReplicaSets = resources.ReplicaSets;
pub const StatefulSets = resources.StatefulSets;
pub const DaemonSets = resources.DaemonSets;
pub const Jobs = resources.Jobs;
pub const CronJobs = resources.CronJobs;
pub const PersistentVolumes = resources.PersistentVolumes;
pub const PersistentVolumeClaims = resources.PersistentVolumeClaims;
pub const Ingresses = resources.Ingresses;
pub const ServiceAccounts = resources.ServiceAccounts;
pub const Roles = resources.Roles;
pub const RoleBindings = resources.RoleBindings;
pub const ClusterRoles = resources.ClusterRoles;
pub const ClusterRoleBindings = resources.ClusterRoleBindings;
pub const NetworkPolicies = resources.NetworkPolicies;
pub const IPAddresses = resources.IPAddresses;
pub const ServiceCIDRs = resources.ServiceCIDRs;
pub const HorizontalPodAutoscalers = resources.HorizontalPodAutoscalers;
pub const StorageClasses = resources.StorageClasses;
pub const ResourceQuotas = resources.ResourceQuotas;
pub const LimitRanges = resources.LimitRanges;
pub const PodDisruptionBudgets = resources.PodDisruptionBudgets;
pub const IngressClasses = resources.IngressClasses;
pub const EndpointsClient = resources.EndpointsClient;
pub const EndpointSlices = resources.EndpointSlices;
pub const Events = resources.Events;
pub const ReplicationControllers = resources.ReplicationControllers;
pub const PodTemplates = resources.PodTemplates;
pub const ControllerRevisions = resources.ControllerRevisions;
pub const Leases = resources.Leases;
pub const PriorityClasses = resources.PriorityClasses;
pub const Bindings = resources.Bindings;
pub const ComponentStatuses = resources.ComponentStatuses;
pub const VolumeAttachments = resources.VolumeAttachments;
pub const CSIDrivers = resources.CSIDrivers;
pub const CSINodes = resources.CSINodes;
pub const CSIStorageCapacities = resources.CSIStorageCapacities;
pub const CertificateSigningRequests = resources.CertificateSigningRequests;
pub const ClusterTrustBundles = resources.ClusterTrustBundles;
pub const PodCertificateRequests = resources.PodCertificateRequests;
pub const ValidatingWebhookConfigurations = resources.ValidatingWebhookConfigurations;
pub const MutatingWebhookConfigurations = resources.MutatingWebhookConfigurations;
pub const ValidatingAdmissionPolicies = resources.ValidatingAdmissionPolicies;
pub const ValidatingAdmissionPolicyBindings = resources.ValidatingAdmissionPolicyBindings;
pub const MutatingAdmissionPolicies = resources.MutatingAdmissionPolicies;
pub const MutatingAdmissionPolicyBindings = resources.MutatingAdmissionPolicyBindings;
pub const APIServices = resources.APIServices;
pub const FlowSchemas = resources.FlowSchemas;
pub const PriorityLevelConfigurations = resources.PriorityLevelConfigurations;
pub const RuntimeClasses = resources.RuntimeClasses;
pub const StorageVersionMigrations = resources.StorageVersionMigrations;
pub const GatewayClasses = resources.GatewayClasses;
pub const Gateways = resources.Gateways;
pub const HTTPRoutes = resources.HTTPRoutes;
pub const GRPCRoutes = resources.GRPCRoutes;
pub const ReferenceGrants = resources.ReferenceGrants;
pub const TCPRoutes = resources.TCPRoutes;
pub const TLSRoutes = resources.TLSRoutes;
pub const UDPRoutes = resources.UDPRoutes;
pub const BackendTLSPolicies = resources.BackendTLSPolicies;
pub const ListenerSets = resources.ListenerSets;
pub const ResourceClaims = resources.ResourceClaims;
pub const ResourceClaimTemplates = resources.ResourceClaimTemplates;
pub const ResourceSlices = resources.ResourceSlices;
pub const DeviceClasses = resources.DeviceClasses;
pub const DeviceTaintRules = resources.DeviceTaintRules;
pub const VolumeAttributesClasses = resources.VolumeAttributesClasses;

// Advanced features
pub const retry = @import("k8s/retry.zig");
pub const RetryConfig = retry.RetryConfig;
pub const defaultConfig = retry.defaultConfig;
pub const aggressiveConfig = retry.aggressiveConfig;
pub const conservativeConfig = retry.conservativeConfig;

pub const watch = @import("k8s/watch.zig");
pub const protobuf = @import("k8s/protobuf.zig");
pub const byte_queue = @import("k8s/byte_queue.zig");
pub const list_policy = @import("k8s/list_policy.zig");
pub const discovery = @import("k8s/discovery.zig");
pub const Discovery = discovery.Discovery;
pub const Watcher = watch.Watcher;
pub const Informer = watch.Informer;
pub const WatchOptions = watch.WatchOptions;
pub const WatchOutcome = watch.WatchOutcome;
pub const WatchErrorDetail = watch.WatchErrorDetail;

pub const tls = @import("k8s/tls.zig");
pub const TlsConfig = tls.TlsConfig;
pub const curl_transport = @import("k8s/curl_transport.zig");
pub const tls_c_enabled: bool = curl_transport.enabled;

pub const crd = @import("k8s/crd.zig");
pub const CRDInfo = crd.CRDInfo;
pub const DynamicClient = crd.DynamicClient;

// Predefined CRDs
pub const CertManagerCertificate = crd.CertManagerCertificate;
pub const IstioVirtualService = crd.IstioVirtualService;
pub const PrometheusServiceMonitor = crd.PrometheusServiceMonitor;
pub const ArgoRollout = crd.ArgoRollout;
pub const KnativeService = crd.KnativeService;

// Authentication
pub const exec_credential = @import("k8s/exec_credential.zig");
pub const ExecCredential = exec_credential.ExecCredential;
pub const awsEksConfig = exec_credential.awsEksConfig;
pub const gcpGkeConfig = exec_credential.gcpGkeConfig;
pub const azureAksConfig = exec_credential.azureAksConfig;

// Kubeconfig parsing (direct YAML parsing, no kubectl required)
const kubeconfig_yaml = @import("k8s/kubeconfig_yaml.zig");
pub const KubeconfigParser = kubeconfig_yaml.KubeconfigParser;
pub const Kubeconfig = kubeconfig_yaml.Kubeconfig;

// In-cluster configuration
pub const incluster = @import("k8s/incluster_config.zig");
pub const InClusterConfig = incluster.InClusterConfig;
pub const loadInClusterConfig = incluster.loadInClusterConfig;
pub const isInCluster = incluster.isInCluster;

// List options for filtering and pagination
pub const list_options = @import("k8s/list_options.zig");
pub const ListOptions = list_options.ListOptions;
pub const LabelSelector = list_options.LabelSelector;
pub const FieldSelector = list_options.FieldSelector;

// Delete, create, and update options
pub const delete_options = @import("k8s/delete_options.zig");
pub const DeleteOptions = delete_options.DeleteOptions;
pub const CreateOptions = delete_options.CreateOptions;
pub const UpdateOptions = delete_options.UpdateOptions;
pub const PropagationPolicy = delete_options.PropagationPolicy;
pub const FieldValidation = delete_options.FieldValidation;

// Server-side apply and patch options
pub const apply = @import("k8s/apply.zig");
pub const ApplyOptions = apply.ApplyOptions;
pub const PatchOptions = apply.PatchOptions;
pub const PatchType = apply.PatchType;
pub const ApplyHelper = apply.ApplyHelper;
pub const JsonPatch = apply.JsonPatch;
pub const StrategicMergePatch = apply.StrategicMergePatch;

// WebSocket operations (pod exec, attach, port-forward)
pub const websocket = @import("k8s/websocket_client.zig");
pub const WebSocketClient = websocket.WebSocketClient;
pub const WebSocketConnection = websocket.WebSocketConnection;
pub const Channel = websocket.Channel;
pub const Subprotocol = websocket.Subprotocol;

pub const exec_mod = @import("k8s/exec.zig");
pub const ExecClient = exec_mod.ExecClient;
pub const ExecOptions = exec_mod.ExecOptions;
pub const ExecResult = exec_mod.ExecResult;
pub const ExecSession = exec_mod.ExecSession;

pub const attach_mod = @import("k8s/attach.zig");
pub const AttachClient = attach_mod.AttachClient;
pub const AttachOptions = attach_mod.AttachOptions;
pub const AttachSession = attach_mod.AttachSession;

pub const port_forward_mod = @import("k8s/port_forward.zig");
pub const PortForwarder = port_forward_mod.PortForwarder;
pub const PortForwardOptions = port_forward_mod.PortForwardOptions;
pub const PortMapping = port_forward_mod.PortMapping;
pub const ForwardSession = port_forward_mod.ForwardSession;

// Helper functions for WebSocket path building (re-exported from websocket_client.zig)
pub const buildExecPath = websocket.buildExecPath;
pub const buildAttachPath = websocket.buildAttachPath;
pub const buildPortForwardPath = websocket.buildPortForwardPath;

// Metrics Server API. Default pin is metrics.k8s.io/v1beta1; initFromDiscovery
// selects v1 only when THIS cluster's /apis prefers it.
pub const metrics = @import("k8s/metrics.zig");
pub const MetricsClient = metrics.MetricsClient;
pub const PodMetrics = metrics.PodMetrics;
pub const NodeMetrics = metrics.NodeMetrics;
pub const ContainerMetrics = metrics.ContainerMetrics;

// RBAC authorization checks (SelfSubjectAccessReview)
pub const auth = @import("k8s/auth.zig");
pub const AccessReview = auth.AccessReview;

// DuckDB CLI analytics over exported K8s snapshots and typed resource slices
pub const duckdb = @import("k8s/duckdb.zig");
pub const DuckDbCli = duckdb.DuckDbCli;

// Version information
/// Library version. MUST be kept in step with `.version` in build.zig.zon --
/// there is no compile-time link between the two, and this copy had drifted three
/// releases behind (it still read 0.1.0-alpha at 0.4.0).
pub const version = .{
    .major = 0,
    .minor = 10,
    .patch = 0,
    .pre_release = @as(?[]const u8, null),
};

pub fn versionString() []const u8 {
    return "0.10.0";
}

test {
    std.testing.refAllDecls(@This());
}
