#!/usr/bin/env bash
# Samples consumer lag every N seconds and appends "epoch_seconds,lag" to a CSV.
# Usage: lag_sampler.sh [intervalSeconds] [outputFile]
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
COMPOSE=(docker compose -f "$ROOT/docker/docker-compose.yml" --profile apps)

INTERVAL="${1:-2}"
OUT="${2:-/dev/stdout}"

printf 'ts,lag\n' > "$OUT"

while true; do
    ts="$(date +%s)"
    lag="$("${COMPOSE[@]}" exec -T kafka /usr/bin/kafka-consumer-groups \
        --bootstrap-server localhost:9092 \
        --describe --group log-processors 2>/dev/null \
        | awk '$2 == "logs.raw" { sum += $6 } END { print sum + 0 }')"
    printf '%s,%s\n' "$ts" "$lag" >> "$OUT"
    sleep "$INTERVAL"
done
