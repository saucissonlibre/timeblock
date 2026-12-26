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

/// Scrape interval in milliseconds (15s). Prometheus/Cortex/Mimir convention.
/// The .tmb format is unit-agnostic (stores i64); ms is the right choice for metrics.
pub const STEP_MS: i64 = 15_000;
/// Base timestamp in milliseconds (2026-01-01T00:00:00Z).
pub const T0_MS: i64 = 1_767_225_600_000;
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

/// Deterministic hash-based noise in [0, 1). Uses xxh3 so each (series, sample)
/// pair gets independent entropy — unlike modular arithmetic which creates
/// repeating patterns that compress unrealistically well.
/// Zero-allocation: hashes the three u64s as a single 24-byte stack array.
fn noise(series: u64, sample: u64, salt: u64) -> f64 {
    let mut buf = [0u8; 24];
    buf[0..8].copy_from_slice(&series.to_le_bytes());
    buf[8..16].copy_from_slice(&sample.to_le_bytes());
    buf[16..24].copy_from_slice(&salt.to_le_bytes());
    let h = xxhash_rust::xxh3::xxh3_64(&buf);
    (h >> 11) as f64 / (1u64 << 53) as f64
}

/// Smooth random-walk component with mean reversion (Ornstein-Uhlenbeck-like).
/// Returns a value in roughly [-1, 1] that changes smoothly over time.
/// Uses hash-based increments so it's deterministic but has temporal correlation.
fn smooth_walk(series: u64, sample: u64, salt: u64, mean_reversion: f64) -> f64 {
    // Sum of decays: each past step contributes less (exponential decay).
    // This creates temporal correlation without storing state.
    let mut value = 0.0f64;
    let mut weight = 1.0f64;
    let decay = 1.0 - mean_reversion;
    // Look back up to 32 steps — enough for smooth correlation.
    let lookback = sample.min(32);
    for k in 0..lookback {
        let step_sample = sample - k;
        let increment = (noise(series, step_sample, salt) - 0.5) * 2.0;
        value += increment * weight;
        weight *= decay;
    }
    // Normalize by total weight to keep in [-1, 1] range.
    let total_weight: f64 = (0..lookback).map(|k| decay.powi(k as i32)).sum();
    if total_weight > 0.0 {
        value / total_weight
    } else {
        0.0
    }
}

/// Diurnal pattern: sinusoidal with per-series random phase and amplitude.
/// Returns a value in [-1, 1].
fn diurnal(series: u64, sample: u64, samples_per_day: f64) -> f64 {
    let phase = noise(series, 0, 100) * 2.0 * std::f64::consts::PI;
    let angle = (sample as f64 / samples_per_day) * 2.0 * std::f64::consts::PI + phase;
    angle.sin()
}

/// Round a value to `decimals` decimal places, mimicking real metric precision.
/// Real exporters report limited precision (e.g. CPU to 4 decimals, memory as
/// integer bytes). This matters for compression: .tmb's VM_DECIMAL codec can
/// scale limited-precision values to integers and delta-encode them, which is
/// far more effective than Gorilla XOR on full-precision f64 noise.
fn round_to(value: f64, decimals: u32) -> f64 {
    let scale = 10f64.powi(decimals as i32);
    (value * scale).round() / scale
}

/// Generate `n` samples for series `i` with realistic value patterns.
///
/// Each metric combines three components:
/// - **Diurnal**: daily cycle (sinusoidal, per-series phase)
/// - **Smooth walk**: temporally correlated drift (Ornstein-Uhlenbeck-like)
/// - **Fast noise**: small independent per-sample variation
///
/// Values are rounded to realistic precision per metric type (e.g. CPU to 4
/// decimals, memory as integer bytes). This mirrors real exporters and allows
/// integer-scaling codecs (VM_DECIMAL) to activate.
pub fn samples(i: u64, n: usize, total: usize, out: &mut Vec<Sample>) {
    out.clear();
    out.reserve(n);
    let cat = category_of(i, total);
    let samples_per_day = 86_400.0 / 15.0; // 15s scrape = 5760 samples/day

    // Per-series constant offsets (hash-based, fixed for the series lifetime).
    let offset_a = noise(i, 0, 200);
    let offset_b = noise(i, 0, 201);

    for j in 0..n as i64 {
        let ju = j as u64;
        // Timestamp jitter: realistic Prometheus scrape timing (milliseconds).
        // Real scrapes are scheduled at fixed intervals with small network/scheduling
        // noise (±30ms), temporally correlated — not independent random jitter.
        // The smooth component models scheduling drift (a slow period persists);
        // the fast component models per-scrape network noise.
        let jitter_smooth = smooth_walk(i, ju, 500, 0.15) * 20.0; // ±20ms correlated
        let jitter_fast = (noise(i, ju, 501) - 0.5) * 20.0; // ±10ms independent
        let jitter = (jitter_smooth + jitter_fast) as i64;
        let ts = T0_MS + j * STEP_MS + jitter;

        let diurnal_val = diurnal(i, ju, samples_per_day);
        let walk_val = smooth_walk(i, ju, 300, 0.1); // 10% mean reversion per step
        let fast_noise = noise(i, ju, 400) - 0.5; // [-0.5, 0.5]

        let base = match cat {
            Category::PodContainer => {
                if i.is_multiple_of(2) {
                    // CPU usage (cores): diurnal workload + smooth drift + noise.
                    // Range: 0.01 to ~2 cores. Counter-style cumulative CPU seconds.
                    let cpu_cores = 0.05 + offset_a * 0.5 + diurnal_val * 0.3 + walk_val * 0.2 + fast_noise * 0.02;
                    let cpu_cores = cpu_cores.max(0.001);
                    // Cumulative CPU seconds = integral of cores over time.
                    // Approximate: sum of per-step CPU usage.
                    // For simplicity, scale by sample index (monotonic counter).
                    j as f64 * cpu_cores * 15.0 + offset_b * 100.0
                } else {
                    // Memory working set (bytes): gradual changes + diurnal + noise.
                    // Step-like: grows slowly, occasional jumps (allocations).
                    let base_mb = 50.0 + offset_a * 200.0;
                    let diurnal_mb = diurnal_val * 20.0;
                    let walk_mb = walk_val * 30.0;
                    let noise_mb = fast_noise * 2.0;
                    // Occasional allocation jumps.
                    let jump = if noise(i, ju, 401) > 0.98 { noise(i, ju, 402) * 50.0 } else { 0.0 };
                    (base_mb + diurnal_mb + walk_mb + noise_mb + jump).max(1.0) * 1_000_000.0
                }
            }
            Category::ServiceHttp => {
                if i.is_multiple_of(2) {
                    // HTTP request counter: monotonic, rate follows diurnal pattern.
                    // Rate varies smoothly (diurnal + walk), counter accumulates.
                    let rate = 1.0 + offset_a * 5.0 + diurnal_val * 3.0 + walk_val * 2.0;
                    let rate = rate.max(0.1);
                    // Counter = cumulative sum. Approximate with linear * varying rate.
                    // Use integral approximation: sum of rate over time.
                    // For simplicity: base + j * avg_rate + walk contribution.
                    offset_b * 10_000.0 + j as f64 * rate + walk_val * 50.0
                } else {
                    // HTTP latency (ms): stable baseline + diurnal + occasional spikes.
                    // p99 >> p50: most values low, rare large spikes.
                    let baseline = 5.0 + offset_a * 30.0;
                    let diurnal_lat = diurnal_val * baseline * 0.3;
                    let walk_lat = walk_val * baseline * 0.2;
                    // Spike: 2% of samples have 10-100x latency.
                    let spike =
                        if noise(i, ju, 403) > 0.98 { baseline * (5.0 + noise(i, ju, 404) * 95.0) } else { 0.0 };
                    let noise_lat = fast_noise * baseline * 0.1;
                    (baseline + diurnal_lat + walk_lat + noise_lat + spike).max(0.1)
                }
            }
            Category::NodeInfra => {
                if i.is_multiple_of(2) {
                    // Network receive bytes: counter, bursty traffic.
                    // Rate follows diurnal + smooth walk (bursty).
                    let base_rate = 50_000.0 + offset_a * 500_000.0;
                    let rate = base_rate * (1.0 + diurnal_val * 0.5 + walk_val * 0.8);
                    let rate = rate.max(1000.0);
                    offset_b * 1e12 + j as f64 * rate + fast_noise * 10_000.0
                } else {
                    // Filesystem free bytes: slowly decreasing, step changes on cleanup.
                    let initial = 200e9 + offset_a * 500e9;
                    let drain_rate = 100_000.0 + offset_b * 500_000.0;
                    let walk_drain = walk_val * 200_000.0;
                    // Occasional cleanup (jump up in free space).
                    let cleanup = if noise(i, ju, 405) > 0.99 { noise(i, ju, 406) * 10e9 } else { 0.0 };
                    (initial - j as f64 * (drain_rate + walk_drain) + cleanup).max(1e9)
                }
            }
            Category::NamespaceQuota => {
                // Quota: constant for long periods, occasional step changes.
                // Uses smooth walk with high mean reversion (stays near base).
                let base_q = 1000.0 + offset_a * 10_000.0;
                let walk_q = smooth_walk(i, ju, 301, 0.5) * 500.0; // high mean reversion
                let step = if noise(i, ju, 407) > 0.998 { (noise(i, ju, 408) - 0.5) * 2000.0 } else { 0.0 };
                (base_q + walk_q + step).max(0.0)
            }
            Category::CustomApp => match i % 4 {
                0 => {
                    // GC pause (ns): mostly small, occasional large (STW pauses).
                    let base_gc = 10_000.0 + offset_a * 100_000.0;
                    let walk_gc = walk_val * base_gc * 0.3;
                    // 5% of samples are large pauses (10-100x).
                    let big_pause =
                        if noise(i, ju, 409) > 0.95 { base_gc * (10.0 + noise(i, ju, 410) * 90.0) } else { 0.0 };
                    base_gc + walk_gc + fast_noise * base_gc * 0.1 + big_pause
                }
                1 => {
                    // Queue size: random walk with mean reversion (buffer dynamics).
                    let base_q = 10.0 + offset_a * 200.0;
                    // Use stronger mean reversion for queue (stays bounded).
                    let walk_q = smooth_walk(i, ju, 302, 0.2) * base_q;
                    (base_q + walk_q + fast_noise * 5.0).max(0.0)
                }
                2 => {
                    // Business counter (orders): monotonic, rate varies by time of day.
                    let rate = 0.5 + offset_a * 3.0 + diurnal_val * 2.0 + walk_val;
                    let rate = rate.max(0.05);
                    offset_b * 50_000.0 + j as f64 * rate + fast_noise
                }
                _ => {
                    // Feature latency (ms): per-series baseline + smooth variation.
                    let baseline = 2.0 + offset_a * 50.0;
                    let walk_lat = walk_val * baseline * 0.4;
                    let diurnal_lat = diurnal_val * baseline * 0.2;
                    (baseline + walk_lat + diurnal_lat + fast_noise * baseline * 0.05).max(0.1)
                }
            },
        };
        // Round to realistic precision per metric type. Real exporters report
        // limited precision, which enables integer-scaling compression codecs.
        let value = match cat {
            Category::PodContainer => {
                if i.is_multiple_of(2) {
                    round_to(base, 4) // CPU seconds: 4 decimal places
                } else {
                    round_to(base, 0) // Memory bytes: integer
                }
            }
            Category::ServiceHttp => {
                if i.is_multiple_of(2) {
                    round_to(base, 0) // Request counter: integer
                } else {
                    round_to(base, 2) // Latency ms: 2 decimal places
                }
            }
            Category::NodeInfra => round_to(base, 0),      // Bytes: integer
            Category::NamespaceQuota => round_to(base, 0), // Quota: integer
            Category::CustomApp => match i % 4 {
                0 => round_to(base, 0), // GC pause ns: integer
                1 => round_to(base, 0), // Queue size: integer
                2 => round_to(base, 0), // Business counter: integer
                _ => round_to(base, 2), // Feature latency ms: 2 decimals
            },
        };
        out.push(Sample { timestamp_ms: ts, value });
    }
}
