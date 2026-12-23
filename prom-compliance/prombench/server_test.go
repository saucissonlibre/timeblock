package prombench

import (
	"encoding/json"
	"testing"
)

// The server emits per-level block counts as the `blocks_by_level` array (index = level), not as
// l0/l1/l2_blocks scalars. This test pins that wire shape so a future stats refactor fails here,
// in a unit test, instead of surfacing as "no .tmb block on S3 yet: N flushes, 0 L0, 0 L1" at the
// end of a full compliance run.
func TestStatsUnmarshalBlocksByLevel(t *testing.T) {
	body := []byte(`{
		"ready": true,
		"hot_samples": 0,
		"flushing_samples": 0,
		"blocks": [{"id": 7, "level": 1, "num_series": 3, "num_samples": 42, "metrics": 2}],
		"blocks_by_level": [5, 3, 1],
		"wal_shards": 8,
		"wal": {"next_seq": 11, "fragments_written": 9, "compacted_through_seq": 4, "fragments": 2, "shards": []},
		"s3": {"profile": "local", "get": {"calls": 1, "p50_ms": 0.1, "p95_ms": 0.2}, "put": {"calls": 2, "p50_ms": 0.3, "p95_ms": 0.4}, "head": {"calls": 0, "p50_ms": 0, "p95_ms": 0}},
		"write_requests": 6,
		"samples_written": 100,
		"read_requests": 2,
		"flushes": 5,
		"compactions": 2,
		"sync_wal": true
	}`)
	var stats Stats
	if err := json.Unmarshal(body, &stats); err != nil {
		t.Fatalf("unmarshal: %v", err)
	}
	if stats.L0Blocks != 5 || stats.L1Blocks != 3 || stats.L2Blocks != 1 {
		t.Errorf("block counts from blocks_by_level: got %d L0 + %d L1 + %d L2, want 5 + 3 + 1",
			stats.L0Blocks, stats.L1Blocks, stats.L2Blocks)
	}
	if stats.Flushes != 5 || stats.SamplesWritten != 100 || !stats.SyncWal || stats.WalShards != 8 {
		t.Errorf("scalar fields: %+v", stats)
	}
	if stats.Wal.NextSeq != 11 || stats.Wal.FragmentsWritten != 9 {
		t.Errorf("wal fields: %+v", stats.Wal)
	}
	if len(stats.Blocks) != 1 || stats.Blocks[0].ID != 7 || stats.Blocks[0].Level != 1 {
		t.Errorf("blocks: %+v", stats.Blocks)
	}
}

// A short `blocks_by_level` (fewer configured levels) must not panic and must leave the missing
// levels at zero; a legacy scalar-only payload keeps working for older servers.
func TestStatsUnmarshalLevelEdgeCases(t *testing.T) {
	var short Stats
	if err := json.Unmarshal([]byte(`{"blocks_by_level": [2]}`), &short); err != nil {
		t.Fatalf("short array: %v", err)
	}
	if short.L0Blocks != 2 || short.L1Blocks != 0 || short.L2Blocks != 0 {
		t.Errorf("short array: got %d L0 + %d L1 + %d L2, want 2 + 0 + 0",
			short.L0Blocks, short.L1Blocks, short.L2Blocks)
	}

	var legacy Stats
	if err := json.Unmarshal([]byte(`{"l0_blocks": 4, "l1_blocks": 2, "l2_blocks": 1}`), &legacy); err != nil {
		t.Fatalf("legacy scalars: %v", err)
	}
	if legacy.L0Blocks != 4 || legacy.L1Blocks != 2 || legacy.L2Blocks != 1 {
		t.Errorf("legacy scalars: got %d L0 + %d L1 + %d L2, want 4 + 2 + 1",
			legacy.L0Blocks, legacy.L1Blocks, legacy.L2Blocks)
	}
}
