#!/usr/bin/env bash
set -u
set -o pipefail

############################################################
# Tool Metadata
############################################################
TOOL_NAME="iperf Uplink Characterization Tool"
TOOL_VERSION="v1.0"
SCRIPT_START_TS=$(date +"%Y-%m-%d_%H-%M-%S")

############################################################
# Configuration (Safe Defaults)
############################################################
IPERF_SERVER="172.25.70.42"

PARALLEL=4
TCP_DURATION=60

UDP_INITIAL_RATE_MBPS=20
UDP_MAX_RATE_MBPS=200
UDP_PROBE_DURATION=20
UDP_CONFIRM_DURATION=60
UDP_PRECISION_MBPS=1

UDP_MAX_LOSS_PCT=0
UDP_MIN_DELIVERY_PCT=99

IPERF_TIMEOUT_SEC=120

############################################################
# Operator Prompts
############################################################
echo ""
read -rp "Test location (e.g. Church, Home): " TEST_LOCATION
read -rp "Test description (incident / ticket / purpose): " TEST_DESCRIPTION

TEST_LOCATION=${TEST_LOCATION:-"unspecified"}
TEST_DESCRIPTION=${TEST_DESCRIPTION:-"no description provided"}

############################################################
# Output Directory (Idempotent)
############################################################
OUTDIR="iperf_test_${TEST_LOCATION}_${SCRIPT_START_TS}"
mkdir -p "${OUTDIR}"

############################################################
# Logging Helpers
############################################################
log() {
  echo "=== $1 ===" | tee -a "${OUTDIR}/run.log"
}

run_cmd() {
  echo "$*" | tee -a "${OUTDIR}/run.log"
  timeout "${IPERF_TIMEOUT_SEC}" "$@" 2>&1 | tee -a "${OUTDIR}/run.log"
  local rc=${PIPESTATUS[0]}
  echo "" | tee -a "${OUTDIR}/run.log"
  return "${rc}"
}

############################################################
# Metadata Capture
############################################################
cat > "${OUTDIR}/test_metadata.txt" <<EOF
Tool: ${TOOL_NAME}
Version: ${TOOL_VERSION}
Start Time: ${SCRIPT_START_TS}

Test Location: ${TEST_LOCATION}
Test Description:
${TEST_DESCRIPTION}

Host: $(hostname)
User: $(whoami)
EOF

############################################################
# Routing / Path Diagnostics
############################################################
log "Routing Table"
route print > "${OUTDIR}/route_print.txt" 2>&1 || true

log "Traceroute"
tracert -d "${IPERF_SERVER}" > "${OUTDIR}/tracert.txt" 2>&1 || true

############################################################
# Path MTU Discovery (DF ICMP Binary Search)
############################################################
find_path_mtu() {
  local low=1200
  local high=1472
  local mid
  local success_payload=0

  log "Path MTU Discovery (DF ICMP)"

  while (( low <= high )); do
    mid=$(( (low + high) / 2 ))
    if ping -n 1 -f -l "${mid}" "${IPERF_SERVER}" | grep -qi "TTL="; then
      success_payload="${mid}"
      low=$(( mid + 1 ))
    else
      high=$(( mid - 1 ))
    fi
  done

  if (( success_payload == 0 )); then
    echo "MTU discovery failed; no DF-safe payload found" \
      | tee "${OUTDIR}/mtu_discovery.txt"
    PATH_MTU=""
    PATH_MTU_PAYLOAD=""
    return 1
  fi

  PATH_MTU_PAYLOAD="${success_payload}"
  PATH_MTU=$(( success_payload + 28 ))

  {
    echo "MTU Discovery Results"
    echo "Max DF ICMP payload: ${PATH_MTU_PAYLOAD} bytes"
    echo "Estimated path MTU:  ${PATH_MTU} bytes"
  } | tee "${OUTDIR}/mtu_discovery.txt"

  return 0
}

############################################################
# MTU Discovery + UDP Payload Selection
############################################################
log "Discovering Path MTU"
if find_path_mtu; then
  UDP_PAYLOAD_BYTES=$(( PATH_MTU_PAYLOAD - 50 ))
  log "Using MTU-safe UDP payload: ${UDP_PAYLOAD_BYTES} bytes"
else
  UDP_PAYLOAD_BYTES=1200
  log "Falling back to safe UDP payload: ${UDP_PAYLOAD_BYTES} bytes"
fi

############################################################
# TCP Tests
############################################################
TCP_UP_STATUS="FAIL"
TCP_DOWN_STATUS="FAIL"

log "TCP Uplink Test"
if run_cmd iperf3 -c "${IPERF_SERVER}" -P "${PARALLEL}" -t "${TCP_DURATION}" \
  | tee "${OUTDIR}/tcp_uplink.txt"; then
  TCP_UP_STATUS="PASS"
fi

log "TCP Downlink Test (Reverse Mode)"
if run_cmd iperf3 -c "${IPERF_SERVER}" -P "${PARALLEL}" -t "${TCP_DURATION}" -R \
  | tee "${OUTDIR}/tcp_downlink.txt"; then
  TCP_DOWN_STATUS="PASS"
fi

############################################################
# UDP Ceiling Discovery
############################################################
log "UDP Ceiling Discovery"
: > "${OUTDIR}/udp_ceiling_search.txt"

UDP_STATUS="INCONCLUSIVE"
UDP_FAIL_RATE_MBPS=""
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

  if ! timeout "${IPERF_TIMEOUT_SEC}" iperf3 \
    -c "${IPERF_SERVER}" \
    -u -b "${rate_mbps}M" \
    -t "${duration}" \
    -l "${UDP_PAYLOAD_BYTES}" \
    | tee "${outfile}"; then
    echo "${label}: FAIL (timeout)" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
    LAST_UDP_TARGET_MBPS="${rate_mbps}"
    LAST_UDP_BITRATE_MBPS=""
    LAST_UDP_JITTER_MS=""
    LAST_UDP_LOSS_PCT=""
    LAST_UDP_STATUS="FAIL"
    LAST_UDP_OUTFILE="${outfile}"
    return 1
  fi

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
  echo "- Confirmation duration: ${UDP_CONFIRM_DURATION}s" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
  echo "- Precision: ${UDP_PRECISION_MBPS} Mbps" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
  echo "- Max loss: ${UDP_MAX_LOSS_PCT}%" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
  echo "- Min delivery: ${UDP_MIN_DELIVERY_PCT}% of target" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
  echo "- UDP payload: ${UDP_PAYLOAD_BYTES} bytes" | tee -a "${OUTDIR}/udp_ceiling_search.txt"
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

  if (( UDP_CEILING_MBPS == 0 )); then
    return 3
  fi

  udp_probe "${UDP_CEILING_MBPS}" "${UDP_CONFIRM_DURATION}" "udp_ceiling_confirm_${UDP_CEILING_MBPS}m"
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
    echo "Confirmation duration: ${UDP_CONFIRM_DURATION}s"
    echo "Confirmed bitrate: ${LAST_UDP_BITRATE_MBPS} Mbps"
    echo "Confirmed loss: ${LAST_UDP_LOSS_PCT}%"
    echo "Confirmed jitter: ${LAST_UDP_JITTER_MS} ms"
    echo "UDP payload used: ${UDP_PAYLOAD_BYTES} bytes"
    echo "Pass criteria: loss <= ${UDP_MAX_LOSS_PCT}% and achieved bitrate >= ${UDP_MIN_DELIVERY_PCT}% of target"
    echo "Confirmation file: ${LAST_UDP_OUTFILE}"
  } | tee "${OUTDIR}/udp_ceiling_summary.txt"
}

if find_udp_ceiling; then
  UDP_STATUS="PASS"
else
  UDP_STATUS="FAIL"
fi

############################################################
# Summary Export
############################################################
cat > "${OUTDIR}/summary.env" <<EOF
TEST_LOCATION=${TEST_LOCATION}
TCP_UP_STATUS=${TCP_UP_STATUS}
TCP_DOWN_STATUS=${TCP_DOWN_STATUS}
UDP_STATUS=${UDP_STATUS}
UDP_CEILING_MBPS=${UDP_CEILING_MBPS}
UDP_FIRST_FAIL_MBPS=${UDP_FAIL_RATE_MBPS}
PATH_MTU=${PATH_MTU:-}
PATH_MTU_PAYLOAD=${PATH_MTU_PAYLOAD:-}
UDP_PAYLOAD_BYTES=${UDP_PAYLOAD_BYTES}
EOF

cat > "${OUTDIR}/summary.txt" <<EOF
${TOOL_NAME} ${TOOL_VERSION}

Location: ${TEST_LOCATION}

TCP Uplink:   ${TCP_UP_STATUS}
TCP Downlink: ${TCP_DOWN_STATUS}

Path MTU:         ${PATH_MTU:-unknown} bytes
MTU DF Payload:   ${PATH_MTU_PAYLOAD:-unknown} bytes
UDP Payload Used: ${UDP_PAYLOAD_BYTES} bytes

UDP Ceiling Status:     ${UDP_STATUS}
UDP Lossless Ceiling:  ${UDP_CEILING_MBPS} Mbps
First Observed Failure: ${UDP_FAIL_RATE_MBPS:-not observed}
EOF

############################################################
# Completion
############################################################
log "Test Run Complete"
echo "Results saved to: ${OUTDIR}"