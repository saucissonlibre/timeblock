//! Realistic synthetic Kubernetes observability dataset for benchmarking.
//!
//! Models a mid-size k8s cluster emitting OTel metrics at 15s scrape interval.
//! 1 hour = 240 samples per series. 50k series total across five metric categories:
//!
//! | Category        | Share | Example metrics                          | Cardinality driver     |
//! |-----------------|-------|------------------------------------------|------------------------|
//! | Pod container   | 38%   | container_cpu_usage_seconds, ...         | per-pod per-container  |
//! | Service HTTP    | 24%   | http_server_requests_total, ...          | per-pod per-route      |
//! | Node infra      | 10%   | node_network_receive_bytes, ...          | per-node per-device    |
//! | Namespace quota | 4%    | kube_namespace_quota, ...                | per-namespace per-quota|
//! | Custom / app    | 24%   | runtime_gc_pause_ns, business_orders, ...| per-service or per-pod |

use std::collections::BTreeMap;

use tmb_core::{AttrKey, AttrScope, MetricKind, Sample, SeriesDescriptor, Temporality};

pub const STEP_NS: i64 = 15_000_000_000;
pub const T0_NS: i64 = 1_767_225_600_000_000_000;
pub const SAMPLES_PER_HOUR: usize = 240;

const CLUSTERS: u64 = 3;
const NAMESPACES: u64 = 20;
const SERVICES: u64 = 80;
const NODES: u64 = 120;
const CONTAINERS_PER_POD: u64 = 2;
const ROUTES_PER_SERVICE: u64 = 6;
const METHODS: [&str; 3] = ["GET", "POST", "PUT"];
const STATUS_CODES: [&str; 4] = ["200", "201", "400", "500"];
const DEVICES_PER_NODE: u64 = 4;
const QUOTAS_PER_NS: u64 = 5;

#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub enum Category {
    PodContainer,
    ServiceHttp,
    NodeInfra,
    NamespaceQuota,
    CustomApp,
}

impl Category {
    pub fn name(self) -> &'static str {
        match self {
            Self::PodContainer => "pod-container",
            Self::ServiceHttp => "service-http",
            Self::NodeInfra => "node-infra",
            Self::NamespaceQuota => "namespace-quota",
            Self::CustomApp => "custom-app",
        }
    }
}

#[derive(Debug, Clone)]
pub struct K8sConfig {
    pub series: usize,
    pub samples_per_series: usize,
}

impl Default for K8sConfig {
    fn default() -> Self {
        Self { series: 50_000, samples_per_series: SAMPLES_PER_HOUR }
    }
}

/// Category boundaries as cumulative series counts, summing to `series`.
fn category_ranges(total: usize) -> [(Category, usize, usize); 5] {
    let pod = total * 38 / 100;
    let http = total * 24 / 100;
    let node = total * 10 / 100;
    let ns = total * 4 / 100;
    [
        (Category::PodContainer, 0, pod),
        (Category::ServiceHttp, pod, pod + http),
        (Category::NodeInfra, pod + http, pod + http + node),
        (Category::NamespaceQuota, pod + http + node, pod + http + node + ns),
        (Category::CustomApp, pod + http + node + ns, total),
    ]
}

pub fn category_of(i: u64, total: usize) -> Category {
    let idx = i as usize;
    for (cat, lo, hi) in category_ranges(total) {
        if idx >= lo && idx < hi {
            return cat;
        }
    }
    Category::CustomApp
}

fn rk(name: &str) -> AttrKey {
    AttrKey::new(AttrScope::Resource, name)
}

fn sk(name: &str) -> AttrKey {
    AttrKey::new(AttrScope::Scope, name)
}

fn pk(name: &str) -> AttrKey {
    AttrKey::new(AttrScope::DataPoint, name)
}

/// Build the descriptor for series `i` in a dataset of `total` series.
pub fn descriptor(i: u64, total: usize) -> SeriesDescriptor {
    let cat = category_of(i, total);
    let mut attrs = BTreeMap::new();
    attrs.insert(rk("k8s.cluster.name"), format!("c{}", i % CLUSTERS));

    let (metric_name, kind, temporality, is_monotonic, unit) = match cat {
        Category::PodContainer => {
            let pod_id = i / CONTAINERS_PER_POD;
            let container = i % CONTAINERS_PER_POD;
            let svc = pod_id % SERVICES;
            attrs.insert(rk("k8s.namespace.name"), format!("ns-{:02}", pod_id % NAMESPACES));
            attrs.insert(rk("service.name"), format!("svc-{:03}", svc));
            attrs.insert(rk("k8s.node.name"), format!("node-{:03}", pod_id % NODES));
            attrs.insert(rk("k8s.pod.name"), format!("svc-{:03}-pod-{:05}", svc, pod_id));
            attrs.insert(rk("k8s.container.name"), format!("container-{}", container));
            attrs.insert(sk("otel.scope.name"), "container-runtime".into());
            attrs.insert(sk("otel.scope.version"), "1.2.0".into());
            let metric =
                if i.is_multiple_of(2) { "container_cpu_usage_seconds" } else { "container_memory_working_set_bytes" };
            (metric, MetricKind::Gauge, Temporality::Unspecified, false, "1")
        }
        Category::ServiceHttp => {
            let pod_id = i / (ROUTES_PER_SERVICE * METHODS.len() as u64);
            let remainder = i % (ROUTES_PER_SERVICE * METHODS.len() as u64);
            let route = remainder / METHODS.len() as u64;
            let method = METHODS[(remainder % METHODS.len() as u64) as usize];
            let svc = pod_id % SERVICES;
            attrs.insert(rk("k8s.namespace.name"), format!("ns-{:02}", pod_id % NAMESPACES));
            attrs.insert(rk("service.name"), format!("svc-{:03}", svc));
            attrs.insert(rk("k8s.node.name"), format!("node-{:03}", pod_id % NODES));
            attrs.insert(rk("k8s.pod.name"), format!("svc-{:03}-pod-{:05}", svc, pod_id));
            attrs.insert(pk("http.route"), format!("/api/v1/resource-{}", route));
            attrs.insert(pk("http.method"), method.into());
            attrs.insert(pk("http.status_code"), STATUS_CODES[(i % 4) as usize].into());
            attrs.insert(sk("otel.scope.name"), "http-server".into());
            attrs.insert(sk("otel.scope.version"), "2.0.1".into());
            let metric =
                if i.is_multiple_of(2) { "http_server_requests_total" } else { "http_server_request_duration_ms" };
            let kind = if i.is_multiple_of(2) { MetricKind::Sum } else { MetricKind::Gauge };
            let tempo = if i.is_multiple_of(2) { Temporality::Cumulative } else { Temporality::Unspecified };
            (metric, kind, tempo, i.is_multiple_of(2), "ms")
        }
        Category::NodeInfra => {
            let node_id = i / DEVICES_PER_NODE;
            let device = i % DEVICES_PER_NODE;
            attrs.insert(rk("k8s.node.name"), format!("node-{:03}", node_id % NODES));
            attrs.insert(rk("k8s.namespace.name"), "kube-system".into());
            attrs.insert(rk("service.name"), "node-exporter".into());
            attrs.insert(rk("device"), format!("eth{}", device));
            attrs.insert(sk("otel.scope.name"), "node-exporter".into());
            attrs.insert(sk("otel.scope.version"), "1.5.0".into());
            let metric = if i.is_multiple_of(2) { "node_network_receive_bytes" } else { "node_filesystem_free_bytes" };
            (metric, MetricKind::Gauge, Temporality::Unspecified, false, "bytes")
        }
        Category::NamespaceQuota => {
            let ns_id = i / QUOTAS_PER_NS;
            let quota = i % QUOTAS_PER_NS;
            attrs.insert(rk("k8s.namespace.name"), format!("ns-{:02}", ns_id % NAMESPACES));
            attrs.insert(rk("service.name"), "kube-state-metrics".into());
            attrs.insert(rk("quota.name"), format!("quota-{}", quota));
            attrs.insert(sk("otel.scope.name"), "kube-state-metrics".into());
            attrs.insert(sk("otel.scope.version"), "2.10.0".into());
            ("kube_namespace_quota", MetricKind::Gauge, Temporality::Unspecified, false, "1")
        }
        Category::CustomApp => {
            let pod_id = i / 4;
            let svc = pod_id % SERVICES;
            attrs.insert(rk("k8s.namespace.name"), format!("ns-{:02}", pod_id % NAMESPACES));
            attrs.insert(rk("service.name"), format!("svc-{:03}", svc));
            attrs.insert(rk("k8s.node.name"), format!("node-{:03}", pod_id % NODES));
            attrs.insert(rk("k8s.pod.name"), format!("svc-{:03}-pod-{:05}", svc, pod_id));
            attrs.insert(sk("otel.scope.name"), format!("lib-{}", i % 8));
            attrs.insert(sk("otel.scope.version"), format!("1.{}", i % 4));
            match i % 4 {
                0 => {
                    attrs.insert(pk("gc.type"), "young".into());
                    ("runtime_gc_pause_ns", MetricKind::Gauge, Temporality::Unspecified, false, "ns")
                }
                1 => ("otel_exporter_queue_size", MetricKind::Gauge, Temporality::Unspecified, false, "1"),
                2 => {
                    attrs.insert(pk("order.type"), if i % 8 == 2 { "standard" } else { "express" }.into());
                    ("business_orders_total", MetricKind::Sum, Temporality::Cumulative, true, "1")
                }
                _ => {
                    attrs.insert(pk("feature.flag"), format!("flag-{}", i % 16));
                    ("custom_feature_latency_ms", MetricKind::Gauge, Temporality::Unspecified, false, "ms")
                }
            }
        }
    };

    SeriesDescriptor { metric_name: metric_name.into(), unit: unit.into(), kind, temporality, is_monotonic, attrs }
}

/// Generate `n` samples for series `i` with deterministic, realistic value patterns.
pub fn samples(i: u64, n: usize, total: usize, out: &mut Vec<Sample>) {
    out.clear();
    out.reserve(n);
    let cat = category_of(i, total);
    for j in 0..n as i64 {
        let jitter =
            (i.wrapping_mul(2_654_435_761).wrapping_add((j as u64).wrapping_mul(40_503)) % 1_000) as i64 * 1_000_000;
        let ts = T0_NS + j * STEP_NS + jitter;
        let base = match cat {
            Category::PodContainer => {
                if i.is_multiple_of(2) {
                    // CPU seconds: slowly increasing counter-like gauge
                    0.001 * (i % 100) as f64 + j as f64 * 0.015 + ((i * 7 + j as u64 * 3) % 10) as f64 * 0.001
                } else {
                    // Memory bytes: diurnal pattern with noise
                    let day_phase = (j as f64 / 240.0) * 2.0 * std::f64::consts::PI;
                    50_000_000.0
                        + (i % 50) as f64 * 1_000_000.0
                        + day_phase.sin() * 10_000_000.0
                        + ((i * 13 + j as u64 * 7) % 100) as f64 * 100_000.0
                }
            }
            Category::ServiceHttp => {
                if i.is_multiple_of(2) {
                    // Request counter: monotonically increasing
                    (i % 1000) as f64 * 100.0 + j as f64 * (1.0 + (i % 5) as f64)
                } else {
                    // Latency: mostly stable with occasional spikes
                    let spike = if (i.wrapping_add(j as u64 * 31)).is_multiple_of(97) { 500.0 } else { 0.0 };
                    20.0 + (i % 30) as f64 + ((i * 17 + j as u64 * 11) % 20) as f64 * 0.5 + spike
                }
            }
            Category::NodeInfra => {
                if i.is_multiple_of(2) {
                    // Network bytes: counter
                    (i % 200) as f64 * 1_000_000.0 + j as f64 * 50_000.0
                } else {
                    // Filesystem free: slowly decreasing
                    500_000_000_000.0 - (i % 100) as f64 * 1_000_000_000.0 - j as f64 * 100_000.0
                }
            }
            Category::NamespaceQuota => {
                // Quota: mostly constant, occasional change
                1000.0 + (i % 20) as f64 * 100.0 + if j % 80 == 0 { 50.0 } else { 0.0 }
            }
            Category::CustomApp => match i % 4 {
                0 => 100_000.0 + ((i * 19 + j as u64 * 23) % 500) as f64 * 1_000.0,
                1 => 50.0 + ((i * 7 + j as u64 * 3) % 200) as f64,
                2 => (i % 500) as f64 * 10.0 + j as f64 * 2.0,
                _ => 5.0 + ((i * 31 + j as u64 * 17) % 100) as f64 * 0.1,
            },
        };
        out.push(Sample { timestamp_ns: ts, value: base });
    }
}

/// All distinct attribute keys across the dataset, sorted.
pub fn all_attr_keys(total: usize) -> Vec<AttrKey> {
    let mut keys = std::collections::BTreeSet::new();
    for i in 0..total as u64 {
        for k in descriptor(i, total).attrs.keys() {
            keys.insert(k.clone());
        }
    }
    keys.into_iter().collect()
}
