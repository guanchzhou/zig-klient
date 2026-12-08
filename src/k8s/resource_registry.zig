/// Comptime resource registry — single source of truth for K8s resource metadata.
///
/// This replaces the 51+ hand-written wrapper structs that each hardcoded
/// api_path, resource name, and scope. Adding a new resource is now a single
/// table entry instead of a new struct + init() + optional list() override.
const std = @import("std");
const types = @import("types.zig");

pub const Scope = enum {
    namespaced,
    cluster,
};

pub const ResourceMeta = struct {
    api_path: []const u8,
    resource_name: []const u8,
    scope: Scope,
    kind: []const u8 = "",

    pub fn apiVersion(self: ResourceMeta) []const u8 {
        if (std.mem.eql(u8, self.api_path, "/api/v1")) return "v1";
        if (std.mem.startsWith(u8, self.api_path, "/apis/")) return self.api_path["/apis/".len..];
        return "";
    }
};

/// Comptime lookup: given a K8s resource type, return its API metadata.
pub fn metaFor(comptime T: type) ResourceMeta {
    const table = .{
        // Core API v1
        .{ types.Pod, "/api/v1", "pods", Scope.namespaced, "Pod" },
        .{ types.Service, "/api/v1", "services", Scope.namespaced, "Service" },
        .{ types.ConfigMap, "/api/v1", "configmaps", Scope.namespaced, "ConfigMap" },
        .{ types.Secret, "/api/v1", "secrets", Scope.namespaced, "Secret" },
        .{ types.Namespace, "/api/v1", "namespaces", Scope.cluster, "Namespace" },
        .{ types.Node, "/api/v1", "nodes", Scope.cluster, "Node" },
        .{ types.PersistentVolume, "/api/v1", "persistentvolumes", Scope.cluster, "PersistentVolume" },
        .{ types.PersistentVolumeClaim, "/api/v1", "persistentvolumeclaims", Scope.namespaced, "PersistentVolumeClaim" },
        .{ types.ServiceAccount, "/api/v1", "serviceaccounts", Scope.namespaced, "ServiceAccount" },
        .{ types.Endpoints, "/api/v1", "endpoints", Scope.namespaced, "Endpoints" },
        .{ types.Event, "/api/v1", "events", Scope.namespaced, "Event" },
        .{ types.ResourceQuota, "/api/v1", "resourcequotas", Scope.namespaced, "ResourceQuota" },
        .{ types.LimitRange, "/api/v1", "limitranges", Scope.namespaced, "LimitRange" },
        .{ types.ReplicationController, "/api/v1", "replicationcontrollers", Scope.namespaced, "ReplicationController" },
        .{ types.PodTemplate, "/api/v1", "podtemplates", Scope.namespaced, "PodTemplate" },
        .{ types.Binding, "/api/v1", "bindings", Scope.namespaced, "Binding" },
        .{ types.ComponentStatus, "/api/v1", "componentstatuses", Scope.cluster, "ComponentStatus" },

        // Apps v1
        .{ types.Deployment, "/apis/apps/v1", "deployments", Scope.namespaced, "Deployment" },
        .{ types.StatefulSet, "/apis/apps/v1", "statefulsets", Scope.namespaced, "StatefulSet" },
        .{ types.DaemonSet, "/apis/apps/v1", "daemonsets", Scope.namespaced, "DaemonSet" },
        .{ types.ReplicaSet, "/apis/apps/v1", "replicasets", Scope.namespaced, "ReplicaSet" },
        .{ types.ControllerRevision, "/apis/apps/v1", "controllerrevisions", Scope.namespaced, "ControllerRevision" },

        // Batch v1
        .{ types.Job, "/apis/batch/v1", "jobs", Scope.namespaced, "Job" },
        .{ types.CronJob, "/apis/batch/v1", "cronjobs", Scope.namespaced, "CronJob" },

        // RBAC
        .{ types.Role, "/apis/rbac.authorization.k8s.io/v1", "roles", Scope.namespaced, "Role" },
        .{ types.RoleBinding, "/apis/rbac.authorization.k8s.io/v1", "rolebindings", Scope.namespaced, "RoleBinding" },
        .{ types.ClusterRole, "/apis/rbac.authorization.k8s.io/v1", "clusterroles", Scope.cluster, "ClusterRole" },
        .{ types.ClusterRoleBinding, "/apis/rbac.authorization.k8s.io/v1", "clusterrolebindings", Scope.cluster, "ClusterRoleBinding" },

        // Networking
        .{ types.Ingress, "/apis/networking.k8s.io/v1", "ingresses", Scope.namespaced, "Ingress" },
        .{ types.NetworkPolicy, "/apis/networking.k8s.io/v1", "networkpolicies", Scope.namespaced, "NetworkPolicy" },
        .{ types.IPAddress, "/apis/networking.k8s.io/v1", "ipaddresses", Scope.cluster, "IPAddress" },
        .{ types.ServiceCIDR, "/apis/networking.k8s.io/v1", "servicecidrs", Scope.cluster, "ServiceCIDR" },
        .{ types.IngressClass, "/apis/networking.k8s.io/v1", "ingressclasses", Scope.cluster, "IngressClass" },

        // Storage
        .{ types.StorageClass, "/apis/storage.k8s.io/v1", "storageclasses", Scope.cluster, "StorageClass" },
        .{ types.VolumeAttachment, "/apis/storage.k8s.io/v1", "volumeattachments", Scope.cluster, "VolumeAttachment" },
        .{ types.CSIDriver, "/apis/storage.k8s.io/v1", "csidrivers", Scope.cluster, "CSIDriver" },
        .{ types.CSINode, "/apis/storage.k8s.io/v1", "csinodes", Scope.cluster, "CSINode" },
        .{ types.CSIStorageCapacity, "/apis/storage.k8s.io/v1", "csistoragecapacities", Scope.namespaced, "CSIStorageCapacity" },
        .{ types.VolumeAttributesClass, "/apis/storage.k8s.io/v1", "volumeattributesclasses", Scope.cluster, "VolumeAttributesClass" },

        // Autoscaling
        .{ types.HorizontalPodAutoscaler, "/apis/autoscaling/v2", "horizontalpodautoscalers", Scope.namespaced, "HorizontalPodAutoscaler" },

        // Policy
        .{ types.PodDisruptionBudget, "/apis/policy/v1", "poddisruptionbudgets", Scope.namespaced, "PodDisruptionBudget" },

        // Discovery
        .{ types.EndpointSlice, "/apis/discovery.k8s.io/v1", "endpointslices", Scope.namespaced, "EndpointSlice" },

        // Coordination
        .{ types.Lease, "/apis/coordination.k8s.io/v1", "leases", Scope.namespaced, "Lease" },

        // Scheduling
        .{ types.PriorityClass, "/apis/scheduling.k8s.io/v1", "priorityclasses", Scope.cluster, "PriorityClass" },

        // Certificates
        .{ types.CertificateSigningRequest, "/apis/certificates.k8s.io/v1", "certificatesigningrequests", Scope.cluster, "CertificateSigningRequest" },
        .{ types.ClusterTrustBundle, "/apis/certificates.k8s.io/v1", "clustertrustbundles", Scope.cluster, "ClusterTrustBundle" },
        .{ types.PodCertificateRequest, "/apis/certificates.k8s.io/v1", "podcertificaterequests", Scope.namespaced, "PodCertificateRequest" },

        // Admission
        .{ types.ValidatingWebhookConfiguration, "/apis/admissionregistration.k8s.io/v1", "validatingwebhookconfigurations", Scope.cluster, "ValidatingWebhookConfiguration" },
        .{ types.MutatingWebhookConfiguration, "/apis/admissionregistration.k8s.io/v1", "mutatingwebhookconfigurations", Scope.cluster, "MutatingWebhookConfiguration" },
        .{ types.ValidatingAdmissionPolicy, "/apis/admissionregistration.k8s.io/v1", "validatingadmissionpolicies", Scope.cluster, "ValidatingAdmissionPolicy" },
        .{ types.ValidatingAdmissionPolicyBinding, "/apis/admissionregistration.k8s.io/v1", "validatingadmissionpolicybindings", Scope.cluster, "ValidatingAdmissionPolicyBinding" },
        .{ types.MutatingAdmissionPolicy, "/apis/admissionregistration.k8s.io/v1", "mutatingadmissionpolicies", Scope.cluster, "MutatingAdmissionPolicy" },
        .{ types.MutatingAdmissionPolicyBinding, "/apis/admissionregistration.k8s.io/v1", "mutatingadmissionpolicybindings", Scope.cluster, "MutatingAdmissionPolicyBinding" },

        // API Registration
        .{ types.APIService, "/apis/apiregistration.k8s.io/v1", "apiservices", Scope.cluster, "APIService" },

        // Flow Control
        .{ types.FlowSchema, "/apis/flowcontrol.apiserver.k8s.io/v1", "flowschemas", Scope.cluster, "FlowSchema" },
        .{ types.PriorityLevelConfiguration, "/apis/flowcontrol.apiserver.k8s.io/v1", "prioritylevelconfigurations", Scope.cluster, "PriorityLevelConfiguration" },

        // Node
        .{ types.RuntimeClass, "/apis/node.k8s.io/v1", "runtimeclasses", Scope.cluster, "RuntimeClass" },

        // Gateway API
        .{ types.GatewayClass, "/apis/gateway.networking.k8s.io/v1", "gatewayclasses", Scope.cluster, "GatewayClass" },
        .{ types.Gateway, "/apis/gateway.networking.k8s.io/v1", "gateways", Scope.namespaced, "Gateway" },
        .{ types.HTTPRoute, "/apis/gateway.networking.k8s.io/v1", "httproutes", Scope.namespaced, "HTTPRoute" },
        .{ types.GRPCRoute, "/apis/gateway.networking.k8s.io/v1", "grpcroutes", Scope.namespaced, "GRPCRoute" },
        .{ types.ReferenceGrant, "/apis/gateway.networking.k8s.io/v1beta1", "referencegrants", Scope.namespaced, "ReferenceGrant" },
        // ReferenceGrant stays on v1beta1 deliberately: Gateway API v1.6.1 serves both
        // v1 and v1beta1, and v1beta1 is still the STORAGE version. Bumping would be
        // churn, not a fix.
        .{ types.TCPRoute, "/apis/gateway.networking.k8s.io/v1", "tcproutes", Scope.namespaced, "TCPRoute" },
        .{ types.TLSRoute, "/apis/gateway.networking.k8s.io/v1", "tlsroutes", Scope.namespaced, "TLSRoute" },
        .{ types.UDPRoute, "/apis/gateway.networking.k8s.io/v1", "udproutes", Scope.namespaced, "UDPRoute" },
        .{ types.BackendTLSPolicy, "/apis/gateway.networking.k8s.io/v1", "backendtlspolicies", Scope.namespaced, "BackendTLSPolicy" },
        .{ types.ListenerSet, "/apis/gateway.networking.k8s.io/v1", "listenersets", Scope.namespaced, "ListenerSet" },

        // Dynamic Resource Allocation — already on v1 (GA 1.34). resource.k8s.io/v1beta1
        // is deprecated; kubernetes#137924 stops serving it in **1.41** (unsupported in
        // 1.38). Either event is a no-op for this table.
        .{ types.ResourceClaim, "/apis/resource.k8s.io/v1", "resourceclaims", Scope.namespaced, "ResourceClaim" },
        .{ types.ResourceClaimTemplate, "/apis/resource.k8s.io/v1", "resourceclaimtemplates", Scope.namespaced, "ResourceClaimTemplate" },
        .{ types.ResourceSlice, "/apis/resource.k8s.io/v1", "resourceslices", Scope.cluster, "ResourceSlice" },
        .{ types.DeviceClass, "/apis/resource.k8s.io/v1", "deviceclasses", Scope.cluster, "DeviceClass" },
        .{ types.DeviceTaintRule, "/apis/resource.k8s.io/v1", "devicetaintrules", Scope.cluster, "DeviceTaintRule" },

        // Storage Migration — v1 GA in 1.37; v1beta1 is deprecated, removal targeted 1.40
        .{ types.StorageVersionMigration, "/apis/storagemigration.k8s.io/v1", "storageversionmigrations", Scope.cluster, "StorageVersionMigration" },
    };

    inline for (table) |entry| {
        if (entry[0] == T) {
            return .{
                .api_path = entry[1],
                .resource_name = entry[2],
                .scope = entry[3],
                .kind = entry[4],
            };
        }
    }
    @compileError("Unknown resource type: " ++ @typeName(T) ++ ". Register it in resource_registry.zig.");
}
