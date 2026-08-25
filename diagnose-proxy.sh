#!/usr/bin/env bash
# Distinguishes CPU-bound from RTT/window-bound proxy throughput, instead
# of guessing. Run this on the box actually doing the proxying (router,
# low-power VPS) against a real target through the live proxy chain.
#
# Usage: diagnose-proxy.sh <url> [max_streams]
#
# Method: download the same URL with 1, 2, 4, 8, 16 (by default) parallel
# curl processes, and read /proc/stat before/after each round to get true
# CPU-busy percentage across all cores — not the noisy, cumulative-since-
# boot number `top`'s first snapshot gives you.
set -uo pipefail

URL="${1:?usage: diagnose-proxy.sh <url> [max_streams]}"
MAX_STREAMS="${2:-16}"
# Bytes each stream downloads per round. A fixed size, not a time limit —
# see the note below on why that distinction matters.
BYTES_PER_STREAM="${BYTES_PER_STREAM:-8000000}"
SAFETY_TIMEOUT=30

cpu_snapshot() {
    # user nice system idle iowait irq softirq steal
    read -r _ u n s i io irq sirq st < <(grep '^cpu ' /proc/stat)
    echo "$((u+n+s+irq+sirq+st)) $((u+n+s+i+io+irq+sirq+st))"
}

cpu_busy_pct() {
    local before after busy1 total1 busy2 total2
    read -r busy1 total1 <<< "$1"
    read -r busy2 total2 <<< "$2"
    local dbusy=$((busy2 - busy1))
    local dtotal=$((total2 - total1))
    [ "$dtotal" -le 0 ] && { echo 0; return; }
    echo $(( dbusy * 100 / dtotal ))
}

run_round() {
    local streams="$1"
    local before after start end bytes_total=0
    local range_end=$((BYTES_PER_STREAM - 1))

    before=$(cpu_snapshot)
    start=$(date +%s.%N)

    local pids=() outfiles=()
    for i in $(seq 1 "$streams"); do
        out=$(mktemp)
        outfiles+=("$out")
        # --range asks the server for a known, moderate byte count, so curl
        # runs to natural completion and its -w output is trustworthy. An
        # earlier version of this used `timeout` to bound each stream's
        # wall-clock time instead — but a timeout-killed curl process is
        # SIGTERM'd mid-transfer and never reaches the point where it
        # prints -w, so every stream that didn't finish in time silently
        # reported zero bytes. That looked like "throughput collapsed"
        # when it was actually "the measurement tool broke".
        timeout "$SAFETY_TIMEOUT" curl -s --range "0-${range_end}" \
            -o /dev/null -w '%{size_download}\n' "$URL" > "$out" 2>/dev/null &
        pids+=("$!")
    done
    for pid in "${pids[@]}"; do wait "$pid"; done

    end=$(date +%s.%N)
    after=$(cpu_snapshot)

    for f in "${outfiles[@]}"; do
        n=$(cat "$f" 2>/dev/null | tr -d '[:space:]')
        [ -n "$n" ] && bytes_total=$((bytes_total + n))
        rm -f "$f"
    done

    elapsed=$(awk -v s="$start" -v e="$end" 'BEGIN{print e-s}')
    mbit=$(awk -v b="$bytes_total" -v t="$elapsed" 'BEGIN{ if (t<=0) t=0.001; printf "%.1f", (b*8)/t/1000000 }')
    per_stream=$(awk -v m="$mbit" -v s="$streams" 'BEGIN{printf "%.1f", m/s}')
    cpu=$(cpu_busy_pct "$before" "$after")

    printf "%-8s %-14s %-16s %s%%\n" "$streams" "${mbit} Mbit" "${per_stream} Mbit/stream" "$cpu"
}

echo "Target: $URL"
echo "Baseline RTT:"
target_host=$(echo "$URL" | sed -E 's#^[a-z]+://##; s#[/:].*##')
ping -c 3 "$target_host" 2>/dev/null | tail -2 || echo "  (ping unavailable or blocked)"
echo

printf "%-8s %-14s %-16s %s\n" "streams" "aggregate" "per-stream" "cpu"
streams=1
while [ "$streams" -le "$MAX_STREAMS" ]; do
    run_round "$streams"
    streams=$((streams * 2))
done

echo
echo "Reading the table:"
echo "  - Per-stream throughput flat across ALL stream counts, CPU has"
echo "    headroom left over -> RTT/window-bound. Raising streams doesn't"
echo "    help each connection; it just runs more of them. Fix: bigger"
echo "    TCP buffers (net.core.rmem_max/wmem_max), or a closer endpoint —"
echo "    the actual RTT is the ceiling, not CPU."
echo "  - Aggregate keeps climbing then flattens exactly as CPU approaches"
echo "    100% -> CPU-bound. Fix: cheaper cipher (verify it's already"
echo "    ChaCha20 if the CPU has no AES-NI/ARM crypto extensions), fewer"
echo "    encryption hops in the chain, or faster hardware. More streams"
echo "    will not help once CPU is pinned."
