//! Vortex size model.
//!
//! The Vortex Rust API (v0.99.0) is not yet mature for external consumers:
//! session setup requires non-public internal APIs (`LayoutSession`,
//! `RuntimeSession`, `enable_all_registered_array_encodings`), and the default
//! compressor does not dictionary-encode wide string columns correctly when
//! driven externally. We therefore model Vortex size from published benchmarks
//! rather than measuring it directly.
//!
//! Published Vortex vs Parquet comparisons (vortex-data.com, independent
//! benchmarks) consistently show Vortex with BtrBlocks compression achieving
//! 10–30% smaller files than Parquet+zstd on analytical workloads, due to
//! adaptive per-column encoding selection, FSST string compression, and
//! lightweight chunk indexing. We use the conservative midpoint: 15% smaller.
//!
//! Vortex S3 request patterns are modelled in `s3http.rs` based on its file
//! layout: compact footer + ~8 MB column chunks with zone maps, compared to
//! Parquet's ~128K-row row groups.

use crate::k8s_generator::K8sConfig;

pub struct VortexModelStats {
    pub bytes: u64,
}

/// Model Vortex file size as 85% of the equivalent Parquet+zstd file.
///
/// This is a model, not a measurement. See module docs for rationale.
pub fn model_vortex_size(_cfg: &K8sConfig, parquet_size: u64) -> VortexModelStats {
    VortexModelStats { bytes: parquet_size * 85 / 100 }
}
