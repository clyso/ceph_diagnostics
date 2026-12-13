#!/bin/sh

#
# Collect Ceph cluster info
#

CENSORED="${CENSORED:-<CENSORED>}"
CEPH="${CEPH:-ceph}"
RADOS="${RADOS:-rados}"
CEPH_CONFIG_FILE="${CEPH_CONFIG_FILE:-/etc/ceph/ceph.conf}"
CEPH_TIMEOUT="${CEPH_TIMEOUT:-10}"
MAX_PARALLEL="${MAX_PARALLEL:-100}"
JSON_ONLY="${JSON_ONLY:-N}"
CURL_TIMEOUT="${CURL_TIMEOUT:-30}"
QUERY_INACTIVE_PG="${QUERY_INACTIVE_PG:-N}"
RADOSGW_ADMIN="${RADOSGW_ADMIN:-radosgw-admin}"
RADOSGW_ADMIN_TIMEOUT="${RADOSGW_ADMIN_TIMEOUT:-60}"
VERBOSE="${VERBOSE:-N}"
ASOK_STATS_MAX_OSDS="${ASOK_STATS_MAX_OSDS:-100}"
CRASH_LAST_DAYS="${CRASH_LAST_DAYS:-10}"
RESET_MDS_PERF_AND_SLEEP="${RESET_MDS_PERF_AND_SLEEP:-0}"
RESET_MGR_PERF_AND_SLEEP="${RESET_MGR_PERF_AND_SLEEP:-0}"
RESET_MON_PERF_AND_SLEEP="${RESET_MON_PERF_AND_SLEEP:-0}"
RESET_OSD_PERF_AND_SLEEP="${RESET_OSD_PERF_AND_SLEEP:-0}"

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
    echo "  -c | --ceph-config-file <file>         ceph configuration file"
    echo "  -d | --archive-dir <dir>               directory to store result archive"
    echo "  -h | --help                            print this help and exit"
    echo "  -m | --asok-stats-max-osds <N>         get data via admin socket (tell) for"
    echo "                                         not more than N osds (default ${ASOK_STATS_MAX_OSDS})"
    echo "  -q | --query-inactive-pg               query inactive pg"
    echo "  -r | --results-dir <dir>               directory to store result"
    echo "                                         (deprecated, use -d and -a instead)"
    echo "  -j | --json-only                       only collect the json rendering of"
    echo "                                         cluster commands (halves their load;"
    echo "                                         the plain name becomes a symlink to"
    echo "                                         the json, so text parsing tools may"
    echo "                                         not work on the result)"
    echo "  -P | --max-parallel <N>                max concurrent daemon queries"
    echo "                                         (default ${MAX_PARALLEL})"
    echo "  -t | --timeout <sec>                   timeout for ceph operations"
    echo "  -u | --uncensored                      don't hide sensitive data"
    echo "  -v | --verbose                         be verbose"
    echo "  -C | --crash-last-days <days>          number of days to look for crash logs"
    echo "  -D | --mds-perf-reset-and-sleep <sec>  reset mds perf counters and sleep"
    echo "  -G | --mgr-perf-reset-and-sleep <sec>  reset mgr perf counters and sleep"
    echo "  -M | --mon-perf-reset-and-sleep <sec>  reset mon perf counters and sleep"
    echo "  -O | --osd-perf-reset-and-sleep <sec>  reset osd perf counters and sleep"
    echo "  -T | --radosgw-admin-timeout <sec>     timeout radosgw-admin operations"
    echo
}

cleanup() {
    test -n "${RESULTS_DIR}" && rm -Rf "${RESULTS_DIR}"
}

info() {
    echo "$*" >&2
}

version() {
    md5sum "$(command -v $0)" | cut -d' ' -f1
}

CENSOR_OPTION_RE='ACCESS_KEY|SECRET_KEY|PASSWORD|_TOKEN$|_STS_KEY$|_ENCRYPTION_KEYS?$'

# Censor secrets embedded in values, whatever the option name.
censor_values() {
    sed -e "s/\(\"\(token\|password\|secret_key\|access_key\)\"\s*:\s*\)\"[^\"]*\"/\1\"${CENSORED}\"/gi" \
        -e "s/eyJ[A-Za-z0-9_-]\+\.[A-Za-z0-9_-]\+\.[A-Za-z0-9_-]\+/${CENSORED}/g"
}

JQ_CENSOR_DEFS='
def is_secret_option: test($re; "i");
def censor_values:
    gsub("(?<k>\"(token|password|secret_key|access_key)\"\\s*:\\s*)\"[^\"]*\"";
         "\(.k)\"" + $c + "\""; "i")
  | gsub("eyJ[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+\\.[A-Za-z0-9_-]+"; $c);
def censor_strings: walk(if type == "string" then censor_values else . end);
'

censor_config() {
    if [ -z "${CENSORED}" ]; then
        "$@"
        return
    fi

    "$@" | sed -e "s/\(ACCESS_KEY\|SECRET_KEY\|PASSWORD\)\(\s*\).*/\1\2${CENSORED}/gi" \
               -e "s/\(_TOKEN\|_STS_KEY\|_ENCRYPTION_KEYS\?\)\([[:space:]=]\+\).*/\1\2${CENSORED}/gi" \
               -e "s/\( TOKEN\| STS KEY\| ENCRYPTION KEYS\?\)\(\s*=\s*\).*/\1\2${CENSORED}/gi" |
        censor_values
}

censor_config_json() {
    if [ -z "${CENSORED}" ]; then
        "$@"
        return
    fi

    "$@" | jq --arg c "${CENSORED}" --arg re "${CENSOR_OPTION_RE}" \
              "${JQ_CENSOR_DEFS}"'
              map(if (.name | is_secret_option)
                  then .value = $c
                  else . end)
              | censor_strings'
}

censor_config_log_json() {
    if [ -z "${CENSORED}" ]; then
        "$@"
        return
    fi

    "$@" | jq --arg c "${CENSORED}" --arg re "${CENSOR_OPTION_RE}" \
              "${JQ_CENSOR_DEFS}"'
              map(
                .changes |= map(
                  if (.name | is_secret_option)
                  then
                    .previous_value = $c
                   |.new_value = $c
                  else .
                  end
                 )
               )
              | censor_strings'
}

# The audit log has the arguments of every command.
censor_audit_log() {
    if [ -z "${CENSORED}" ]; then
        "$@"
        return
    fi

    "$@" | sed -E "s/(\"(value|val|key|secret|password|token|access_key|secret_key)\"[[:space:]]*:[[:space:]]*)\"[^\"]*\"/\1\"${CENSORED}\"/g" |
        censor_values
}

censor_auth() {
    if [ -z "${CENSORED}" ]; then
        "$@"
        return
    fi

    "$@" | sed "s/\(key:\)\(\s*\).*/\1\2${CENSORED}/g"
}

censor_auth_json() {
    if [ -z "${CENSORED}" ]; then
        "$@"
        return
    fi

    "$@" | jq '.auth_dump |= map(.key = "'"${CENSORED}"'")'
}

prettyfy_command() {
    echo "$*" | sed -Ee 's/  +/ /g' \
                    -Ee 's/--conf[= ][^ ]+ //g' \
                    -Ee 's/--cluster[= ][^ ]+ //g' \
                    -Ee 's/--connect-timeout[= ][^ ]+ //g' \
                    -Ee 's/--timeout[= ][^ ]+ //g' \
                    -Ee 's/timeout (-v:?)* *[0-9]+ //g' \
		    -Ee 's/censor_[^ ]+ //g' \
                    -Ee 's|/|_|g'
}

store() {
    local skip_json=0
    local json_file_compat=0
    local cmd

    while true; do
        case "$1" in
            -s)
                skip_json=1
                shift
                ;;
            -S)
                skip_json=2
                shift
                ;;
            -c)
                json_file_compat=1
                shift
                ;;
            *)
                break
                ;;
        esac
    done

    local name=$1; shift;
    local log_name="${name}.log"
    local rc=0
    local json_rc=-

    if [ ${skip_json} -eq 0 ] && [ "${JSON_ONLY}" = Y ]; then
        # only the json rendering: the plain one costs a second run of the
        # same command against the cluster
        "$@" -f json > "${RESULTS_DIR}/${name}.json" 2> "${RESULTS_DIR}/${log_name}"
        json_rc=$?
        ln -sr "${RESULTS_DIR}/${name}.json" "${RESULTS_DIR}/${name}"
        rc=${json_rc}
    else
        "$@" > "${RESULTS_DIR}/${name}" 2> "${RESULTS_DIR}/${log_name}"
        rc=$?

        if [ ${skip_json} -eq 0 ]; then
	    "$@" -f json > "${RESULTS_DIR}/${name}.json" 2>> \
	         "${RESULTS_DIR}/${log_name}"
            json_rc=$?
        elif [ ${skip_json} -eq 1 ]; then
	    ln -sr "${RESULTS_DIR}/${name}" "${RESULTS_DIR}/${name}.json"
        fi
    fi

    # A command that failed leaves an empty file, which looks exactly like a
    # command that had nothing to report. Record the outcome so the archive
    # can say which is which without grepping every .log by hand.
    echo "${rc} ${json_rc} ${name}" >> "${RESULTS_DIR}/COLLECT_STATUS"

    # TODO: remove this when all tools are updated to use *.json files only.
    if [ $json_file_compat -eq 1 ]; then
        ln -sr "${RESULTS_DIR}/${name}.json" "${RESULTS_DIR}/${name}_json"
    fi

    cmd=$(prettyfy_command "$@")
    ln -sr "${RESULTS_DIR}/${name}" "${RESULTS_DIR}/COMMANDS/${cmd}"
}

store_tell() {
    local opt="$1"; shift
    local daemons="$1"; shift
    local t="$1"; shift
    local name="$1"; shift
    local d
    local n=0

    # Bounded: one ceph CLI per daemon is a python process of its own, and an
    # unbounded fan-out over a large cluster is one of them per daemon at once
    # on the admin node and on the mons.
    for d in ${daemons}; do
	store ${opt} ${t}-${d}-${name} ${CEPH} tell ${d} "$@" &
	n=$((n + 1))
	if [ ${n} -ge ${MAX_PARALLEL} ]; then
	    wait
	    n=0
	fi
    done
    wait
}

store_messanger_info() {
    local daemons="$1"; shift
    local t="$1"; shift
    local d msgr

    store_tell -s "${daemons}" ${t} messenger_dump messenger dump

    for d in ${daemons}; do
        show_stored ${t}-${d}-messenger_dump | jq -r '.messengers[]' |
        while read msgr; do
            store_tell -S "${d}" ${t} messenger_dump_${msgr} messenger dump ${msgr} --tcp-info
        done
    done
}

show_stored() {
    local name="$1"

    cat "${RESULTS_DIR}/${name}"
}

get_script_info() {
    local t=script_info

    info "collecting script info ..."

    store -S ${t}-version version
}

get_system_info() {
    local t=system_info

    info "collecting system info ..."

    store -S ${t}-uname       uname -a
    store -S ${t}-cmdline     cat /proc/cmdline
    store -S ${t}-lsb_release lsb_release -a
}

get_ceph_info() {
    local t=ceph_cluster_info

    info "collecting ceph cluster info ..."

    store    ${t}-status           ${CEPH} status
    store    ${t}-version          ${CEPH} version
    store    ${t}-versions         ${CEPH} versions
    store    ${t}-fsid             ${CEPH} fsid
    store -S ${t}-ceph_conf        censor_config          cat ${CEPH_CONFIG_FILE}
    store -S ${t}-config_dump      censor_config          ${CEPH} config dump
    store -S ${t}-config_dump.json censor_config_json     ${CEPH} config dump -f json
    store -S ${t}-config_log       censor_config          ${CEPH} config log
    store -S ${t}-config_log.json  censor_config_log_json ${CEPH} config log -f json
    store -S ${t}-auth_list        censor_auth            ${CEPH} auth list
    store -S ${t}-auth_list.json   censor_auth_json       ${CEPH} auth list -f json
}

get_health_info() {
    local t=cluster_health
    local id ids oldest

    info "collecting cluster health info ..."

    store    ${t}-stat            ${CEPH} health
    store    ${t}-detail          ${CEPH} health detail
    store    ${t}-df              ${CEPH} df
    store    ${t}-df-detail       ${CEPH} df detail
    store -s ${t}-report          ${CEPH} report
    store    ${t}-crash_ls        ${CEPH} crash ls
    store    ${t}-balancer-status ${CEPH} balancer status
    store -s ${t}-service-status  ${CEPH} service status
    store -S ${t}-cluster_log     ${CEPH} log last 10000 cluster
    # who ran which command when: osd down/out/destroy, config changes
    store -S ${t}-audit_log       censor_audit_log ${CEPH} log last 10000 audit

    if [ "${CRASH_LAST_DAYS}" -gt 0 ]; then
        oldest=$(date -d "-${CRASH_LAST_DAYS} days" +%F)
    else
        oldest=''
    fi
    # from the json: with --json-only the plain name is the json too, and
    # the text table the fallback parses is never written
    ids=$(show_stored ${t}-crash_ls.json |
          jq -r '.[]?.crash_id // empty' 2>/dev/null)
    if [ -z "${ids}" ]; then
        ids=$(show_stored ${t}-crash_ls | grep -o '^[0-9][^ ]*')
    fi
    for id in ${ids}; do
        test "${id}" '<' "${oldest}" && continue
        store -s ${t}-crash_info_${id} ${CEPH} crash info ${id}
    done

    # the daemons behind those crashes: get_osd_info adds the osds to its
    # sample, and the Rook collector fetches the logs of their pods
    for id in ${ids}; do
        test "${id}" '<' "${oldest}" && continue
        show_stored ${t}-crash_info_${id} | jq -r '.entity_name // empty' 2>/dev/null
    done | sort -u > "${RESULTS_DIR}/${t}-crashed_daemons"
}

get_monitor_info() {
    local t=monitor_info
    local mons

    info "collecting monitor info ..."

    store    ${t}-stat     ${CEPH} mon stat
    store    ${t}-dump     ${CEPH} mon dump
    store -s ${t}-map      ${CEPH} mon getmap
    store -s ${t}-metadata ${CEPH} mon metadata

    # from the json: the text rendering is a display format that has changed
    # between releases, and it is not what --json-only leaves behind
    mons=$(show_stored ${t}-dump.json |
           jq -r '.mons[]? | "mon." + .name' 2>/dev/null)
    if [ -z "${mons}" ]; then
        mons=$(show_stored ${t}-dump | sed -nEe 's/^.* (mon\.[^; ]*).*$/\1/p')
    fi

    if [ "${RESET_MON_PERF_AND_SLEEP}" -gt 0 ]; then
        store_tell -S "${mons}" ${t} perf_reset perf reset all
        info "sleeping for ${RESET_MON_PERF_AND_SLEEP} sec after reseting mon perf counters ..."
        sleep ${RESET_MON_PERF_AND_SLEEP}
    fi

    store_tell -s "${mons}" ${t} config_diff            config diff
    store_tell -s "${mons}" ${t} config_show            config show
    store_tell -s "${mons}" ${t} dump_historic_ops      dump_historic_ops
    store_tell -s "${mons}" ${t} dump_historic_slow_ops dump_historic_slow_ops
    store_tell -s "${mons}" ${t} dump_mempools          dump_mempools
    store_tell -s "${mons}" ${t} mon_status             mon_status
    store_tell -s "${mons}" ${t} ops                    ops
    store_tell -s "${mons}" ${t} perf_dump              perf dump
    store_tell -s "${mons}" ${t} sessions               sessions

    store_messanger_info "${mons}" ${t}
}

get_device_info() {
    local t=device_info

    info "collecting device info ..."

    store -c ${t}-ls ${CEPH} device ls
}

get_manager_info() {
    local t=manager_info
    local mgrs

    info "collecting manager info ..."

    store    ${t}-ls-modules ${CEPH} mgr module ls
    store -s ${t}-dump    ${CEPH} mgr dump
    store -s ${t}-metadata   ${CEPH} mgr metadata

    mgrs=$(show_stored ${t}-dump |
           sed -nEe 's/^.*"active_name": "([^"]*)".*$/mgr.\1/p')

    if [ "${RESET_MGR_PERF_AND_SLEEP}" -gt 0 ]; then
        store_tell -S "${mgrs}" ${t} perf_reset perf reset all
        info "sleeping for ${RESET_MGR_PERF_AND_SLEEP} sec after reseting mgr perf counters ..."
        sleep ${RESET_MGR_PERF_AND_SLEEP}
    fi

    store_tell -s "${mgrs}" ${t} mds_requests  mds_requests
    store_tell -s "${mgrs}" ${t} config_diff   config diff
    store_tell -s "${mgrs}" ${t} config_show   config show
    store_tell -s "${mgrs}" ${t} dump_cache    dump_cache
    store_tell -s "${mgrs}" ${t} dump_mempools dump_mempools
    store_tell -s "${mgrs}" ${t} mgr_status    mgr_status
    store_tell -s "${mgrs}" ${t} perf_dump     perf dump
    store_tell -s "${mgrs}" ${t} status        status

    store_messanger_info "${mgrs}" ${t}
}

get_osd_info() {
    local t=osd_info
    local osds crashed

    info "collecting osd info ..."

    store -c ${t}-tree      		${CEPH} osd tree
    store    ${t}-df        		${CEPH} osd df
    store    ${t}-df-tree   		${CEPH} osd df tree
    store    ${t}-dump      		${CEPH} osd dump
    store    ${t}-stat      		${CEPH} osd stat
    store -s ${t}-crushmap  		${CEPH} osd getcrushmap
    store -s ${t}-map       		${CEPH} osd getmap
    store -s ${t}-metadata  		${CEPH} osd metadata
    store    ${t}-perf      		${CEPH} osd perf
    store    ${t}-osd-pool-stats    ${CEPH} osd pool stats	

    # not a ceph command: crushtool has no -f json, so no json run for it
    show_stored ${t}-crushmap | store -S ${t}-crushmap.txt crushtool -d -

    # Sort osds by weight and collect stats for up to ASOK_STATS_MAX_OSDS
    # of every class with highest weight. The text fallback below parses
    # lines like this:
    #
    #   99    ssd     0.21799          osd.99               up   1.00000  1.00000
    #
    osds=$(show_stored ${t}-tree.json |
           jq -r --argjson max "${ASOK_STATS_MAX_OSDS}" '
               [.nodes[]? |
                select(.type == "osd" and .status == "up" and
                       (.reweight // 0) > 0.1)] |
               sort_by(-(.crush_weight // 0)) |
               group_by(.device_class // "unknown") |
               map(.[0:$max]) | flatten | .[].name' 2>/dev/null)
    if [ -z "${osds}" ]; then
        osds=$(show_stored ${t}-tree | sort -nrk 3 |
               awk -v max_osds=${ASOK_STATS_MAX_OSDS} '
                   n[$2] < max_osds && $5 == "up" && $6 > 0.1 {
                       print $4;
                       n[$2]++;
                   }'
             )
    fi

    # An osd that crashed recently is the one to look at, whatever its
    # weight: add those that are up to the sample.
    crashed=$(show_stored ${t}-tree.json |
              jq -r '.nodes[]? | select(.type == "osd" and .status == "up") |
                     .name' 2>/dev/null |
              grep -Fx -f "${RESULTS_DIR}/cluster_health-crashed_daemons" 2>/dev/null)
    osds=$(printf '%s\n' ${osds} ${crashed} | awk 'NF && !seen[$0]++')

    if [ "${RESET_OSD_PERF_AND_SLEEP}" -gt 0 ]; then
        store_tell -S "${osds}" ${t} perf_reset perf reset all
        info "sleeping for ${RESET_OSD_PERF_AND_SLEEP} sec after reseting osd perf counters ..."
        sleep ${RESET_OSD_PERF_AND_SLEEP}
    fi

    store_tell -s "${osds}" ${t} cache_status                      cache status
    store_tell -s "${osds}" ${t} config_diff                       config diff
    store_tell -s "${osds}" ${t} config_show                       config show
    store_tell -s "${osds}" ${t} dump_historic_ops                 dump_historic_ops
    store_tell -s "${osds}" ${t} dump_historic_slow_ops            dump_historic_slow_ops
    store_tell -s "${osds}" ${t} dump_mempools                     dump_mempools
    store_tell -s "${osds}" ${t} dump_ops_in_flight                dump_ops_in_flight
    store_tell -s "${osds}" ${t} dump_osd_network                  dump_osd_network
    store_tell -s "${osds}" ${t} dump_scrub_reservations           dump_scrub_reservations
    store_tell -s "${osds}" ${t} dump_scrubs                       dump_scrubs
    store_tell -s "${osds}" ${t} perf_dump                         perf dump
    store_tell -s "${osds}" ${t} status                            status
    store_tell -s "${osds}" ${t} bluestore_allocator_fragmentation bluestore allocator fragmentation block

    store_messanger_info "${osds}" ${t}
}

get_pg_info() {
    local t=pg_info
    local pgid

    info "collecting pg info ..."

    store    ${t}-stat       ${CEPH} pg stat
    store -c ${t}-dump       ${CEPH} pg dump
    store    ${t}-dump_stuck ${CEPH} pg dump_stuck

    if [ "$QUERY_INACTIVE_PG" = Y ]; then
        store -S ${t}-dump_stuck_inactive ${CEPH} pg dump_stuck inactive
        show_stored ${t}-dump_stuck_inactive | grep -o '^[0-9][^ ]*' |
        while read pgid; do
            store -s ${t}-query-${pgid} ${CEPH} pg ${pgid} query
        done
    fi
}

get_mds_info() {
    local t=mds_info

    info "collecting mds info ..."

    store    ${t}-stat ${CEPH} mds stat
    store -s ${t}-metadata ${CEPH} mds metadata
}

get_fs_info() {
    local t=fs_info
    local mdss standby_mdss

    info "collecting fs info ..."

    store ${t}-ls     ${CEPH} fs ls
    store ${t}-status ${CEPH} fs status
    store ${t}-dump   ${CEPH} fs dump

    # served by the stats mgr module, which is not enabled by default
    if show_stored manager_info-ls-modules.json |
       jq -e '.enabled_modules | index("stats")' > /dev/null 2>&1; then
        store -s ${t}-perf_stats ${CEPH} fs perf stats
    fi

    # from the json rather than the text rendering, and standby-replay is
    # discovered too: it has its own cache and perf counters, and it is the
    # daemon that takes over
    mdss=$(show_stored ${t}-dump.json |
           jq -r '.filesystems[]?.mdsmap.info[]? |
                  select(.state == "up:active") | "mds." + .name' 2>/dev/null)
    if [ -z "${mdss}" ]; then
        mdss=$(show_stored ${t}-dump |
               sed -nEe 's/^\[(mds\.[^{]*).*state up:active.*/\1/p')
    fi
    standby_mdss=$(show_stored ${t}-dump.json |
           jq -r '.filesystems[]?.mdsmap.info[]? |
                  select(.state == "up:standby-replay") | "mds." + .name' \
           2>/dev/null)

    if [ "${RESET_MDS_PERF_AND_SLEEP}" -gt 0 ]; then
        store_tell -S "${mdss}" ${t} perf_reset perf reset all
        info "sleeping for ${RESET_MDS_PERF_AND_SLEEP} sec after reseting mds perf counters ..."
        sleep ${RESET_MDS_PERF_AND_SLEEP}
    fi

    store_tell -s "${mdss}" ${t} cache_status       cache status
    store_tell -s "${mdss}" ${t} dump_historic_ops  dump_historic_ops
    store_tell -s "${mdss}" ${t} dump_loads         dump loads
    store_tell -s "${mdss}" ${t} dump_mempools      dump_mempools
    store_tell -s "${mdss}" ${t} dump_ops_in_flight dump_ops_in_flight
    store_tell -s "${mdss}" ${t} get_subtrees       get subtrees
    store_tell -s "${mdss}" ${t} perf_dump          perf dump
    store_tell -s "${mdss}" ${t} scrub_status       scrub status
    store_tell -s "${mdss}" ${t} session_ls         session ls
    store_tell -s "${mdss}" ${t} status             status
    store_tell -s "${mdss}" ${t} config_diff        config diff
    store_tell -s "${mdss}" ${t} config_show        config show
    store_tell -s "${mdss}" ${t} damage_ls          damage ls
    store_tell -s "${mdss}" ${t} dump_blocked_ops   dump_blocked_ops
    store_tell -s "${mdss}" ${t} dump_historic_ops_by_duration \
                                                    dump_historic_ops_by_duration
    store_tell -s "${mdss}" ${t} objecter_requests  objecter_requests
    store_tell -s "${mdss}" ${t} perf_schema        perf schema

    # A standby-replay daemon has its own cache and perf counters and is the
    # one that takes over, so it is worth the few read-only commands it
    # answers. The active-only ones (sessions, subtrees, loads) are skipped.
    if [ -n "${standby_mdss}" ]; then
        store_tell -s "${standby_mdss}" ${t} cache_status  cache status
        store_tell -s "${standby_mdss}" ${t} perf_dump     perf dump
        store_tell -s "${standby_mdss}" ${t} status        status
        store_tell -s "${standby_mdss}" ${t} dump_mempools dump_mempools
        store_tell -s "${standby_mdss}" ${t} config_diff   config diff
    fi

    store_messanger_info "${mdss}" ${t}
}

censor_rgw_zone_json() {
    if [ -z "${CENSORED}" ]; then
        "$@"
        return
    fi

    "$@" | jq '(.system_key // {}) |= map_values("'"${CENSORED}"'")'
}

rgw_name() {
    echo "$1" | tr -c 'A-Za-z0-9._\n-' '_'
}

get_radosgw_admin_zone_info() {
    local t="$1"; shift
    local realm="$1"; shift
    local zonegroup="$1"; shift
    local zone="$1"; shift
    local args="--rgw-zone=${zone}"
    local z

    [ -n "${zonegroup}" ] && args="--rgw-zonegroup=${zonegroup} ${args}"
    [ -n "${realm}" ] && args="--rgw-realm=${realm} ${args}"
    z=${t}-zone-$(rgw_name "${zone}")

    echo "${realm:--} ${zonegroup:--} ${zone}" >> "${RESULTS_DIR}/${t}-zones"

    store -s ${z}-zone_get                    censor_rgw_zone_json ${RADOSGW_ADMIN} zone get ${args}
    store -s ${z}-zonegroup_get               ${RADOSGW_ADMIN} zonegroup get ${args}
    store -s ${z}-bucket_stats                ${RADOSGW_ADMIN} bucket stats ${args}
    store -s ${z}-bucket_limit_check          ${RADOSGW_ADMIN} bucket limit check ${args}
    store -s ${z}-metadata_list_bucket        ${RADOSGW_ADMIN} metadata list bucket ${args}
    store -s ${z}-metadata_list_bucket.instance ${RADOSGW_ADMIN} metadata list bucket.instance ${args}
    store -s ${z}-metadata_list_user          ${RADOSGW_ADMIN} metadata list user ${args}
    store -s ${z}-reshard_list                ${RADOSGW_ADMIN} reshard list ${args}
    store -s ${z}-reshard_stale-instances_list ${RADOSGW_ADMIN} reshard stale-instances list ${args}
    store -s ${z}-lc_list                     ${RADOSGW_ADMIN} lc list ${args}
    store -S ${z}-sync_status                 ${RADOSGW_ADMIN} sync status ${args}
}

get_radosgw_admin_info() {
    local t=radosgw_admin_info
    local realm zonegroup zone

    if ! ${CEPH} osd dump | grep -q '^pool .* application rgw'; then
        return
    fi

    root_pool=$(${CEPH} config get client.admin rgw_realm_root_pool)
    if [ -z "${root_pool}" ]; then
        return
    fi
    if ! ${CEPH} osd pool ls | fgrep -q "${root_pool}"; then
        return
    fi

    info "collecting radosgw info ..."

    # Default realm/zone view, kept under the historical names.
    store -s ${t}-bucket_stats                  ${RADOSGW_ADMIN} bucket stats
    store -s ${t}-bucket_limit_check            ${RADOSGW_ADMIN} bucket limit check
    store -s ${t}-metadata_list_bucket.instance ${RADOSGW_ADMIN} metadata list bucket.instance
    store -s ${t}-period_get                    ${RADOSGW_ADMIN} period get
    store -S ${t}-sync_status                   ${RADOSGW_ADMIN} sync status

    # Everything defined in the realm root pool. A cluster may host several
    # independent realms (and zones outside any realm), while radosgw-admin
    # without --rgw-realm/--rgw-zone only looks at the default one.
    store -s ${t}-realm_list                    ${RADOSGW_ADMIN} realm list
    store -s ${t}-zonegroup_list                ${RADOSGW_ADMIN} zonegroup list
    store -s ${t}-zone_list                     ${RADOSGW_ADMIN} zone list
    # The raw realm/zonegroup/zone/period objects, in case the above fail.
    store -S ${t}-rgw_root_ls                   ${RADOS} -p "${root_pool}" ls

    : > "${RESULTS_DIR}/${t}-zones"

    for realm in $(show_stored ${t}-realm_list | jq -r '.realms[]?'); do
        info "collecting radosgw info for realm ${realm} ..."
        store -s ${t}-realm-$(rgw_name "${realm}")-period_get \
              ${RADOSGW_ADMIN} period get --rgw-realm="${realm}"
        show_stored ${t}-realm-$(rgw_name "${realm}")-period_get |
            jq -r '.period_map.zonegroups[]? | .name as $zg | .zones[]? |
                   "\($zg) \(.name)"' 2>/dev/null |
        while read zonegroup zone; do
            get_radosgw_admin_zone_info ${t} "${realm}" "${zonegroup}" "${zone}"
        done
    done

    # Zones not part of any realm period (single-site without realm, or
    # leftovers from failed/abandoned setups that may still hold data).
    for zone in $(show_stored ${t}-zone_list | jq -r '.zones[]?'); do
        if ! awk -v z="${zone}" '$3 == z {f=1} END {exit !f}' \
             "${RESULTS_DIR}/${t}-zones"; then
            info "collecting radosgw info for realm-less zone ${zone} ..."
            get_radosgw_admin_zone_info ${t} "" "" "${zone}"
        fi
    done
}

get_orch_info() {
    local t=orch_info

    info "collecting orchestrator info ..."

    store    ${t}-status ${CEPH} orch status
    store    ${t}-ls ${CEPH} orch ls
    store -s ${t}-ls-export ${CEPH} orch ls --export
    store -S ${t}-ls_yaml ${CEPH} orch ls --format yaml
    store    ${t}-ps ${CEPH} orch ps
    store    ${t}-host ${CEPH} orch host ls
    store    ${t}-host-ls-detail ${CEPH} orch host ls --detail
    store    ${t}-osd-rm-status ${CEPH} orch osd rm status
    store    ${t}-client-keyring-ls ${CEPH} orch client-keyring ls
    store    ${t}-device-ls ${CEPH} orch device ls
}

get_rados_info() {
    local t=rados

    info "collecting rados info ..."

    store    ${t}-df ${RADOS} df
}

get_prometheus_info() {
    local t=prometheus_info
    local target

    info "collecting prometheus info ..."

    store    ${t}-healthcheck_history_ls ${CEPH} healthcheck history ls
    store -s ${t}-file_sd_config         ${CEPH} prometheus file_sd_config

    show_stored ${t}-file_sd_config | jq -r '.[].targets[]' | sort -u |
    while read target; do
        # every other command here is wrapped in timeout(1); an unreachable
        # exporter would otherwise hang the whole collection
        store -S ${t}-${target}-metrics \
              curl -sS --connect-timeout 5 --max-time ${CURL_TIMEOUT} \
                   http://${target}/metrics
    done
}

#
# report_status: what did not come back. An archive from a customer is
# usually the only chance to notice that half the mds data is missing, so
# the summary goes both to the operator and into the archive.
#
report_status() {
    local status="${RESULTS_DIR}/COLLECT_STATUS"
    local summary="${RESULTS_DIR}/COLLECT_SUMMARY"
    local failed total

    [ -f "${status}" ] || return 0

    total=$(wc -l < "${status}")
    failed=$(awk '$1 != 0 || ($2 != "-" && $2 != 0)' "${status}" | wc -l)

    {
        if [ -n "${ROOK_NOTE}" ]; then
            echo "${ROOK_NOTE}"
            echo ""
        fi
        echo "collected ${total} commands, ${failed} did not succeed"
        if [ "${failed}" -gt 0 ]; then
            echo ""
            echo "rc  json_rc  name"
            awk '$1 != 0 || ($2 != "-" && $2 != 0) {
                     printf "%-3s %-8s %s\n", $1, $2, $3 }' "${status}"
            echo ""
            echo "the stderr of each is in <name>.log"
        fi
    } > "${summary}"

    info ""
    cat "${summary}" >&2
    info ""

    return 0
}

archive_result() {
    local result_archive compress

    info "archiving ${RESULTS_DIR} ..."

    if which tar > /dev/null 2>&1; then
        result_archive=${RESULTS_DIR}.tar.gz

        tar -czf ${result_archive} -C $(dirname ${RESULTS_DIR}) $(basename ${RESULTS_DIR})

    elif which cpio > /dev/null 2>&1; then
        result_archive=${RESULTS_DIR}.cpio

        if which gzip > /dev/null 2>&1; then
            compress="gzip -c"
            result_archive=${result_archive}.gz
        elif which bzip2 > /dev/null 2>&1; then
            compress="bzip2 -c"
            result_archive=${result_archive}.bz2
        else
            compress="cat"
        fi

        (
           cd $(dirname ${RESULTS_DIR}) &&
           find $(basename ${RESULTS_DIR}) -print | cpio -o -H newc
        ) | ${compress} > ${result_archive}
    else
        info "no archiving tool found, keeping results in directory"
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

OPTIONS=$(getopt -o a:c:d:hjm:p:qr:t:uvC:D:G:M:O:P:T:V --long archive-name:,archive-dir:,archive-prefix-name:,asok-stats-max-osds:,ceph-config-file:,crash-last-days:,help,json-only,max-parallel:,query-inactive-pg,results-dir:,timeout:,uncensored,verbose,mds-perf-reset-and-sleep:,mgr-perf-reset-and-sleep:,mon-perf-reset-and-sleep:,osd-perf-reset-and-sleep:,radosgw-admin-timeout:,version -- "$@")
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
	-a|--archive-name)
	    ARCHIVE_NAME="$2"
	    shift 2
	    ;;
	-p|--archive-prefix-name)
	    ARCHIVE_PREFIX_NAME="$2"
	    shift 2
	    ;;
        -c|--ceph-config-file)
            CEPH_CONFIG_FILE="$2"
            shift 2
            ;;
	-d|--archive-dir)
	    ARCHIVE_DIR="$2"
	    shift 2
	    ;;
        -j|--json-only)
            JSON_ONLY=Y
            shift
            ;;
        -P|--max-parallel)
            MAX_PARALLEL="$2"
            shift 2
            ;;
        -m|--asok-stats-max-osds)
            ASOK_STATS_MAX_OSDS="$2"
            shift 2
            ;;
        -q|--query-inactive-pg)
            QUERY_INACTIVE_PG=Y
            shift
            ;;
        -r|--results-dir)
            RESULTS_DIR="$2"
            shift 2
            ;;
        -t|--timeout)
            CEPH_TIMEOUT="$2"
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
        -C|--crash-last-days)
            CRASH_LAST_DAYS="$2"
            shift 2
            ;;
        -D|--mds-perf-reset-and-sleep)
            RESET_MDS_PERF_AND_SLEEP="$2"
            shift 2
            ;;
        -G|--mgr-perf-reset-and-sleep)
            RESET_MGR_PERF_AND_SLEEP="$2"
            shift 2
            ;;
        -M|--mon-perf-reset-and-sleep)
            RESET_MON_PERF_AND_SLEEP="$2"
            shift 2
            ;;
        -O|--osd-perf-reset-and-sleep)
            RESET_OSD_PERF_AND_SLEEP="$2"
            shift 2
            ;;
        -T|--radosgw-admin-timeout)
            RADOSGW_ADMIN_TIMEOUT="$2"
            shift 2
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
            echo "Invalid option: $1" >&2
            usage >&2
            exit 1
            ;;
    esac
done

if ! [ "${CEPH_TIMEOUT}" -gt 0 ]; then
    echo "Invalid ceph timeout: ${CEPH_TIMEOUT}" >&2
    usage >&2
    exit 1
fi

if ! [ "${MAX_PARALLEL}" -gt 0 ]; then
    echo "Invalid max parallel: ${MAX_PARALLEL}" >&2
    usage >&2
    exit 1
fi

if [ "${VERBOSE}" = Y ]; then
    set -x
fi

# No ceph CLI or ceph config here, but kubectl sees a Rook cluster: this is
# a Kubernetes admin host, and the Rook collector is the right tool (it runs
# this script in the toolbox itself). Only checked when the normal path
# would fail anyway, so a cephadm admin node that also has kubectl is not
# affected.
if { ! which ${CEPH%% *} > /dev/null 2>&1 || [ ! -r "${CEPH_CONFIG_FILE}" ]; } &&
   which kubectl > /dev/null 2>&1; then
    rook_ns=$(kubectl get cephclusters -A --request-timeout=10s \
                  -o jsonpath='{.items[*].metadata.namespace}' 2>/dev/null)
    if [ -n "${rook_ns}" ]; then
        echo "No ceph CLI or ${CEPH_CONFIG_FILE} here, but kubectl sees a Rook" \
             "cluster in namespace(s): ${rook_ns}." >&2
        echo "For Rook, run ceph_diagnostics_rook_collect.sh instead: it" \
             "collects the Kubernetes side and runs this script in the" \
             "toolbox pod." >&2
        exit 1
    fi
fi

# Run by hand in the Rook toolbox: the Ceph side is all this script can see
# from there. FROM_ROOK_COLLECT is set by the Rook collector.
ROOK_NOTE=
if [ -z "${FROM_ROOK_COLLECT}" ] &&
   { [ -d /etc/rook ] || [ -n "${ROOK_CEPH_USERNAME}" ]; }; then
    ROOK_NOTE="NOTE: this is a Rook cluster, and this archive has the Ceph side only:
no daemon logs, pod restarts, events or node info. For those, run
ceph_diagnostics_rook_collect.sh on a machine where kubectl works; it also
runs this script in the toolbox."
    echo "${ROOK_NOTE}" >&2
    echo >&2
fi

# check `jq` is available
if ! which jq > /dev/null 2>&1; then
    echo "jq command not found, please install jq package" >&2
    exit 1
fi

CEPH="${CEPH} --conf=${CEPH_CONFIG_FILE} --connect-timeout=${CEPH_TIMEOUT}"
RADOS="${RADOS} --conf=${CEPH_CONFIG_FILE}"
RADOSGW_ADMIN="${RADOSGW_ADMIN} --conf=${CEPH_CONFIG_FILE}"

# use timeout(1) when running cli commands if it is available
if `which timeout > /dev/null 2>&1`; then
    # use verbose option if it is available
    verbose_opt=
    if `timeout -v 10 true /dev/null 2>&1`; then
        verbose_opt=-v
    fi
    CEPH="timeout ${verbose_opt} $((CEPH_TIMEOUT * 2)) ${CEPH}"
    RADOSGW_ADMIN="timeout ${verbose_opt} ${RADOSGW_ADMIN_TIMEOUT} ${RADOSGW_ADMIN}"
fi

if [ -n "${ARCHIVE_NAME}" -o -n "${ARCHIVE_DIR}" -o -n "${ARCHIVE_PREFIX_NAME}" ]; then
    if [ -n "${RESULTS_DIR}" ]; then
        echo "Cannot use both --results-dir and --archive-name|dir|prefix" \
             "options simultaneously" >&2
        exit 1
    fi
    if [ -z "${ARCHIVE_DIR}" ]; then
        ARCHIVE_DIR="/tmp"
    fi
    if [ -n "${ARCHIVE_NAME}" ]; then
        RESULTS_DIR="${ARCHIVE_DIR}/${ARCHIVE_NAME}"
        if [ -e "${RESULTS_DIR}" ]; then
            echo "Cannot use ${RESULTS_DIR} as directory for storing results:" \
                 "already exists" >&2
            exit 1
        fi
        mkdir "${RESULTS_DIR}"
    else
        RESULTS_DIR=$(mktemp -d "${ARCHIVE_DIR}/${ARCHIVE_PREFIX_NAME}ceph-collect_$(date +%Y%m%d_%H%M%S)-XXX")
    fi
elif [ -n "${RESULTS_DIR}" ]; then
    echo "WARNING: --results-dir option is deprecated, please use" \
         "--archive-name and --archive-dir options instead" >&2
    if [ -e "${RESULTS_DIR}" ]; then
        echo "Cannot use ${RESULTS_DIR} as directory for storing results:" \
             "already exists" >&2
        exit 1
    fi
    mkdir "${RESULTS_DIR}"
else
    RESULTS_DIR=$(mktemp -d /tmp/ceph-collect_$(date +%Y%m%d_%H%M%S)-XXX)
fi
mkdir  "${RESULTS_DIR}"/COMMANDS

trap cleanup INT TERM EXIT

get_script_info
get_system_info
get_ceph_info
get_health_info
get_monitor_info
get_device_info
get_manager_info
get_osd_info
get_pg_info
get_mds_info
get_fs_info
get_radosgw_admin_info
get_orch_info
get_rados_info
get_prometheus_info

report_status

archive_result
