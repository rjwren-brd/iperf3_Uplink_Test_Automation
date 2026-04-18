#!/usr/bin/env bash

# ============================
# Configuration
# ============================
IPERF_SERVER="172.25.70.42"
PARALLEL=4
DURATION=60
UDP_INITIAL_RATE_MBPS=20
UDP_MAX_RATE_MBPS=1000
UDP_PROBE_DURATION=20
UDP_PRECISION_MBPS=1
UDP_MAX_LOSS_PCT=0
UDP_MIN_DELIVERY_PCT=99

TIMESTAMP=$(date +"%Y-%m-%d_%H-%M-%S")
OUTDIR="iperf_test_${TIMESTAMP}"

mkdir -p "${OUTDIR}"

log() {
  echo "=== $1 ===" | tee -a "${OUTDIR}/run.log"
}

run() {
  echo "$@" | tee -a "${OUTDIR}/run.log"
  "$@" 2>&1 | tee -a "${OUTDIR}/run.log"
  echo "" | tee -a "${OUTDIR}/run.log"
}

LAST_UDP_TARGET_MBPS=""
LAST_UDP_BITRATE_MBPS=""
LAST_UDP_JITTER_MS=""
LAST_UDP_LOSS_PCT=""
LAST_UDP_STATUS=""
LAST_UDP_OUTFILE=""

udp_probe() {
  local rate_mbps="$1"
  local duration="$2"
  local label="$3"
  local outfile="${OUTDIR}/${label}.txt"
  local receiver_line

  log "UDP Probe (${label} at ${rate_mbps} Mbps for ${duration}s)"
  iperf3 -c "${IPERF_SERVER}" -u -b "${rate_mbps}M" -t "${duration}" | tee "${outfile}"

  receiver_line=$(awk '/receiver$/ { line=$0 } END { print line }' "${outfile}")
  if [[ -z "${receiver_line}" ]]; then
    echo "${label}: unable to parse receiver summary" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
    LAST_UDP_TARGET_MBPS="${rate_mbps}"
    LAST_UDP_BITRATE_MBPS=""
    LAST_UDP_JITTER_MS=""
    LAST_UDP_LOSS_PCT=""
    LAST_UDP_STATUS="PARSE_ERROR"
    LAST_UDP_OUTFILE="${outfile}"
    return 2
  fi

  if [[ "${receiver_line}" =~ ([0-9.]+)[[:space:]]+Mbits/sec[[:space:]]+([0-9.]+)[[:space:]]+ms[[:space:]]+[0-9]+/[0-9]+[[:space:]]+\(([0-9.]+)%\)[[:space:]]+receiver$ ]]; then
    LAST_UDP_TARGET_MBPS="${rate_mbps}"
    LAST_UDP_BITRATE_MBPS="${BASH_REMATCH[1]}"
    LAST_UDP_JITTER_MS="${BASH_REMATCH[2]}"
    LAST_UDP_LOSS_PCT="${BASH_REMATCH[3]}"
    LAST_UDP_OUTFILE="${outfile}"
  else
    echo "${label}: unable to parse metrics from '${receiver_line}'" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
    LAST_UDP_TARGET_MBPS="${rate_mbps}"
    LAST_UDP_BITRATE_MBPS=""
    LAST_UDP_JITTER_MS=""
    LAST_UDP_LOSS_PCT=""
    LAST_UDP_STATUS="PARSE_ERROR"
    LAST_UDP_OUTFILE="${outfile}"
    return 2
  fi

  if awk -v loss="${LAST_UDP_LOSS_PCT}" -v max_loss="${UDP_MAX_LOSS_PCT}" -v achieved="${LAST_UDP_BITRATE_MBPS}" -v target="${rate_mbps}" -v min_delivery="${UDP_MIN_DELIVERY_PCT}" 'BEGIN { exit ! (loss <= max_loss && achieved >= (target * min_delivery / 100.0)) }'; then
    LAST_UDP_STATUS="PASS"
    echo "${label}: PASS target=${rate_mbps}Mbps achieved=${LAST_UDP_BITRATE_MBPS}Mbps loss=${LAST_UDP_LOSS_PCT}% jitter=${LAST_UDP_JITTER_MS}ms" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
    return 0
  fi

  LAST_UDP_STATUS="FAIL"
  echo "${label}: FAIL target=${rate_mbps}Mbps achieved=${LAST_UDP_BITRATE_MBPS}Mbps loss=${LAST_UDP_LOSS_PCT}% jitter=${LAST_UDP_JITTER_MS}ms" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
  return 1
}

find_udp_ceiling() {
  local low=0
  local high="${UDP_INITIAL_RATE_MBPS}"
  local next_high
  local mid
  local final_fail_rate

  : > "${OUTDIR}/udp_ceiling_search.txt"

  echo "UDP ceiling search settings:" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
  echo "- Initial rate: ${UDP_INITIAL_RATE_MBPS} Mbps" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
  echo "- Max rate: ${UDP_MAX_RATE_MBPS} Mbps" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
  echo "- Probe duration: ${UDP_PROBE_DURATION}s" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
  echo "- Precision: ${UDP_PRECISION_MBPS} Mbps" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
  echo "- Max loss: ${UDP_MAX_LOSS_PCT}%" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
  echo "- Min delivery: ${UDP_MIN_DELIVERY_PCT}% of target" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
  echo "" | tee -a "${OUTDIR}/udp_ceiling_search.txt"

  while true; do
    udp_probe "${high}" "${UDP_PROBE_DURATION}" "udp_probe_${high}m"
    case "${LAST_UDP_STATUS}" in
      PASS)
        low="${high}"
        if (( high >= UDP_MAX_RATE_MBPS )); then
          break
        fi
        next_high=$(( high * 2 ))
        if (( next_high > UDP_MAX_RATE_MBPS )); then
          next_high="${UDP_MAX_RATE_MBPS}"
        fi
        if (( next_high == high )); then
          break
        fi
        high="${next_high}"
        ;;
      FAIL)
        break
        ;;
      *)
        return 2
        ;;
    esac
  done

  if (( low == 0 )) && [[ "${LAST_UDP_STATUS}" != "FAIL" ]]; then
    return 2
  fi

  if (( low < high )); then
    while (( high - low > UDP_PRECISION_MBPS )); do
      mid=$(( (low + high + 1) / 2 ))
      udp_probe "${mid}" "${UDP_PROBE_DURATION}" "udp_probe_${mid}m"
      case "${LAST_UDP_STATUS}" in
        PASS)
          low="${mid}"
          ;;
        FAIL)
          high=$(( mid - 1 ))
          ;;
        *)
          return 2
          ;;
      esac
    done
  fi

  UDP_CEILING_MBPS="${low}"

  if (( UDP_CEILING_MBPS < UDP_MAX_RATE_MBPS )); then
    final_fail_rate=$(( UDP_CEILING_MBPS + UDP_PRECISION_MBPS ))
    udp_probe "${final_fail_rate}" "${UDP_PROBE_DURATION}" "udp_ceiling_fail_${final_fail_rate}m"
    if [[ "${LAST_UDP_STATUS}" == "FAIL" ]]; then
      UDP_FAIL_RATE_MBPS="${final_fail_rate}"
    else
      UDP_FAIL_RATE_MBPS=""
    fi
  else
    UDP_FAIL_RATE_MBPS=""
  fi

  udp_probe "${UDP_CEILING_MBPS}" "${DURATION}" "udp_ceiling_confirm_${UDP_CEILING_MBPS}m"
  if [[ "${LAST_UDP_STATUS}" != "PASS" ]]; then
    return 3
  fi

  {
    echo "UDP ceiling summary"
    echo "Ceiling rate: ${UDP_CEILING_MBPS} Mbps"
    if [[ -n "${UDP_FAIL_RATE_MBPS}" ]]; then
      echo "First failing rate: ${UDP_FAIL_RATE_MBPS} Mbps"
    else
      echo "First failing rate: not observed up to ${UDP_MAX_RATE_MBPS} Mbps"
    fi
    echo "Confirmation duration: ${DURATION}s"
    echo "Confirmed bitrate: ${LAST_UDP_BITRATE_MBPS} Mbps"
    echo "Confirmed loss: ${LAST_UDP_LOSS_PCT}%"
    echo "Confirmed jitter: ${LAST_UDP_JITTER_MS} ms"
    echo "Pass criteria: loss <= ${UDP_MAX_LOSS_PCT}% and achieved bitrate >= ${UDP_MIN_DELIVERY_PCT}% of target"
    echo "Confirmation file: ${LAST_UDP_OUTFILE}"
  } | tee "${OUTDIR}/udp_ceiling_summary.txt"
}

# ============================
# Header
# ============================
log "iperf3 Full Test Run"
log "Server: ${IPERF_SERVER}"
log "Parallel Streams: ${PARALLEL}"
log "Duration: ${DURATION}s"
log "Output Directory: ${OUTDIR}"
log "UDP Ceiling Search: ${UDP_INITIAL_RATE_MBPS}-${UDP_MAX_RATE_MBPS} Mbps, ${UDP_PROBE_DURATION}s probes, ${UDP_PRECISION_MBPS} Mbps precision"
echo "" | tee -a "${OUTDIR}/run.log"

# ============================
# Routing & Path Diagnostics
# ============================
log "Routing Table (route print)"
route print > "${OUTDIR}/route_print.txt"

log "Traceroute"
tracert -d "${IPERF_SERVER}" > "${OUTDIR}/tracert.txt"

log "MTU / PMTU Tests"
{
  echo "ping -f -l 1472 ${IPERF_SERVER}"
  ping -n 4 -f -l 1472 "${IPERF_SERVER}"
  echo
  echo "ping -f -l 1400 ${IPERF_SERVER}"
  ping -n 4 -f -l 1400 "${IPERF_SERVER}"
  echo
  echo "ping -f -l 1300 ${IPERF_SERVER}"
  ping -n 4 -f -l 1300 "${IPERF_SERVER}"
} > "${OUTDIR}/mtu_tests.txt"

# ============================
# TCP Tests
# ============================
log "TCP Uplink Test"
iperf3 -c "${IPERF_SERVER}" -P "${PARALLEL}" -t "${DURATION}" | tee "${OUTDIR}/tcp_uplink.txt"

log "TCP Downlink Test (Reverse Mode)"
iperf3 -c "${IPERF_SERVER}" -P "${PARALLEL}" -t "${DURATION}" -R | tee "${OUTDIR}/tcp_downlink.txt"

# ============================
# UDP Ceiling Search
# ============================
log "UDP Ceiling Discovery"
if ! find_udp_ceiling; then
  log "UDP Ceiling Discovery Failed"
  exit 1
fi

# ============================
# Completion
# ============================
log "Test Run Complete"
echo "Results saved to: ${OUTDIR}"