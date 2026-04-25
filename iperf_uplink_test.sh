#!/usr/bin/env bash
set -u
set -o pipefail

# OS detection
case "$(uname -s 2>/dev/null)" in
  Linux*)  OS_TYPE="linux"   ;;
  Darwin*) OS_TYPE="linux"   ;;
  *)       OS_TYPE="windows" ;;
esac

# Pre-flight dependency check
command -v iperf3 &>/dev/null || { echo "ERROR: iperf3 not found in PATH" >&2; exit 1; }
command -v timeout &>/dev/null || { echo "ERROR: timeout utility not found in PATH" >&2; exit 1; }

# UDP probe return codes (explicit constants)
UDP_PROBE_PASS=0
UDP_PROBE_FAIL=1
UDP_PROBE_INCONCLUSIVE=2

# UDP Status states documentation:
#   PASS           = Exact ceiling confirmed (100 Mbps proved, 101+ Mbps failed)
#   LOWER_BOUND    = Lower bound proven (100 Mbps passes, but 101 Mbps not tested due to limit)
#   INFO_ONLY      = Informational probe only (public mode with target bitrate)
#   INCONCLUSIVE   = Test could not complete reliably (server busy, connectivity issues)
#   FAIL           = No valid ceiling found

# ---------------- Metadata ----------------
TOOL_NAME="iperf Uplink Characterization Tool"
# v1.8 changes:
# - Auto-discovery mode: finds optimal sustainable bitrate (no target prompt)
# - Reports achievable rates for common streaming bitrates
# - Simplified output focused on discovered ceiling
# v1.9 changes:
# - UDP probe retries once before accepting FAIL (filters transient control-socket errors)
# - Retry output saved to separate _retry.txt file for traceability
# - TCP duration reduced 60s -> 30s
# - UDP probe duration reduced 20s -> 10s
# - UDP confirm duration reduced 60s -> 30s
# - Traceroute timeout reduced 45s -> 25s
TOOL_VERSION="v1.9"
SCRIPT_START_TS=$(date +"%Y-%m-%d_%H-%M-%S")

# ---------------- Config ----------------
SERVER_MODE="private"

PRIVATE_SERVER="13.92.28.242"
PRIVATE_PORT=5201

# ---------------- Public iPerf Servers ----------------
# TCP-focused public server
PUBLIC_TCP_SERVER="13.92.28.242"
PUBLIC_TCP_PORT=5201

# UDP-capable public server
PUBLIC_UDP_SERVER="13.92.28.242"
PUBLIC_UDP_PORT=5201

PARALLEL=4
TCP_DURATION=30

UDP_INITIAL_RATE_MBPS=2
UDP_MAX_RATE_MBPS=200
UDP_PROBE_DURATION=10
UDP_CONFIRM_DURATION=30
UDP_PRECISION_MBPS=1
UDP_INFO_PROBE_DURATION=15

UDP_MAX_LOSS_PCT=0
UDP_MIN_DELIVERY_PCT=99
IPERF_TIMEOUT_SEC=120
# Optional: structured parsing (future-safe)
IPERF_JSON=0

# Auto-discovery mode: test these common streaming bitrates for readiness
STREAMING_TEST_RATES=(5 8 10 15 20 25)

case "${SERVER_MODE}" in
  public)
    TCP_SERVER="${PUBLIC_TCP_SERVER}"
    TCP_PORT="${PUBLIC_TCP_PORT}"
    UDP_SERVER="${PUBLIC_UDP_SERVER}"
    UDP_PORT="${PUBLIC_UDP_PORT}"
    ;;
  private)
    TCP_SERVER="${PRIVATE_SERVER}"
    TCP_PORT="${PRIVATE_PORT}"
    UDP_SERVER="${PRIVATE_SERVER}"
    UDP_PORT="${PRIVATE_PORT}"
    ;;
  *)
    echo "Invalid SERVER_MODE: ${SERVER_MODE}. Valid values: public | private" >&2
    exit 1
    ;;
esac

# ---------------- Operator Input ----------------
read -rp "Test location (e.g. Church, Home): " TEST_LOCATION
read -rp "Test description: " TEST_DESCRIPTION
TEST_LOCATION=${TEST_LOCATION:-unspecified}
TEST_DESCRIPTION=${TEST_DESCRIPTION:-none}

OUTDIR="iperf_test_${TEST_LOCATION}_${SCRIPT_START_TS}"
mkdir -p "${OUTDIR}"

TEST_INCONCLUSIVE=0
TEST_INCONCLUSIVE_REASON="${TEST_INCONCLUSIVE_REASON:-}"

# ---------------- Logging ----------------
log() {
  printf '[%s] %s\n' "$(date +"%H:%M:%S")" "$1" | tee -a "${OUTDIR}/run.log"
}

abort_run() {
  log "ERROR: $1"
  exit 1
}

mark_inconclusive() {
  log "INCONCLUSIVE: $1"
}

iperf_connectivity_failed() {
  local outfile="$1"
  grep -Eqi 'unable to connect to server|connection refused|no route to host|network is unreachable|name or service not known|could not connect to server|timed out|connection reset|operation now in progress' "${outfile}"
}

iperf_inconclusive_failed() {
  local outfile="$1"
  grep -Eqi 'server is busy running a test|busy running a test|access denied|control socket has closed unexpectedly|the server is busy|server has terminated|unable to receive control message' "${outfile}"
}

abort_if_iperf_connectivity_failed() {
  local outfile="$1"
  local context="$2"

  if iperf_connectivity_failed "${outfile}"; then
    abort_run "${context} failed because the iPerf server was unreachable. See ${outfile}."
  fi
}

mark_if_iperf_inconclusive_failed() {
  local outfile="$1"
  local context="$2"

  if iperf_inconclusive_failed "${outfile}"; then
    TEST_INCONCLUSIVE=1
    TEST_INCONCLUSIVE_REASON="${context} could not complete because the iPerf server was busy or refused the test. See ${outfile}."
    mark_inconclusive "${TEST_INCONCLUSIVE_REASON}"
    return 0
  fi

  return 1
}

run_cmd() {
  echo "$*" | tee -a "${OUTDIR}/run.log"
  timeout "${IPERF_TIMEOUT_SEC}" "$@" 2>&1 | tee -a "${OUTDIR}/run.log"
  local rc=${PIPESTATUS[0]}
  echo "" | tee -a "${OUTDIR}/run.log"
  return "${rc}"
}

# ---------------- Metadata ----------------
cat > "${OUTDIR}/test_metadata.txt" <<EOF
Tool: ${TOOL_NAME} ${TOOL_VERSION}
Start Time: ${SCRIPT_START_TS}
Location: ${TEST_LOCATION}
Description: ${TEST_DESCRIPTION}
Server Mode: ${SERVER_MODE}
TCP Endpoint: ${TCP_SERVER}:${TCP_PORT}
UDP Endpoint: ${UDP_SERVER}:${UDP_PORT}
Host: $(hostname)
User: $(whoami)
Mode: Auto-discovery (no target bitrate specified)
EOF

# ---------------- Path Evidence ----------------
log "Collecting path evidence"

log "Path evidence: ipconfig"
if [[ "${OS_TYPE}" == "windows" ]]; then
  ipconfig.exe //all > "${OUTDIR}/path_ipconfig.txt"
else
  { ip addr show 2>/dev/null || ifconfig -a 2>/dev/null; } > "${OUTDIR}/path_ipconfig.txt"
fi

log "Path evidence: wlan"
if [[ "${OS_TYPE}" == "windows" ]]; then
  netsh.exe wlan show interfaces > "${OUTDIR}/path_wlan.txt" 2>&1 || true
else
  { iw dev 2>/dev/null || iwconfig 2>/dev/null || echo "wireless info unavailable"; } > "${OUTDIR}/path_wlan.txt" 2>&1 || true
fi

log "Path evidence: route"
if [[ "${OS_TYPE}" == "windows" ]]; then
  route.exe print > "${OUTDIR}/path_route.txt"
else
  { ip route show 2>/dev/null || route -n 2>/dev/null; } > "${OUTDIR}/path_route.txt"
fi

log "Path evidence: arp"
if [[ "${OS_TYPE}" == "windows" ]]; then
  arp.exe -a > "${OUTDIR}/path_arp.txt"
else
  { ip neigh show 2>/dev/null || arp -a 2>/dev/null; } > "${OUTDIR}/path_arp.txt"
fi

if [[ "${SERVER_MODE}" == "private" ]]; then
  log "Path evidence: traceroute"
  if [[ "${OS_TYPE}" == "windows" ]]; then
    if ! timeout 25s tracert.exe -d -h 12 -w 750 "${TCP_SERVER}" > "${OUTDIR}/path_traceroute.txt" 2>&1; then
      echo "Traceroute timed out or failed after 25 seconds" > "${OUTDIR}/path_traceroute.txt"
    fi
  else
    if ! timeout 25s traceroute -n -m 12 -w 1 "${TCP_SERVER}" > "${OUTDIR}/path_traceroute.txt" 2>&1; then
      echo "Traceroute timed out or failed after 25 seconds" > "${OUTDIR}/path_traceroute.txt"
    fi
  fi
else
  echo "Public server mode: traceroute skipped" > "${OUTDIR}/path_traceroute.txt"
fi

PATH_INTERFACE="wired"
if [[ "${OS_TYPE}" == "windows" ]]; then
  if grep -Eqi '^[[:space:]]*State[[:space:]]*:[[:space:]]*connected[[:space:]]*$' "${OUTDIR}/path_wlan.txt"; then
    PATH_INTERFACE="wifi"
  fi
else
  if grep -qi 'ssid\|type managed\|Interface ' "${OUTDIR}/path_wlan.txt" 2>/dev/null; then
    PATH_INTERFACE="wifi"
  fi
fi

cat > "${OUTDIR}/path_summary.txt" <<EOF
Server Mode: ${SERVER_MODE}
Interface Type: ${PATH_INTERFACE}
See path_* files for raw evidence.
EOF

# ---------------- MTU Discovery ----------------
find_path_mtu() {
  local low=1200 high=1472 mid ok=0
  while (( low <= high )); do
    mid=$(( (low + high) / 2 ))
    if [[ "${OS_TYPE}" == "windows" ]]; then
      ping.exe -n 1 -f -l "${mid}" "${UDP_SERVER}" | grep -qi "TTL="
    else
      ping -c 1 -M do -s "${mid}" -W 2 "${UDP_SERVER}" &>/dev/null
    fi && { ok="${mid}"; low=$(( mid + 1 )); } || high=$(( mid - 1 ))
  done
  [[ $ok -gt 0 ]] || return 1
  PATH_MTU_PAYLOAD="${ok}"
  PATH_MTU=$(( ok + 28 ))
  {
    echo "MTU Discovery Results"
    echo "Max DF ICMP payload: ${PATH_MTU_PAYLOAD} bytes"
    echo "Estimated path MTU:  ${PATH_MTU} bytes"
  } > "${OUTDIR}/mtu_discovery.txt"
}

PATH_MTU=""
PATH_MTU_PAYLOAD=""

log "Evaluating path MTU"
if [[ "${SERVER_MODE}" == "private" ]] && find_path_mtu; then
  UDP_PAYLOAD_BYTES=$(( PATH_MTU_PAYLOAD - 50 ))
  (( UDP_PAYLOAD_BYTES < 900 )) && UDP_PAYLOAD_BYTES=900
else
  UDP_PAYLOAD_BYTES=1200
  if [[ "${SERVER_MODE}" == "public" ]]; then
    echo "Public server mode: MTU discovery skipped" > "${OUTDIR}/mtu_discovery.txt"
  else
    echo "Private server mode: MTU discovery failed" > "${OUTDIR}/mtu_discovery.txt"
  fi
fi

# ---------------- TCP Tests ----------------
TCP_UP_STATUS="FAIL"
TCP_DOWN_STATUS="FAIL"

if [[ "${SERVER_MODE}" == "public" ]]; then
  log "Public mode TCP: running reverse-mode baseline test"
  TCP_UP_STATUS="INFO_ONLY"
  echo "Public server mode: uplink TCP test skipped" > "${OUTDIR}/tcp_uplink.txt"

  if run_cmd iperf3 -c "${TCP_SERVER}" -p "${TCP_PORT}" -t "${TCP_DURATION}" -R \
     | tee "${OUTDIR}/tcp_downlink.txt"; then
    TCP_DOWN_STATUS="PASS"
  else
    abort_if_iperf_connectivity_failed "${OUTDIR}/tcp_downlink.txt" "Public TCP baseline test"
    if mark_if_iperf_inconclusive_failed "${OUTDIR}/tcp_downlink.txt" "Public TCP baseline test"; then
      TCP_DOWN_STATUS="INCONCLUSIVE"
    fi
  fi
else
  log "Private mode TCP: running uplink test"
  if run_cmd iperf3 -c "${TCP_SERVER}" -p "${TCP_PORT}" -P "${PARALLEL}" -t "${TCP_DURATION}" \
     | tee "${OUTDIR}/tcp_uplink.txt"; then
    TCP_UP_STATUS="PASS"
  else
    abort_if_iperf_connectivity_failed "${OUTDIR}/tcp_uplink.txt" "Private TCP uplink test"
    if mark_if_iperf_inconclusive_failed "${OUTDIR}/tcp_uplink.txt" "Private TCP uplink test"; then
      TCP_UP_STATUS="INCONCLUSIVE"
    fi
  fi

  if (( ! TEST_INCONCLUSIVE )); then
    log "Private mode TCP: running downlink test"
    if run_cmd iperf3 -c "${TCP_SERVER}" -p "${TCP_PORT}" -P "${PARALLEL}" -t "${TCP_DURATION}" -R \
       | tee "${OUTDIR}/tcp_downlink.txt"; then
      TCP_DOWN_STATUS="PASS"
    else
      abort_if_iperf_connectivity_failed "${OUTDIR}/tcp_downlink.txt" "Private TCP downlink test"
      if mark_if_iperf_inconclusive_failed "${OUTDIR}/tcp_downlink.txt" "Private TCP downlink test"; then
        TCP_DOWN_STATUS="INCONCLUSIVE"
      fi
    fi
  else
    log "Skipping remaining TCP tests due to inconclusive result"
    echo "Skipped due to earlier inconclusive TCP result" > "${OUTDIR}/tcp_downlink.txt"
    TCP_DOWN_STATUS="INCONCLUSIVE"
  fi
fi

# ---------------- UDP Discovery ----------------
: > "${OUTDIR}/udp_ceiling_search.txt"
UDP_STATUS="FAIL"
UDP_CEILING_MBPS=""
UDP_FIRST_FAIL_MBPS="${UDP_FIRST_FAIL_MBPS:-}"
UDP_EXACT_CEILING_MBPS=""
UDP_LOWER_BOUND_MBPS=""

record_udp_first_fail() {
  [[ -n "${UDP_FIRST_FAIL_MBPS}" ]] || UDP_FIRST_FAIL_MBPS="$1"
}

udp_probe() {
  local rate="$1" dur="$2" tag="$3"
  local attempt outfile pipe_rc line achieved loss

  for attempt in 1 2; do
    if (( attempt == 2 )); then
      log "UDP probe ${rate} Mbps retrying (attempt 2 of 2)"
      outfile="${OUTDIR}/${tag}_retry.txt"
    else
      outfile="${OUTDIR}/${tag}.txt"
      log "UDP probe ${rate} Mbps for ${dur}s"
    fi

    timeout "${IPERF_TIMEOUT_SEC}" iperf3 \
      -c "${UDP_SERVER}" \
      -p "${UDP_PORT}" \
      -u -b "${rate}M" \
      -t "${dur}" \
      -l "${UDP_PAYLOAD_BYTES}" \
      $( (( IPERF_JSON )) && echo "--json" ) \
      | tee "${outfile}"
    pipe_rc=${PIPESTATUS[0]}

    if (( pipe_rc != 0 )); then
      abort_if_iperf_connectivity_failed "${outfile}" "UDP probe ${rate} Mbps"
      if mark_if_iperf_inconclusive_failed "${outfile}" "UDP probe ${rate} Mbps"; then
        return "${UDP_PROBE_INCONCLUSIVE}"
      fi
      if (( attempt < 2 )); then
        log "UDP probe ${rate} Mbps failed on attempt ${attempt}, retrying..."
        continue
      fi
      return "${UDP_PROBE_FAIL}"
    fi

    # Extract receiver throughput and loss from iperf3 output
    line=$(awk '
      /receiver/ && /Mbits\/sec/ { last=$0 }
      END { print last }
    ' "${outfile}")

    if [[ ! "${line}" =~ ([0-9.]+)[[:space:]]+Mbits/sec.*\(([0-9.]+)%\) ]]; then
      if (( attempt < 2 )); then
        log "UDP probe ${rate} Mbps output unparseable on attempt ${attempt}, retrying..."
        continue
      fi
      return "${UDP_PROBE_FAIL}"
    fi

    achieved="${BASH_REMATCH[1]}"
    loss="${BASH_REMATCH[2]}"

    # Validate: loss <= max_loss_pct AND achieved >= (rate * min_delivery_pct / 100)
    # Using awk for floating-point arithmetic (bash only handles integers)
    if awk -v a="${achieved}" -v r="${rate}" -v l="${loss}" \
        -v maxl="${UDP_MAX_LOSS_PCT}" -v mind="${UDP_MIN_DELIVERY_PCT}" \
        'BEGIN { exit !(l <= maxl && a >= (r * mind / 100)) }'; then
      return "${UDP_PROBE_PASS}"
    fi

    if (( attempt < 2 )); then
      log "UDP probe ${rate} Mbps did not meet threshold on attempt ${attempt}, retrying..."
      continue
    fi
    return "${UDP_PROBE_FAIL}"
  done

  return "${UDP_PROBE_FAIL}"
}

low=0
high="${UDP_INITIAL_RATE_MBPS}"

if (( TEST_INCONCLUSIVE )); then
  log "Skipping UDP due to earlier inconclusive result"
  UDP_STATUS="INCONCLUSIVE"
elif [[ "${SERVER_MODE}" == "public" ]]; then
  log "Public mode UDP: running informational probe only"
  if udp_probe "${LIVESTREAM_TARGET_MBPS}" "${UDP_INFO_PROBE_DURATION}" \
       "udp_info_${LIVESTREAM_TARGET_MBPS}m"; then
    echo "INFO RATE ${LIVESTREAM_TARGET_MBPS} PASS" >> "${OUTDIR}/udp_ceiling_search.txt"
  else
    rc=$?
    if (( rc == UDP_PROBE_INCONCLUSIVE )); then
      UDP_STATUS="INCONCLUSIVE"
    else
      record_udp_first_fail "${LIVESTREAM_TARGET_MBPS}"
      echo "INFO RATE ${LIVESTREAM_TARGET_MBPS} FAIL" >> "${OUTDIR}/udp_ceiling_search.txt"
    fi
  fi
  [[ "${UDP_STATUS}" == "FAIL" ]] && UDP_STATUS="INFO_ONLY"
else
  log "Private mode UDP: discovering ceiling"
  while (( high <= UDP_MAX_RATE_MBPS )); do
    if udp_probe "${high}" "${UDP_PROBE_DURATION}" "udp_probe_${high}m"; then
      echo "RATE ${high} PASS" >> "${OUTDIR}/udp_ceiling_search.txt"
      low="${high}"
      next=$(( high * 2 ))
      (( next > UDP_MAX_RATE_MBPS )) && next="${UDP_MAX_RATE_MBPS}"
      (( next == high )) && break
      high="${next}"
    else
      rc=$?
      if (( rc == UDP_PROBE_INCONCLUSIVE )); then
        UDP_STATUS="INCONCLUSIVE"
      else
        record_udp_first_fail "${high}"
        echo "RATE ${high} FAIL" >> "${OUTDIR}/udp_ceiling_search.txt"
      fi
      break
    fi
  done

  if [[ "${UDP_STATUS}" != "INCONCLUSIVE" ]] && (( low > 0 )); then
    while (( high - low > UDP_PRECISION_MBPS )); do
      mid=$(( (low + high) / 2 ))
      if udp_probe "${mid}" "${UDP_PROBE_DURATION}" "udp_probe_${mid}m"; then
        echo "RATE ${mid} PASS" >> "${OUTDIR}/udp_ceiling_search.txt"
        low="${mid}"
      else
        rc=$?
        if (( rc == UDP_PROBE_INCONCLUSIVE )); then
          UDP_STATUS="INCONCLUSIVE"
          break
        else
          record_udp_first_fail "${mid}"
          echo "RATE ${mid} FAIL" >> "${OUTDIR}/udp_ceiling_search.txt"
          high=$(( mid - 1 ))
        fi
      fi
    done

    if [[ "${UDP_STATUS}" != "INCONCLUSIVE" ]]; then
      UDP_CEILING_MBPS="${low}"
      UDP_LOWER_BOUND_MBPS="${low}"
      PROOF_RATE=$(( UDP_CEILING_MBPS + UDP_PRECISION_MBPS ))

      if (( PROOF_RATE <= UDP_MAX_RATE_MBPS )); then
        if udp_probe "${PROOF_RATE}" "${UDP_PROBE_DURATION}" "udp_probe_plus${PROOF_RATE}m"; then
          echo "PROOF ${PROOF_RATE} PASS" >> "${OUTDIR}/udp_ceiling_search.txt"
          UDP_STATUS="LOWER_BOUND"
          UDP_LOWER_BOUND_MBPS="${PROOF_RATE}"
        else
          rc=$?
          if (( rc == UDP_PROBE_INCONCLUSIVE )); then
            UDP_STATUS="INCONCLUSIVE"
          else
            record_udp_first_fail "${PROOF_RATE}"
            echo "PROOF ${PROOF_RATE} FAIL" >> "${OUTDIR}/udp_ceiling_search.txt"
            if udp_probe "${UDP_CEILING_MBPS}" "${UDP_CONFIRM_DURATION}" \
                 "udp_ceiling_confirm_${UDP_CEILING_MBPS}m"; then
              echo "CONFIRM ${UDP_CEILING_MBPS} PASS" >> "${OUTDIR}/udp_ceiling_search.txt"
              UDP_STATUS="PASS"
              UDP_EXACT_CEILING_MBPS="${UDP_CEILING_MBPS}"
            else
              rc=$?
              if (( rc == UDP_PROBE_INCONCLUSIVE )); then
                UDP_STATUS="INCONCLUSIVE"
              else
                record_udp_first_fail "${UDP_CEILING_MBPS}"
                echo "CONFIRM ${UDP_CEILING_MBPS} FAIL" >> "${OUTDIR}/udp_ceiling_search.txt"
                UDP_STATUS="FAIL"
              fi
            fi
          fi
        fi
      else
        UDP_STATUS="LOWER_BOUND"
      fi
    fi
  fi
fi

# ---------------- Livestream Readiness ----------------
LIVESTREAM_STATUS="NOT READY"
LIVESTREAM_BASIS="TCP uplink failed or UDP target not proven"
LIVESTREAM_PROVEN_MBPS=0

if [[ -n "${UDP_EXACT_CEILING_MBPS}" ]]; then
  LIVESTREAM_PROVEN_MBPS="${UDP_EXACT_CEILING_MBPS}"
elif [[ -n "${UDP_LOWER_BOUND_MBPS}" ]]; then
  LIVESTREAM_PROVEN_MBPS="${UDP_LOWER_BOUND_MBPS}"
fi

# Auto-discovery mode: determine test reliability and achievable rates
if (( TEST_INCONCLUSIVE )) || [[ "${UDP_STATUS}" == "INCONCLUSIVE" ]]; then
  DISCOVERY_STATUS="INCONCLUSIVE"
  DISCOVERY_BASIS="${TEST_INCONCLUSIVE_REASON:-Testing could not complete reliably}"
  DISCOVERED_CEILING="unknown"
else
  DISCOVERY_STATUS="SUCCESS"
  DISCOVERED_CEILING="${LIVESTREAM_PROVEN_MBPS}"
  if [[ "${UDP_STATUS}" == "PASS" ]]; then
    DISCOVERY_BASIS="Exact UDP ceiling confirmed at ${UDP_EXACT_CEILING_MBPS} Mbps"
  elif [[ "${UDP_STATUS}" == "LOWER_BOUND" ]]; then
    DISCOVERY_BASIS="UDP lower bound proven at ${UDP_LOWER_BOUND_MBPS} Mbps (higher rates not tested)"
  else
    DISCOVERY_STATUS="LIMITED"
    DISCOVERED_CEILING="0"
    DISCOVERY_BASIS="UDP discovery did not find a usable ceiling"
  fi
fi

# Determine achievable rates
ACHIEVABLE_RATES=""
for rate in "${STREAMING_TEST_RATES[@]}"; do
  if (( LIVESTREAM_PROVEN_MBPS >= rate )); then
    ACHIEVABLE_RATES="${ACHIEVABLE_RATES}${rate}Mbps "
  fi
done
ACHIEVABLE_RATES=${ACHIEVABLE_RATES%% }  # trim trailing space

# ---------------- Summary ----------------
cat > "${OUTDIR}/summary.txt" <<EOF
${TOOL_NAME} ${TOOL_VERSION}

Location: ${TEST_LOCATION}
Server Mode: ${SERVER_MODE}
Interface: ${PATH_INTERFACE}

TCP Endpoint: ${TCP_SERVER}:${TCP_PORT}
UDP Endpoint: ${UDP_SERVER}:${UDP_PORT}

TCP Uplink:   ${TCP_UP_STATUS}
TCP Downlink: ${TCP_DOWN_STATUS}

Discovery Status:    ${DISCOVERY_STATUS}
Discovered Ceiling:  ${DISCOVERED_CEILING} Mbps
Discovery Basis:     ${DISCOVERY_BASIS}

Achievable Bitrates: ${ACHIEVABLE_RATES:-none}
UDP Status:          ${UDP_STATUS}
UDP Mode Note:       $( [[ "${SERVER_MODE}" == "public" ]] && echo "Public informational probe only" || echo "Certified private ceiling test" )
UDP Exact Ceiling:   ${UDP_EXACT_CEILING_MBPS:-none} Mbps
UDP Lower Bound:     ${UDP_LOWER_BOUND_MBPS:-none} Mbps
UDP First Fail:      ${UDP_FIRST_FAIL_MBPS:-not observed}

Path MTU:            ${PATH_MTU:-unknown}
UDP Payload:         ${UDP_PAYLOAD_BYTES}
EOF

log "Test Run Complete"
echo "Results saved to: ${OUTDIR}"
echo ""
echo "Simple Report"
echo "-------------"
cat "${OUTDIR}/summary.txt"