#!/bin/bash
# Capture goroutine dump, CPU profile and heap profile from every TiCDC pod at the same time,
# and copy them to a local directory. Run it as soon as the lag starts.
#
# Usage:
#   ./pull_cdc_pprof.sh
#   NAMESPACE=xxx CDC_PORT=8301 CPU_SECONDS=30 ./pull_cdc_pprof.sh

set -u

SCRIPT_DIR="$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)"
# env.sh is optional; without it, fall back to the kubectl current-context namespace.
if [ -r "${SCRIPT_DIR}/env.sh" ]; then
    . "${SCRIPT_DIR}/env.sh"
fi
if [ -z "${NAMESPACE:-}" ]; then
    NAMESPACE="$(kubectl config view --minify --output 'jsonpath={..namespace}' 2>/dev/null)"
fi
: "${NAMESPACE:?set NAMESPACE or a namespace in the kubectl context}"

NS="$NAMESPACE"
CDC_PORT="${CDC_PORT:-8301}"
CDC_CONTAINER="${CDC_CONTAINER:-ticdc}"
CPU_SECONDS="${CPU_SECONDS:-30}"
TS="$(date -u +%Y%m%d_%H%M%SZ)"
OUT_DIR="./ticdc_pprof_${TS}"

mkdir -p "$OUT_DIR"

pods=$(kubectl get pod -n "$NS" -o name | grep 'ticdc-' | sed 's#pod/##')
if [ -z "$pods" ]; then
    echo "ERROR: no ticdc pods found in namespace $NS" >&2
    exit 1
fi

echo "namespace=$NS port=$CDC_PORT start_utc=$(date -u '+%Y-%m-%d %H:%M:%S')" | tee "$OUT_DIR/summary.txt"
echo "pods: $(echo $pods)" | tee -a "$OUT_DIR/summary.txt"

fetch() {
    # $1=pod $2=url path $3=local file
    kubectl exec -n "$NS" "$1" -c "$CDC_CONTAINER" -- \
        curl -sS --max-time $((CPU_SECONDS + 30)) "http://127.0.0.1:${CDC_PORT}$2" > "$3" 2> "$3.err"
    [ -s "$3.err" ] || rm -f "$3.err"
}

# Start everything in parallel so all pods are captured at the same moment.
for pod in $pods; do
    fetch "$pod" "/debug/pprof/goroutine?debug=2"                 "$OUT_DIR/${pod}-goroutine.txt" &
    fetch "$pod" "/debug/pprof/profile?seconds=${CPU_SECONDS}"    "$OUT_DIR/${pod}-cpu.pprof" &
    fetch "$pod" "/debug/pprof/heap"                              "$OUT_DIR/${pod}-heap.pprof" &
done

echo "Capturing (about ${CPU_SECONDS}s for the CPU profile)..."
wait

echo "end_utc=$(date -u '+%Y-%m-%d %H:%M:%S')" | tee -a "$OUT_DIR/summary.txt"

# Report empty or failed files.
bad=0
for f in "$OUT_DIR"/*-goroutine.txt "$OUT_DIR"/*.pprof; do
    if [ ! -s "$f" ] || [ -e "$f.err" ]; then
        echo "WARN: problem with $(basename "$f")" | tee -a "$OUT_DIR/summary.txt"
        [ -e "$f.err" ] && cat "$f.err"
        bad=1
    fi
done

ls -l "$OUT_DIR" | tee -a "$OUT_DIR/summary.txt"

tar -czf "${OUT_DIR}.tar.gz" "$OUT_DIR"
echo "Done: ${OUT_DIR}.tar.gz"
[ "$bad" -eq 0 ] || echo "Some captures failed; see warnings above."
