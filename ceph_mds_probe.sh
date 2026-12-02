#!/bin/sh

#
# CephFS MDS tuning probe: continuous timestamped sampling for
# mds_max_caps_per_client / max_mds sizing decisions.
#
# Centralized: run on any admin node; samples active MDS ranks via
# `ceph tell`.
#
# Run >= 24h for a baseline; re-run with a different --tag after config
# changes so the two collections can be compared. Step-by-step
# instructions for such a run, to hand to whoever runs it:
# doc/ceph_mds_probe_24h_collection_instructions.md
# https://github.com/clyso/ceph_diagnostics/blob/main/doc/ceph_mds_probe_24h_collection_instructions.md
#
# Every stream runs in its own background worker, so a slow or hung
# `ceph tell` on one stream (or on one rank) never delays the others.
# The set of sampled MDSs is re-discovered every --discovery-interval
# seconds, so ranks that fail over to another daemon during a long run
# keep being sampled.
#
# Output layout (<out-dir>/mds-probe_<tag>_<ts>_XXXXXX/):
#
#   run/                        pid, running flag, internal state
#   meta/                       run info, active mdss, fs dump, mds metadata,
#                               effective MDS options, perf schemas, errors,
#                               quality-report
#   fs-perf-stats.<day>.jsonl   per-client workload snapshots (30s)
#   fs-status-<fs>.<day>.jsonl  per-rank req/s, cache and standby list (60s)
#   health.<day>.jsonl          cluster health detail (300s)
#   perf-<mds>.<day>.jsonl      raw perf counters (5s)
#   objecter-<mds>.<day>.jsonl  MDS -> OSD requests in flight (60s)
#   session-<mds>.<day>.jsonl   per-session caps (180s)
#   loads-<mds>.<day>.jsonl     balancer / subtree load, depth-limited (900s)
#   mempools-<mds>.<day>.jsonl  cache memory accounting (300s)
#   cache-<mds>.<day>.log       cache status snapshots (60s)
#   histops-<mds>.<day>.log     historic ops by duration + ops in flight (300s)
#   osd-perf-<osd>.<day>.jsonl  metadata pool OSDs, filtered perf (300s)
#   osd-histops-<osd>.<day>.log metadata pool OSDs, slow/blocked ops (300s)
#   host-<mds>.<day>.log        per-thread CPU on the MDS host (--ssh)
#   daemonperf-<mds>.<day>.log  daemonperf on the MDS host (--daemonperf)
#
# Data files carry the local date and roll over at midnight. The file
# name is taken when a sample starts, so a file can end with a few
# records from just after midnight: order the records by "t", not by
# file. A sample that fails is recorded as {"ts","t","mds","rc","error"}
# instead of being dropped, so a gap in a stream is always explained.
#
# Unless --no-compress, every data file is gzipped as it is written
# (<file>.gz): each record, snapshot or remote session is appended as
# one more gzip member, so what is on disk is always readable (zcat,
# gzip.open) and a crash loses at most the record being written. The
# files are repacked as single gzip streams before the archive is made.
#
# --ssh uses the cephadm SSH identity (ceph cephadm get-user /
# get-ssh-config / config-key get mgr/cephadm/ssh_identity_key); the
# private key is kept in an in-memory ssh-agent, or in a 0600 file on
# tmpfs that is shredded on exit. Use --plain-ssh for your own identity.
#
# Stop a detached run with `--stop`, check on it with `--status`.
#

CEPH="${CEPH:-ceph}"
CEPH_CONFIG_FILE="${CEPH_CONFIG_FILE:-/etc/ceph/ceph.conf}"
CEPH_TIMEOUT="${CEPH_TIMEOUT:-10}"
TELL_TIMEOUT="${TELL_TIMEOUT:-120}"
PERF_INTERVAL="${PERF_INTERVAL:-5}"
FS_PERF_INTERVAL="${FS_PERF_INTERVAL:-30}"
FS_STATUS_INTERVAL="${FS_STATUS_INTERVAL:-60}"
CACHE_INTERVAL="${CACHE_INTERVAL:-60}"
OBJECTER_INTERVAL="${OBJECTER_INTERVAL:-60}"
SESSION_INTERVAL="${SESSION_INTERVAL:-180}"
HISTOPS_INTERVAL="${HISTOPS_INTERVAL:-300}"
# also take the time-ordered dump_historic_ops (Y/N)
HISTOPS_RECENT="${HISTOPS_RECENT:-N}"
HEALTH_INTERVAL="${HEALTH_INTERVAL:-300}"
LOADS_INTERVAL="${LOADS_INTERVAL:-900}"
# `dump loads` holds mds_lock while it walks the hot dirfrags and formats
# every one of them; without a depth limit that stalls every client
# request on a busy MDS for seconds. -1 = no limit (the old behaviour).
LOADS_DEPTH="${LOADS_DEPTH:-2}"
MEMPOOLS_INTERVAL="${MEMPOOLS_INTERVAL:-300}"
OSD_INTERVAL="${OSD_INTERVAL:-300}"
DISCOVERY_INTERVAL="${DISCOVERY_INTERVAL:-60}"
OSD_LIMIT="${OSD_LIMIT:-4}"
MAX_PARALLEL="${MAX_PARALLEL:-8}"
REMOTE_RETRY="${REMOTE_RETRY:-120}"
DURATION="${DURATION:-86400}"
OUT_DIR="${OUT_DIR:-/var/log/ceph}"
TAG="${TAG:-}"
FS="${FS:-}"
SKIP_SESSIONS="${SKIP_SESSIONS:-N}"
ENABLE_STATS_MODULE="${ENABLE_STATS_MODULE:-N}"
ARCHIVE="${ARCHIVE:-Y}"
COMPRESS="${COMPRESS:-Y}"
VERBOSE="${VERBOSE:-N}"
USE_SSH="${USE_SSH:-N}"
PLAIN_SSH="${PLAIN_SSH:-N}"
DO_DAEMONPERF="${DO_DAEMONPERF:-N}"
SSH_OPTS="${SSH_OPTS:-}"
SPACE_CHECK="${SPACE_CHECK:-Y}"
MIN_FREE_PCT="${MIN_FREE_PCT:-10}"
FORCE="${FORCE:-N}"
QUALITY_STRICT="${QUALITY_STRICT:-N}"
ACTION=run
RUN_DIR="${RUN_DIR:-}"
CURRENT_LINK=""

# Effective values of these are recorded per MDS daemon in
# meta/options-<mds>.json; the analyzer reads its baselines from there.
MDS_OPTS_OF_INTEREST='mds_cache_memory_limit
mds_cache_reservation
mds_health_cache_threshold
mds_cache_trim_threshold
mds_cache_trim_decay_rate
mds_cache_trim_interval
mds_max_caps_per_client
mds_min_caps_per_client
mds_min_caps_working_set
mds_recall_max_caps
mds_recall_max_decay_rate
mds_recall_max_decay_threshold
mds_recall_global_max_decay_threshold
mds_recall_warning_threshold
mds_recall_warning_decay_rate
mds_session_cache_liveness_decay_rate
mds_session_cache_liveness_magnitude
mds_session_cap_acquisition_throttle
mds_session_cap_acquisition_decay_rate
mds_session_max_caps_throttle_ratio
mds_cap_acquisition_throttle_retry_request_timeout
mds_op_history_size
mds_op_history_duration
mds_op_complaint_time
mds_bal_interval
mds_bal_fragment_size_max
mds_bal_split_size
mds_bal_merge_size
mds_log_max_segments
mds_log_max_events
mds_session_blocklist_on_timeout
mds_beacon_grace
mds_client_delegate_inos_pct
mds_client_prealloc_inos
mds_cap_revoke_eviction_timeout'

#
# Functions
#

usage()
{
    echo
    echo "usage: $0 [options]"
    echo
    echo "Options:"
    echo
    echo "  -h | --help                     print this help and exit"
    echo "  -c | --ceph-config-file <file>  ceph configuration file"
    echo "  -t | --timeout <sec>            timeout for quick ceph operations"
    echo "                                  (default ${CEPH_TIMEOUT})"
    echo "  -T | --tell-timeout <sec>       timeout for ceph tell operations"
    echo "                                  (default ${TELL_TIMEOUT})"
    echo "  -d | --duration <sec>           probe duration, 0 = until stopped"
    echo "                                  (default ${DURATION})"
    echo "  -i | --perf-interval <sec>      perf dump sampling interval"
    echo "                                  (default ${PERF_INTERVAL})"
    echo "      --fs-perf-interval <sec>    fs perf stats sampling interval"
    echo "                                  (default ${FS_PERF_INTERVAL})"
    echo "      --fs-status-interval <sec>  fs status sampling interval, 0 = disable"
    echo "                                  (default ${FS_STATUS_INTERVAL})"
    echo "      --cache-interval <sec>      cache status sampling interval"
    echo "                                  (default ${CACHE_INTERVAL})"
    echo "      --objecter-interval <sec>   objecter_requests sampling interval,"
    echo "                                  0 = disable (default ${OBJECTER_INTERVAL})"
    echo "  -s | --session-interval <sec>   session ls sampling interval, 0 = disable"
    echo "                                  (default ${SESSION_INTERVAL})"
    echo "      --skip-sessions             same as --session-interval 0"
    echo "      --histops-interval <sec>    historic ops / ops in flight sampling"
    echo "                                  interval, 0 = disable"
    echo "                                  (default ${HISTOPS_INTERVAL})"
    echo "      --skip-histops              same as --histops-interval 0"
    echo "      --histops-recent            also sample dump_historic_ops (the most"
    echo "                                  recent ops, not only the slowest)"
    echo "      --loads-interval <sec>      dump loads sampling interval, 0 = disable"
    echo "                                  (default ${LOADS_INTERVAL}); dump loads"
    echo "                                  blocks the MDS while it runs, see USAGE.md"
    echo "      --loads-depth <n>           dirfrag depth of dump loads, -1 = no"
    echo "                                  limit (default ${LOADS_DEPTH})"
    echo "      --mempools-interval <sec>   dump_mempools sampling interval,"
    echo "                                  0 = disable (default ${MEMPOOLS_INTERVAL})"
    echo "      --health-interval <sec>     cluster health detail sampling"
    echo "                                  interval, 0 = disable"
    echo "                                  (default ${HEALTH_INTERVAL})"
    echo "      --osd-limit <n>             sample this many metadata pool OSDs,"
    echo "                                  0 = disable (default ${OSD_LIMIT})"
    echo "      --osd-interval <sec>        metadata pool OSD sampling interval"
    echo "                                  (default ${OSD_INTERVAL})"
    echo "      --discovery-interval <sec>  how often the active MDS set is"
    echo "                                  re-discovered (default ${DISCOVERY_INTERVAL})"
    echo "      --max-parallel <n>          max concurrent ceph calls per stream"
    echo "                                  (default ${MAX_PARALLEL})"
    echo "  -f | --fs <name>                only sample MDS ranks of this filesystem"
    echo "  -o | --out-dir <dir>            base directory for the run directory"
    echo "                                  (default ${OUT_DIR})"
    echo "      --tag <name>                tag for the run, e.g. before-max-mds-4"
    echo "      --ssh                       also sample per-thread CPU (top -b -H)"
    echo "                                  on the MDS hosts over ssh"
    echo "      --daemonperf                also run daemonperf on the MDS hosts"
    echo "                                  (implies --ssh)"
    echo "      --plain-ssh                 use the invoking user's ssh identity"
    echo "                                  instead of the cephadm one"
    echo "      --archive                   pack the run directory into a tar.gz"
    echo "                                  on exit (the directory is kept;"
    echo "                                  this is the default)"
    echo "      --no-archive                do not pack the run directory on exit"
    echo "      --no-compress               write the data files uncompressed"
    echo "                                  (default: gzip them as they are written)"
    echo "      --enable-stats-module       enable the mgr stats module if it is"
    echo "                                  off (needed for fs perf stats);"
    echo "                                  restored on exit"
    echo "      --no-space-check            do not estimate the data volume and"
    echo "                                  check the free space before starting,"
    echo "                                  nor stop when --out-dir runs below"
    echo "                                  MIN_FREE_PCT% free (default ${MIN_FREE_PCT})"
    echo "      --force                     start even if the estimated data"
    echo "                                  volume does not fit in --out-dir"
    echo "      --stop                      stop the running probe in --out-dir"
    echo "      --status                    show the state of the probe in --out-dir"
    echo "      --run-dir <dir>             run directory for --stop/--status/--pack"
    echo "      --pack                      (re)create the tar.gz of a run directory"
    echo "  -v | --verbose                  be verbose"
    echo "  -V | --version                  print script version and exit"
    echo
}

info() {
    echo "$*" >&2
    # also into the run directory: the estimate, the warnings and the
    # reason of a stop have to travel with the archive, not only with
    # whatever file the caller redirected stderr to
    if [ -n "${RUN_DIR}" ] && [ -d "${RUN_DIR}/run" ]; then
        echo "$(now_iso) $*" >> "${RUN_DIR}/run/probe.log"
    fi
    return 0
}

log() {
    local line
    line="$(now_iso) $*"
    echo "${line}" >&2
    if [ -n "${RUN_DIR}" ] && [ -d "${RUN_DIR}/run" ]; then
        echo "${line}" >> "${RUN_DIR}/run/probe.log"
    fi
    return 0
}

version() {
    md5sum "$(command -v $0)" | cut -d' ' -f1
}

now_iso() {
    date -Is
}

day() {
    date +%Y%m%d
}

# running: the probe keeps sampling while the flag file exists. Using a
# file rather than a signal means `--stop` lets every sampler finish the
# call it is in the middle of instead of killing it.
running() {
    [ -f "${RUN_DIR}/run/running" ]
}

# nap <sec>: sleep in 1s steps so a stop is noticed quickly
nap() {
    local n="$1"

    while [ "${n}" -gt 0 ] && running; do
        sleep 1
        n=$((n - 1))
    done
}

# nap_rest <round-start> <interval>: sleep what is left of the interval
# after the round's own work, so the sampling period is the interval and
# not interval + call time. Never busy-loops: a round that overruns its
# interval still yields for a second.
nap_rest() {
    local rest

    rest=$(($1 + $2 - $(date +%s)))
    [ "${rest}" -gt 0 ] || rest=1
    nap "${rest}"
}

# run_parallel <fn> <item>...: run "fn item" for every item, at most
# MAX_PARALLEL at a time. One slow rank delays only the rest of its own
# batch, never another stream.
run_parallel() {
    local fn="$1"; shift
    local n=0
    local item

    for item in "$@"; do
        "${fn}" "${item}" &
        n=$((n + 1))
        if [ "${n}" -ge "${MAX_PARALLEL}" ]; then
            wait
            n=0
        fi
    done
    wait
}

# append <file>: stdin to the end of <file>, or with compression to
# <file>.gz as one more gzip member: concatenated members are a single
# valid gzip stream. One writer per file: gzip writes a member in more
# than one write(2), so two writers would interleave them.
append() {
    if [ "${COMPRESS}" = Y ]; then
        gzip -c >> "$1.gz"
    else
        cat >> "$1"
    fi
}

# append_stream <file> [<regex>]: append() for the output of a long
# lived remote command. gzip holds its output until it has enough to
# write, so a 10 minute top session piped into one gzip would leave
# nothing on disk until the session ends: the stream would look empty to
# --status and a killed probe would lose the whole session. A new member
# is started at every line matching <regex> (a new top snapshot) and
# every 60 lines at the latest.
append_stream() {
    if [ "${COMPRESS}" = Y ]; then
        awk -v out="$1.gz" -v pat="$2" '
            BEGIN { gsub(/\047/, "\047\\\047\047", out); cmd = "gzip -c >> \047" out "\047" }
            n && ((pat != "" && $0 ~ pat) || n >= 60) { close(cmd); n = 0 }
            { print | cmd; n++ }
            END { close(cmd) }'
    else
        cat >> "$1"
    fi
}

# rd <file>: a data file's content, compressed or not. A last member cut
# short (a writer killed mid-record) yields what precedes it.
rd() {
    gzip -dcf "$1" 2>/dev/null
}

# stream_file <base> [<name>]: data file for a stream, dated so files
# roll over at midnight
stream_file() {
    if [ -n "$2" ]; then
        echo "${RUN_DIR}/$1-$2.$(day)"
    else
        echo "${RUN_DIR}/$1.$(day)"
    fi
}

#
# record_json <outfile> <mds|-> <jq-filter> <cmd>...
#
# One JSONL record per sample: {"ts","t","mds","data"} on success,
# {"ts","t","mds","rc","error"} when the command fails or does not
# return JSON. Failures are recorded rather than dropped so that a gap
# in a stream can always be told apart from an idle MDS.
#
# RECORD_JSON_RC is the command's own exit code, so that a caller can
# tell a reply that is not json from a command that did not answer.
#
RECORD_JSON_RC=0

# json_finite: Ceph's JSON formatter prints non-finite doubles bare
# (`dump loads` has "halflife":-inf), which is not JSON. jq 1.6 accepts
# them and writes -DBL_MAX, which is not JSON either (every record of the
# stream is lost to the analyzer); jq 1.7 rejects the whole reply. Turn
# them into null before jq sees them. One value per pass, so that
# adjacent ones ([inf,inf]) are all caught; a value can also start a
# line, as in an array that is pretty-printed one element per line.
json_finite() {
    sed -E -e ':a' \
        -e 's/(^|:|,|\[)([[:space:]]*)-?(inf|nan)([[:space:]]*([],}]|$))/\1\2null\4/' \
        -e 'ta'
}

# err_msg <file>: the start of a command's stderr, without the messenger
# chatter of the ceph CLI (ms_handle_reset ...) that would hide the error
err_msg() {
    grep -v 'ms_handle_reset' "$1" 2>/dev/null | head -c 500 | tr -d '\000'
}

record_json() {
    local out="$1"; shift
    local mds="$1"; shift
    local filter="$1"; shift
    local err raw rc json ts t msg record_rc

    record_rc=1

    err=$(mktemp "${RUN_DIR}/run/tmp/err.XXXXXX" 2>/dev/null) || err=""
    if [ -n "${err}" ]; then
        raw=$(PYTHONUNBUFFERED=1 "$@" 2>"${err}")
        rc=$?
    else
        raw=$(PYTHONUNBUFFERED=1 "$@" 2>/dev/null)
        rc=$?
    fi
    RECORD_JSON_RC=${rc}
    ts=$(now_iso)
    t=$(date +%s)

    # normalize to a single line (some builds pretty-print or emit
    # leading whitespace)
    if [ ${rc} -eq 0 ] &&
       json=$(printf '%s' "${raw}" | json_finite | jq -c "${filter}" 2>/dev/null) &&
       [ -n "${json}" ]; then
        record_rc=0
        if [ "${mds}" = "-" ]; then
            printf '{"ts":"%s","t":%s,"data":%s}\n' "${ts}" "${t}" "${json}"
        else
            printf '{"ts":"%s","t":%s,"mds":"%s","data":%s}\n' \
                   "${ts}" "${t}" "${mds}" "${json}"
        fi | append "${out}"
    else
        msg=""
        [ -n "${err}" ] && msg=$(err_msg "${err}")
        [ -n "${msg}" ] || msg=$(printf '%s' "${raw}" | head -c 500)
        [ -n "${msg}" ] || msg="no output"
        msg=$(printf '%s' "${msg}" | jq -Rs . 2>/dev/null)
        [ -n "${msg}" ] || msg='"unprintable error"'
        if [ "${mds}" = "-" ]; then
            printf '{"ts":"%s","t":%s,"rc":%s,"error":%s}\n' \
                   "${ts}" "${t}" "${rc}" "${msg}"
        else
            printf '{"ts":"%s","t":%s,"mds":"%s","rc":%s,"error":%s}\n' \
                   "${ts}" "${t}" "${mds}" "${rc}" "${msg}"
        fi | append "${out}"
    fi
    [ -n "${err}" ] && rm -f "${err}"
    return ${record_rc}
}

# record_text <outfile> <label> <cmd>...: snapshot with a header, for
# the commands that have no json formatter. stderr is not mixed into the
# data (the ceph CLI prints messenger chatter there on every call); a
# failed command adds a "!!! rc=<n>: <stderr>" line that the quality
# report counts as an error.
record_text() {
    local out="$1"; shift
    local label="$1"; shift
    local err rc msg

    err=$(mktemp "${RUN_DIR}/run/tmp/err.XXXXXX" 2>/dev/null) || err=""
    {
        echo "=== $(now_iso) ${label} ==="
        PYTHONUNBUFFERED=1 "$@" 2>"${err:-/dev/null}"
        rc=$?
        if [ ${rc} -ne 0 ]; then
            msg=""
            [ -n "${err}" ] && msg=$(err_msg "${err}" | tr '\n' ' ')
            echo "!!! rc=${rc}: ${msg:-no output}"
        fi
    } | append "${out}"
    [ -n "${err}" ] && rm -f "${err}"
    return 0
}

# meta_json <file> <cmd>...: one-shot metadata into meta/<file>.
# stderr is only kept when the command actually failed: a ceph CLI that
# chats on stderr (a dev build prints banners) would otherwise fill
# meta/errors.log with noise and make the quality report cry wolf.
meta_json() {
    local out="$1"; shift

    meta_run "${RUN_DIR}/meta/${out}" "$@"
}

# meta_run <outfile> <cmd>...: same, for an explicit path
meta_run() {
    local out="$1"; shift
    local err rc

    err=$(mktemp "${RUN_DIR}/run/tmp/meta.XXXXXX" 2>/dev/null) || err=""
    if [ -n "${err}" ]; then
        PYTHONUNBUFFERED=1 "$@" > "${out}" 2>"${err}"
        rc=$?
        if [ ${rc} -ne 0 ]; then
            {
                printf '%s rc=%s %s\n' "$(now_iso)" "${rc}" "$*"
                head -c 1000 "${err}"
                echo
            } >> "${RUN_DIR}/meta/errors.log"
        fi
        rm -f "${err}"
    else
        PYTHONUNBUFFERED=1 "$@" > "${out}" 2>/dev/null
        rc=$?
    fi
    return ${rc}
}

#
# Remote access (--ssh / --daemonperf)
#
# By default the cephadm SSH identity is used, so no extra credentials
# are needed on the admin node and no ceph CLI is needed on the MDS
# hosts: remote ceph commands go through the host's own deployed
# cephadm binary. The private key never reaches persistent storage.
#
SSH_USER=""
SSH_CONFIG_OPT=""
SSH_IDENT_OPT=""
SSH_SECDIR=""
SSH_AGENT_PID=""
REMOTE_SUDO=""
FSID=""

setup_ssh() {
    local key cfg i

    if ! command -v ssh > /dev/null 2>&1; then
        info "WARNING: ssh not found, disabling --ssh/--daemonperf"
        USE_SSH=N
        DO_DAEMONPERF=N
        return 1
    fi

    if [ "${PLAIN_SSH}" = Y ]; then
        SSH_USER=$(id -un)
        [ "${SSH_USER}" = root ] || REMOTE_SUDO="sudo "
        log "remote access: plain ssh as ${SSH_USER}"
        return 0
    fi

    SSH_USER=$(${CEPH} cephadm get-user 2>/dev/null | tr -d '[:space:]')
    case "${SSH_USER}" in
        ''|*rror*) SSH_USER=root ;;
    esac

    key=$(${CEPH} config-key get mgr/cephadm/ssh_identity_key 2>/dev/null)
    case "${key}" in
        *"PRIVATE KEY"*) ;;
        *)
            info "WARNING: no cephadm ssh identity in config-key" \
                 "(mgr/cephadm/ssh_identity_key), falling back to plain ssh"
            PLAIN_SSH=Y
            setup_ssh
            return
            ;;
    esac

    cfg=$(${CEPH} cephadm get-ssh-config 2>/dev/null)
    case "${cfg}" in
        *Host*) ;;
        *) cfg='Host *
  StrictHostKeyChecking no
  UserKnownHostsFile /dev/null
  ConnectTimeout 30
  LogLevel ERROR' ;;
    esac

    # private scratch directory on tmpfs (RAM), never on the data disk
    SSH_SECDIR=$(mktemp -d -p /dev/shm mds-probe.XXXXXX 2>/dev/null) ||
        SSH_SECDIR=$(mktemp -d)
    chmod 700 "${SSH_SECDIR}"
    (umask 077; printf '%s\n' "${cfg}" > "${SSH_SECDIR}/ssh_config")
    SSH_CONFIG_OPT="-F ${SSH_SECDIR}/ssh_config"

    if command -v ssh-agent > /dev/null 2>&1 &&
       command -v ssh-add > /dev/null 2>&1; then
        ssh-agent -D -a "${SSH_SECDIR}/agent.sock" > /dev/null 2>&1 &
        SSH_AGENT_PID=$!
        i=0
        while [ ! -S "${SSH_SECDIR}/agent.sock" ] && [ ${i} -lt 20 ]; do
            sleep 1
            i=$((i + 1))
        done
        if printf '%s\n' "${key}" |
           SSH_AUTH_SOCK="${SSH_SECDIR}/agent.sock" ssh-add - > /dev/null 2>&1; then
            SSH_AUTH_SOCK="${SSH_SECDIR}/agent.sock"
            export SSH_AUTH_SOCK
            log "remote access: cephadm identity (user ${SSH_USER}) in an in-memory ssh-agent"
        else
            kill "${SSH_AGENT_PID}" 2>/dev/null
            SSH_AGENT_PID=""
        fi
    fi

    if [ -z "${SSH_AGENT_PID}" ]; then
        (umask 077; printf '%s\n' "${key}" > "${SSH_SECDIR}/id_cephadm")
        chmod 600 "${SSH_SECDIR}/id_cephadm"
        SSH_IDENT_OPT="-i ${SSH_SECDIR}/id_cephadm -o IdentitiesOnly=yes"
        log "remote access: cephadm identity (user ${SSH_USER}) in ${SSH_SECDIR}/id_cephadm (removed on exit)"
    fi

    key=
    [ "${SSH_USER}" = root ] || REMOTE_SUDO="sudo "
    return 0
}

cleanup_ssh() {
    [ -n "${SSH_AGENT_PID}" ] && kill "${SSH_AGENT_PID}" 2>/dev/null
    if [ -n "${SSH_SECDIR}" ] && [ -d "${SSH_SECDIR}" ]; then
        if [ -f "${SSH_SECDIR}/id_cephadm" ]; then
            shred -u "${SSH_SECDIR}/id_cephadm" 2>/dev/null ||
                rm -f "${SSH_SECDIR}/id_cephadm"
        fi
        rm -rf "${SSH_SECDIR}"
    fi
    SSH_AGENT_PID=""
    SSH_SECDIR=""
    return 0
}

# remote_sh <host> <command>...
remote_sh() {
    local host="$1"; shift

    ssh -n -o BatchMode=yes -o ConnectTimeout=10 -o LogLevel=ERROR \
        ${SSH_CONFIG_OPT} ${SSH_IDENT_OPT} ${SSH_OPTS} \
        -l "${SSH_USER}" "${host}" "$@"
}

# remote_sh_tty <host> <command>...: daemonperf sizes its table from the
# tty on stdin, so it needs a pty
remote_sh_tty() {
    local host="$1"; shift

    ssh -tt -o BatchMode=yes -o ConnectTimeout=10 -o LogLevel=ERROR \
        ${SSH_CONFIG_OPT} ${SSH_IDENT_OPT} ${SSH_OPTS} \
        -l "${SSH_USER}" "${host}" "$@" < /dev/null
}

# remote_ceph_prefix <daemon>: shell snippet that locates the deployed
# cephadm binary on the remote host and enters the daemon's container,
# so the MDS hosts need no ceph CLI of their own
remote_ceph_prefix() {
    printf 'CB=$(ls -t /var/lib/ceph/%s/cephadm.* 2>/dev/null | head -1); [ -n "$CB" ] || { echo "no /var/lib/ceph/%s/cephadm.* on $(hostname)" >&2; exit 2; }; %spython3 "$CB" shell --fsid %s --name %s --' \
        "${FSID}" "${FSID}" "${REMOTE_SUDO}" "${FSID}" "$1"
}

mds_host() {
    ${CEPH} mds metadata "${1#mds.}" -f json 2>/dev/null |
        jq -r '.hostname // empty' 2>/dev/null
}

# host_addr <host>: the address cephadm itself connects to; the bare
# hostname does not always resolve from the admin node. Falls back to the
# hostname when the orchestrator does not know the host.
host_addr() {
    local addr

    addr=$(${CEPH} orch host ls -f json 2>/dev/null |
           jq -r --arg h "$1" '.[] | select(.hostname == $h) | .addr // empty' 2>/dev/null |
           head -1)
    echo "${addr:-$1}"
}

#
# Discovery
#
# The active MDS set is re-read every DISCOVERY_INTERVAL seconds. Every
# sampler reads run/current-mdss at the start of each round, so a rank
# that fails over to another daemon during a long run keeps being
# sampled without restarting anything. meta/active-mdss keeps the union
# of every daemon ever seen, which is what the analyzer enumerates.
#
get_active_mdss() {
    local filter

    if [ -n "${FS}" ]; then
        filter=".filesystems[] | select(.mdsmap.fs_name == \"${FS}\")"
    else
        filter=".filesystems[]"
    fi

    ${CEPH} fs dump -f json 2>/dev/null |
        jq -r "[${filter}.mdsmap.info[] |
                select(.state | contains(\"active\")) |
                (.name | if startswith(\"mds.\") then . else \"mds.\" + . end)] |
                unique | .[]"
}

get_fs_list() {
    if [ -n "${FS}" ]; then
        echo "${FS}"
    else
        ${CEPH} fs ls -f json 2>/dev/null | jq -r '.[].name' 2>/dev/null
    fi
}

current_mdss() {
    cat "${RUN_DIR}/run/current-mdss" 2>/dev/null
}

current_fses() {
    cat "${RUN_DIR}/run/fs-list" 2>/dev/null
}

current_osds() {
    cat "${RUN_DIR}/run/osd-list" 2>/dev/null
}

# note_mdss <mds>...: update the current set and the union, collect the
# per-daemon metadata of daemons seen for the first time
note_mdss() {
    local new="$1"
    local d

    printf '%s\n' "${new}" > "${RUN_DIR}/run/current-mdss"

    for d in ${new}; do
        if ! grep -qx "${d}" "${RUN_DIR}/meta/active-mdss" 2>/dev/null; then
            echo "${d}" >> "${RUN_DIR}/meta/active-mdss"
            echo "$(now_iso) new active mds: ${d}" >> "${RUN_DIR}/meta/mds-changes.log"
            [ "${META_READY}" = Y ] && collect_mds_meta "${d}"
        fi
    done
}

#
# Metadata pool OSDs: the MDS is only as fast as the pool its journal
# and dentries live in, so the OSDs carrying the most metadata PGs are
# sampled too. Without this a slow metadata pool looks exactly like a
# slow MDS.
#
get_metadata_osds() {
    local fs pool pid

    for fs in $(current_fses); do
        pid=$(${CEPH} fs get "${fs}" -f json 2>/dev/null |
              jq -r '.mdsmap.metadata_pool // empty' 2>/dev/null)
        [ -n "${pid}" ] || continue
        pool=$(${CEPH} osd pool ls detail -f json 2>/dev/null |
               jq -r --argjson id "${pid}" \
                  '.[] | select(.pool_id == $id) | .pool_name' 2>/dev/null)
        [ -n "${pool}" ] || continue
        echo "${pool}" >> "${RUN_DIR}/meta/metadata-pools"
        ${CEPH} pg ls-by-pool "${pool}" -f json 2>/dev/null |
            jq -r '[(.pg_stats // .)[]? | .acting_primary] |
                   group_by(.) | map({osd: .[0], n: length}) |
                   sort_by(-.n) | .[].osd' 2>/dev/null
    done | grep -E '^[0-9]+$' | awk '!seen[$0]++' | head -n "${OSD_LIMIT}"
}

#
# One-shot metadata
#
collect_mds_meta() {
    local d="$1"
    local want

    meta_run "${RUN_DIR}/meta/perf-schema-${d}.json" \
        ${CEPH_TELL} tell "${d}" perf schema -f json

    meta_run "${RUN_DIR}/meta/config-diff-${d}.json" \
        ${CEPH_TELL} tell "${d}" config diff -f json

    # Effective per-daemon values, not the mds section value: a rank
    # level override or a runtime `config set` on one daemon is exactly
    # what `ceph config get mds <opt>` cannot show, and the analyzer
    # takes its baselines from here.
    want=$(printf '%s\n' "${MDS_OPTS_OF_INTEREST}" | jq -R . | jq -sc .)
    meta_run "${RUN_DIR}/run/tmp/cfg-${d}.json" \
        ${CEPH} config show-with-defaults "${d}" -f json
    if ! jq --argjson want "${want}" \
            'map(select(.name as $n | $want | index($n))) |
             map({(.name): .value}) | add // {}' \
            "${RUN_DIR}/run/tmp/cfg-${d}.json" \
            > "${RUN_DIR}/meta/options-${d}.json" 2>/dev/null; then
        echo '{}' > "${RUN_DIR}/meta/options-${d}.json"
    fi
    rm -f "${RUN_DIR}/run/tmp/cfg-${d}.json"
    if [ ! -s "${RUN_DIR}/meta/options-${d}.json" ]; then
        echo '{}' > "${RUN_DIR}/meta/options-${d}.json"
    fi

    if [ "${USE_SSH}" = Y ]; then
        collect_host_meta "${d}"
    fi
    return 0
}

collect_host_meta() {
    local d="$1"
    local host addr

    host=$(mds_host "${d}")
    if [ -z "${host}" ]; then
        echo "$(now_iso) cannot resolve host of ${d}" >> "${RUN_DIR}/meta/errors.log"
        return 1
    fi
    addr=$(host_addr "${host}")
    echo "${addr}" > "${RUN_DIR}/run/host-${d}"

    remote_sh "${addr}" 'hostname -f; uname -r; nproc;
        lscpu 2>/dev/null | grep -E "Model name|Socket|NUMA node\(s\)|Thread|MHz";
        cat /sys/devices/system/cpu/cpu0/cpufreq/scaling_governor 2>/dev/null;
        free -g; uptime' \
        > "${RUN_DIR}/meta/host-info-${d}.txt" 2>&1 ||
        info "WARNING: ${d} host ${host} (${addr}) not reachable over ssh," \
             "host samplers will retry every ${REMOTE_RETRY}s"
    return 0
}

collect_meta() {
    local d

    {
        echo "start: $(now_iso)"
        echo "probe-version: $(version)"
        echo "tag: ${TAG}"
        echo "duration: ${DURATION}"
        echo "fs: ${FS:-all}"
        echo "perf-interval: ${PERF_INTERVAL}"
        echo "fs-perf-interval: ${FS_PERF_INTERVAL}"
        echo "fs-status-interval: ${FS_STATUS_INTERVAL}"
        echo "cache-interval: ${CACHE_INTERVAL}"
        echo "objecter-interval: ${OBJECTER_INTERVAL}"
        echo "session-interval: ${SESSION_INTERVAL}"
        echo "histops-interval: ${HISTOPS_INTERVAL}"
        echo "histops-recent: ${HISTOPS_RECENT}"
        echo "loads-interval: ${LOADS_INTERVAL}"
        echo "loads-depth: ${LOADS_DEPTH}"
        echo "mempools-interval: ${MEMPOOLS_INTERVAL}"
        echo "health-interval: ${HEALTH_INTERVAL}"
        echo "osd-interval: ${OSD_INTERVAL}"
        echo "osd-limit: ${OSD_LIMIT}"
        echo "discovery-interval: ${DISCOVERY_INTERVAL}"
        echo "ssh: ${USE_SSH}"
        echo "daemonperf: ${DO_DAEMONPERF}"
        echo "compress: ${COMPRESS}"
        echo "host: $(hostname -f 2>/dev/null || hostname)"
        echo "ceph: $(${CEPH} version 2>/dev/null)"
        echo "fsid: ${FSID}"
    } > "${RUN_DIR}/meta/probe-info"

    meta_json fs-dump.json      ${CEPH} fs dump -f json
    meta_json mds-metadata.json ${CEPH} mds metadata -f json
    meta_json versions.json     ${CEPH} versions -f json
    meta_json config-dump.json  ${CEPH} config dump -f json
    meta_json osd-pool-ls-detail.json ${CEPH} osd pool ls detail -f json

    # kept for compatibility with earlier runs; the analyzer prefers
    # the per-daemon effective values in meta/options-<mds>.json
    meta_run "${RUN_DIR}/meta/mds_max_caps_per_client" \
        ${CEPH} config get mds mds_max_caps_per_client
    meta_run "${RUN_DIR}/meta/mds_cache_memory_limit" \
        ${CEPH} config get mds mds_cache_memory_limit
    meta_run "${RUN_DIR}/meta/mds_recall_max_caps" \
        ${CEPH} config get mds mds_recall_max_caps

    for d in $(current_mdss); do
        collect_mds_meta "${d}"
    done
}

collect_meta_final() {
    meta_json fs-dump-end.json ${CEPH} fs dump -f json
    meta_json status-end.json  ${CEPH} status -f json
    meta_run "${RUN_DIR}/meta/cluster-log.txt" \
        ${CEPH} log last 10000 cluster
    echo "end: $(now_iso)" >> "${RUN_DIR}/meta/probe-info"
    return 0
}

#
# Samplers (one call, one record)
#
sample_perf_one() {
    record_json "$(stream_file perf "$1").jsonl" "$1" . \
        ${CEPH_TELL} tell "$1" perf dump -f json
}

sample_objecter_one() {
    # what the MDS is waiting for in the metadata pool: the difference
    # between "the MDS is slow" and "the OSDs under it are slow"
    record_json "$(stream_file objecter "$1").jsonl" "$1" . \
        ${CEPH_TELL} tell "$1" objecter_requests -f json
}

# `dump loads` runs under mds_lock: the MDS walks the dentries of every
# dirfrag with load on it and formats each one before it serves any other
# request. Unlimited, that is tens of MB of JSON on a busy MDS and every
# client request stalls 1-5 s for it, every sample. The depth (the "depth"
# argument, quincy and later) bounds both the walk and the output to the
# top levels of the tree, which is all the analyzer uses: it ranks the
# busiest subtrees, and the load of a subtree is carried by its top
# dirfrag (pop_auth_subtree_nested). A release that does not take the
# argument (pacific) rejects it with EINVAL; there the unlimited dump is
# not taken behind the user's back, the stream is turned off instead
# unless --loads-depth -1 asked for it.
sample_loads_one() {
    local d="$1"

    if [ "${LOADS_DEPTH}" -lt 0 ]; then
        record_json "$(stream_file loads "${d}").jsonl" "${d}" . \
            ${CEPH_TELL} tell "${d}" dump loads -f json
        return 0
    fi
    [ -e "${RUN_DIR}/run/loads-nodepth-${d}" ] && return 0
    record_json "$(stream_file loads "${d}").jsonl" "${d}" . \
        ${CEPH_TELL} tell "${d}" dump loads "${LOADS_DEPTH}" -f json && return 0
    if [ "${RECORD_JSON_RC}" = 22 ]; then
        : > "${RUN_DIR}/run/loads-nodepth-${d}"
        echo "$(now_iso) ${d}: dump loads does not take a depth on this release; not sampling it (--loads-depth -1 samples it unlimited, which blocks the MDS for the whole dump)" \
            >> "${RUN_DIR}/meta/errors.log"
        info "WARNING: ${d} does not take a dump loads depth, the loads stream is off for it"
    fi
    return 0
}

sample_mempools_one() {
    record_json "$(stream_file mempools "$1").jsonl" "$1" . \
        ${CEPH_TELL} tell "$1" dump_mempools -f json
}

sample_cache_one() {
    record_text "$(stream_file cache "$1").log" "$1" \
        ${CEPH_TELL} tell "$1" cache status
}

# The op history keeps the mds_op_history_size slowest ops of the last
# mds_op_history_duration seconds: what dump_historic_ops_by_duration
# returns is the tail of the latency distribution, not a sample of the
# workload. dump_historic_ops returns the same history in time order;
# --histops-recent takes it as well, under a header of its own
# ("<mds> recent ops"), for an op mix that is not biased towards the
# slow ops. Neither takes mds_lock (the op tracker has its own lock).
sample_histops_one() {
    local out
    out="$(stream_file histops "$1").log"

    record_text "${out}" "$1" \
        ${CEPH_TELL} tell "$1" dump_historic_ops_by_duration
    [ "${HISTOPS_RECENT}" = Y ] &&
        record_text "${out}" "$1 recent ops" \
            ${CEPH_TELL} tell "$1" dump_historic_ops
    record_text "${out}" "$1 ops in flight" \
        ${CEPH_TELL} tell "$1" dump_ops_in_flight
}

sample_session_one() {
    local d="$1"

    record_json "$(stream_file session "${d}").jsonl" "${d}" . \
        ${CEPH_TELL} tell "${d}" session ls -f json && return 0

    # a release without a json formatter for `session ls` answers with
    # the plain output (rc 0) or rejects -f (EINVAL); only then is the
    # plain call worth making. A timeout or a connection error would just
    # be repeated, and on an MDS with tens of thousands of sessions that
    # is another --tell-timeout on a rank that is already slow.
    case "${RECORD_JSON_RC}" in
        0|22)
            record_text "$(stream_file session "${d}").log" "${d}" \
                ${CEPH_TELL} tell "${d}" session ls
            ;;
    esac
    return 0
}

sample_fs_status_one() {
    record_json "$(stream_file fs-status "$1").jsonl" "$1" . \
        ${CEPH} fs status "$1" -f json
}

sample_osd_one() {
    local osd="$1"

    # only the subtrees that say anything about metadata latency; a full
    # osd perf dump every 5 min would dwarf the MDS data
    record_json "$(stream_file osd-perf "${osd}").jsonl" "osd.${osd}" \
        '{osd: ((.osd // {}) | with_entries(select(.key | test("op_|_lat|slow")))), bluestore, bluefs, rocksdb}' \
        ${CEPH_TELL} tell "osd.${osd}" perf dump -f json
    record_text "$(stream_file osd-histops "${osd}").log" "osd.${osd}" \
        ${CEPH_TELL} tell "osd.${osd}" dump_historic_slow_ops
}

#
# Workers: one background loop per stream. A stream that blocks (a hung
# `ceph tell` runs into --tell-timeout) delays only itself.
#
worker_perf() {
    local t0

    while running; do
        t0=$(date +%s)
        run_parallel sample_perf_one $(current_mdss)
        nap_rest "${t0}" "${PERF_INTERVAL}"
    done
}

worker_objecter() {
    local t0

    while running; do
        t0=$(date +%s)
        run_parallel sample_objecter_one $(current_mdss)
        nap_rest "${t0}" "${OBJECTER_INTERVAL}"
    done
}

worker_cache() {
    local t0

    while running; do
        t0=$(date +%s)
        run_parallel sample_cache_one $(current_mdss)
        nap_rest "${t0}" "${CACHE_INTERVAL}"
    done
}

worker_session() {
    local t0

    while running; do
        t0=$(date +%s)
        run_parallel sample_session_one $(current_mdss)
        nap_rest "${t0}" "${SESSION_INTERVAL}"
    done
}

worker_histops() {
    local t0

    while running; do
        t0=$(date +%s)
        run_parallel sample_histops_one $(current_mdss)
        nap_rest "${t0}" "${HISTOPS_INTERVAL}"
    done
}

worker_loads() {
    local t0

    while running; do
        t0=$(date +%s)
        run_parallel sample_loads_one $(current_mdss)
        nap_rest "${t0}" "${LOADS_INTERVAL}"
    done
}

worker_mempools() {
    local t0

    while running; do
        t0=$(date +%s)
        run_parallel sample_mempools_one $(current_mdss)
        nap_rest "${t0}" "${MEMPOOLS_INTERVAL}"
    done
}

worker_fs_perf() {
    local t0

    while running; do
        t0=$(date +%s)
        record_json "$(stream_file fs-perf-stats).jsonl" - . \
            ${CEPH_TELL} fs perf stats -f json
        nap_rest "${t0}" "${FS_PERF_INTERVAL}"
    done
}

worker_fs_status() {
    local t0

    while running; do
        t0=$(date +%s)
        run_parallel sample_fs_status_one $(current_fses)
        nap_rest "${t0}" "${FS_STATUS_INTERVAL}"
    done
}

worker_health() {
    local t0

    while running; do
        t0=$(date +%s)
        record_json "$(stream_file health).jsonl" - . \
            ${CEPH} health detail -f json
        nap_rest "${t0}" "${HEALTH_INTERVAL}"
    done
}

worker_osd() {
    local t0

    while running; do
        t0=$(date +%s)
        run_parallel sample_osd_one $(current_osds)
        nap_rest "${t0}" "${OSD_INTERVAL}"
    done
}

worker_discovery() {
    local mdss

    while running; do
        nap "${DISCOVERY_INTERVAL}"
        running || break

        # the estimate is only an estimate (a busy MDS's historic ops can
        # grow far beyond it); /var/log/ceph often shares its filesystem
        # with the mon store, and a mon stops when that fills up
        if [ "${SPACE_CHECK}" = Y ] && ! free_space_ok "${OUT_DIR}"; then
            info "WARNING: less than ${MIN_FREE_PCT}% free in ${OUT_DIR}," \
                 "stopping the probe to protect the host"
            # no archive either: it would be another copy of the run
            touch "${RUN_DIR}/run/space-low"
            rm -f "${RUN_DIR}/run/running"
            break
        fi

        mdss=$(get_active_mdss)
        if [ -z "${mdss}" ]; then
            echo "$(now_iso) no active mds found, keeping the previous set" \
                >> "${RUN_DIR}/meta/mds-changes.log"
            continue
        fi
        if [ "${mdss}" != "$(current_mdss)" ]; then
            echo "$(now_iso) active mds set changed: $(echo ${mdss} | tr '\n' ' ')" \
                >> "${RUN_DIR}/meta/mds-changes.log"
        fi
        note_mdss "${mdss}"

        # the metadata pool OSDs can come back empty at startup (the mgr
        # serves `pg ls-by-pool` and may not have pg stats yet), so keep
        # trying instead of staying blind to the backend for the run
        if [ "${OSD_LIMIT}" -gt 0 ] && [ ! -s "${RUN_DIR}/run/osd-list" ]; then
            get_metadata_osds > "${RUN_DIR}/run/osd-list.new" 2>/dev/null
            if [ -s "${RUN_DIR}/run/osd-list.new" ]; then
                mv -f "${RUN_DIR}/run/osd-list.new" "${RUN_DIR}/run/osd-list"
                echo "$(now_iso) metadata pool osds: $(tr '\n' ' ' < "${RUN_DIR}/run/osd-list")" \
                    >> "${RUN_DIR}/meta/mds-changes.log"
            else
                rm -f "${RUN_DIR}/run/osd-list.new"
            fi
        fi
    done
}

#
# Remote workers
#
# ensure_bg <key> <fn> <arg>: (re)start a long lived background sampler
# if it is not running; the supervisor loop below also picks up ranks
# that only appeared after a failover.
#
ensure_bg() {
    local key="$1"; shift
    local pidf

    pidf="${RUN_DIR}/run/${key}.bgpid"
    if [ -f "${pidf}" ] && kill -0 "$(cat "${pidf}" 2>/dev/null)" 2>/dev/null; then
        return 0
    fi
    "$@" &
    echo $! > "${pidf}"
    return 0
}

# stop_sampler: TERM handler of the remote samplers. kill_workers only
# signals the sampler shell; the ssh pipeline is a grandchild of the
# probe that `pkill -P $$` does not reach, and bash defers a trap until
# a foreground pipeline has ended - up to an hour later, still appending
# to a run directory that has been archived by then. So the pipeline
# runs in the background and is taken down here: TERM to timeout(1)
# reaches ssh, and the rest of the pipeline follows on EOF.
stop_sampler() {
    local p

    for p in $(jobs -p); do
        kill -TERM "${p}" 2>/dev/null
    done
    wait
    exit 0
}

ts_prefix() {
    if [ "${AWK_HAS_STRFTIME}" = Y ]; then
        awk '{ print strftime("%Y-%m-%dT%H:%M:%S"), $0; fflush() }'
    else
        cat
    fi
}

# Per-thread CPU of the MDS daemon. ceph-mds concentrates its work in a
# few threads, so whether ms_dispatch is pinned at 100% is the evidence
# that decides whether more ranks would help at all.
#
# top is limited to the daemon's own pid: hosts commonly run several MDS
# daemons, and a host-wide thread list cannot be told apart per daemon.
# -w 512 because without a tty top cuts every line at 80 columns, which
# truncates the thread names to 8 characters (ms_disp+). Kept per
# snapshot: the header lines, every thread with CPU time in the interval
# and the threads in HOST_THREADS even when idle. top is restarted every
# 10 minutes so a restarted daemon is picked up under its new pid.
#
# MDS thread names, from the sources of 15.2 to 20.2 (the renames were
# backported: reef 18.2.5, squid 19.2.3):
#
#   up to reef 18.2.4 / squid 19.2.2    reef 18.2.5+ / squid 19.2.3+ / tentacle
#   MR_Finisher                         mds-rank-fin
#   PQ_Finisher                         mds-pq-fin
#   md_submit                           mds-log-submit
#   md_log_replay                       mds-log-replay
#   md_recov_open / md_recov_reopen     mds-log-recvr / mds-log-reopen
#   mds_rank_progr                      mds-rank-progr
#   quiesce.agt / quiesce_db_mgr        mds-q-agt / mds-q-db (squid+)
#   (unnamed, see below)                mds-cache-trim, mds-beacon,
#                                       mds-metrics, mds-ping
#   -                                   mds-log-trim (squid 19.2.3+)
#
# Before the renames, the cache trimming (MDCache upkeep), metrics and
# ping threads had no name of their own and inherited the name of the
# thread that started them: ms_dispatch (MDSRank is built while handling
# the mdsmap) or MR_Finisher, and ceph-mds for the beacon. On those
# releases an ms_dispatch thread at 100% may well be the cache trimming
# one: the real dispatcher is the oldest ms_dispatch thread. So every
# session starts with a "=== threads" line listing the daemon's threads
# as tid:start-time-in-ticks:name, for the analyzer to tell them apart.
HOST_THREADS='ms_dispatch|ms_local|OpHistorySvc|safe_timer|fn_anonymous|msgr-worker-[0-9]+|log|ceph-mds'
HOST_THREADS="${HOST_THREADS}|MR_Finisher|PQ_Finisher|md_submit|md_log_replay|md_recov_open|md_recov_reopen|mds_rank_progr"
HOST_THREADS="${HOST_THREADS}|quiesce.agt|quiesce_db_mgr"
HOST_THREADS="${HOST_THREADS}|mds-rank-fin|mds-pq-fin|mds-log-submit|mds-log-replay|mds-log-recvr|mds-log-reopen|mds-rank-progr"
HOST_THREADS="${HOST_THREADS}|mds-cache-trim|mds-beacon|mds-metrics|mds-ping|mds-log-trim|mds-q-agt|mds-q-db"

host_remote_cmd() {
    local d="$1" re

    # the daemon name goes into an ERE: its dots must not match any
    # character (mds.a.b would also find mds.a-b)
    re=$(printf '%s' "${d}" | sed 's/[.]/\\./g')
    printf '%s' "P=\$(pgrep -f -- '^(/usr/bin/)?ceph-mds -n ${re}( |\$)' | head -1);" \
        " if [ -z \"\$P\" ]; then echo \"!!! rc=2: no ceph-mds process for ${d} on \$(hostname)\"; exit 2; fi;" \
        " echo \"=== ${d} pid \$P on \$(hostname) ===\";" \
        " printf '=== threads'; for T in /proc/\$P/task/*; do" \
        " printf ' %s:%s:%s' \"\${T##*/}\" \"\$(sed 's/.*) //' \$T/stat 2>/dev/null | cut -d' ' -f20)\" \"\$(cat \$T/comm 2>/dev/null)\";" \
        " done; echo;" \
        " top -b -H -w 512 -d 5 -n 120 -p \"\$P\" |" \
        " awk '/^(top|Threads|%Cpu|MiB)/ { print; fflush(); next }" \
        " \$9 + 0 > 0 || \$12 ~ /^(${HOST_THREADS})\$/ { print; fflush() }'"
}

host_sampler() {
    local d="$1"
    local host t0 rest

    trap stop_sampler TERM
    while running; do
        host=$(cat "${RUN_DIR}/run/host-${d}" 2>/dev/null)
        if [ -z "${host}" ]; then
            collect_host_meta "${d}"
            host=$(cat "${RUN_DIR}/run/host-${d}" 2>/dev/null)
        fi
        if [ -z "${host}" ]; then
            nap "${REMOTE_RETRY}"
            continue
        fi
        t0=$(date +%s)
        timeout 700 ssh -n -o BatchMode=yes -o ConnectTimeout=10 \
            -o LogLevel=ERROR ${SSH_CONFIG_OPT} ${SSH_IDENT_OPT} ${SSH_OPTS} \
            -l "${SSH_USER}" "${host}" "$(host_remote_cmd "${d}")" \
            2>&1 | ts_prefix | append_stream "$(stream_file host "${d}").log" '(^| )top - ' &
        wait $!
        # a run that ends within 30s is a connection failure, not data
        rest=$(($(date +%s) - t0))
        if [ ${rest} -lt 30 ]; then
            running &&
                echo "$(now_iso) !!! rc=1: remote sampler on ${host} ended after ${rest}s, retrying in ${REMOTE_RETRY}s" \
                    | append "$(stream_file host "${d}").log"
            nap "${REMOTE_RETRY}"
        else
            nap 2
        fi
    done
}

# daemonperf reads the daemon's local admin socket, so it has to run on
# the MDS host, inside the container of that daemon. 'debugonly' is
# required to get all counters.
daemonperf_sampler() {
    local d="$1"
    local host t0

    trap stop_sampler TERM
    while running; do
        host=$(cat "${RUN_DIR}/run/host-${d}" 2>/dev/null)
        if [ -z "${host}" ]; then
            nap "${REMOTE_RETRY}"
            continue
        fi
        t0=$(date +%s)
        timeout 3700 ssh -tt -o BatchMode=yes -o ConnectTimeout=10 \
            -o LogLevel=ERROR ${SSH_CONFIG_OPT} ${SSH_IDENT_OPT} ${SSH_OPTS} \
            -l "${SSH_USER}" "${host}" \
            "stty cols 2000 rows 50 2>/dev/null; $(remote_ceph_prefix "${d}") ceph daemonperf ${d} debugonly 5 720" \
            < /dev/null 2>&1 |
            sed -u 's/\x1b\[[0-9;]*[A-Za-z]//g; s/\r$//' 2>/dev/null |
            ts_prefix | append_stream "$(stream_file daemonperf "${d}").log" &
        wait $!
        if [ $(($(date +%s) - t0)) -lt 30 ]; then
            nap "${REMOTE_RETRY}"
        else
            nap 2
        fi
    done
}

worker_remote() {
    local d t0

    while running; do
        t0=$(date +%s)
        for d in $(current_mdss); do
            [ "${USE_SSH}" = Y ] && ensure_bg "host-${d}" host_sampler "${d}"
            [ "${DO_DAEMONPERF}" = Y ] &&
                ensure_bg "daemonperf-${d}" daemonperf_sampler "${d}"
        done
        nap_rest "${t0}" "${DISCOVERY_INTERVAL}"
    done
}

WORKER_PIDS=""

start_worker() {
    # workers ignore SIGINT so that Ctrl-C reaches only the main shell:
    # the stop flag then lets every sampler finish the call it is in
    ( trap '' INT; "$@" ) &
    WORKER_PIDS="${WORKER_PIDS} $!"
}

#
# Data volume estimate and free space check
#
# The default output directory is /var/log/ceph; filling it up on a
# customer cluster is a production incident, so the projected volume is
# measured from real samples before anything is started.
#
human() {
    awk -v b="$1" 'BEGIN {
        split("B KiB MiB GiB TiB", u, " ");
        i = 1;
        while (b >= 1024 && i < 5) { b /= 1024; i++ }
        printf "%.1f %s", b, u[i]
    }'
}

# free_space_ok <dir> [<KiB>]: at least MIN_FREE_PCT% of the filesystem
# of <dir> free, after setting <KiB> aside
free_space_ok() {
    df -Pk "$1" 2>/dev/null |
        awk -v min="${MIN_FREE_PCT}" -v use="${2:-0}" \
            'NR == 2 && $2 > 0 { exit (($4 - use) * 100 / $2 < min) }'
}

# stored_size: bytes that stdin takes on disk, compressed as append()
# would store it
stored_size() {
    if [ "${COMPRESS}" = Y ]; then
        gzip -c | wc -c | tr -d ' '
    else
        wc -c | tr -d ' '
    fi
}

sample_size() {
    PYTHONUNBUFFERED=1 "$@" 2>/dev/null | jq -c . 2>/dev/null | stored_size
}

# per_day <interval> <size> [<count>] -> bytes per day
per_day() {
    local interval="$1" size="$2" count="${3:-1}"

    if ! [ "${interval}" -gt 0 ] 2>/dev/null; then
        echo 0
        return 0
    fi
    echo $((86400 / interval * size * count))
}

# histops_size <mds>: projected size of one historic ops snapshot. The
# history fills up to mds_op_history_size ops (1000 when the recommended
# setting is applied right before the run, against 20 by default), at a
# few KiB per op under load, so the size is extrapolated from the bytes
# per op seen now rather than taken as is.
histops_size() {
    local d="$1"
    local raw bytes nops hsize

    raw=$(PYTHONUNBUFFERED=1 ${CEPH_TELL} tell "${d}" dump_historic_ops_by_duration 2>/dev/null)
    bytes=$(printf '%s' "${raw}" | stored_size)
    nops=$(printf '%s' "${raw}" | json_finite | jq '.ops | length' 2>/dev/null)
    hsize=$(jq -r '.mds_op_history_size // empty' \
                "${RUN_DIR}/meta/options-${d}.json" 2>/dev/null)
    [ "${hsize}" -gt 0 ] 2>/dev/null || hsize=20
    if [ "${nops}" -gt 0 ] 2>/dev/null; then
        [ "${nops}" -gt "${hsize}" ] && hsize=${nops}
        echo $((bytes / nops * hsize))
    else
        # empty history: assume 3 KiB per op, 150 bytes gzipped
        if [ "${COMPRESS}" = Y ]; then
            echo $((150 * hsize))
        else
            echo $((3072 * hsize))
        fi
    fi
}

estimate_volume() {
    local d nmds nosd total days avail need cz s_host
    local s_perf=40000 s_sess=20000 s_fsperf=10000 s_hist=8192

    # the small fixed-size records shrink about 3x when gzipped one by
    # one, a 5 s top snapshot about 3.5x
    cz=1
    s_host=40000000
    if [ "${COMPRESS}" = Y ]; then
        cz=3
        s_host=11000000
    fi

    nmds=$(current_mdss | grep -c .)
    nosd=$(current_osds | grep -c .)
    [ "${nmds}" -gt 0 ] || nmds=1

    d=$(current_mdss | head -1)
    if [ -n "${d}" ]; then
        s_perf=$(sample_size ${CEPH_TELL} tell "${d}" perf dump -f json)
        [ "${s_perf}" -gt 100 ] 2>/dev/null || s_perf=40000
        if [ "${SESSION_INTERVAL}" -gt 0 ]; then
            s_sess=$(sample_size ${CEPH_TELL} tell "${d}" session ls -f json)
            [ "${s_sess}" -gt 100 ] 2>/dev/null || s_sess=20000
        fi
        if [ "${HISTOPS_INTERVAL}" -gt 0 ]; then
            s_hist=$(histops_size "${d}")
            [ "${s_hist}" -gt 100 ] 2>/dev/null || s_hist=8192
        fi
    fi
    s_fsperf=$(sample_size ${CEPH_TELL} fs perf stats -f json)
    [ "${s_fsperf}" -gt 100 ] 2>/dev/null || s_fsperf=10000

    total=0
    total=$((total + $(per_day "${PERF_INTERVAL}"      "${s_perf}"  "${nmds}")))
    total=$((total + $(per_day "${SESSION_INTERVAL}"   "${s_sess}"  "${nmds}")))
    total=$((total + $(per_day "${OBJECTER_INTERVAL}"  $((2048 / cz)) "${nmds}")))
    total=$((total + $(per_day "${CACHE_INTERVAL}"     $((2048 / cz)) "${nmds}")))
    [ "${HISTOPS_RECENT}" = Y ] && s_hist=$((s_hist * 2))
    total=$((total + $(per_day "${HISTOPS_INTERVAL}"   "${s_hist}"  "${nmds}")))
    total=$((total + $(per_day "${LOADS_INTERVAL}"     $((8192 / cz)) "${nmds}")))
    total=$((total + $(per_day "${MEMPOOLS_INTERVAL}"  $((4096 / cz)) "${nmds}")))
    total=$((total + $(per_day "${FS_PERF_INTERVAL}"   "${s_fsperf}" 1)))
    total=$((total + $(per_day "${FS_STATUS_INTERVAL}" $((4096 / cz)) "$(current_fses | grep -c .)")))
    total=$((total + $(per_day "${HEALTH_INTERVAL}"    $((4096 / cz)) 1)))
    [ "${nosd}" -gt 0 ] &&
        total=$((total + $(per_day "${OSD_INTERVAL}" $((8192 / cz)) "${nosd}")))
    # ~2 KiB per 5 s top snapshot of one daemon
    [ "${USE_SSH}" = Y ] &&
        total=$((total + s_host * nmds))

    if [ "${DURATION}" -gt 0 ]; then
        days=$(((DURATION + 86399) / 86400))
    else
        days=1
    fi
    need=$((total * days))
    info "estimated data volume$([ "${COMPRESS}" = Y ] && echo ' (gzipped)'): $(human ${total})/day" \
         "($(human ${need}) for this run, ${nmds} mds, ${nosd} metadata osd)"
    echo "estimated-bytes-per-day: ${total}" >> "${RUN_DIR}/meta/probe-info"

    # the archive is written next to the run directory, which is kept;
    # gzipped data files do not shrink any further in it
    if [ "${ARCHIVE}" = Y ]; then
        if [ "${COMPRESS}" = Y ]; then
            need=$((need * 2))
        else
            need=$((need + need / 10))
        fi
        info "with the archive: $(human ${need})"
    fi

    [ "${SPACE_CHECK}" = Y ] || return 0

    avail=$(df -Pk "${OUT_DIR}" 2>/dev/null | awk 'NR == 2 {printf "%.0f", $4 * 1024}')
    [ -n "${avail}" ] || return 0
    info "free space in ${OUT_DIR}: $(human ${avail})"
    # the guard would stop the run at its first check, without packing
    # it, so --force does not help here
    if ! free_space_ok "${OUT_DIR}"; then
        info "WARNING: less than ${MIN_FREE_PCT}% free in ${OUT_DIR}"
        info "refusing to start; use a different --out-dir or --no-space-check"
        return 1
    fi
    if [ $((need * 5)) -gt $((avail * 4)) ]; then
        info "WARNING: the estimate uses more than 80% of the free space in ${OUT_DIR}"
        if [ "${FORCE}" != Y ]; then
            info "refusing to start; use a different --out-dir, a longer"
            info "--perf-interval, a shorter --duration, or --force"
            return 1
        fi
        info "--force given, starting anyway"
    fi
    return 0
}

#
# Data quality
#
# A 24h collection happens once; the run has to say by itself whether
# the data is usable, not leave it to be discovered at analysis time.
#
pi_get() {
    sed -n "s/^$1: //p" "${RUN_DIR}/meta/probe-info" 2>/dev/null | head -1
}

expected_interval() {
    local v

    case "$1" in
        perf-*)          pi_get perf-interval ;;
        objecter-*)      pi_get objecter-interval ;;
        session-*)       pi_get session-interval ;;
        cache-*)         pi_get cache-interval ;;
        histops-*)       pi_get histops-interval ;;
        loads-*)         pi_get loads-interval ;;
        mempools-*)      v=$(pi_get mempools-interval)
                         # runs made before the two were split
                         [ -n "${v}" ] || v=$(pi_get loads-interval)
                         echo "${v}" ;;
        fs-perf-stats*)  pi_get fs-perf-interval ;;
        fs-status*)      pi_get fs-status-interval ;;
        health*)         pi_get health-interval ;;
        osd-*)           pi_get osd-interval ;;
        *)               echo 0 ;;
    esac
}

# scan_records: reads a JSONL stream, prints "records errors invalid
# first_t last_t". Every record starts with the prefix record_json writes,
# {"ts":"..","t":N,["mds":"..",]["rc":N,]..., so error records and the
# sample time are read off the prefix by awk, without parsing the
# payload; a line without that prefix or without the closing brace (a
# record cut short) is not JSON. QUALITY_STRICT=Y parses every record
# with jq instead, which also catches invalid JSON inside the payload,
# at about four times the cost.
scan_records() {
    if [ "${QUALITY_STRICT}" = Y ]; then
        jq -R -r 'try (fromjson | if has("rc") then "E \(.t // 0)" else "O \(.t // 0)" end)
                  catch "X"' 2>/dev/null |
        awk '$1 == "X" { x++; next }
             { n++; if ($1 == "E") e++; if (!first) first = $2; last = $2 }
             END { printf "%d %d %d %d %d\n", n + x, e, x, first, last }'
    else
        awk '!/^[{]"ts":"[^"]*","t":[0-9]+,/ || !/[}]$/ { x++; next }
             { n++
               if ($0 ~ /^[{]"ts":"[^"]*","t":[0-9]+,("mds":"[^"]*",)?"rc":/) e++
               match($0, /"t":[0-9]+/)
               t = substr($0, RSTART + 4, RLENGTH - 4) + 0
               if (!first) first = t; last = t }
             END { printf "%d %d %d %d %d\n", n + x, e, x, first, last }'
    fi
}

quality_report() {
    local f base tot err snap interval elapsed want covered bad=0
    local start end invalid t_first t_last note pat

    start=$(pi_get start)
    end=$(pi_get end)
    [ -n "${end}" ] || end=$(now_iso)
    elapsed=$(( $(date -d "${end}" +%s 2>/dev/null || echo 0) -
                $(date -d "${start}" +%s 2>/dev/null || echo 0) ))
    [ "${elapsed}" -gt 0 ] 2>/dev/null || elapsed=0

    echo "data quality of $(basename "${RUN_DIR}")"
    echo "window: ${start} .. ${end} (${elapsed}s)"
    echo
    printf '%-52s %9s %9s %9s\n' stream records errors expected

    for f in "${RUN_DIR}"/*.jsonl "${RUN_DIR}"/*.jsonl.gz; do
        [ -e "${f}" ] || continue
        base=$(basename "${f}")
        # one pass: records, error records, lines that are not JSON at
        # all (they count as errors: the analyzer cannot read them), and
        # the first and last sample time
        read -r tot err invalid t_first t_last <<EOF
$(rd "${f}" | scan_records)
EOF
        err=$((err + invalid))
        interval=$(expected_interval "${base}")
        want=""
        if [ -n "${interval}" ] && [ "${interval}" -gt 0 ] 2>/dev/null &&
           [ "${tot}" -gt 1 ]; then
            # measure against the window the stream itself covers, not
            # against the whole run: a rank that only became active
            # halfway through is not missing the first half
            covered=$((t_last - t_first))
            [ "${covered}" -gt 0 ] 2>/dev/null || covered=0
            want=$((covered / interval + 1))
        fi
        note=""
        [ "${err}" -gt 0 ] && note='  <-- CHECK'
        [ "${invalid}" -gt 0 ] && note="${note} (${invalid} not JSON)"
        printf '%-52s %9s %9s %9s%s\n' "${base}" "${tot}" "${err}" "${want:--}" "${note}"
        [ "${err}" -gt 0 ] && bad=1
        # less than half the expected samples means a stream was
        # starved, e.g. by a hung tell running into --tell-timeout
        if [ -n "${want}" ] && [ "${want}" -gt 4 ] &&
           [ $((tot * 2)) -lt "${want}" ]; then
            echo "    WARNING: ${base} has less than half the expected samples"
            bad=1
        fi
    done

    # text streams: one snapshot per "===" header (per top refresh for
    # the host streams), one error per "!!! rc=" line
    for f in "${RUN_DIR}"/*.log "${RUN_DIR}"/*.log.gz; do
        [ -e "${f}" ] || continue
        base=$(basename "${f}")
        # one pass over the (decompressed) file: snapshots and errors
        case "${base}" in
            # without strftime ts_prefix is cat and a line starts with "top - "
            host-*)       pat='(^| )top - ' ;;
            daemonperf-*) pat='.' ;;
            *)            pat='^===' ;;
        esac
        read -r snap err <<EOF
$(rd "${f}" | awk -v pat="${pat}" '$0 ~ pat { s++ } /!!! rc=/ { e++ }
                                    END { printf "%d %d\n", s, e }')
EOF
        note=""
        if [ "${err}" -gt 0 ] || [ "${snap}" -eq 0 ]; then
            note='  <-- CHECK'
            bad=1
        fi
        printf '%-52s %9s %9s %9s%s\n' "${base}" "${snap}" "${err}" "-" "${note}"
    done

    if [ -s "${RUN_DIR}/meta/errors.log" ]; then
        echo
        echo "metadata collection errors (meta/errors.log):"
        head -5 "${RUN_DIR}/meta/errors.log" | sed 's/^/    /'
        bad=1
    fi
    if [ -s "${RUN_DIR}/meta/mds-changes.log" ]; then
        echo
        echo "mds set changes during the run (meta/mds-changes.log):"
        cat "${RUN_DIR}/meta/mds-changes.log" | sed 's/^/    /'
    fi

    echo
    if [ ${bad} -eq 0 ]; then
        echo "all streams clean"
    else
        echo "WARNING: some streams have error records or are short of samples."
        echo "inspect them with:"
        echo "  gzip -dcf <file>.jsonl.gz | jq -r 'select(.rc) | .error' | sort | uniq -c | sort -rn | head"
        echo "  gzip -dcf <file>.log.gz | grep '!!! rc=' | sort | uniq -c | sort -rn | head"
    fi
    return ${bad}
}

#
# Packaging
#

# compact_run: written one gzip member per record, a file compresses
# each record on its own; perf dumps repeat the same keys from one sample
# to the next, so repacking every file as one gzip stream shrinks the run
# by another third or so. Only for a run that has stopped: a file still
# being appended to would lose the records written meanwhile. A file
# whose last member was cut short is left as it is.
compact_run() {
    local f gz

    [ -f "${RUN_DIR}/run/running" ] && return 0
    gz=gzip
    command -v pigz > /dev/null 2>&1 && gz="pigz -p 4"
    for f in "${RUN_DIR}"/*.gz; do
        [ -e "${f}" ] || continue
        gzip -t "${f}" 2>/dev/null || continue
        if gzip -dc "${f}" | ${gz} -6 > "${f}.tmp" && gzip -t "${f}.tmp"; then
            touch -r "${f}" "${f}.tmp"
            mv -f "${f}.tmp" "${f}"
        else
            rm -f "${f}.tmp"
        fi
    done
    return 0
}

archive_result() {
    local result_archive gz base parent level

    if ! command -v tar > /dev/null 2>&1; then
        info "no tar found, keeping results in the directory only"
        return 1
    fi

    base=$(basename "${RUN_DIR}")
    parent=$(dirname "${RUN_DIR}")
    result_archive="${RUN_DIR}.tar.gz"

    # the run directory's own size is an upper bound for the archive;
    # packing must not take the filesystem below MIN_FREE_PCT% either
    if [ "${SPACE_CHECK}" = Y ] &&
       ! free_space_ok "${parent}" "$(du -sk "${RUN_DIR}" | cut -f1)"; then
        info "WARNING: not enough free space in ${parent} to pack ${RUN_DIR}"
        info "copy the run directory off the host, or run --pack once there is room"
        return 1
    fi

    info "archiving ${RUN_DIR} ..."
    compact_run

    # manifest so the analyst can verify the transfer is complete
    {
        echo "# ceph_mds_probe manifest"
        echo "# run: ${base}"
        echo "# packed: $(now_iso) on $(hostname -f 2>/dev/null || hostname)"
        echo "# columns: sha256  bytes  path"
        (
            cd "${RUN_DIR}" &&
            find . -type f ! -name MANIFEST.txt ! -path './run/running' |
            sort |
            while read -r f; do
                printf '%s  %s  %s\n' \
                       "$(sha256sum "${f}" | cut -d' ' -f1)" \
                       "$(stat -c %s "${f}")" "${f#./}"
            done
        )
    } > "${RUN_DIR}/MANIFEST.txt"

    gz=gzip
    command -v pigz > /dev/null 2>&1 && gz="pigz -p 4"
    # gzipping data files a second time gains nothing; only the metadata
    # is left to compress
    level=6
    ls "${RUN_DIR}"/*.gz > /dev/null 2>&1 && level=1

    # the exit status of a pipeline is the compressor's, so the archive
    # is read back: a tar that failed halfway is caught there
    if tar -C "${parent}" --exclude="${base}/run/running" \
           --exclude="${base}/run/tmp" -cf - "${base}" |
       ${gz} -${level} > "${result_archive}.tmp" &&
       gzip -dc "${result_archive}.tmp" | tar -tf - > /dev/null 2>&1; then
        mv -f "${result_archive}.tmp" "${result_archive}"
        (cd "${parent}" && sha256sum "$(basename "${result_archive}")" \
            > "$(basename "${result_archive}").sha256")
        info "archive: ${result_archive} ($(human $(stat -c %s "${result_archive}")))"
        info "checksum: ${result_archive}.sha256"
    else
        rm -f "${result_archive}.tmp"
        info "ERROR: packing failed; the run directory is still complete: ${RUN_DIR}"
        return 1
    fi
    return 0
}

#
# --stop / --status / --pack
#
resolve_run_dir() {
    if [ -n "${RUN_DIR}" ]; then
        :
    elif [ -e "${OUT_DIR}/mds-probe-current" ]; then
        RUN_DIR=$(readlink -f "${OUT_DIR}/mds-probe-current")
    else
        info "no probe run found under ${OUT_DIR}; pass --run-dir"
        return 1
    fi
    if [ ! -d "${RUN_DIR}/meta" ]; then
        info "not a probe run directory: ${RUN_DIR}"
        return 1
    fi
    return 0
}

cmd_stop() {
    resolve_run_dir || return 1
    if [ ! -f "${RUN_DIR}/run/running" ]; then
        info "probe in ${RUN_DIR} is not running"
        return 0
    fi
    rm -f "${RUN_DIR}/run/running"
    info "stop requested; pid $(cat "${RUN_DIR}/run/probe.pid" 2>/dev/null)" \
         "will finish the calls in flight and pack up"
    return 0
}

cmd_status() {
    resolve_run_dir || return 1
    echo "run directory: ${RUN_DIR}"
    cat "${RUN_DIR}/meta/probe-info"
    if [ -f "${RUN_DIR}/run/running" ]; then
        echo "state: RUNNING (pid $(cat "${RUN_DIR}/run/probe.pid" 2>/dev/null))"
    else
        echo "state: STOPPED"
    fi
    echo "size: $(du -sh "${RUN_DIR}" 2>/dev/null | cut -f1)"
    echo "sampled mds: $(tr '\n' ' ' < "${RUN_DIR}/meta/active-mdss" 2>/dev/null)"
    echo
    quality_report
    return 0
}

cmd_pack() {
    resolve_run_dir || return 1
    if [ -f "${RUN_DIR}/run/running" ]; then
        info "WARNING: the probe is still running, the archive is a snapshot"
    fi
    archive_result
}

#
# Run
#
workers_alive() {
    local p

    for p in ${WORKER_PIDS}; do
        kill -0 "${p}" 2>/dev/null && return 0
    done
    return 1
}

bg_pids() {
    local f

    for f in "${RUN_DIR}"/run/*.bgpid; do
        [ -e "${f}" ] && cat "${f}" 2>/dev/null
    done
}

kill_workers() {
    local p i

    for p in $(bg_pids); do
        kill -TERM "${p}" 2>/dev/null
    done
    for p in ${WORKER_PIDS}; do
        kill -TERM "${p}" 2>/dev/null
    done
    command -v pkill > /dev/null 2>&1 && pkill -TERM -P $$ 2>/dev/null

    # the remote samplers take their ssh pipelines down on TERM; nothing
    # may still write into the run directory once it is reported on and
    # packed
    i=0
    while [ ${i} -lt 10 ]; do
        sleep 1
        i=$((i + 1))
        for p in $(bg_pids) ${WORKER_PIDS}; do
            kill -0 "${p}" 2>/dev/null && continue 2
        done
        break
    done
    for p in $(bg_pids) ${WORKER_PIDS}; do
        kill -KILL "${p}" 2>/dev/null
    done
    return 0
}

run_probe() {
    local start i

    info "sampling $(current_mdss | tr '\n' ' ')for ${DURATION} sec (0 = until stopped)"
    info "run directory: ${RUN_DIR}"
    info "stop it with: $0 --stop -o ${OUT_DIR}"

    start=$(date +%s)

    start_worker worker_perf
    start_worker worker_fs_perf
    start_worker worker_discovery
    [ "${CACHE_INTERVAL}"     -gt 0 ] && start_worker worker_cache
    [ "${OBJECTER_INTERVAL}"  -gt 0 ] && start_worker worker_objecter
    [ "${SESSION_INTERVAL}"   -gt 0 ] && start_worker worker_session
    [ "${HISTOPS_INTERVAL}"   -gt 0 ] && start_worker worker_histops
    [ "${LOADS_INTERVAL}"     -gt 0 ] && start_worker worker_loads
    [ "${MEMPOOLS_INTERVAL}"  -gt 0 ] && start_worker worker_mempools
    [ "${HEALTH_INTERVAL}"    -gt 0 ] && start_worker worker_health
    [ "${FS_STATUS_INTERVAL}" -gt 0 ] && start_worker worker_fs_status
    [ "${OSD_LIMIT}" -gt 0 ]          && start_worker worker_osd
    [ "${USE_SSH}" = Y ]              && start_worker worker_remote

    while running; do
        sleep 1
        if [ "${DURATION}" -gt 0 ] &&
           [ $(($(date +%s) - start)) -ge "${DURATION}" ]; then
            rm -f "${RUN_DIR}/run/running"
        fi
    done

    info "stopping; waiting for the samplers to finish the calls in flight ..."
    i=0
    while [ ${i} -lt $((TELL_TIMEOUT + 10)) ] && workers_alive; do
        sleep 1
        i=$((i + 1))
    done
    kill_workers
    return 0
}

restore_stats() {
    if [ "${STATS_WAS_DISABLED}" = Y ]; then
        info "restoring mgr stats module state ..."
        if ! meta_run /dev/null ${CEPH} mgr module disable stats; then
            info "WARNING: failed to restore mgr stats module state"
        fi
        STATS_WAS_DISABLED=N
    fi
    return 0
}

# cleanup: give the cluster back the state it had and do not let the
# cephadm key outlive the run, whichever way the probe exits. Both steps
# are idempotent, so the EXIT trap may run it once more.
cleanup() {
    cleanup_ssh
    restore_stats
}

#
# Main
#

OPTIONS=$(getopt -o c:d:f:hi:o:s:t:T:vV --long archive,cache-interval:,ceph-config-file:,daemonperf,discovery-interval:,duration:,enable-stats-module,force,fs:,fs-perf-interval:,fs-status-interval:,health-interval:,help,histops-interval:,histops-recent,loads-depth:,loads-interval:,mempools-interval:,max-parallel:,no-archive,no-compress,no-space-check,objecter-interval:,osd-interval:,osd-limit:,out-dir:,pack,perf-interval:,plain-ssh,run-dir:,session-interval:,skip-histops,skip-sessions,ssh,status,stop,tag:,tell-timeout:,timeout:,verbose,version -- "$@")
if [ $? -ne 0 ]; then
    usage >&2
    exit 1
fi

eval set -- "$OPTIONS"
while true; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        -c|--ceph-config-file)
            CEPH_CONFIG_FILE="$2"
            shift 2
            ;;
        -t|--timeout)
            CEPH_TIMEOUT="$2"
            shift 2
            ;;
        -T|--tell-timeout)
            TELL_TIMEOUT="$2"
            shift 2
            ;;
        -d|--duration)
            DURATION="$2"
            shift 2
            ;;
        -i|--perf-interval)
            PERF_INTERVAL="$2"
            shift 2
            ;;
        --fs-perf-interval)
            FS_PERF_INTERVAL="$2"
            shift 2
            ;;
        --fs-status-interval)
            FS_STATUS_INTERVAL="$2"
            shift 2
            ;;
        --cache-interval)
            CACHE_INTERVAL="$2"
            shift 2
            ;;
        --objecter-interval)
            OBJECTER_INTERVAL="$2"
            shift 2
            ;;
        -s|--session-interval)
            SESSION_INTERVAL="$2"
            shift 2
            ;;
        --skip-sessions)
            SESSION_INTERVAL=0
            shift
            ;;
        --histops-interval)
            HISTOPS_INTERVAL="$2"
            shift 2
            ;;
        --histops-recent)
            HISTOPS_RECENT=Y
            shift
            ;;
        --skip-histops)
            HISTOPS_INTERVAL=0
            shift
            ;;
        --loads-interval)
            LOADS_INTERVAL="$2"
            shift 2
            ;;
        --loads-depth)
            LOADS_DEPTH="$2"
            shift 2
            ;;
        --mempools-interval)
            MEMPOOLS_INTERVAL="$2"
            shift 2
            ;;
        --health-interval)
            HEALTH_INTERVAL="$2"
            shift 2
            ;;
        --osd-limit)
            OSD_LIMIT="$2"
            shift 2
            ;;
        --osd-interval)
            OSD_INTERVAL="$2"
            shift 2
            ;;
        --discovery-interval)
            DISCOVERY_INTERVAL="$2"
            shift 2
            ;;
        --max-parallel)
            MAX_PARALLEL="$2"
            shift 2
            ;;
        -f|--fs)
            FS="$2"
            shift 2
            ;;
        -o|--out-dir)
            OUT_DIR="$2"
            shift 2
            ;;
        --tag)
            TAG="$2"
            shift 2
            ;;
        --ssh)
            USE_SSH=Y
            shift
            ;;
        --daemonperf)
            DO_DAEMONPERF=Y
            USE_SSH=Y
            shift
            ;;
        --plain-ssh)
            PLAIN_SSH=Y
            shift
            ;;
        --archive)
            ARCHIVE=Y
            shift
            ;;
        --no-archive)
            ARCHIVE=N
            shift
            ;;
        --no-compress)
            COMPRESS=N
            shift
            ;;
        --enable-stats-module)
            ENABLE_STATS_MODULE=Y
            shift
            ;;
        --no-space-check)
            SPACE_CHECK=N
            shift
            ;;
        --force)
            FORCE=Y
            shift
            ;;
        --stop)
            ACTION=stop
            shift
            ;;
        --status)
            ACTION=status
            shift
            ;;
        --pack)
            ACTION=pack
            shift
            ;;
        --run-dir)
            RUN_DIR="$2"
            shift 2
            ;;
        -v|--verbose)
            VERBOSE=Y
            shift
            ;;
        -V|--version)
            version
            exit 0
            ;;
        --)
            shift
            break
            ;;
        *)
            echo "Invalid option: $1" >&1
            usage >&2
            exit 1
            ;;
    esac
done

if ! [ "${CEPH_TIMEOUT}" -gt 0 ]; then
    echo "Invalid ceph timeout: ${CEPH_TIMEOUT}" >&1
    usage >&2
    exit 1
fi

if ! [ "${LOADS_DEPTH}" -ge -1 ] 2>/dev/null; then
    echo "Invalid --loads-depth: ${LOADS_DEPTH} (-1 = no limit, or >= 0)" >&2
    usage >&2
    exit 1
fi

if [ "${VERBOSE}" = Y ]; then
    set -x
fi

# check `jq` is available
if ! command -v jq > /dev/null 2>&1; then
    echo "jq command not found, please install jq package" >&2
    exit 1
fi

if [ "${COMPRESS}" = Y ] && ! command -v gzip > /dev/null 2>&1; then
    echo "gzip not found, writing the data files uncompressed" >&2
    COMPRESS=N
fi

case "${ACTION}" in
    stop)   cmd_stop;   exit $? ;;
    status) cmd_status; exit $? ;;
    pack)   cmd_pack;   exit $? ;;
esac

CEPH="${CEPH} --conf=${CEPH_CONFIG_FILE} --connect-timeout=${CEPH_TIMEOUT}"

# use timeout(1) when running cli commands if it is available. The tell
# wrapper has to be built from the bare command: wrapping the already
# wrapped ${CEPH} would leave the shorter inner timeout in charge and
# --tell-timeout would have no effect at all.
CEPH_TELL="${CEPH}"
if command -v timeout > /dev/null 2>&1; then
    # use verbose option if it is available
    verbose_opt=
    if timeout -v 10 true /dev/null 2>&1; then
        verbose_opt=-v
    fi
    CEPH_TELL="timeout ${verbose_opt} ${TELL_TIMEOUT} ${CEPH}"
    CEPH="timeout ${verbose_opt} $((CEPH_TIMEOUT * 2)) ${CEPH}"
fi

AWK_HAS_STRFTIME=N
awk 'BEGIN { exit (strftime("%Y") == "") }' > /dev/null 2>&1 &&
    AWK_HAS_STRFTIME=Y

FSID=$(${CEPH} fsid 2>/dev/null | tr -d '[:space:]')

MDSS=$(get_active_mdss)
if [ -z "${MDSS}" ]; then
    if [ -n "${FS}" ]; then
        info "no active MDS found for filesystem ${FS}"
    else
        info "no active MDS found"
    fi
    exit 1
fi
info "active MDS: $(echo ${MDSS} | tr '\n' ' ')"

TAG=$(printf '%s' "${TAG}" | sed 's/[^a-zA-Z0-9_.-]/_/g')
RUN_DIR=$(mktemp -d "${OUT_DIR}/mds-probe_${TAG}_$(date +%Y%m%d_%H%M%S)_XXXXXX")
if [ $? -ne 0 ] || [ -z "${RUN_DIR}" ]; then
    info "cannot create run directory under ${OUT_DIR}"
    exit 1
fi
mkdir -p "${RUN_DIR}/meta" "${RUN_DIR}/run/tmp"
touch "${RUN_DIR}/meta/errors.log"
echo $$ > "${RUN_DIR}/run/probe.pid"
touch "${RUN_DIR}/run/running"
CURRENT_LINK="${OUT_DIR}/mds-probe-current"
ln -sfn "${RUN_DIR}" "${CURRENT_LINK}" 2>/dev/null

# --stop and Ctrl-C both go through the flag file, so a sampler is never
# killed in the middle of a `ceph tell`
trap 'info "stop requested"; rm -f "${RUN_DIR}/run/running"' INT TERM
trap cleanup EXIT

META_READY=N
note_mdss "${MDSS}"

STATS_WAS_DISABLED=N
if ${CEPH} mgr module ls -f json 2>/dev/null |
   jq -e '.enabled_modules | index("stats")' > /dev/null 2>&1; then
    :
elif [ "${ENABLE_STATS_MODULE}" = Y ]; then
    info "mgr stats module is not enabled, enabling it ..."
    if meta_run /dev/null ${CEPH} mgr module enable stats; then
        info "mgr stats module enabled (will be restored on exit)"
        STATS_WAS_DISABLED=Y
        # the mgr reloads its modules; commands it serves (fs perf
        # stats, pg ls-by-pool) are unreliable until it has settled
        sleep 5
    else
        info "WARNING: failed to enable mgr stats module, fs perf stats will fail"
    fi
else
    info "WARNING: mgr stats module is not enabled, fs perf stats will fail"
    info "enable it with: ceph mgr module enable stats"
fi

if [ "${USE_SSH}" = Y ]; then
    setup_ssh
fi

if [ "${OSD_LIMIT}" -gt 0 ]; then
    get_fs_list > "${RUN_DIR}/run/fs-list"
    get_metadata_osds > "${RUN_DIR}/run/osd-list" 2>/dev/null
    if [ -s "${RUN_DIR}/run/osd-list" ]; then
        info "metadata pool osds: $(tr '\n' ' ' < "${RUN_DIR}/run/osd-list")"
    fi
else
    get_fs_list > "${RUN_DIR}/run/fs-list"
fi

collect_meta
META_READY=Y

if ! estimate_volume; then
    cleanup
    rm -f "${CURRENT_LINK}"
    rm -rf "${RUN_DIR}"
    exit 1
fi

run_probe

collect_meta_final
cleanup
rm -rf "${RUN_DIR}/run/tmp"

quality_report > "${RUN_DIR}/meta/quality-report.txt"
QUALITY_RC=$?
cat "${RUN_DIR}/meta/quality-report.txt"

info "done"
info "result: ${RUN_DIR}"
ARCHIVE_RC=0
if [ "${ARCHIVE}" = Y ]; then
    if [ -f "${RUN_DIR}/run/space-low" ]; then
        info "not packing: the free space guard stopped the run;" \
             "copy ${RUN_DIR} off the host, or run --pack once there is room"
        ARCHIVE_RC=2
    else
        archive_result || ARCHIVE_RC=2
    fi
fi

# 0: clean; 1: the quality report found something to check; 2: the
# archive asked for was not made. A wrapper can tell a clean collection
# from one that needs a look, and knows whether there is a tar.gz.
[ "${ARCHIVE_RC}" -ne 0 ] && exit ${ARCHIVE_RC}
exit ${QUALITY_RC}
