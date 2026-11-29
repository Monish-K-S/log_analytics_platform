# `log_analytics_platform` — The Scaling Chapter
### Executable plan for turning a working demo into measured, defensible engineering evidence

**Companion to:** `PROJECT_UPGRADE_PLAYBOOK.md` (Part 1)
**Owner:** Monish · final-year, Bengaluru, interview season
**Repo audited at commit:** `af61406` ("updated docker config", 2026-10-29) — 31 commits, 653 lines of Java
**Dev machine:** Apple M4, 10 cores, 16 GB RAM, OrbStack (10 CPU / 8 GB allocated)
**Published benchmark box (decided below):** GitHub-hosted `ubuntu-latest`, public repo = **4 vCPU / 16 GB**, so any stranger can reproduce the number
**Effort:** 6 day-blocks (≈5–7 h each) — compressible to 10 days at 3 h/day (§9.2). **Not a rewrite.** No new services.

**Progress (updated 2026-11-29):**
- [x] Infra stack runs via `docker compose up -d`
- [x] Both apps containerized (multi-stage Dockerfiles, non-root) behind `profiles: ["apps"]`
- [x] `docker compose --profile apps up -d --build` verified end-to-end (producer → Kafka → consumer → Postgres)
- [x] Grafana dashboard rebuilt manually (summary gauges, top services, level pie, recent logs) — not yet provisioned as files
- [ ] Day 1 measurement fields (`seq` / `eventId` / `runId` / `processedAt`), Flyway, `LoadRunner`, `bench/run.sh`
- [ ] Baseline measured and recorded in `BENCHMARK.md`

---

## 0. How to use this document

Read §1 and §2 first — they set the target. Then execute §4 top to bottom; every item has an exact artifact and a commit message you can paste. §5 is the part that actually wins interviews (the failures). If you are behind schedule, use the cut list in §9.3 instead of inventing scope.

**One rule that overrides everything:** no number goes into a README, resume, or this document unless `bench/run.sh` produced it and the raw output is committed under `bench/results/`. Predicted numbers (§3.4) are labelled predictions and get replaced by measurements — including when the measurement is embarrassing.

---

## 1. What the repo actually is (verified, not assumed)

I cloned and read every Java file, both `application.properties`, the compose file, and the full commit history. The code is genuinely well-shaped for a portfolio piece (clean layering, real Kafka consumer, real Lucene usage, real Compose infra). It is **not** a toy. What it is missing is *measurement* and *a durability story*.

### 1.1 Evidence table

| # | Evidence (exact location) | Implication | Severity |
|---|---|---|---|
| 1 | `processing-engine/.../service/LuceneIndexService.java:33` — `new ByteBuffersDirectory()`, and `indexLog()` does `new IndexWriter(directory, config)` → `addDocument` → `writer.close()` **per event** | The index is **in-memory only** (lost on restart) **and** every event pays writer-open + commit + close. Restart the consumer and `/search` returns nothing while `/logs` returns 50 000 rows. | **Critical** |
| 2 | `LogEvent.java` — no `eventId`, no `seq`, no timestamps beyond event time | Loss and duplication are **unmeasurable**, and `LogEntity` uses `@GeneratedValue(strategy = IDENTITY)` so DB ids are not a usable sequence proxy. There is no frozen invariant to test. | **Critical** |
| 3 | `LogAnalyticsService.processLog()` → `logRepository.save(logEntity)` (one transaction/row) + `LuceneIndexService.indexLog()` per message | Single-message processing path. This is the throughput ceiling. | **Critical** |
| 4 | `processing-engine/.../resources/application.properties` — `spring.jpa.show-sql=true`, `ddl-auto=update` | Row-by-row SQL logging on the hot path; schema is whatever Hibernate hallucinated. No migration history. | High |
| 5 | `docker/docker-compose.yml` — no topic creation, no `KAFKA_NUM_PARTITIONS` | `logs.raw` auto-creates with **1 partition**. `@KafkaListener` has no `concurrency`. You physically cannot scale consumers. | High |
| 6 | `producer-service/.../service/KafkaProducerService.java` — `send("logs.raw", logEvent.getService(), logEvent)` | Only 4 distinct keys (4 services). Even after adding partitions, at most 4 partitions can ever be active. | High |
| 7 | `producer-service/.../generator/LogGenerator.java` — `@Scheduled(fixedRate = 2000)` | Ingestion is 0.5 events/s by design. Feature demo, not a workload. | Medium |
| 8 | No error handler, no DLQ, no `@Transactional`, no retry policy anywhere | Spring Kafka's default `DefaultErrorHandler` retries ~10× then **logs and skips**. A short Postgres outage silently drops events and the pipeline keeps looking healthy. | High |
| 9 | `LogAnalyticsService` — `HashMap` `levelCounts`/`serviceCounts` mutated by the consumer thread, read by Tomcat threads; anomaly check divides by **lifetime** totals | Two real defects: (a) unsynchronised `HashMap` resize under concurrent read/write → corrupted counts / rare spin loop; (b) the 40 %-error-rate rule is mathematically unreachable after a few minutes because the denominator only grows. The existing test passes only because it feeds 5 ERROR out of 5 total. | High |
| 10 | `LogController.java` — `findByLevel` / `findByService` / `findByTimestampAfter` return **unbounded** `List<>` | At 5 000 msg/s, `/logs/level/ERROR` is a heap bomb. Also no `ORDER BY` index. | Medium |
| 11 | `LuceneIndexService.searchLogs()` — `DirectoryReader.open(directory)` **per request**, `TopDocs(10)` hardcoded, raw `QueryParser` on user input, no exception handling | Reader-open per request is the p99 killer; `?query=foo:` → `ParseException` → HTTP 500 leaking Lucene internals; no total-hit count, no pagination. | Medium |
| 12 | `LogController.getHealth()` — hardcoded `"database":"UP","kafka":"UP"` | The health endpoint can only ever say UP. A reviewer who notices this distrusts everything else in the README. | Medium (cheap fix, disproportionate trust cost) |
| 13 | `README.md` claims "**Fully Dockerized architecture**", "Multi-service orchestration", "Production-style local deployment" | Commit `af61406` **deleted** `producer-service/Dockerfile` and `processing-engine/Dockerfile` and pointed both apps at `localhost`. The claim is now false. | Medium |
| 14 | `docker/docker-compose.yml` — Grafana with no `provisioning/` mount | Dashboards live only on your laptop. A stranger who runs `docker compose up` gets an empty Grafana, so the screenshots in the README are unreproducible. | Medium |
| 15 | `.github/` absent; 3 tests total (`LogAnalyticsServiceTest` ×2 + one empty context test) | No CI badge, no regression net, nothing that a recruiter can see running. | Medium |
| 16 | GitHub metadata: **no description, no topics, no license, 0 stars** | Recruiters scan profile pages. An undescribed repo reads as abandoned. 10-minute fix, permanent effect. | Low, high ROI |

### 1.2 What is genuinely good (protect it)

- `docker-compose.yml` already configures **dual listeners** (`INTERNAL://kafka:29092`, `EXTERNAL://localhost:9092`). That is a deliberate, correct piece of infrastructure thinking — it is exactly what you need to bring app containers back in without breaking host-run development. Nobody junior writes that. Keep it and explain it.
- The API surface is broad and coherent (11 endpoints, aggregated metrics, anomaly endpoint, Swagger). The *shape* is right; only the internals need work.
- Commit messages are narrative and dated. The playbook is right that recruiters read these. Keep the habit; upgrade the content to carry numbers (§4.9).

### 1.3 Blameless diagnosis (one paragraph, keep this for your walkthrough)

> I built the pipeline feature-first: every capability works end-to-end and I never put a single message through it faster than 0.5/s. Nothing was *wrong* in the sense of broken — it was unmeasured. The scaling chapter is me putting 200 000 events through it, discovering that three specific things (per-row JPA writes, a Lucene writer opened and committed per document, and a one-partition topic with one consumer thread) made it cap out in the low hundreds of messages per second, and then fixing each one with numbers before and after. Along the way I found two correctness bugs — duplicate rows after a consumer kill and a search index that evaporates on restart — and one logic bug in my own anomaly detector that meant it could never fire after warm-up.

---

## 2. The statement you are buying

### 2.1 End state (what a stranger sees in 10 minutes)

1. `git clone && docker compose --profile apps up -d` → Kafka (KRaft), Postgres, Grafana **with provisioned dashboards**, producer, processing engine. No manual steps.
2. `./bench/run.sh 5000` → generates load with stamped `seq`/`event_id`, samples consumer lag, kills the consumer mid-flight, restarts it, then asserts the invariant and prints a table.
3. `BENCHMARK.md` shows baseline → +batch writes → +partitioned consumers → +NRT search, with the hardware line and a `run_id` pointing at committed raw JSON for every row.
4. `INCIDENTS.md` documents the three failures I hit, with the actual SQL output and log lines.
5. CI is green (25+ tests) and a nightly job re-runs the whole load+kill+verify loop so the numbers can never silently rot.
6. README top line: live numbers, one lag chart, one architecture diagram, and a 90-second screen recording of the kill test.

### 2.2 The resume bullets you are working toward

Fill the brackets **only** with measured values. Two bullets, ≤40 words each:

> **Real-Time Log Analytics Pipeline** — Java 21 · Spring Boot 3 · Kafka · Postgres · Lucene
> - Raised end-to-end ingestion from **[XXX]** to **[X,XXX]** msg/s on a 4 vCPU box by replacing per-row JPA writes with idempotent batched `INSERT ... ON CONFLICT`, re-keying and partitioning the topic (1→8) with 3 concurrent batch consumers, and rewriting Lucene writes to a single long-lived writer over an on-disk index.
> - Cut p99 ingest→queryable latency from **[X.X s]** to **[XXX ms]** and p95 search over **[X]M** indexed events to **[XX ms]**; proved zero loss and zero duplicates across mid-load `kill -9` via a `seq`-gap invariant that runs in CI on every push and nightly under load.

*Why the multiple will be smaller than the playbook's "80×":* the playbook assumed a 30 msg/s baseline. Your real baseline will be in the hundreds (both per-doc Lucene writes and `IDENTITY`-keyed JPA inserts are slow but not that slow). **A 12–25× improvement that survives cross-examination beats an 80× that dies the moment someone asks how you measured the baseline.** Never inflate the "before".

### 2.3 The one-sentence version (cold DMs, LinkedIn)

> I built a Kafka → Postgres + Lucene log pipeline in Java and then had to fix it: it capped at **[XXX]** msg/s, so I found and fixed the three bottlenecks, and now it does **[X,XXX]** msg/s with zero loss or duplicates when you kill the consumer mid-load — the invariant test runs in CI. Repo: [link]

---

## 3. Measurement protocol (Day 1 — before you touch logic)

### 3.1 The five metrics (definitions, so they can't drift)

| Metric | Definition | Instrument |
|---|---|---|
| **Sustained throughput** | Highest offered rate held for **5 minutes** at which consumer lag returns to **< 1 000 within 60 s** after load stops — no loss, no duplicates | `kafka-consumer-groups --describe` sampled every 2 s |
| **Consumer lag** | `LogEndOffset − committedOffset` per partition, sampled over time; report the **curve**, not the peak | same sampler → `bench/results/lag-<run>.csv` |
| **End-to-end latency** | `processed_at − ingested_at`, both stamped on the same machine; report **p50/p95/p99** via `percentile_cont`. Never the average. | SQL + `pipeline_run_stats` |
| **Durability** | `count(*) = max(seq) − min(seq) + 1` **and** `count(*) = count(DISTINCT seq)` per `run_id` after a kill | `bench/verify.sql` |
| **Search latency / freshness** | `/search` p50/p95/p99 at 20 results over N indexed docs (k6); freshness = `now() − max(processed_at)` | k6 + Grafana stat panel |

**Clock caveat to state out loud in the README:** producer, consumer and load generator share one physical clock (same host, or one OrbStack VM on one host), so `processed_at − ingested_at` has no clock-skew term. In a real multi-machine deployment you would need NTP/PTP and would report skew separately. Saying this unprompted is worth more than the number itself.

**Durability settings frozen for the whole chapter:** Postgres defaults, i.e. `synchronous_commit=on`, `fsync=on`. Do **not** "gain" throughput by disabling fsync — the entire claim is about durability. Note this in `BENCHMARK.md`; it preempts the obvious attack.

### 3.2 The invariant that makes correctness testable

Add three fields to `LogEvent`: `eventId` (UUID), `seq` (long), `runId` (string). The load generator stamps `seq` from one `AtomicLong` starting at 1 for a fresh `runId`. Kafka may reorder records — that's fine, **gaps in `seq` can only come from loss**, and repeats can only come from duplicate delivery, because assignment is gap-free by construction.

```sql
-- bench/verify.sql  (run: psql -f bench/verify.sql -v run="'run-123'")
SELECT count(*)                                   AS rows,
       count(DISTINCT seq)                        AS distinct_seq,
       max(seq) - min(seq) + 1                    AS expected_range,
       count(*) = max(seq) - min(seq) + 1         AS no_loss,
       count(*) = count(DISTINCT seq)             AS no_dupes
FROM logs WHERE run_id = :run;
```

Lucene must agree with Postgres once the index catches up (bounded by the refresh interval):

```
GET /search?query=run_id:run-123&size=1   →  totalHits == rows          (both stores consistent)
GET /search/count?runId=run-123          →  same number
```

Expose `totalHits` from `/search` (see §4.6) — you cannot assert index/DB agreement without a count, and today's endpoint can't even tell you how many results exist.

### 3.3 Workload generation — two generators, two different jobs

**Generator A — `LoadRunner` in `producer-service` (your own, stamps the invariant).** Activated by env (`LOADGEN=1`), a `CommandLineRunner` that replaces `@Scheduled` generation with a target-rate loop:

```java
// producer-service/.../bench/LoadRunner.java  (sketch — ~60 lines)
@ConditionalOnProperty(name = "app.loadgen.enabled", havingValue = "true")
@Component
public class LoadRunner implements ApplicationRunner {
    private final AtomicLong seq = new AtomicLong(0);
    private final String runId = System.getenv().getOrDefault("RUN_ID", "run-" + Instant.now().toEpochMilli());

    public void run(ApplicationArguments a) throws Exception {
        int rate = envInt("RATE", 1000), threads = envInt("PRODUCER_THREADS", 4);
        long total = envLong("TOTAL", rate * 300L);          // 5 min at target rate
        ExecutorService pool = Executors.newFixedThreadPool(threads);
        for (int t = 0; t < threads; t++) {
            pool.submit(() -> {
                // each thread: assign seq, stamp ingestedAt, send, pace to rate/threads
                while (sent.get() < total) { sendOne(); pace(); }
            });
        }
        pool.shutdown(); pool.awaitTermination(30, MINUTES);
        // print achieved produce rate + this generator's own measured ceiling
    }
    private LogEvent sendOne() {
        LogEvent e = new LogEvent();
        e.setSeq(seq.incrementAndGet());          // gap-free assignment, single AtomicLong
        e.setEventId(UUID.randomUUID().toString());
        e.setRunId(runId);
        e.setIngestedAt(LocalDateTime.now());     // BEFORE send
        ... // service/level/message/host from a 200-line corpus, not a 4-line array
        kafka.send(TOPIC, e.getService() + ":" + e.getHost(), e);
    }
}
```

Build the message corpus from **200+ realistic log lines with a realistic level distribution** (≈78 % INFO / 12 % DEBUG / 8 % WARN / 2 % ERROR). Random 4-message corpora with 25 % ERROR make every analytics number meaningless.

**Generator B — `kafka-producer-perf-test.sh` (already inside the Kafka container).** Use it only to establish the broker ceiling, i.e. to prove *your* generator is not the bottleneck:

```bash
docker compose exec kafka /usr/bin/kafka-producer-perf-test \
  --topic logs.raw --num-records 2000000 --record-size 300 --throughput -1 \
  --producer-props bootstrap.servers=localhost:9092 acks=1
```

Report that number once as "broker accepts ≈ N msg/s; my pipeline does M — the pipeline, not Kafka, is the wall." That single sentence pre-empts the most common interview follow-up.

> **Do not** use `--payload-file` for the integrity runs: it picks payloads at random, so `seq` would not be gap-free and the invariant becomes unusable. Generator A exists precisely because the invariant needs deterministic stamping.

### 3.4 Prediction table (fill this in, then falsify it)

Writing down predictions before measuring is how you find out whether you understand your own system. Replace with measured values; keep the prediction column in `BENCHMARK.md` — a model that was wrong and got corrected reads as competence, not weakness.

| Stage | Predicted sustained | Predicted p99 e2e | Reasoning |
|---|---|---|---|
| Baseline (HEAD `af61406`) | **200–600 msg/s** | 2–10 s and diverging | 1–3 ms Lucene open+commit+close per doc, plus per-row JPA insert with SQL logging; one consumer thread |
| + batched idempotent writes | 3 000–8 000 msg/s | 0.3–1.5 s | one multi-row insert per ~1 000 events; removes ~90 % of round trips |
| + 8 partitions, concurrency 3, producer tuning | 6 000–15 000 msg/s | 0.2–0.8 s | near-linear until Postgres WAL fsync becomes the wall |
| Search, 1 M docs | p95 20–80 ms | — | on-disk index + NRT searcher; the old code re-opened the whole index per request |

If the baseline comes in **below 100 msg/s**, check first: Docker VM resource allocation (OrbStack → Settings → CPU/Memory; give it ≥6 cores / 8 GB), `System.out.println` contention from `printAnalytics()` every 10 s, and JVM warm-up (discard the first 30 s of every run).

---

## 4. The fix ladder — one commit per step, before/after numbers in each message

Order matters: each step's measurement is only interpretable if the previous step is already in place. **Commit after every numbered item**, run a 60 s measurement at the target rate, paste the table row into the commit body.

### 4.1 (P0-0) Make it runnable and reproducible — 45 min, zero logic

| Action | Detail |
|---|---|
| Start Docker | OrbStack daemon is currently **down** (`docker info` fails). Start it, then set the VM to ≥6 cores / 8 GB and **record it** — bench numbers on a laptop are only meaningful with the VM's allocation stated. |
| Bring back Dockerfiles | `af61406` deleted them. Two multi-stage files, `eclipse-temurin:21-jdk` → `21-jre`. Needed anyway: the CI kill-test and `docker compose up` reproduction both require app containers. The dual-listener config you already wrote was designed for exactly this. |
| Compose `--profile apps` | Put `producer-service` + `processing-engine` behind a profile so plain `docker compose up -d` stays infra-only for fast local dev. Point app containers at `kafka:29092` / `postgres:5432` (env var, not a hardcoded `localhost`). |
| Makefile | `make up`, `make test`, `make bench RATE=5000`, `make verify`, `make down`. Reviewers read Makefiles. |
| `.gitignore` | Add `bench/results/*.raw`, `*.hprof`, `!bench/results/*.json` (JSONs are evidence — commit them). |
| LICENSE | MIT. `brd-agent` has one; this repo doesn't. Missing licence = "can't legally use this". |

**Commit:** `chore: reproducible stack — Dockerfiles back for both services (apps profile), Makefile, MIT licence`

### 4.2 (P0-1) Schema + migration + measurement fields — half day

Deliverables:
- `processing-engine/src/main/resources/db/migration/V1__baseline.sql` with the full table, plus `V2__pipeline_run_stats.sql`.
- `LogEvent` gains `eventId`, `seq`, `runId`, `ingestedAt`.
- `LogEntity` gains the same plus `processedAt`; rename columns so SQL reads cleanly (`@Column(name = "event_time")` for `timestamp`).
- `application.properties`: `ddl-auto=validate`, **delete `show-sql=true`**, add `spring.flyway.enabled=true`, `logging.level.root=WARN`, and the pgjdbc flag `reWriteBatchedInserts=true` in the datasource URL.
- Add `LogRepository extends JpaRepository` → also `StatRepository` for `pipeline_run_stats`.

```sql
-- V1__baseline.sql
CREATE TABLE logs (
  id           bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  event_id     uuid        NOT NULL,
  seq          bigint      NOT NULL,
  run_id       text        NOT NULL,
  event_time   timestamptz NOT NULL,
  ingested_at  timestamptz NOT NULL,
  processed_at timestamptz NOT NULL,
  service      text        NOT NULL,
  level        text        NOT NULL,
  message      text        NOT NULL,
  host         text        NOT NULL,
  CONSTRAINT logs_event_id_key UNIQUE (event_id)   -- the whole duplicate-suppression mechanism
);
CREATE INDEX logs_run_seq_idx      ON logs (run_id, seq);
CREATE INDEX logs_time_idx         ON logs (event_time DESC);
CREATE INDEX logs_level_time_idx   ON logs (level, event_time DESC);
CREATE INDEX logs_service_time_idx ON logs (service, event_time DESC);
```

> **Note the migration risk:** the current DB was created by `ddl-auto=update`, so `V1` is a *baseline* on a dirty schema. Either drop the volume (`docker compose down -v` — acceptable, it is log data) or write `V1` defensively with `IF NOT EXISTS`. Choose one, and say which in the commit message; silent drift here is how people end up with "works on my machine" migrations forever.

**Deliberate measurement design in this schema:** `pipeline_run_stats` is written by `bench/run.sh` at the end of each run (produced, inserted, dupes_suppressed, p50/p95/p99, wall time, commit SHA, hardware). `BENCHMARK.md` and the Grafana dashboard then read *from the same table*. That is what makes the rule "every number comes from the script" mechanically true instead of aspirational:

```sql
CREATE TABLE pipeline_run_stats (
  id bigint GENERATED BY DEFAULT AS IDENTITY PRIMARY KEY,
  run_id text UNIQUE NOT NULL, stage text NOT NULL, commit_sha text NOT NULL,
  offered_rate int NOT NULL, produced bigint NOT NULL, inserted bigint NOT NULL,
  dupes_suppressed bigint NOT NULL, lost bigint NOT NULL,
  lag_end bigint, drain_seconds numeric(10,2),
  p50_ms numeric(10,3), p95_ms numeric(10,3), p99_ms numeric(10,3),
  search_docs bigint, search_p95_ms numeric(10,3),
  hardware text NOT NULL, finished_at timestamptz NOT NULL DEFAULT now()
);
```

**Commit:** `feat(schema): Flyway baseline + seq/event_id/run_id and processed_at (measurement fields); ddl-auto=validate, show-sql off`
**Baseline row goes into `BENCHMARK.md` in this same commit** — ugly numbers included.

### 4.3 (P0-2) Batched, idempotent writes — the biggest single win

**Design decision: no custom buffer queue.** A `@KafkaListener(batch = "true")` already hands you up to `max.poll.records` events in one call, so you get 500–1 000-row batches under load with zero bespoke concurrency, no flush timer, and no unbounded queue to OOM on. The playbook suggests a `LinkedBlockingQueue` + 200 ms flush; that is **strictly more code and more failure modes** for the same throughput. Take the batch listener; if you later want a lower latency floor under light load, tune `fetch.max.wait.ms` instead of writing a buffer.

```java
// processing-engine/.../consumer/LogConsumer.java
@KafkaListener(topics = "${app.topic.raw}", batch = "true",
               concurrency = "${app.consumer.concurrency:3}",
               containerFactory = "batchListenerFactory")
public void onBatch(List<ConsumerRecord<String, LogEvent>> records, Acknowledgment ack) {
    long t0 = System.nanoTime();
    int inserted = logWriter.writeBatch(records);   // throws on real failure -> error handler
    metrics.recordBatch(records.size(), inserted, System.nanoTime() - t0);
    ack.acknowledge();                              // commit offset ONLY after durability
}
```

```java
// processing-engine/.../persistence/LogWriter.java  (JdbcTemplate, not JPA — see tradeoff below)
private static final String INSERT = """
    INSERT INTO logs (event_id, seq, run_id, event_time, ingested_at, processed_at,
                      service, level, message, host)
    VALUES (?::uuid, ?, ?, ?, ?, now(), ?, ?, ?, ?)
    ON CONFLICT (event_id) DO NOTHING
    """;

public int writeBatch(List<ConsumerRecord<String, LogEvent>> records) {
    int[] res = jdbc.batchUpdate(INSERT, new BatchPreparedStatementSetter() { /* ... */ });
    int inserted = 0, dupes = 0;
    for (int r : res) { if (r > 0) inserted++; else dupes++; }   // 0 = conflicted
    metrics.dupesSuppressed(dupes);                              // first-class metric, not noise
    return inserted;
}
```

**Why `JdbcTemplate` and not Hibernate on the write path** (write this paragraph in the README — it is exactly the kind of reasoning that separates a finisher from a feature-builder):
1. Hibernate **cannot batch inserts** with `GenerationType.IDENTITY` (it must round-trip for the generated key), so the current `save()` design blocks batching at the ORM level.
2. `ON CONFLICT DO NOTHING` is not expressible in JPQL/Hibernate without native queries, and it is the mechanism that makes crash-recovery safe.
3. This path needs no managed entities, no dirty checking, no first-level cache. JPA stays for the read APIs where it earns its keep.

**Config (processing-engine):**

```properties
spring.kafka.listener.ack-mode=manual
spring.kafka.consumer.max-poll-records=1000
spring.kafka.consumer.fetch-min-bytes=1048576
spring.kafka.consumer.fetch-max-wait=100ms
spring.kafka.consumer.max-poll-interval-ms=300000
app.consumer.concurrency=3
spring.datasource.hikari.maximum-pool-size=12
# datasource url gains: ?reWriteBatchedInserts=true
```

`reWriteBatchedInserts=true` makes pgjdbc collapse a JDBC batch into **one multi-row `INSERT`** instead of N round trips — on its own it is often a 5–10× difference. Verify it, don't assume it: check `pg_stat_statements`/`pg_stat_database` for the statement count, or log batch sizes. This is the single best "small config, large effect" detail in the whole plan.

**Ack protocol (the crux — memorise this):** consume → batch insert with `ON CONFLICT` → **on success** commit offsets → on failure throw so the error handler retries. Crash before commit ⇒ reprocessing ⇒ duplicates ⇒ suppressed by the unique `event_id`. Delivery is at-least-once; the *effect* is exactly-once. That sentence is the answer to a dozen different interview questions.

**Backpressure:** set `max.poll.interval.ms=300000` and let a sustaining overload simply increase lag and leave offsets uncommitted. Because apply is idempotent, this is safe and self-healing. An unbounded in-memory queue is not — it converts overload into OOM.

**Commit:** `perf(consumer): batched idempotent INSERT..ON CONFLICT via JdbcTemplate + manual ack after durable write — sustained 400→X msg/s, p99 e2e Y→Z ms`

### 4.4 (P0-3) Partitions + keys + producer tuning — half day

```bash
# docker/init/create-topics.sh — run once via a tiny init container (kafka-init)
/usr/bin/kafka-topics --bootstrap-server kafka:29092 --create --if-not-exists \
  --topic logs.raw --partitions 8 --replication-factor 1
/usr/bin/kafka-topics --bootstrap-server kafka:29092 --create --if-not-exists \
  --topic logs.dlq --partitions 3 --replication-factor 1
```

Key change: `send(topic, service, event)` → `send(topic, service + ":" + host, event)`.

**The tradeoff you must be able to defend:** keying by `service` preserves per-service ordering but, with 4 services, can only ever use 4 partitions — your `concurrency=3` setting would be decoration. A composite `service:host` key gives 16 keys across 8 partitions (full utilisation) while preserving per-service-per-host ordering, which is what log analysis actually needs. Measure it: run once with the old key and 8 partitions and show 4 idle partitions in the lag output. That is a 30-minute experiment with a permanent paragraph to show for it.

**Producer:** `linger.ms=20`, `batch.size=65536`, `compression.type=lz4`, and measure **both**:
- `acks=1` (faster, can lose a batch if the leader dies before replication, and retries can reorder records),
- `acks=all` + `enable.idempotence=true` (no producer-side duplicates, ordering preserved).

Publish both rows and pick `acks=all`. The delta on a single broker is usually small, and "I kept the durability setting and can defend it" is worth more than 10 % of a number nobody can attack.

**Commit:** `perf(kafka): topic 1→8 partitions, composite service:host key, batch listener concurrency=3, producer linger/batch/compression; acks=all+idempotence (measured vs acks=1)`

### 4.5 (P0-4) Lucene: on-disk, single writer, NRT reader, commit timer

This is where the p99 story lives, and the one place where the current design is outright wrong (in-memory index ⇒ search silently empty after restart).

```java
// processing-engine/.../service/LuceneIndexService.java  (rewrite)
private final Directory dir = FSDirectory.open(Path.of(indexPath));   // MMapDirectory default on 64-bit
private final IndexWriter writer;            // ONE writer for the app lifetime
private final SearcherManager searcherManager;

LuceneIndexService(@Value("${app.lucene.path}") String path, Analyzer analyzer) {
    IndexWriterConfig cfg = new IndexWriterConfig(analyzer)
        .setRAMBufferSizeMB(256)             // 16 GB laptop: 128–256 is the sane band
        .setUseCompoundFile(false)
        .setCommitOnClose(false);
    this.writer = new IndexWriter(dir, cfg);
    this.searcherManager = new SearcherManager(writer, true, true, null);
    var reopen = new ControlledRealTimeReopenThread<>(writer, searcherManager, 5.0, 0.025);
    reopen.setDaemon(true); reopen.start();
    // commit timer: THIS interval is the search-side loss window on power loss
    scheduler.scheduleAtFixedRate(() -> writer.commit(), 1, 1, SECONDS);
}
```

Semantics to write up in the README (this is the "why", and it is the bit interviewers probe):

| Lucene operation | Cost | Guarantees |
|---|---|---|
| `addDocument` | ~µs, RAM buffer | nothing visible yet |
| `refresh()` / searcher reopen | NRT, no fsync | document **searchable** (target: <1 s visibility) |
| `writer.commit()` | **fsync** — stalls everything on this thread | durable on disk |

The old code did `commit` (via writer close) **per event**, i.e. it paid the durable-path cost 5 000 times per second, and got a reader that re-opened the entire index on every HTTP request. Split them: commit on a 1 s timer, NRT for visibility, and both p99s collapse independently.

**Architectural rule, state it explicitly:** *Postgres is the system of record; the Lucene index is a derived, disposable projection.* On startup, compare index doc count to `count(*)` for the run and rebuild if they disagree. Twenty lines of code, and it converts "my search index evaporated" into a designed behaviour with a test (`delete the index dir → restart → assert search returns the same hits as SQL`). Freshers almost never articulate derived-vs-source-of-truth; it reads as senior because it is.

**Search endpoint fixes (same commit or the next):**
- `MultiFieldQueryParser` over `message^2, service, level` with `level`/`service` indexed as `StringField` (so `level:ERROR` is an exact term filter, not an analysed token).
- `QueryParser.escape(userInput)`; catch `ParseException` → **HTTP 400 with a clean body** (today `?query=foo:` is a 500 leaking Lucene internals).
- `size` param, clamped to ≤100; return `{ totalHits, tookMillis, hits[] }`.
- `searcher.doc(docId, Set.of("service","level","message","event_time","run_id"))` to avoid loading stored fields you don't return.

**Commit:** `perf(search): single long-lived IndexWriter on FSDirectory + NRT searcher + 1s commit timer; p99 search X→Y ms, index now survives restart (rebuild-on-mismatch)`

### 4.6 (P0-5) Analytics: windowed, thread-safe, and honest

Fix the two real defects from §1.1 #9 and the lying health endpoint:

```java
// 60 s tumbling window, 60 one-second buckets, rotated; per-service breakdown
public record Snapshot(long total, long errors, double errorPct) {}
// rotate() runs on each ingest; reads are lock-free snapshots
if (snap.errorPct() > 40.0) anomalies.add(anomaly("service=" + svc, "HIGH ERROR RATE", snap));
```

- Replace both `HashMap`s with the windowed aggregator (or `ConcurrentHashMap` if you want the one-line fix — but the window is what makes the detector *work*).
- Add tests: 41 % window fires; 39 % does not; window expiry clears the anomaly; 8 threads × 10 000 increments through the aggregator produce an exact total (this test fails against the current `HashMap` — keep it as the regression proof).
- Delete the hardcoded `/health`, add `spring-boot-starter-actuator` and use `/actuator/health` (real DB check; Kafka health via a cheap `AdminClient.describeCluster()` indicator). Keep `/health` as an alias if you like, but it must not be a hardcoded string.
- Replace `printAnalytics()`'s `System.out.println` snapshot with Micrometer gauges; keep `/metrics` as-is for backwards compatibility.
- Bound the unbounded `List<>` endpoints: convert `findByLevel`/`findByService`/`findByTimestampAfter` to paged equivalents with a default page size and a `Pageable` param.

**Commit:** `fix(analytics): 60s windowed error-rate detection (was lifetime denominator — could never fire), thread-safe aggregation, real health checks via Actuator`

### 4.7 (P0-6) Error handling: stop dropping events silently

Today: default `DefaultErrorHandler` retries ~10× then logs and **skips the record**. Postgres down for a minute ⇒ silent loss. Fix with a DLQ and an explicit policy:

```java
@Bean
DefaultErrorHandler errorHandler(KafkaTemplate<String, Object> template) {
    var recoverer = new DeadLetterPublishingRecoverer(template,
        (rec, ex) -> new TopicPartition("logs.dlq", rec.partition() % 3));
    var handler = new DefaultErrorHandler(recoverer, new FixedBackOff(500L, 5));
    handler.addNotRetryableExceptions(DeserializationException.class, JsonParseException.class);
    handler.setCommitRecovered(true);      // record is in the DLQ; advancing the offset is correct
    return handler;
}
```

Poison-pill handling for a batch listener: throw `BatchListenerFailedException` with the offending record's index — the handler re-processes the good records and sends only the bad one to the DLQ. Without that, **one malformed JSON message fails the whole batch forever and the pipeline wedges** — a genuinely nasty failure mode you will hit the moment you start fuzzing (§5.4).

Expose `logs.dlq` depth as a panel. "Nothing dropped silently; the DLQ depth is on the dashboard" is a durability claim a reviewer can verify.

**Commit:** `fix(kafka): DLQ + explicit retry policy, BatchListenerFailedException for poison pills; DLQ depth on dashboard (was: silent skip after 10 attempts)`

### 4.8 (P0-7) Optional: HTTP ingest endpoint (only if you have slack)

The playbook suggests k6 against an ingest endpoint. Tempting, but it adds a surface to load-test and a second ingestion path to keep consistent, and it isn't needed for any number in §2. **Defer.** If Day 5 finishes early: `POST /ingest` accepting a batch of events (stamps `seq` server-side), because "HTTP ingest → Kafka" is a useful line for product-company interviews and it lets you demo with `curl`. Not before the numbers exist.

### 4.9 (P0-8) Commit-message standard (recruiters read these)

Every commit in this chapter follows:

```
perf(consumer): batched idempotent writes replace per-row JPA save

before: sustained 412 msg/s, p99 e2e 6.8s, lag diverging above 500 offered
after:  sustained 5,900 msg/s, p99 e2e 610ms, lag drains to <1k in 22s
why:    Hibernate cannot batch with GenerationType.IDENTITY -> 1 txn/row;
        switched write path to JdbcTemplate + reWriteBatchedInserts=true
run:    bench/results/run-2026-11-04T09-12.json
```

`before/after/why/run` in the body. When someone asks "how did you get there", the answer is already written down, by you, at the time you knew the details.

---

## 5. The war stories — what will actually break, and how to diagnose it

Strategy: **hunt these deliberately instead of discovering them at 2 a.m.** Run each experiment, capture the raw evidence, write it up in `INCIDENTS.md` with the same structure as real postmortems. These four paragraphs are the highest-value output of the whole week — they are what you talk about for ten minutes in an interview while other candidates describe CRUD.

### 5.1 Duplicate rows after a mid-load kill (predicted, high confidence)

**Experiment:** start load at 5 000 msg/s, `docker compose kill processing-engine` after 30 s, wait 10 s, `docker compose start processing-engine`, let lag drain, run `bench/verify.sql`.

**Expected:** `no_loss = true`, `no_dupes = false` — your consumer had already inserted rows whose offsets were never committed (Spring Kafka's default `AckMode.BATCH` commits after the whole poll batch returns, so a crash mid-batch reprocesses the already-written prefix).

**Note the nuance precisely, because getting it right is the point:** Spring Kafka has defaulted `enable.auto.commit=false` since 2.3, so this is *not* a 5-second auto-commit window — it is a mid-batch crash window, sized by `max.poll.records`. Measure it: run the experiment at `max.poll.records` = 500 and 5 000 and show the duplicate count scale with the batch size. That is a mechanism understood, not a bug observed.

**Fix:** `UNIQUE(event_id)` + `ON CONFLICT DO NOTHING`, plus the `dupes_suppressed` counter from §4.3. **Then re-run the same experiment and show `dupes_suppressed = 1 842, inserted = 299 158, rows = 300 000`.** A run that *shows* the duplicates being suppressed is far stronger evidence than a run that shows none.

### 5.2 The search index that evaporates (certain — `ByteBuffersDirectory`)

**Experiment:** run load, confirm `/search?query=...` returns hits, restart the consumer, search again.

**Expected failure:** search returns 0 hits while `/logs` returns 300 000 rows — the index lived in a `ByteBuffersDirectory` in heap. This is a *silent* correctness bug: nothing errors, the dashboard still shows throughput, the search panel just lies.

**Fix:** on-disk `FSDirectory` + rebuild-on-mismatch at startup + the test in §4.5. Write-up angle: "the failure was invisible for four months because the index is a derived store whose emptiness looks exactly like a query with no matches."

### 5.3 Concurrency on the index and in the HashMap (likely, intermittent)

**Experiments:**
- Start 8 concurrent `/search` requests while load is running, before §4.5. Expect intermittent `LockObtainFailedException` / `IndexNotFoundException` — a per-request `DirectoryReader.open()` racing an active writer over a directory whose segments file can be momentarily absent.
- Run the 8-thread aggregation test from §4.6 against the current `HashMap`. Expect corrupted or lost counts.

**Write-up angle:** intermittent bugs that appear only under load are the ones that justify the load test in the first place. "I could not reproduce it at 0.5 msg/s; I reproduced it in 20 seconds at 5 000."

### 5.4 Poison pill (certain once you fuzz)

**Experiment:** publish `{"level":"INFO"` (truncated JSON) and `{"service":null,...}` to `logs.raw` mid-load.

**Expected, before the fix:** the batch listener throws, retries the whole batch ~10 times, then the default handler skips. With `max.poll.records=1000` that is up to 1 000 legitimately-consumed events cycling through retries; lag spikes, latency spikes, and the log line is the only trace. **Expected, after the fix:** the record lands in `logs.dlq`, the good records commit, the DLQ panel moves by one.

### 5.5 Also worth generating, if time allows (each 20 min)

| Chaos input | Invariant under test |
|---|---|
| `docker compose stop postgres` for 30 s mid-load | no loss (lag absorbed, then drained — verifies backpressure and that a sustained DB outage does not silently skip) |
| `docker compose restart kafka` mid-load | producer retry path; `acks=all` + idempotence ⇒ no producer-side duplicates; document the outage window and whether lag recovered or offsets were reset |
| clock/DST sanity: `processing_at` before `ingested_at` ever? | `SELECT count(*) FROM logs WHERE processed_at < ingested_at` must be 0 |
| Crash the consumer at the exact moment the Lucene commit timer fires | index integrity after an unclean shutdown (Lucene is crash-safe by design; prove it rather than assuming it) |

### 5.6 The Postgres wall (where you stop, and why)

Ramp offered rate 5 000 → 20 000 and watch `inserted/s` stop tracking offered rate. Measure and report:
- WAL fsync per transaction is the floor (each batch commit = one fsync unless grouped); `pg_stat_database.xact_commit`, `pg_stat_bgwriter`, `pg_stat_statements.total_exec_time`.
- Index write amplification: the level/service/time indexes each cost on insert. **Run the experiment**: drop `logs_level_time_idx` + `logs_service_time_idx`, re-measure, then decide (read latency vs write throughput). After ~5 M rows, `SELECT` on the indexed columns becomes measurably worse — that is the tradeoff paragraph, in numbers, and it's the difference between "I added indexes" and "I priced my indexes".
- Stop here and write why: *"at 8 partitions × 3 consumers the DB was the wall at N rows/s; the next step is `COPY`/`CopyManager` or a segment-based writer, which trades per-row durability granularity for throughput — I stopped because it changes the durability story I'm claiming."* Knowing where to stop is the same skill as knowing what to fix.

---

## 6. Test plan — 3 tests → 25+

Grouped by what they protect. Names are the deliverable; each is small.

| Group | Tests |
|---|---|
| **Batching & durability (6)** | batch insert returns correct `inserted`/`dupes`; `ON CONFLICT` on a repeated `event_id` inserts once; `%s` empty batch is a no-op; partial failure surfaces (no silent half-commit); `processed_at >= ingested_at` for every row; `run_id` isolation (two runs don't contaminate each other's counts) |
| **Invariant (3)** | `no_loss` holds for a synthetic gap-free run; a deliberately dropped event fails the assert (the test must be able to fail — prove the detector works by removing a row); duplicate injection flips `no_dupes` to false |
| **Lucene (6)** | indexed doc searchable within X ms of refresh; documents survive process restart (on-disk); rebuild-on-mismatch repairs a deleted index; 4 writer threads + 1 searcher thread → no `LockObtainFailedException`; special characters in a query return 400, not 500; `totalHits` matches the SQL row count for a run |
| **Analytics (5)** | 41 % window fires; 39 % does not; window expiry clears; per-service detection isolates the noisy service; 8-thread concurrency yields an exact total |
| **Kafka error paths (3)** | malformed JSON → DLQ, offsets advance, pipeline continues; retryable DB failure retries then recovers; recoverer commits the recovered offset |
| **Web layer (4)** | `@WebMvcTest` for `/search` (bad query → 400), `/logs/recent/{count}` (count clamped), `/logs/level/{level}` (paged), `/actuator/health` reflects a down datasource |
| **Integration (2)** | Testcontainers (Postgres + Kafka): 10 000 events with a `seq` → DB row count matches exactly; same 10 000 → Lucene `totalHits` matches after refresh |
| **Load/kill (CI-only, 1)** | the compose chaos job in §7.3 — not a unit test, an assertion in the nightly workflow |

Keep the existing two tests (they document intent) — they will need small updates once aggregation is windowed; update them, don't delete them.

---

## 7. Provability: `bench/`, CI, and the nightly chaos job

### 7.1 `bench/` layout

```
bench/
  run.sh          # orchestrate: up → seed → load → sample lag → kill → restart → verify → stats row → JSON
  verify.sql      # the invariant queries (§3.2)
  lag_sampler.sh  # kafka-consumer-groups --describe | tee bench/results/lag-<run>.csv (every 2s)
  search_bench.js # k6 script for /search latency at N docs
  seed_search.sh  # seed N docs directly into the index (isolates search latency from ingestion)
  plot.py         # lag curve + percentile chart → docs/img/*.png (matplotlib)
  results/*.json  # committed raw evidence, one file per run
```

`./bench/run.sh 5000 --kill-after 30s --drain-timeout 60s` should be the only command anyone needs. It prints a table and writes the `pipeline_run_stats` row. **No number in the README is typed by hand after Day 4.**

### 7.2 `BENCHMARK.md` template (fill progressively)

```markdown
# Benchmarks
Hardware: GitHub Actions ubuntu-latest, 4 vCPU / 16 GB (public repo) — CI-produced rows
          Dev box: Apple M4 10c/16 GB, OrbStack VM 6c/8 GB (local iteration rows only)
Durability: Postgres defaults (fsync on, synchronous_commit=on). acks=all + idempotence.
Definition: sustained = 5-min run, lag < 1k within 60s after load stops, zero loss, zero dupes.

| Run | Change | Offered | Sustained | p50 | p95 | p99 e2e | Lag at end | Loss | Dupes | Source |
|-----|--------|---------|-----------|-----|-----|---------|-----------|------|-------|--------|
| r-01 | baseline af61406 | 500/s | ???/s | | | | | 0 | ??? | results/run-...json |
| r-02 | +batching | ... | | | | | 0 | 0 | ... |
| r-03 | +8 partitions, conc 3 | ... |
| r-04 | +producer acks=all | ... |

| Search | Docs | p50 | p95 | p99 | KV/KN |
| r-05 | 250k / 1M | | | | |

## Predicted vs measured
| Stage | Predicted | Measured | Why the model was wrong |
## What I did not measure (and why)
```

### 7.3 CI: two workflows

**`.github/workflows/ci.yml`** (push/PR): checkout → Temurin 21 + Maven cache → `./mvnw -B verify` in both modules (unit + Testcontainers integration) → build both Docker images. Target: **< 6 minutes**. Add the badge to the README line 3.

**`.github/workflows/nightly-bench.yml`** (schedule + `workflow_dispatch`):

```
compose up -d (infra + apps) → wait healthy → bench/run.sh 5000 --kill-after 30s
→ psql verify.sql  → FAIL the job if no_loss/no_dupes is false
→ upload bench/results/** as artifacts
→ append the run's row to $GITHUB_STEP_SUMMARY (renders as markdown on the run page)
```

This is the artifact that makes the claim permanent: a stranger clicks **Actions → nightly-bench → latest run** and sees the invariant holding on a 4 vCPU machine they can reproduce. Publish *these* numbers, not your laptop's, and put the runner spec in the hardware line.

### 7.4 `INCIDENTS.md` template (one section per §5 experiment)

```markdown
## 2026-11-04 — 1,842 duplicate rows after consumer kill
**Symptom** verify.sql: rows=301842, distinct_seq=300000, no_dupes=false
**Why** container killed mid-batch; offsets commit after the whole poll batch returns
        (Spring Kafka default AckMode.BATCH, enable.auto.commit=false since 2.3)
**Evidence** results/lag-r-kill.csv (lag spike), log excerpt, SQL output (verbatim)
**Fix** unique event_id + ON CONFLICT DO NOTHING; dupes_suppressed counter
**After** rows=300000, no_dupes=true, dupes_suppressed=1842 (dashboard panel)
**Cost/tradeoff** ~2-4% extra insert work on the conflicted path; no added latency
```

---

## 8. Legibility (Day 6) — the part that gets the replies

### 8.1 README structure (replace the current 319 lines)

```
# Real-Time Log Analytics Pipeline  ·  Java 21 · Kafka · Postgres · Lucene
[CI badge] [nightly benchmark badge] [MIT]

## TL;DR
- Sustains N,NNN msg/s end-to-end on a 4 vCPU box (baseline: NNN) — reproduce: ./bench/run.sh 5000
- Zero loss, zero duplicates across mid-load kill -9 (1,842 duplicates suppressed and counted) — verified in CI
- p99 ingest→queryable: NNN ms · p95 search over N M docs: NN ms
- 31 tests (was 3) · docker compose up → full stack + Grafana dashboards, no manual steps
[one screenshot: Grafana throughput + lag during the kill test] [90s kill-test recording]

## Architecture (mermaid + the dual-listener explanation)
## Scaling chapter  ← the money section, ~600 words with the tables
   What broke at NNN msg/s, measured · Fix 1 · Fix 2 · Fix 3 · where it stopped and why
## Failure modes & tradeoffs
   acks choice · at-least-once + idempotent apply = effectively-once · search-side loss window
   = commit interval · Postgres is the source of truth, Lucene is a derived projection
## Incidents  (link INCIDENTS.md — 3 real postmortems)
## Benchmarks (link BENCHMARK.md + raw JSON)
## Reproduce (docker compose --profile apps up · make bench · make test)
## What I'd do next  (COPY/segment writes, partitioned Postgres, real k8s)  ← shows judgment
```

Delete every adjective-only claim. "Fast keyword-based log search" becomes "p95 22 ms at 1 M docs (k6, 20 results)". "Fully Dockerized" becomes true again (§4.1) or gets deleted.

### 8.2 Grafana: make the screenshots reproducible

```
docker/grafana/provisioning/datasources/postgres.yml      # read-only user
docker/grafana/dashboards/{pipeline.json,search.json}     # committed, auto-loaded
docker/postgres/init/10-readonly-role.sh                  # grafana_reader, SELECT on logs, pipeline_run_stats
```

Four panels (all from `logs` / `pipeline_run_stats`, so no Prometheus needed):

```sql
-- 1. Throughput by level       t = date_trunc('minute', processed_at)
SELECT $__timeGroup(processed_at,'1m') AS t, level, count(*) AS per_min
FROM logs WHERE $__timeFilter(processed_at) GROUP BY 1,2 ORDER BY 1;

-- 2. e2e latency percentiles    (single-clock, stated in the README)
SELECT $__timeGroup(processed_at,'1m') AS t,
       percentile_cont(0.5) WITHIN GROUP (ORDER BY extract(epoch FROM (processed_at-ingested_at))*1000) AS p50,
       percentile_cont(0.95) WITHIN GROUP (ORDER BY extract(epoch FROM (processed_at-ingested_at))*1000) AS p95,
       percentile_cont(0.99) WITHIN GROUP (ORDER BY extract(epoch FROM (processed_at-ingested_at))*1000) AS p99
FROM logs WHERE $__timeFilter(processed_at) GROUP BY 1 ORDER BY 1;

-- 3. Freshness stat (app-visible proxy for consumer lag)
SELECT extract(epoch FROM (now() - max(processed_at))) AS freshness_seconds FROM logs;

-- 4. Duplicates suppressed per run (from pipeline_run_stats) + DLQ depth row count
SELECT run_id, dupes_suppressed, p95_ms, p99_ms, sustained_rate FROM pipeline_run_stats ORDER BY finished_at DESC LIMIT 10;
```

Note in the README that true consumer lag lives in Kafka and is graphed from `bench/results/lag-*.csv`; the freshness panel is the app-side proxy. Honest scoping beats a fake lag graph.

> **Dashboard cost warning:** percentile queries over a 5 M-row table are slow. Restrict the time range to 15 min for the live panels and let `pipeline_run_stats` carry the historical numbers. Write that sentence in the README — it shows you priced your own dashboard.

### 8.3 Repo metadata (10 minutes, permanent)

GitHub → Settings: description `"Kafka → Postgres + Lucene log pipeline in Java: measured from 400 to N,NNN msg/s, zero-loss under kill -9, CI-verified"`; topics `kafka postgresql lucene spring-boot java21 observability load-testing distributed-systems`; add a social preview image (the lag chart). Move `screenshots/` → `docs/img/` with `git mv`, and put the architecture diagram in `docs/ARCHITECTURE.md` as mermaid so it diffs.

---

## 9. Calendar, compression, cuts

### 9.1 Six day-blocks (≈5–7 h each)

| Day | Deliverable (hard) | Definition of done |
|---|---|---|
| **1** | Instrumented baseline + reproducible stack | OrbStack up with recorded allocation; Dockerfiles/apps profile/Makefile/LICENSE committed; Flyway V1+V2, `seq`/`event_id`/`run_id`/`processed_at` in place, `show-sql` gone; `LoadRunner` runs 200k events; `bench/run.sh` prints a table; **baseline row in BENCHMARK.md including the 1-partition finding** |
| **2** | Batched idempotent writes | `JdbcTemplate` + `ON CONFLICT` + manual ack + listener concurrency; per-step before/after rows (r-02, r-03); `reWriteBatchedInserts` verified by statement counts |
| **3** | Partitions + producer + Lucene rewrite | 8 partitions + composite key (with the 4-idle-partitions evidence), `acks=all` vs `acks=1` rows, single writer + NRT + commit timer, search endpoint hardened, restart-persistence test |
| **4** | Incidents day | §5.1–5.4 experiments run, raw evidence captured, fixes in, `INCIDENTS.md` with 3 entries, dupes-suppressed counter observable; 1M-doc search bench + k6 numbers |
| **5** | Tests + CI | 25+ tests green locally, `ci.yml` green on a PR, `nightly-bench.yml` green via `workflow_dispatch`, artifacts uploaded, job summary table rendering |
| **6** | Legibility | README rewritten, Grafana provisioned + new screenshots, lag chart in `docs/img/`, 90s kill-test recording, resume bullets filled with real numbers, GitHub description/topics, 3 DMs sent using §2.3 |

### 9.2 If you only have ~2–3 h/day (10-day version)

Split each day-block in half, in this order: `4.1+4.2` → `4.8 baseline measure` → `4.3` → `4.4` → `4.5` → `4.6` → `5.1+5.2` → `5.3+5.4` → `7.3 CI` → `8.1+8.3`. **Never split a measurement from its fix** — a number without a before/after pair is unusable.

### 9.3 Cut list (in this order, if behind)

1. HTTP ingest endpoint (§4.8) — never needed for the headline.
2. Zookeeper → KRaft migration (nice, modern, saves a container, but cosmetic for the claim).
3. k6 search bench at 1 M docs → do 250k and state it (or JMH in-process); **do not** skip the p95 search number, just make its scale honest.
4. Grafana percentile panels → keep throughput + freshness + dupes only.
5. Per-service anomaly dimension → global error-rate window only.
6. Micrometer Prometheus scraping → Actuator + `pipeline_run_stats` is enough.

**Never cut:** the invariant + its CI job, the batched write path, the Lucene rewrite, `INCIDENTS.md`, the README numbers. Those *are* the chapter.

### 9.4 Kill criteria (be honest with yourself)

- **End of Day 2: no measured before/after pair.** Stop feature work. The chapter is the pair; without it you have a faster demo and nothing to say.
- **End of Day 4: no incident written up.** Find one deliberately (§5.2 and §5.4 are near-certain) — a repo with numbers and no failures reads as curated, not engineered.
- **End of Day 6: README has no number a stranger can reproduce in 10 minutes.** You did feature work, not Part 1. Cut scope to the single best row and publish that.

---

## 10. Interview drill — 12 questions this repo must answer cold

Rehearse out loud, ≤90 s each, numbers included. Record yourself once; you'll hear the hedging.

1. Why did it cap at [XXX] msg/s? *(the three bottlenecks, in order, with the measurement that identified each)*
2. Why a batch listener instead of a custom queue with a 200 ms flush timer? *(same throughput, fewer failure modes; latency floor is `fetch.max.wait.ms`, which I measured)*
3. Why `JdbcTemplate` and not Hibernate here? *(IDENTITY blocks batching; no `ON CONFLICT` in JPQL; no managed entities needed on this path)*
4. At-least-once and "zero duplicates" sound contradictory. Reconcile them. *(delivery vs effect; unique key + ON CONFLICT; 1,842 suppressed and counted)*
5. Walk me through what happens when Kafka is down for 60 s. *(producer buffer/linger, block-on-buffer-full, consumer lag absorbing the outage, backpressure via uncommitted offsets, drain behaviour with numbers)*
6. What happens when Postgres is down for 60 s? *(retry, then DLQ, `commitRecovered` reasoning, why lag is the observability signal)*
7. Why is p99 the number you report and not the average? *(tail = what the user feels; average hides the fsync stalls I removed)*
8. What exactly did the Lucene commit-per-document cost you? *(fsync on the ingest thread; the graph; commit vs refresh vs reopen semantics)*
9. What's the loss window in your design? *(search side = commit interval; DB side = zero for committed batches; producer = acks=all)*
10. How do you know there's no message loss — maybe your test is broken? *(prove the detector fails: delete a row, watch the invariant flip; the test that can't fail is worthless)*
11. Where does this stop scaling, and what would you change next? *(Postgres WAL fsync + insert path; COPY/segment writes; the durability tradeoff that came with it)*
12. What would break first if traffic were 10× spikier? *(partition skew from the key distribution — and how you'd detect it: per-partition lag)*

---

## 11. Do NOT do (scope containment)

| Anti-goal | Why |
|---|---|
| Migrate to Elasticsearch / ClickHouse / Redpanda | Destroys the "I fixed my own system" narrative and gives you a wrapper story instead of a scaling story |
| Kubernetes, Helm, Terraform | One compose file with a profile is the right size; a k8s manifest for a single host is costume |
| Schema Registry + Avro | A month of learning for zero difference to the number; mention it as "next" if asked |
| Split into more services | The repo already has 2 apps + infra. Adding services lowers the depth-to-width ratio |
| ML anomaly detection ("isolation forest on log embeddings") | The windowed error-rate detector, done properly with tests, is more credible — and you can explain every line |
| Full React frontend for the logs | Grafana is the UI. Time spent here buys nothing on a backend resume |
| Rewriting it in Go/Rust | You'd be starting the climbing chapter over at zero |
| Tuning `synchronous_commit=off` for a prettier number | It silently deletes the durability claim the whole chapter rests on |

---

## 12. Definition of done

- [ ] `docker compose --profile apps up -d` → full stack, provisioned dashboards, zero manual steps
- [ ] `./bench/run.sh 5000` reproduces the headline number in one command and writes a `pipeline_run_stats` row
- [ ] `BENCHMARK.md`: baseline → +batching → +partitions → +producer, hardware line, prediction-vs-measured table, raw JSON linked per row
- [ ] `INCIDENTS.md`: 3 postmortems with verbatim evidence (duplicates after kill, index loss on restart, poison pill / concurrency)
- [ ] Invariant (`no_loss` and `no_dupes`) asserted in CI nightly, job fails if violated, artifacts uploaded
- [ ] ≥25 tests, green badge, `mvn verify` < 6 min
- [ ] p50/p95/p99 for both ingestion and search, from scripts, not from memory
- [ ] README rewritten with numbers, no adjective-only claims, false "fully Dockerized" claim resolved
- [ ] Commit history: one commit per fix, `before/after/why/run` in every message
- [ ] Two resume bullets filled with measured values; one 90 s kill-test recording; GitHub description + topics + LICENSE set
- [ ] You can answer all 12 questions in §10 out loud without notes

---

## Appendix A — highest-leverage code sketches, in one place

| Artifact | Path | Size |
|---|---|---|
| `LoadRunner` (seq/eventId/runId stamping, target rate) | `producer-service/.../bench/LoadRunner.java` | ~60 LOC |
| Batch listener + manual ack | `processing-engine/.../consumer/LogConsumer.java` | ~25 LOC |
| `LogWriter` (JdbcTemplate, `ON CONFLICT DO NOTHING`, dupe counter) | `processing-engine/.../persistence/LogWriter.java` | ~50 LOC |
| Lucene rewrite (writer + NRT + commit timer + rebuild-on-mismatch) | `.../service/LuceneIndexService.java` | ~120 LOC |
| Windowed analytics (60×1 s buckets) | `.../analytics/ErrorWindowAggregator.java` | ~70 LOC |
| DLQ + retry config | `.../config/KafkaErrorConfig.java` | ~25 LOC |
| Flyway migrations | `.../resources/db/migration/V1__baseline.sql`, `V2__pipeline_run_stats.sql` | ~40 LOC |
| Topic init | `docker/init/create-topics.sh` | ~6 LOC |
| Bench harness | `bench/{run.sh,verify.sql,lag_sampler.sh,search_bench.js,plot.py}` | ~250 LOC |
| Workflows | `.github/workflows/{ci.yml,nightly-bench.yml}` | ~90 LOC |

Total new/rewritten code ≈ **700–900 lines**, mostly configuration and tests. The existing architecture survives; the internals change. That ratio — small diff, large measured difference — is itself the story.

## Appendix B — exact commands

```bash
# 0. stack
open -a OrbStack              # daemon is currently DOWN; then set VM to >=6 CPU / 8 GB
cd docker && docker compose up -d
docker compose exec kafka /usr/bin/kafka-topics --describe --bootstrap-server localhost:9092 --topic logs.raw
                              # Day 1: expect PartitionCount: 1  <-- the smoking gun to record

# 1. baseline (before any fix)
cd producer-service && LOADGEN=1 RATE=500 TOTAL=200000 RUN_ID=baseline-1 ./mvnw spring-boot:run
psql -h localhost -U postgres -d log_analytics -f bench/verify.sql -v run="'baseline-1'"

# 2. after fixes
./bench/run.sh 5000 --kill-after 30s --drain-timeout 60s
./bench/seed_search.sh 1000000 && k6 run bench/search_bench.js
make verify && make test

# 3. CI, without waiting for a push
git push && gh workflow run nightly-bench.yml     # gh CLI is not installed yet: brew install gh
```
