//! Deterministic synthetic OTel/K8s metrics dataset for benchmarking.

use std::collections::BTreeMap;

use tmb_core::{AttrKey, AttrScope, MetricKind, Sample, SeriesDescriptor, Temporality};

pub const STEP_NS: i64 = 15_000_000_000;
pub const T0_NS: i64 = 1_767_225_600_000_000_000;

const METRICS: [&str; 8] = [
    "container_cpu_usage_seconds",
    "container_memory_working_set_bytes",
    "http_server_request_duration_ms",
    "http_server_requests_total",
    "node_network_receive_bytes",
    "node_filesystem_free_bytes",
    "runtime_gc_pause_ns",
    "otel_exporter_queue_size",
];

const SERVICES: u64 = 50;
const NAMESPACES: u64 = 20;
const CLUSTERS: u64 = 5;
const NODES: u64 = 200;

#[derive(Debug, Clone)]
pub struct Config {
    pub series: usize,
    pub samples_per_series: usize,
}

impl Default for Config {
    fn default() -> Self {
        Self { series: 100_000, samples_per_series: 240 }
    }
}

/// Build the descriptor for series `i`: 5 dense resource keys + 2 scope keys.
pub fn descriptor(i: u64) -> SeriesDescriptor {
    let mut attrs = BTreeMap::new();
    attrs.insert(AttrKey::new(AttrScope::Resource, "k8s.cluster.name"), format!("c{}", i % CLUSTERS));
    attrs.insert(AttrKey::new(AttrScope::Resource, "k8s.namespace.name"), format!("ns-{:02}", i % NAMESPACES));
    attrs.insert(AttrKey::new(AttrScope::Resource, "service.name"), format!("svc-{:02}", i % SERVICES));
    attrs.insert(AttrKey::new(AttrScope::Resource, "k8s.node.name"), format!("node-{:03}", i % NODES));
    attrs.insert(
        AttrKey::new(AttrScope::Resource, "k8s.pod.name"),
        format!("svc-{:02}-pod-{:07}", i % SERVICES, i),
    );
    attrs.insert(AttrKey::new(AttrScope::Scope, "otel.scope.name"), format!("lib-{}", i % 8));
    attrs.insert(AttrKey::new(AttrScope::Scope, "otel.scope.version"), format!("1.{}", i % 4));
    SeriesDescriptor {
        metric_name: METRICS[(i % 8) as usize].into(),
        unit: "1".into(),
        kind: MetricKind::Gauge,
        temporality: Temporality::Unspecified,
        is_monotonic: false,
        attrs,
    }
}

/// Generate `n` samples for series `i` with deterministic jitter.
pub fn samples(i: u64, n: usize, out: &mut Vec<Sample>) {
    out.clear();
    out.reserve(n);
    for j in 0..n as i64 {
        let jitter =
            (i.wrapping_mul(2_654_435_761).wrapping_add((j as u64).wrapping_mul(40_503)) % 1_000) as i64 * 1_000_000;
        out.push(Sample {
            timestamp_ns: T0_NS + j * STEP_NS + jitter,
            value: i as f64 * 0.5 + j as f64 * 0.25,
        });
    }
}
