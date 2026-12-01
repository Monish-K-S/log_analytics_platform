-- Invariant check for one benchmark run.
-- Usage: psql -v run_id=baseline-01 -f bench/verify.sql
-- Emits a single CSV row: run_id,inserted,min_seq,max_seq,distinct_seq,gaps,p50_ms,p95_ms,p99_ms

\pset footer off

WITH run AS (
    SELECT seq, processed_at, ingested_at
    FROM log_entity
    WHERE run_id = :'run_id'
)
SELECT
    :'run_id'                                                                    AS run_id,
    count(*)                                                                     AS inserted,
    coalesce(min(seq), 0)                                                        AS min_seq,
    coalesce(max(seq), 0)                                                        AS max_seq,
    count(DISTINCT seq)                                                          AS distinct_seq,
    CASE WHEN count(*) = 0 THEN 0
         ELSE (max(seq) - min(seq) + 1) - count(DISTINCT seq) END                AS gaps,
    round((percentile_cont(0.50) WITHIN GROUP (
        ORDER BY extract(epoch FROM (processed_at - ingested_at)) * 1000))::numeric, 2) AS p50_ms,
    round((percentile_cont(0.95) WITHIN GROUP (
        ORDER BY extract(epoch FROM (processed_at - ingested_at)) * 1000))::numeric, 2) AS p95_ms,
    round((percentile_cont(0.99) WITHIN GROUP (
        ORDER BY extract(epoch FROM (processed_at - ingested_at)) * 1000))::numeric, 2) AS p99_ms
FROM run;
