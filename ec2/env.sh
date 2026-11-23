#!/usr/bin/env sh

# Common environment for the ec2 helper scripts.
# Override any value before running a script, for example:
#   CLUSTER_NAME=my-cluster-prod BEGIN_TIME="2026-09-03 17:50:00" ./pull_cdc_log.sh

# Machine-specific settings (hostnames, cert paths, default cluster, Clinic token) live in a
# private file outside this repo, never in the scripts. Override its path with COLLECT_CONF.
: "${COLLECT_CONF:=$HOME/.config/pingcap/collect-scripts}"
if [ -r "$COLLECT_CONF" ]; then
    _conf_perm="$(stat -c '%a' "$COLLECT_CONF" 2>/dev/null || stat -f '%Lp' "$COLLECT_CONF" 2>/dev/null)"
    case "$_conf_perm" in
        ""|*00) ;;
        *) echo "[WARN] $COLLECT_CONF has permissions $_conf_perm; run: chmod 600 $COLLECT_CONF" >&2 ;;
    esac
    unset _conf_perm
    . "$COLLECT_CONF"
fi

# --- gironde ssh output that must be saved byte-for-byte -------------------
# `gironde ssh` may print messages such as
#   "Adding new (storage) certificate to the ssh-agent"
# to stdout (e.g. when it refreshes the ssh certificate). When the remote
# output is a gzip or tar stream, that text ends up in front of the stream and
# corrupts the saved file.
#
# collect_ssh_stream HOST REMOTE_COMMAND
#   Runs REMOTE_COMMAND on HOST through gironde ssh. The remote side first
#   prints a marker line; everything gironde prints before the marker is moved
#   to stderr, and only the bytes after it are written to stdout. stdin is
#   passed through to the remote command. The exit status is the ssh/remote
#   status (or 1 if output arrived without the marker).
COLLECT_STREAM_MARKER='__COLLECT_SCRIPTS_PAYLOAD_BEGIN__'

_collect_strip_until_marker() {
    _cs_seen=0
    # `read` consumes a pipe one byte at a time, so the payload after the
    # marker line is left untouched for `cat`.
    while IFS= read -r _cs_line; do
        case "$_cs_line" in
            *"$COLLECT_STREAM_MARKER")
                _cs_prefix="${_cs_line%"$COLLECT_STREAM_MARKER"}"
                [ -n "$_cs_prefix" ] && printf '%s\n' "$_cs_prefix" >&2
                cat
                return 0
                ;;
        esac
        _cs_seen=1
        printf '%s\n' "$_cs_line" >&2
    done
    # A final line without a trailing newline is still in _cs_line.
    if [ -n "${_cs_line:-}" ]; then
        _cs_seen=1
        printf '%s\n' "$_cs_line" >&2
    fi
    # No marker: the remote command never started. Fail only if something was
    # printed; otherwise let the ssh exit status speak (see pipefail below).
    return "$_cs_seen"
}

collect_ssh_stream() (
    set -o pipefail
    gironde ssh -T "$1" "printf '%s\n' '$COLLECT_STREAM_MARKER'; $2" | _collect_strip_until_marker
)

: "${CLUSTER_NAME:=${EC2_CLUSTER:?set EC2_CLUSTER in $COLLECT_CONF, or export CLUSTER_NAME}}"
# Previous window (NAID-12273): 2026-10-08 17:00:00 -> 2026-10-09 14:15:00
# Previous window (ticdc-lag full CDC logs): 2026-11-12 20:00:00 -> 2026-11-13 18:00:00
# NAID-12651: store-wide resolved-ts stall (leaked memory lock + grpc-server-3 spinning in
# BatchReceiver). Covers the 06:30 background errors, the 06:33 CDC re-registration storm,
# the 07:35-07:40 leader eviction and the 07:49 TiKV restart. All times here are UTC.
: "${BEGIN_TIME:=2026-11-20 06:20:00}"
: "${END_TIME:=2026-11-20 08:00:00}"
: "${LOG_DIR:=/var/log/tidb}"
: "${DEBUG:=1}"
: "${INTERVAL_MINUTES:=20}"
# Optional awk regular expression matched against the TiKV instance name
# (infra-tidb-tikv-<cluster>-<id>). Only matching instances are collected by
# pull_tikv_log.sh and pull_rocksdb_log.sh. Empty = collect all TiKV instances.
# NAID-12651 (previous run): the stuck store 0a031a1e (store id 1879666671).
# : "${TIKV_INSTANCE_FILTER=0a031a1e}"
# NAID-12651 (R&D request): the stores that took over leadership during the incident.
#   store 1882268494 -> 0a03d802, store 1879648001 -> 0a03b3fd
# Set to empty to collect every TiKV.
: "${TIKV_INSTANCE_FILTER=0a03d802|0a03b3fd}"
# : "${TIKV_INSTANCE_FILTER=}"

# Optional awk regular expression. Matching CDC log lines are excluded from output.
#: "${CDC_LOG_FILTER_PATTERN:=scan window local advance due to pending barrier}"
#: "${CDC_LOG_FILTER_PATTERN:=scan window local advance due to pending barrier event|multiStmtExecute failed, fallback to sequence way|execute DMLs with error, retry later}"
: "${CDC_LOG_FILTER_PATTERN:=}"

# Optional awk regular expression matched against the TiDB instance name
# (infra-tidb-sql-<cluster>-<id>). Only matching instances are collected by
# pull_tidb_log.sh and pull_slow_log.sh. Empty = collect all TiDB instances.
: "${TIDB_INSTANCE_FILTER=}"
# : "${TIDB_INSTANCE_FILTER=0a01d1c5}"

# Optional awk regular expression for pull_tidb_log.sh. Only matching TiDB log
# lines are kept; the filtering runs on the remote host, so a wide time window
# stays small. Empty = keep all lines.
# NAID-12651: the leaked memory-lock txn (start_ts) and the stuck TiKV (name / store id).
: "${TIDB_LOG_INCLUDE_PATTERN=470589482680476065|0a031a1e|1879666671}"
# : "${TIDB_LOG_INCLUDE_PATTERN=}"
# Lines longer than this are shortened field by field: each long field keeps
# its first and last CDC_LOG_MAX_LINE_LEN/8 bytes, the middle is replaced by
# " ...<cut N bytes>... ". Some TiCDC logs (e.g. "execute DMLs with error,
# retry later") dump whole SQL batches with arguments, up to tens of MB per
# line; the error cause sits at the end of the [error="..."] field.
# 0 = keep full lines.
: "${CDC_LOG_MAX_LINE_LEN:=4096}"

_ec2_date_slash() {
    printf '%s\n' "$1" | tr 'T' ' ' | awk '{print $1}' | tr '-' '/'
}

_ec2_date_hyphen() {
    printf '%s\n' "$1" | tr 'T' ' ' | awk '{print $1}' | tr '/' '-'
}

_ec2_clock() {
    printf '%s\n' "$1" | tr 'T' ' ' | awk '{print $2}' | sed 's/Z$//' | sed 's/+00:00$//' | sed 's/\.[0-9][0-9]*$//'
}

_ec2_begin_date="$(_ec2_date_slash "$BEGIN_TIME")"
_ec2_end_date="$(_ec2_date_slash "$END_TIME")"
_ec2_begin_date_hyphen="$(_ec2_date_hyphen "$BEGIN_TIME")"
_ec2_end_date_hyphen="$(_ec2_date_hyphen "$END_TIME")"
_ec2_begin_clock="$(_ec2_clock "$BEGIN_TIME")"
_ec2_end_clock="$(_ec2_clock "$END_TIME")"

: "${BEGIN_TIME_SLASH:=${_ec2_begin_date} ${_ec2_begin_clock}}"
: "${END_TIME_SLASH:=${_ec2_end_date} ${_ec2_end_clock}}"
: "${BEGIN_TIME_ISO:=${_ec2_begin_date_hyphen}T${_ec2_begin_clock}Z}"
: "${END_TIME_ISO:=${_ec2_end_date_hyphen}T${_ec2_end_clock}Z}"

unset _ec2_begin_date _ec2_end_date
unset _ec2_begin_date_hyphen _ec2_end_date_hyphen
unset _ec2_begin_clock _ec2_end_clock

: "${TIUP_METRICS_SCRIPT:=${SCRIPT_DIR}/tiup_metrics.sh}"
