# Benchmarks

Every number here was produced by `bench/run.sh` and has a raw JSON file in
`bench/results/`. Nothing in this document is estimated, and nothing is copied
from a dashboard.

## Machine

| | |
|---|---|
| Host | Apple M4, 10 cores, 16 GB RAM |
| Runtime | OrbStack, all containers on one VM |
| Database | Postgres 17 (container) |
| Broker | Kafka 7.5.0 via Zookeeper (container) |
| Commit | recorded per run in `pipeline_run_stats.commit_sha` |

Producer, consumer and database share one machine, so `processed_at - ingested_at`
is measured without clock skew. On a two-host deployment that subtraction would
need NTP and a stated skew budget.

## Method

```bash
./bench/run.sh <rate> <count> [runId]
```

1. wait for a consumer to be assigned to `logs.raw`
2. warm up with 200 events and discard that run id
3. sample consumer lag every 2 s
4. offer `count` events at `rate` events/second
5. wait for the database to stop growing (drain), cap 180 s
6. run `bench/verify.sql` against that run id
7. write one row to `pipeline_run_stats` and one JSON file to `bench/results/`

Correctness is not inferred from the absence of errors. It is the invariant:

```
gaps         = (max(seq) - min(seq) + 1) - count(distinct seq)
missing_tail = sent - max(seq)
```

`gaps > 0` means an event inside the range never landed.
`missing_tail > 0` means events were sent and never seen at all.

## Predictions (written before measuring)

Recorded so the result can falsify something rather than confirm a story.

| Offered rate | Prediction | Reasoning |
|---|---|---|
| 100 /s | keeps up, p99 under 100 ms | per-row insert is ~1 ms; one partition is not the limit yet |
| 500 /s | keeps up, lag drains, p99 climbing | consumer does JPA insert + Lucene open/commit/close per event |
| 1000 /s | lag never drains within 180 s | ~500 events/s ceiling from one commit per document |

Overall prediction: **the pipeline saturates between 500 and 1000 events/s, and
the cause is the per-event Lucene commit, not Kafka.**

## Results

Each rung is a fixed offered rate for a fixed window (30 s except where noted),
after a discarded 200-event warmup.

| Run | Rate | Window | Sent | Inserted | Gaps | Missing | p50 ms | p95 ms | p99 ms | Drain s | Peak lag |
|---|---|---|---|---|---|---|---|---|---|---|---|
| `baseline-100` | 100/s | 30 s | 3,000 | 3,000 | 0 | 0 | 7.4 | 21.4 | 26.5 | 7 | 5 |
| `baseline-500` | 500/s | 30 s | 15,000 | 15,000 | 0 | 0 | 18.4 | 35.5 | 42.0 | 6 | 27 |
| `baseline-1000` | 1,000/s | 30 s | 30,000 | 30,000 | 0 | 0 | 5,794 | 11,455 | 11,925 | 19 | 8,532 |
| `baseline-2000` | 2,000/s | 20 s | 40,000 | 40,000 | 0 | 0 | 17,538 | 33,861 | 35,304 | 43 | 25,439 |

Raw JSON: `bench/results/baseline-*.json`. Same rows live in `pipeline_run_stats`.

### Reading the cliff

The pipeline **does not lose data** at any rate tested. What it loses is latency.

- At 100/s and 500/s the consumer keeps up: peak lag is 5 and 27, p99 stays
  under 50 ms. This is a healthy pipeline.
- At 1,000/s lag rises to 8,532 and never returns to zero during the load.
  p99 latency becomes 11.9 s — the event is not slow to process, it is slow to
  be *reached*, because it waits in Kafka behind a backlog.
- At 2,000/s lag peaks at 25,439 and p99 is 35 s. Still zero loss.

The consumer's real ceiling can be derived from the two saturated runs, and the
two independent estimates agree:

```
1,000/s run: 30,000 sent, 8,532 still queued  → 21,468 processed in 30 s = 716/s
2,000/s run: 40,000 sent, 25,439 still queued → 14,561 processed in 20 s = 728/s
```

**Sustained consumer throughput ≈ 720 events/s, single partition, per-row writes.**

### Prediction vs measured

| Prediction | Outcome |
|---|---|
| 100/s keeps up, p99 < 100 ms | ✅ p99 26 ms, zero lag |
| 500/s keeps up, p99 climbing | ✅ p99 42 ms, lag 27 |
| 1000/s lag never drains | ❌ lag drained, but p99 hit 11.9 s — worse than "no drain" in a sense, because it silently degrades instead of failing |
| Saturates 500–1000/s | ✅ saturates between them |
| Cause is the per-event Lucene commit | ⚠️ **not proven.** The sink is slow; *which* part is slow was not isolated. Candidates are the JPA insert per row and opening/committing/closing an `IndexWriter` per document. Day 2 removes the first, Day 3 the second — that before/after is what attributes the cost |

The third prediction was wrong in an instructive way: I expected a hard stop, and
got graceful degradation. A single Kafka partition plus a slow consumer produces
unbounded latency rather than failure, which is worse operationally — nothing
pages, the dashboard just gets staler.

### Does the invariant actually detect loss?

A monitor that cannot fail is decoration. Verified by deleting one row from a
completed run:

```sql
delete from log_entity where run_id='falsify-test' and seq=25;
```

```
run_id        inserted min max distinct gaps
falsify-test        49   1  50       49    1
```

`gaps = 1`. The detector works.

## What I did not measure (and why)


- **Sustained 5-minute throughput.** These are 30 s rungs, enough to find the
  cliff. The 5-minute number belongs in the post-fix comparison.
- **Multi-partition behaviour.** `logs.raw` has one partition today, so partition
  skew cannot be observed yet.
- **Durability across a crash.** `kill -9` mid-load is a separate experiment
  (see `INCIDENTS.md` when it exists).
- **Search latency.** Lucene is still in-memory and rewritten per event; search
  timing is meaningless until that changes.
