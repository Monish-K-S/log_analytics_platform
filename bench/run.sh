#!/usr/bin/env bash
# Runs one measured load experiment against the running stack.
#
#   ./bench/run.sh <rate> <count> [runId]
#   ./bench/run.sh 500 30000 baseline-500
#
# Requires the stack to be up already:
#   docker compose --profile apps up -d
set -euo pipefail

RATE="${1:-}"
COUNT="${2:-}"
if [[ -z "$RATE" || -z "$COUNT" ]]; then
    echo "usage: run.sh <rate> <count> [runId]" >&2
    exit 2
fi

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
RESULTS="$ROOT/bench/results"
COMPOSE=(docker compose -f "$ROOT/docker/docker-compose.yml" --profile apps)
PRODUCER="http://localhost:8081"
GROUP="log-processors"
TOPIC="logs.raw"
DRAIN_TIMEOUT=180

STAMP="$(date +%Y%m%d-%H%M%S)"
RUN_ID="${3:-bench-$STAMP}"

log() { printf '[bench] %s\n' "$*" >&2; }
die() { printf '[bench] ERROR: %s\n' "$*" >&2; exit 1; }

psql_run() { "${COMPOSE[@]}" exec -T postgres psql -U postgres -d log_analytics "$@"; }
psql_value() { psql_run -t -A -c "$1" | tr -d '[:space:]'; }

load_field() {
    curl -sf "$PRODUCER/load/status" \
        | sed -n "s/.*\"$1\":\\([^,}]*\\).*/\\1/p"
}

wait_for_load() {
    local deadline=$((SECONDS + $1))
    while :; do
        if [[ "$(load_field running)" == "false" ]]; then
            return 0
        fi
        if (( SECONDS >= deadline )); then
            return 1
        fi
        sleep 1
    done
}

# ---------------------------------------------------------------- preflight
log "preflight"
"${COMPOSE[@]}" ps --status running --format '{{.Name}}' | grep -qx processing-engine \
    || die "stack is not running; start it with: docker compose --profile apps up -d"
curl -sf "$PRODUCER/load/status" >/dev/null \
    || die "producer not reachable at $PRODUCER"

log "waiting for a consumer to be assigned to $TOPIC"
deadline=$((SECONDS + 120))
until "${COMPOSE[@]}" exec -T kafka /usr/bin/kafka-consumer-groups \
        --bootstrap-server localhost:9092 --describe --group "$GROUP" 2>/dev/null \
        | grep -q "$TOPIC"; do
    if (( SECONDS >= deadline )); then
        die "consumer did not join $GROUP within 120s"
    fi
    sleep 2
done

EXISTING="$(psql_value "select count(*) from log_entity where run_id = '$RUN_ID'")"
if [[ "$EXISTING" != "0" ]]; then
    die "run_id '$RUN_ID' already has $EXISTING rows; reusing it would violate unique(run_id, seq) and block the consumer"
fi

# ---------------------------------------------------------------- metadata
COMMIT="$(git -C "$ROOT" rev-parse --short HEAD 2>/dev/null || echo unknown)"
if [[ -n "$(git -C "$ROOT" status --porcelain 2>/dev/null)" ]]; then
    COMMIT="${COMMIT}-dirty"
fi
CORES="$(sysctl -n hw.ncpu 2>/dev/null || nproc)"
RAM_BYTES="$(sysctl -n hw.memsize 2>/dev/null || echo 0)"
RAM_GB=$(( RAM_BYTES / 1024 / 1024 / 1024 ))

mkdir -p "$RESULTS"

# ---------------------------------------------------------------- warmup
WARMUP_COUNT=200
log "warmup: $WARMUP_COUNT events at $RATE/s (run_id=$RUN_ID-warmup)"
curl -sf -X POST "$PRODUCER/load/start?rate=$RATE&count=$WARMUP_COUNT&runId=$RUN_ID-warmup" >/dev/null
wait_for_load 120 || die "warmup did not finish"

# ---------------------------------------------------------------- sampler
LAG_CSV="$RESULTS/$RUN_ID-lag.csv"
"$ROOT/bench/lag_sampler.sh" 2 "$LAG_CSV" &
SAMPLER_PID=$!
trap 'kill "$SAMPLER_PID" 2>/dev/null || true' EXIT

# ---------------------------------------------------------------- load
LOAD_BUDGET="$(awk -v c="$COUNT" -v r="$RATE" 'BEGIN { print int(c / r) + 120 }')"
STARTED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

log "load: rate=$RATE count=$COUNT run_id=$RUN_ID"
curl -sf -X POST "$PRODUCER/load/start?rate=$RATE&count=$COUNT&runId=$RUN_ID" >/dev/null \
    || die "load start refused (a run may still be in progress)"
wait_for_load "$LOAD_BUDGET" || die "load did not finish within ${LOAD_BUDGET}s"

SENT="$(load_field sent)"
ELAPSED_MS="$(load_field elapsedMs)"
FINISHED_AT="$(date -u +%Y-%m-%dT%H:%M:%SZ)"

# ---------------------------------------------------------------- drain
log "waiting for drain (timeout ${DRAIN_TIMEOUT}s)"
DRAIN_START=$SECONDS
DRAIN_TIMEOUT_HIT=0
prev=-1
stable=0
while :; do
    inserted="$(psql_value "select count(*) from log_entity where run_id = '$RUN_ID'")"
    if [[ "$inserted" == "$prev" ]]; then
        stable=$((stable + 1))
    else
        stable=0
        prev="$inserted"
    fi
    if (( stable >= 3 )); then
        break
    fi
    if (( SECONDS - DRAIN_START >= DRAIN_TIMEOUT )); then
        DRAIN_TIMEOUT_HIT=1
        log "drain timed out at ${DRAIN_TIMEOUT}s"
        break
    fi
    sleep 2
done
DRAIN_SECONDS=$(( SECONDS - DRAIN_START ))

kill "$SAMPLER_PID" 2>/dev/null || true
wait "$SAMPLER_PID" 2>/dev/null || true
trap - EXIT

PEAK_LAG="$(awk -F, 'NR > 1 && $2 + 0 > m { m = $2 + 0 } END { print m + 0 }' "$LAG_CSV")"

# ---------------------------------------------------------------- verify
VERIFY_CSV="$(psql_run -t -A -F, -v run_id="$RUN_ID" -f - < "$ROOT/bench/verify.sql" | tail -1)"

IFS=',' read -r _ INSERTED MIN_SEQ MAX_SEQ DISTINCT_SEQ GAPS P50 P95 P99 <<< "$VERIFY_CSV"
MISSING_TAIL=$(( SENT - MAX_SEQ ))

NOTES=""
if (( DRAIN_TIMEOUT_HIT == 1 )); then
    NOTES="drain-timeout"
fi

# ---------------------------------------------------------------- record
psql_run -v ON_ERROR_STOP=1 \
    -v run_id="$RUN_ID" \
    -v commit_sha="$COMMIT" \
    -v started_at="$STARTED_AT" \
    -v finished_at="$FINISHED_AT" \
    -v rate="$RATE" \
    -v requested="$COUNT" \
    -v sent="$SENT" \
    -v inserted="$INSERTED" \
    -v gaps="$GAPS" \
    -v missing_tail="$MISSING_TAIL" \
    -v p50="$P50" \
    -v p95="$P95" \
    -v p99="$P99" \
    -v drain="$DRAIN_SECONDS" \
    -v peak_lag="$PEAK_LAG" \
    -v cores="$CORES" \
    -v ram="$RAM_GB" \
    -v notes="$NOTES" <<'SQL' >/dev/null
insert into pipeline_run_stats (
    run_id, commit_sha, started_at, finished_at, offered_rate,
    requested_count, sent, inserted, gaps, missing_tail,
    p50_latency_ms, p95_latency_ms, p99_latency_ms,
    drain_seconds, peak_lag, cpu_cores, ram_gb, notes
) values (
    :'run_id', :'commit_sha', :'started_at'::timestamptz, :'finished_at'::timestamptz,
    :'rate'::double precision, :'requested'::bigint, :'sent'::bigint, :'inserted'::bigint,
    :'gaps'::bigint, :'missing_tail'::bigint, :'p50'::double precision,
    :'p95'::double precision, :'p99'::double precision, :'drain'::double precision,
    :'peak_lag'::bigint, :'cores'::int, :'ram'::int, :'notes'
);
SQL

RUN_ID="$RUN_ID" COMMIT="$COMMIT" STARTED_AT="$STARTED_AT" FINISHED_AT="$FINISHED_AT" \
RATE="$RATE" COUNT="$COUNT" SENT="$SENT" INSERTED="$INSERTED" GAPS="$GAPS" \
MISSING_TAIL="$MISSING_TAIL" P50="$P50" P95="$P95" P99="$P99" \
DRAIN="$DRAIN_SECONDS" PEAK_LAG="$PEAK_LAG" CORES="$CORES" RAM_GB="$RAM_GB" \
NOTES="$NOTES" ELAPSED_MS="$ELAPSED_MS" LAG_CSV="$LAG_CSV" \
python3 - "$RESULTS/$RUN_ID.json" <<'PY'
import json
import os
import sys

env = os.environ
lag = []
with open(env["LAG_CSV"]) as fh:
    next(fh, None)
    for line in fh:
        ts, value = line.strip().split(",")[:2]
        lag.append({"ts": int(ts), "lag": int(value)})

payload = {
    "run_id": env["RUN_ID"],
    "commit_sha": env["COMMIT"],
    "started_at": env["STARTED_AT"],
    "finished_at": env["FINISHED_AT"],
    "offered_rate": float(env["RATE"]),
    "requested_count": int(env["COUNT"]),
    "sent": int(env["SENT"]),
    "inserted": int(env["INSERTED"]),
    "gaps": int(env["GAPS"]),
    "missing_tail": int(env["MISSING_TAIL"]),
    "latency_ms": {
        "p50": float(env["P50"] or 0),
        "p95": float(env["P95"] or 0),
        "p99": float(env["P99"] or 0),
    },
    "drain_seconds": float(env["DRAIN"]),
    "peak_lag": int(env["PEAK_LAG"]),
    "load_elapsed_ms": int(env["ELAPSED_MS"]),
    "machine": {"cpu_cores": int(env["CORES"]), "ram_gb": int(env["RAM_GB"])},
    "notes": env["NOTES"],
    "lag_samples": lag,
}

with open(sys.argv[1], "w") as fh:
    json.dump(payload, fh, indent=2)
PY

# ---------------------------------------------------------------- report
printf '\n'
printf '%-20s %6s %8s %8s %6s %8s %8s %8s %6s %7s\n' \
    run_id rate sent inserted gaps miss p50 p95 p99 peak_lag
printf '%-20s %6s %8s %8s %6s %8s %8s %8s %6s %7s\n' \
    "$RUN_ID" "$RATE" "$SENT" "$INSERTED" "$GAPS" "$MISSING_TAIL" "$P50" "$P95" "$P99" "$PEAK_LAG"
printf 'json: %s\n' "$RESULTS/$RUN_ID.json"

if (( GAPS > 0 )); then
    log "FAIL: $GAPS events missing inside the observed range"
    exit 1
fi

if (( DRAIN_TIMEOUT_HIT == 1 )); then
    log "INCOMPLETE: consumer had not drained after ${DRAIN_TIMEOUT}s (missing_tail=$MISSING_TAIL, still queued)"
    exit 3
fi

if (( MISSING_TAIL > 0 )); then
    log "FAIL: $MISSING_TAIL events were sent and never reached the database"
    exit 1
fi

log "OK: no gaps, no missing events"
