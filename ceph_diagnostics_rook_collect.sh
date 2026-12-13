#!/bin/sh

#
# Collect Rook / Kubernetes info for a Rook-deployed Ceph cluster
#
# Runs wherever kubectl works against the cluster (an admin workstation, a
# jump host, a CI runner); Linux and macOS. It only reads: no Secret is ever
# fetched, and nothing in the cluster is changed. Unless told otherwise it
# also runs ceph_diagnostics_collect.sh inside the Rook toolbox pod and puts
# that archive next to the Kubernetes data.
#

CENSORED="${CENSORED:-<CENSORED>}"
KUBECTL="${KUBECTL:-kubectl}"
HELM="${HELM:-helm}"
KUBE_CONTEXT="${KUBE_CONTEXT:-}"
NAMESPACE="${NAMESPACE:-rook-ceph}"
OPERATOR_NAMESPACE="${OPERATOR_NAMESPACE:-}"
KUBECTL_TIMEOUT="${KUBECTL_TIMEOUT:-30}"
LOG_LINES="${LOG_LINES:-2000}"
DAEMONS="${DAEMONS:-}"
DAEMON_LOG_LINES="${DAEMON_LOG_LINES:-200000}"
CLUSTER_LOG_SINCE="${CLUSTER_LOG_SINCE:-48h}"
NODE_INFO="${NODE_INFO:-Y}"
CEPH_COLLECT="${CEPH_COLLECT:-Y}"
CEPH_COLLECT_OPTS="${CEPH_COLLECT_OPTS:-}"
VERBOSE="${VERBOSE:-N}"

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
    echo "  -a | --archive-name <name>             name of the result archive"
    echo "  -p | --archive-prefix-name <prefix>    prefix prepended to the auto-generated archive name"
    echo "  -d | --archive-dir <dir>               directory to store result archive (default /tmp)"
    echo "  -h | --help                            print this help and exit"
    echo "  -k | --context <name>                  kubeconfig context to use (default: current)"
    echo "  -n | --namespace <ns>                  namespace of the CephCluster (default ${NAMESPACE})"
    echo "  -o | --operator-namespace <ns>         namespace of the Rook operator and CSI pods"
    echo "                                         (default: same as --namespace)"
    echo "  -l | --log-lines <N>                   lines of operator / restarted pod logs (default ${LOG_LINES})"
    echo "  -D | --daemon <type.id>                also collect the logs of this daemon's pod, e.g."
    echo "                                         osd.12 (repeatable; daemons with a recent crash"
    echo "                                         report are added automatically)"
    echo "  -L | --daemon-log-lines <N>            lines of those daemon logs (default ${DAEMON_LOG_LINES})"
    echo "  -C | --cluster-log-since <duration>    how far back to read the cluster log from a mon"
    echo "                                         pod (default ${CLUSTER_LOG_SINCE})"
    echo "  -N | --skip-node-info                  don't exec into osd pods for kernel / device info"
    echo "  -t | --timeout <sec>                   timeout for each kubectl request (default ${KUBECTL_TIMEOUT})"
    echo "  -s | --skip-ceph-collect               don't run ceph_diagnostics_collect.sh in the toolbox"
    echo "  -c | --ceph-collect-opts <opts>        extra options for ceph_diagnostics_collect.sh"
    echo "  -u | --uncensored                      don't hide sensitive data"
    echo "  -v | --verbose                         be verbose"
    echo
}

cleanup() {
    test -n "${RESULTS_DIR}" && rm -Rf "${RESULTS_DIR}"
}

info() {
    echo "$*" >&2
}

version() {
    if command -v md5sum > /dev/null 2>&1; then
        md5sum "$0" | cut -d' ' -f1
    else
        md5 -q "$0"
    fi
}

# Censor values whose key looks secret in YAML (helm values, manifests).
# Rook keeps keys in Secrets, which are never fetched; this catches what
# people put into helm values by hand (S3 credentials, tokens, passwords).
censor_yaml() {
    if [ -z "${CENSORED}" ]; then
        cat
        return
    fi

    sed -E "s/^([[:space:]-]*[A-Za-z0-9_.-]*([Pp]assword|PASSWORD|[Ss]ecret|SECRET|[Tt]oken|TOKEN|[Aa]ccess[_-]?[Kk]ey|ACCESS_KEY|[Pp]rivate[_-]?[Kk]ey|[Aa]pi[_-]?[Kk]ey|[Kk]eyring)[A-Za-z0-9_.-]*:[[:space:]]*)[^[:space:]{}\[].*$/\1${CENSORED}/"
}

# Censor the same in log lines: key=value and key: value pairs.
censor_log() {
    if [ -z "${CENSORED}" ]; then
        cat
        return
    fi

    # no sed I flag: BSD sed (macOS) lacks it
    sed -E "s/(([Pp]assword|PASSWORD|[Ss]ecret|SECRET|[Tt]oken|TOKEN|[Aa]ccess_?[Kk]ey|ACCESS_KEY|[Kk]ey|KEY)[\"']?[[:space:]]*[=:][[:space:]]*)[\"']?[A-Za-z0-9+\/=_.-]{8,}/\1${CENSORED}/g"
}

kube() {
    ${KUBECTL} ${KUBE_CONTEXT:+--context=${KUBE_CONTEXT}} \
               --request-timeout=${KUBECTL_TIMEOUT}s "$@"
}

#
# store [-f filter] <name> <command...>
#
# Runs the command, writes stdout to <name> and stderr to <name>.log, and
# records the exit status in COLLECT_STATUS, so an empty file from a failed
# command can be told apart from one that had nothing to report.
#
store() {
    local filter=cat
    local rc

    if [ "$1" = "-f" ]; then
        filter="$2"
        shift 2
    fi

    local name=$1; shift

    mkdir -p "$(dirname "${RESULTS_DIR}/${name}")"
    { "$@" 2> "${RESULTS_DIR}/${name}.log"; echo $? > "${RESULTS_DIR}/.rc"; } |
        ${filter} > "${RESULTS_DIR}/${name}"
    rc=$(cat "${RESULTS_DIR}/.rc")
    rm -f "${RESULTS_DIR}/.rc"

    test -s "${RESULTS_DIR}/${name}.log" || rm -f "${RESULTS_DIR}/${name}.log"
    echo "${rc} ${name} $*" >> "${RESULTS_DIR}/COLLECT_STATUS"

    return ${rc}
}

get_script_info() {
    local t=script_info

    info "collecting script info ..."

    store ${t}-version        version
    store ${t}-date           date -u '+%Y-%m-%dT%H:%M:%SZ'
    store ${t}-options        echo "namespace=${NAMESPACE}" \
                                   "operator_namespace=${OPERATOR_NAMESPACE}" \
                                   "context=${KUBE_CONTEXT:-<current>}" \
                                   "log_lines=${LOG_LINES}" \
                                   "daemons=${DAEMONS}" \
                                   "daemon_log_lines=${DAEMON_LOG_LINES}" \
                                   "cluster_log_since=${CLUSTER_LOG_SINCE}" \
                                   "node_info=${NODE_INFO}"
}

get_kubernetes_info() {
    local t=kubernetes_info

    info "collecting kubernetes info ..."

    store ${t}-client_version kube version --client -o yaml
    store ${t}-version        kube version -o yaml
    store ${t}-current_context ${KUBECTL} config current-context
    store ${t}-api_resources  kube api-resources -o wide
}

get_node_info() {
    local t=node_info

    info "collecting node info ..."

    # Nodes are cluster-wide but small: labels carry the zone, region,
    # instance type and node pool, status the capacity and conditions.
    store ${t}-wide           kube get nodes -o wide --show-labels
    store ${t}-yaml           kube get nodes -o yaml
    # allocated resources per node (requests/limits of everything on it)
    store ${t}-describe       kube describe nodes
    # needs metrics-server; fails harmlessly without it
    store ${t}-top            kube top nodes
}

get_storage_info() {
    local t=storage_info

    info "collecting storage info ..."

    store ${t}-storageclasses kube get storageclasses -o yaml
    store ${t}-csidrivers     kube get csidrivers -o yaml
    store ${t}-csinodes       kube get csinodes -o yaml
    store ${t}-volumesnapshotclasses kube get volumesnapshotclasses -o yaml
    # one line per PV, all classes: shows which workloads (namespace/claim)
    # sit on Ceph and what the OSD PVCs sit on, without dumping app specs
    store ${t}-pv_summary     kube get pv -o custom-columns='NAME:.metadata.name,CLASS:.spec.storageClassName,CAPACITY:.spec.capacity.storage,ACCESS:.spec.accessModes,MODE:.spec.volumeMode,RECLAIM:.spec.persistentVolumeReclaimPolicy,STATUS:.status.phase,CLAIM_NS:.spec.claimRef.namespace,CLAIM:.spec.claimRef.name,DRIVER:.spec.csi.driver,ZONE:.metadata.labels.topology\.kubernetes\.io/zone'
    store ${t}-pvc_summary    kube get pvc -A -o custom-columns='NAMESPACE:.metadata.namespace,NAME:.metadata.name,CLASS:.spec.storageClassName,REQUEST:.spec.resources.requests.storage,ACCESS:.spec.accessModes,MODE:.spec.volumeMode,STATUS:.status.phase,VOLUME:.spec.volumeName'
    store ${t}-volumeattachments kube get volumeattachments -o wide
}

get_helm_info() {
    local t=helm_info
    local releases ns rel

    info "collecting helm info ..."

    if ! command -v ${HELM} > /dev/null 2>&1; then
        info "  helm not found, skipping (install helm or send the values files by hand)"
        echo "helm not found" > "${RESULTS_DIR}/${t}-skipped"
        return
    fi

    store ${t}-version ${HELM} version
    store ${t}-list    ${HELM} ${KUBE_CONTEXT:+--kube-context=${KUBE_CONTEXT}} list -A -o yaml

    # every release whose chart is a rook chart, in any namespace
    releases=$(${HELM} ${KUBE_CONTEXT:+--kube-context=${KUBE_CONTEXT}} list -A \
                   -o json 2>/dev/null |
               tr '{' '\n' | grep '"chart":"rook-ceph' |
               sed -E 's/.*"name":"([^"]*)".*"namespace":"([^"]*)".*/\2 \1/')

    echo "${releases}" | while read ns rel; do
        test -n "${rel}" || continue
        store -f censor_yaml ${t}-${ns}-${rel}-values \
              ${HELM} ${KUBE_CONTEXT:+--kube-context=${KUBE_CONTEXT}} \
              get values -n ${ns} ${rel} -o yaml
        store -f censor_yaml ${t}-${ns}-${rel}-values_all \
              ${HELM} ${KUBE_CONTEXT:+--kube-context=${KUBE_CONTEXT}} \
              get values -n ${ns} ${rel} --all -o yaml
        store ${t}-${ns}-${rel}-history \
              ${HELM} ${KUBE_CONTEXT:+--kube-context=${KUBE_CONTEXT}} \
              history -n ${ns} ${rel}
    done
}

get_rook_crd_info() {
    local t=rook_info
    local res

    info "collecting rook custom resources ..."

    store ${t}-crds kube get crd -o custom-columns='NAME:.metadata.name,VERSIONS:.spec.versions[*].name,CREATED:.metadata.creationTimestamp'

    # every kind in the ceph.rook.io group this Rook version knows about
    # (CephCluster, CephBlockPool, CephFilesystem, CephObjectStore, ...).
    # Their specs hold no keys: those live in Secrets, which we don't read.
    for res in $(kube api-resources --api-group=ceph.rook.io -o name 2>/dev/null); do
        store -f censor_yaml ${t}-${res%%.*} kube get ${res} -A -o yaml
    done

    # Newer Rook runs CSI through the ceph-csi-operator: its Driver,
    # OperatorConfig, CephConnection and ClientProfile resources say how
    # the RBD/CephFS drivers are deployed and configured.
    for res in $(kube api-resources --api-group=csi.ceph.io -o name 2>/dev/null); do
        store -f censor_yaml csi_info-${res%%.*} kube get ${res} -A -o yaml
    done
}

get_namespace_info() {
    local ns=$1
    local t=namespace_info-${ns}

    info "collecting namespace ${ns} ..."

    store ${t}-all            kube -n ${ns} get all -o wide
    store ${t}-pods_wide      kube -n ${ns} get pods -o wide
    store -f censor_yaml ${t}-pods kube -n ${ns} get pods -o yaml
    store -f censor_yaml ${t}-deployments  kube -n ${ns} get deployments -o yaml
    store -f censor_yaml ${t}-daemonsets   kube -n ${ns} get daemonsets -o yaml
    store -f censor_yaml ${t}-statefulsets kube -n ${ns} get statefulsets -o yaml
    store -f censor_yaml ${t}-jobs         kube -n ${ns} get jobs -o yaml
    store ${t}-services       kube -n ${ns} get services -o yaml
    store ${t}-pvcs           kube -n ${ns} get pvc -o yaml
    store ${t}-pdbs           kube -n ${ns} get pdb -o yaml
    store ${t}-networkpolicies kube -n ${ns} get networkpolicies -o yaml
    store ${t}-resourcequotas kube -n ${ns} get resourcequotas,limitranges -o yaml
    # names and types only: never the data
    store ${t}-secret_names   kube -n ${ns} get secrets -o custom-columns='NAME:.metadata.name,TYPE:.type,CREATED:.metadata.creationTimestamp'
    store ${t}-configmap_names kube -n ${ns} get configmaps
    store ${t}-events         kube -n ${ns} get events --sort-by=.lastTimestamp
    store ${t}-top_pods       kube -n ${ns} top pods --containers
}

get_configmap_info() {
    local ns=$1
    local t=configmap_info-${ns}
    local cm

    info "collecting rook configmaps in ${ns} ..."

    # rook-config-override: the ceph.conf overrides;
    # rook-ceph-operator-config: operator and CSI settings;
    # rook-ceph-mon-endpoints: mon placement; rook-ceph-csi-config: CSI clusters
    for cm in rook-config-override rook-ceph-operator-config \
              rook-ceph-mon-endpoints rook-ceph-csi-config \
              rook-ceph-pdbstatemap; do
        if kube -n ${ns} get configmap ${cm} > /dev/null 2>&1; then
            store -f censor_yaml ${t}-${cm} kube -n ${ns} get configmap ${cm} -o yaml
        fi
    done
}

get_log_info() {
    local ns=$1
    local t=log_info-${ns}
    local pod container restarts

    info "collecting logs in ${ns} ..."

    # the operator log: reconcile errors, orchestration history
    if kube -n ${ns} get deploy rook-ceph-operator > /dev/null 2>&1; then
        store -f censor_log ${t}-rook-ceph-operator \
              kube -n ${ns} logs deploy/rook-ceph-operator --tail=${LOG_LINES} --timestamps
    fi

    # previous logs of every container that has restarted (OOMKilled,
    # crash loops): the reason is in pods_wide / pods, the log here
    kube -n ${ns} get pods -o go-template='{{range .items}}{{$p := .metadata.name}}{{range .status.containerStatuses}}{{$p}} {{.name}} {{.restartCount}}{{"\n"}}{{end}}{{end}}' 2>/dev/null |
    while read pod container restarts; do
        test -n "${restarts}" || continue
        test "${restarts}" -gt 0 || continue
        store -f censor_log ${t}-${pod}-${container}-previous \
              kube -n ${ns} logs ${pod} -c ${container} --previous \
                   --tail=${LOG_LINES} --timestamps
    done
}

# cluster and audit log lines of a mon's stderr; the mgr's audit [DBG]
# polling is most of it and says nothing
filter_cluster_log() {
    grep -E '^(debug )?(cluster|audit) [0-9]' | grep -v ' audit \[DBG\] ' |
        uniq | censor_log
}

#
# The mons keep only the last few thousand cluster log lines ("ceph log
# last"), hours on a large cluster. Rook mons also write it to stderr, so a
# mon pod's log reaches as far back as the container runtime keeps it.
#
get_cluster_log_info() {
    local ns=$1
    local t=log_info-${ns}
    local pod

    pod=$(kube -n ${ns} get pods -l app=rook-ceph-mon \
               --field-selector=status.phase=Running \
               -o jsonpath='{.items[0].metadata.name}' 2>/dev/null)
    test -n "${pod}" || return

    info "collecting the cluster log from ${pod} ..."

    store -f filter_cluster_log ${t}-cluster_log-${pod} \
          kube --request-timeout=0 -n ${ns} logs ${pod} -c mon \
               --since=${CLUSTER_LOG_SINCE}
}

#
# Logs of the pods of the daemons named with --daemon and of those with a
# recent crash report (listed by ceph_diagnostics_collect.sh).
#
get_daemon_log_info() {
    local ns=$1
    local t=daemon_info
    local daemon dtype id pod pods container restarts crashed

    if [ -s "${RESULTS_DIR}/ceph_collect.tar.gz" ]; then
        crashed=$(tar -xzOf "${RESULTS_DIR}/ceph_collect.tar.gz" \
                      ceph-collect/cluster_health-crashed_daemons 2>/dev/null)
    fi

    for daemon in $(printf '%s\n' ${DAEMONS} ${crashed} | awk 'NF && !seen[$0]++'); do
        dtype=${daemon%%.*}
        id=${daemon#*.}
        case "${daemon}" in
            *.*) ;;
            *) info "  ${daemon}: not a <type>.<id> daemon name, skipped"; continue ;;
        esac

        info "collecting logs of ${daemon} ..."

        pods=$(kube -n ${ns} get pods \
                    -l ceph_daemon_type=${dtype},ceph_daemon_id=${id} \
                    -o jsonpath='{.items[*].metadata.name}' 2>/dev/null)
        if [ -z "${pods}" ]; then
            # scaled to 0 or removed: the pod's log went with it
            echo "no pod with labels ceph_daemon_type=${dtype},ceph_daemon_id=${id}" \
                 "in ${ns}: its log is only in your log aggregator, if any" \
                 > "${RESULTS_DIR}/${t}-${daemon}-no_pod"
            continue
        fi

        for pod in ${pods}; do
            store ${t}-${daemon}-${pod}-describe kube -n ${ns} describe pod ${pod}
            kube -n ${ns} get pod ${pod} -o go-template='{{range .status.containerStatuses}}{{.name}} {{.restartCount}}{{"\n"}}{{end}}' 2>/dev/null |
            while read container restarts; do
                test -n "${container}" || continue
                store -f censor_log ${t}-${daemon}-${pod}-${container} \
                      kube --request-timeout=0 -n ${ns} logs ${pod} -c ${container} \
                           --tail=${DAEMON_LOG_LINES} --timestamps
                test "${restarts:-0}" -gt 0 || continue
                store -f censor_log ${t}-${daemon}-${pod}-${container}-previous \
                      kube --request-timeout=0 -n ${ns} logs ${pod} -c ${container} \
                           --previous --tail=${DAEMON_LOG_LINES} --timestamps
            done
        done
    done
}

NODE_INFO_SCRIPT='
run() { echo "### $*"; "$@" 2>&1; echo; }
run uname -a
run cat /proc/cmdline
run grep -m2 -E "model name|microcode" /proc/cpuinfo
run lsblk -o NAME,KNAME,TYPE,SIZE,ROTA,MODEL,REV,FSTYPE
run dmsetup table
echo "### dmesg (errors only)"
dmesg -T 2>&1 |
    grep -iE "mce|hardware error|edac|nvme|i/o error|aer:|blk_update|ata[0-9]+|oom|killed process|segfault|hung task" |
    tail -n 1000
echo
for d in $(smartctl --scan 2>/dev/null | cut -d" " -f1); do
    run smartctl -H -A -l error $d
done
'

#
# Kernel and device info of the storage nodes, read through one running
# osd pod per node (the osd container is privileged and sees the host's
# devices and kernel log).
#
get_osd_node_info() {
    local ns=$1
    local t=osd_node_info
    local node pod

    if [ "${NODE_INFO}" != Y ]; then
        info "skipping node info (--skip-node-info)"
        return
    fi

    info "collecting kernel and device info through the osd pods ..."

    kube -n ${ns} get pods -l app=rook-ceph-osd \
         --field-selector=status.phase=Running \
         -o go-template='{{range .items}}{{.spec.nodeName}} {{.metadata.name}}{{"\n"}}{{end}}' 2>/dev/null |
    sort -u -k1,1 |
    while read node pod; do
        test -n "${pod}" || continue
        # the script goes in on stdin, which also keeps it out of
        # COLLECT_STATUS
        echo "${NODE_INFO_SCRIPT}" |
            store ${t}-${node} kube -n ${ns} exec -i ${pod} -c osd -- sh
    done
}

find_toolbox_pod() {
    # a Running pod that is ready and not being deleted: a toolbox that was
    # just scaled down still shows phase Running while it terminates
    kube -n ${NAMESPACE} get pods -l app=rook-ceph-tools \
         --field-selector=status.phase=Running \
         -o go-template='{{range .items}}{{if not .metadata.deletionTimestamp}}{{$n := .metadata.name}}{{range .status.conditions}}{{if and (eq .type "Ready") (eq .status "True")}}{{$n}}{{"\n"}}{{end}}{{end}}{{end}}{{end}}' \
         2>/dev/null | head -1
}

get_ceph_collect() {
    local t=ceph_collect
    local pod script remote_dir name

    if [ "${CEPH_COLLECT}" != Y ]; then
        info "skipping ceph_diagnostics_collect.sh (--skip-ceph-collect)"
        return
    fi

    info "running ceph_diagnostics_collect.sh in the toolbox ..."

    script="$(cd "$(dirname "$0")" && pwd)/ceph_diagnostics_collect.sh"
    if [ ! -f "${script}" ]; then
        info "  ${script} not found: put it next to this script, or use --skip-ceph-collect"
        echo "ceph_diagnostics_collect.sh not found next to $0" > "${RESULTS_DIR}/${t}-skipped"
        return
    fi

    pod=$(find_toolbox_pod)
    if [ -z "${pod}" ]; then
        info "  no running toolbox pod (label app=rook-ceph-tools) in ${NAMESPACE}."
        info "  Enable it (helm: rook-ceph-cluster toolbox.enabled=true) and run again,"
        info "  or run ceph_diagnostics_collect.sh by hand where the ceph CLI works."
        echo "no running rook-ceph-tools pod in ${NAMESPACE}" > "${RESULTS_DIR}/${t}-skipped"
        return
    fi

    # the toolbox image is the Ceph image; jq and getopt are what the
    # collect script needs beyond the ceph CLI
    store ${t}-toolbox_tools kube -n ${NAMESPACE} exec ${pod} -- sh -c \
          'for c in jq getopt timeout tar curl; do printf "%s: " $c; command -v $c || echo MISSING; done'
    if grep -q 'jq: MISSING' "${RESULTS_DIR}/${t}-toolbox_tools"; then
        info "  jq is missing in the toolbox image; ceph_diagnostics_collect.sh needs it."
        info "  Install it in the toolbox (dnf install -y jq) and run again, or use --skip-ceph-collect."
        echo "jq missing in toolbox ${pod}" > "${RESULTS_DIR}/${t}-skipped"
        return
    fi

    remote_dir=/tmp/rook-collect.$$
    name=ceph-collect
    # stream the script in with exec (kubectl cp needs tar in the pod, and
    # exec works through the same API path as everything else)
    if ! kube -n ${NAMESPACE} exec -i ${pod} -- sh -c \
            "mkdir -p ${remote_dir} && cat > ${remote_dir}/ceph_diagnostics_collect.sh" \
            < "${script}"; then
        info "  could not copy the script into ${pod}"
        echo "copy into ${pod} failed" > "${RESULTS_DIR}/${t}-skipped"
        return
    fi

    # in the toolbox, the ceph CLI finds its config in /etc/ceph
    store -f censor_log ${t}-run kube --request-timeout=0 -n ${NAMESPACE} exec ${pod} -- sh -c \
          "cd ${remote_dir} && FROM_ROOK_COLLECT=Y sh ./ceph_diagnostics_collect.sh -d ${remote_dir} -a ${name} ${CEPH_COLLECT_OPTS}"

    # bring the archive back the same way
    if kube --request-timeout=0 -n ${NAMESPACE} exec ${pod} -- \
            cat ${remote_dir}/${name}.tar.gz > "${RESULTS_DIR}/${t}.tar.gz" &&
       [ -s "${RESULTS_DIR}/${t}.tar.gz" ]; then
        info "  ceph collect archive: ${t}.tar.gz"
    else
        info "  could not fetch the ceph collect archive from ${pod}:${remote_dir}"
        rm -f "${RESULTS_DIR}/${t}.tar.gz"
    fi

    kube -n ${NAMESPACE} exec ${pod} -- rm -rf ${remote_dir} > /dev/null 2>&1
}

archive_result() {
    local result_archive

    info "archiving ${RESULTS_DIR} ..."

    if command -v tar > /dev/null 2>&1; then
        result_archive=${RESULTS_DIR}.tar.gz
        tar -czf ${result_archive} -C "$(dirname ${RESULTS_DIR})" "$(basename ${RESULTS_DIR})"
    else
        info "no tar found, keeping results in directory"
        result_archive=${RESULTS_DIR}
        # Reset RESULTS_DIR to prevent removal on cleanup
        RESULTS_DIR=
    fi

    info "done"
    info "result: ${result_archive}"
}

#
# Main
#

while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            usage
            exit 0
            ;;
        -a|--archive-name)
            ARCHIVE_NAME="$2"
            shift 2
            ;;
        -p|--archive-prefix-name)
            ARCHIVE_PREFIX_NAME="$2"
            shift 2
            ;;
        -d|--archive-dir)
            ARCHIVE_DIR="$2"
            shift 2
            ;;
        -k|--context)
            KUBE_CONTEXT="$2"
            shift 2
            ;;
        -n|--namespace)
            NAMESPACE="$2"
            shift 2
            ;;
        -o|--operator-namespace)
            OPERATOR_NAMESPACE="$2"
            shift 2
            ;;
        -l|--log-lines)
            LOG_LINES="$2"
            shift 2
            ;;
        -D|--daemon)
            DAEMONS="${DAEMONS} $2"
            shift 2
            ;;
        -L|--daemon-log-lines)
            DAEMON_LOG_LINES="$2"
            shift 2
            ;;
        -C|--cluster-log-since)
            CLUSTER_LOG_SINCE="$2"
            shift 2
            ;;
        -N|--skip-node-info)
            NODE_INFO=N
            shift
            ;;
        -t|--timeout)
            KUBECTL_TIMEOUT="$2"
            shift 2
            ;;
        -s|--skip-ceph-collect)
            CEPH_COLLECT=N
            shift
            ;;
        -c|--ceph-collect-opts)
            CEPH_COLLECT_OPTS="$2"
            shift 2
            ;;
        -u|--uncensored)
            CENSORED=
            shift
            ;;
        -v|--verbose)
            VERBOSE=Y
            shift
            ;;
        -V|--version)
            version
            exit 0
            ;;
        *)
            echo "Invalid option: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if [ "${VERBOSE}" = Y ]; then
    set -x
fi

if ! command -v ${KUBECTL} > /dev/null 2>&1; then
    echo "kubectl not found (set KUBECTL= to its path)" >&2
    exit 1
fi

if ! kube get namespace ${NAMESPACE} > /dev/null; then
    echo "cannot read namespace ${NAMESPACE}: check the kubeconfig context" \
         "(-k) and the namespace (-n)" >&2
    exit 1
fi

OPERATOR_NAMESPACE="${OPERATOR_NAMESPACE:-${NAMESPACE}}"
ARCHIVE_DIR="${ARCHIVE_DIR:-/tmp}"

if [ -n "${ARCHIVE_NAME}" ]; then
    RESULTS_DIR="${ARCHIVE_DIR}/${ARCHIVE_NAME}"
    if [ -e "${RESULTS_DIR}" ]; then
        echo "Cannot use ${RESULTS_DIR} as directory for storing results:" \
             "already exists" >&2
        exit 1
    fi
    mkdir "${RESULTS_DIR}" || exit 1
else
    RESULTS_DIR=$(mktemp -d "${ARCHIVE_DIR}/${ARCHIVE_PREFIX_NAME}rook-collect_$(date +%Y%m%d_%H%M%S)-XXX") || exit 1
fi

trap cleanup INT TERM EXIT

get_script_info
get_kubernetes_info
get_node_info
get_storage_info
get_helm_info
get_rook_crd_info
get_namespace_info ${NAMESPACE}
get_configmap_info ${NAMESPACE}
get_log_info ${NAMESPACE}
get_cluster_log_info ${NAMESPACE}
get_osd_node_info ${NAMESPACE}
if [ "${OPERATOR_NAMESPACE}" != "${NAMESPACE}" ]; then
    get_namespace_info ${OPERATOR_NAMESPACE}
    get_configmap_info ${OPERATOR_NAMESPACE}
    get_log_info ${OPERATOR_NAMESPACE}
fi
get_ceph_collect
get_daemon_log_info ${NAMESPACE}

archive_result
