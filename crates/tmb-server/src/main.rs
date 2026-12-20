//! `tmb-server` binary: S3 WAL + `.tmb` blocks behind Prometheus Remote Write/Read.

use clap::Parser;
use tmb_server::{http, s3_store, Config, S3Profile, Server};
use tracing_subscriber::fmt::format::FmtSpan;
use tracing_subscriber::EnvFilter;

#[derive(Parser, Debug)]
#[command(about = "Prometheus remote-write server over S3 `.tmb` blocks")]
struct Args {
    /// HTTP listen address. Defaults to `0.0.0.0:$PORT` when `PORT` is set (Railway), else
    /// `127.0.0.1:9099`.
    #[arg(long, env = "TMB_LISTEN", default_value = "")]
    listen: String,
    /// S3 endpoint (e.g. http://127.0.0.1:7070).
    #[arg(long, env = "TMB_S3_ENDPOINT", default_value = "http://127.0.0.1:7070")]
    endpoint: String,
    #[arg(long, env = "TMB_S3_BUCKET", default_value = "tmb-bench")]
    bucket: String,
    /// S3 access key (default matches `scripts/local-s3.sh`).
    #[arg(long, env = "AWS_ACCESS_KEY_ID", default_value = "tmbadmin")]
    access_key: String,
    /// S3 secret key.
    #[arg(long, env = "AWS_SECRET_ACCESS_KEY", default_value = "tmbsecret123")]
    secret_key: String,
    /// Key prefix of the WAL, cursor and blocks.
    #[arg(long, default_value = "tmb-server")]
    prefix: String,
    /// Group-commit interval of one shard in milliseconds.
    #[arg(long, default_value_t = 500)]
    wal_interval_ms: u64,
    /// Independent WAL shards: one group commit at a time on a single node beats splitting the
    /// same writers across shards that each sit out their commit timer (see Task 11).
    #[arg(long, default_value_t = 1)]
    wal_shards: usize,
    /// Flush the pending group early once it holds this many bytes.
    #[arg(long, default_value_t = 4 << 20)]
    wal_max_bytes: usize,
    /// Ack a write only once its fragment is on S3.
    #[arg(long, default_value_t = true, action = clap::ArgAction::Set)]
    sync_wal: bool,
    /// Seal the hot memtable into an L0 block every N seconds.
    #[arg(long, default_value_t = 30)]
    flush_interval_s: u64,
    /// ... or as soon as it holds this many samples.
    #[arg(long, default_value_t = 250_000)]
    flush_max_samples: usize,
    /// Blocks merged per compaction at each level.
    #[arg(long, env = "TMB_COMPACT_FANIN", default_value_t = 4)]
    compact_fanin: usize,
    #[arg(long, env = "TMB_COMPACT_INTERVAL_S", default_value_t = 60)]
    compact_interval_s: u64,
    /// Number of block levels (L0..L{n-1}). The top level is never compacted.
    /// Default 3 = L0→L1→L2. Set to 4 for L0→L1→L2→L3, etc.
    #[arg(long, env = "TMB_COMPACT_LEVELS", default_value_t = 3)]
    compact_levels: u8,
    /// Simulated S3 latency: `local` (raw loopback), `zonal` (3 ms + 250 MiB/s) or `regional`
    /// (25 ms + 100 MiB/s).
    #[arg(long, default_value = "local")]
    s3_profile: S3Profile,
    /// How long a catalog listing may be served from memory; `0` reads S3 on every query.
    #[arg(long, default_value_t = 1000)]
    catalog_cache_ms: u64,
    /// Bearer token required on read endpoints. Unset leaves them open.
    #[arg(long, env = "TMB_READ_TOKEN")]
    read_token: Option<String>,
    /// Bearer token required on write endpoints. Unset leaves them open.
    #[arg(long, env = "TMB_WRITE_TOKEN")]
    write_token: Option<String>,
    /// Maximum number of open block readers cached in memory (foyer LRU eviction).
    #[arg(long, env = "TMB_READER_CACHE_CAPACITY", default_value_t = 256)]
    reader_cache_capacity: usize,
}

impl From<Args> for Config {
    fn from(a: Args) -> Self {
        Self {
            listen: a.listen,
            endpoint: a.endpoint,
            bucket: a.bucket,
            prefix: a.prefix,
            wal_interval_ms: a.wal_interval_ms,
            wal_shards: a.wal_shards,
            wal_max_bytes: a.wal_max_bytes,
            sync_wal: a.sync_wal,
            flush_interval_s: a.flush_interval_s,
            flush_max_samples: a.flush_max_samples,
            compact_fanin: a.compact_fanin,
            compact_interval_s: a.compact_interval_s,
            compact_levels: a.compact_levels,
            s3_profile: a.s3_profile,
            catalog_cache_ms: a.catalog_cache_ms,
            read_token: a.read_token,
            write_token: a.write_token,
            reader_cache_capacity: a.reader_cache_capacity,
        }
    }
}

#[tokio::main]
async fn main() -> Result<(), Box<dyn std::error::Error>> {
    let mut args = Args::parse();
    if args.listen.is_empty() {
        args.listen = match std::env::var("PORT") {
            Ok(port) => format!("0.0.0.0:{port}"),
            Err(_) => "127.0.0.1:9099".into(),
        };
    }
    // Quiet unless RUST_LOG asks for more: `RUST_LOG=tmb_server=info` prints one line per flush,
    // compaction, WAL commit and request span (`=debug` adds every single S3 request).
    tracing_subscriber::fmt()
        .with_env_filter(EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("tmb_server=warn")))
        .with_span_events(FmtSpan::CLOSE)
        .with_writer(std::io::stderr)
        .init();

    let store = s3_store(&args.endpoint, &args.bucket, &args.access_key, &args.secret_key)?;
    let cfg: Config = args.into();
    let server = Server::open(store, cfg.clone()).await?;
    server.start().await;
    let listener = tokio::net::TcpListener::bind(&cfg.listen).await?;
    eprintln!(
        "tmb-server listening on http://{} (s3 {}/{}, prefix {}, profile {})",
        cfg.listen, cfg.endpoint, cfg.bucket, cfg.prefix, cfg.s3_profile
    );
    axum::serve(listener, http::router(server))
        .with_graceful_shutdown(async {
            let _ = tokio::signal::ctrl_c().await;
        })
        .await?;
    Ok(())
}
