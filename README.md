# iperf3 Uplink Characterization Tool (Windows Git Bash)

This repository provides a **Git Bash-friendly automation script** for running a complete network diagnostic test suite using `iperf3` on **Windows**. The script supports both **private certification mode** and **public estimation mode**, captures Windows path evidence, derives a path-safe UDP payload when private MTU discovery is valid, classifies hard failures versus inconclusive server-side failures, and saves the results in a timestamped directory.

The canonical script in this repository is `iperf_uplink_test.sh`.

## Overview

The script is designed to:

- ✅ Run all required **iperf3 tests in one execution**
- ✅ Capture **routing, path, and MTU evidence** using Windows‑native tools
- ✅ Produce **repeatable, timestamped outputs**
- ✅ Find the **exact UDP ceiling** to 1 Mbps precision
- ✅ Support **location comparison testing** (e.g., Church vs Home)
- ✅ Generate artifacts appropriate for **Tier 2 / Network Engineering review**
- ✅ Show a simple end-of-run report in the terminal
- ✅ **Auto-discover the optimal sustainable bitrate** — no target needed
- ✅ Report achievable bitrates for common streaming tiers (5, 8, 10, 15, 20, 25 Mbps)
- ✅ Separate **public estimation** from **private certification** explicitly
- ✅ Distinguish **hard connectivity failures** from **inconclusive server-side failures**
- ✅ Show live stage progress during a run

## Prerequisites

Before running the script, ensure the following are installed:

1. **Git for Windows** (includes Git Bash)  
   <https://gitforwindows.org/>

2. **iperf3 for Windows**  
   Download precompiled binary from <https://iperf.fr/>.
   - Ensure `iperf3.exe` is in your system `PATH`

3. **Network connectivity** to the configured test endpoint for the selected mode

## Server Modes

The script requires an explicit operating mode near the top of `iperf_uplink_test.sh`:

- `SERVER_MODE="private"` uses the controlled server path for authoritative testing semantics
- `SERVER_MODE="public"` uses the public/estimation test flow semantics

Endpoint selection is mode-aware:

- Private mode uses one server for both TCP and UDP
- Public mode uses separately configurable TCP and UDP endpoints

Current built-in configured endpoints:

- Private: `13.92.28.242:5201`
- Public TCP: `13.92.28.242:5201`
- Public UDP: `13.92.28.242:5201`

This separation is intentional. The same host can be used in both modes, but the test semantics remain different: `private` mode performs full certification-style UDP ceiling logic, while `public` mode remains informational and estimation-focused.

## Files Provided

- `iperf_uplink_test.sh` – Main automation script
- `README.md` – This documentation

## What the Script Does

When executed, the script performs the following steps:

### 1. Environment Setup

- Prompts for a test location and short description only
- Creates a timestamped output directory:  
  `iperf_test_<Location>_YYYY-MM-DD_HH-MM-SS/`

### 2. Routing & Path Diagnostics

- Captures `ipconfig /all`, `netsh wlan show interfaces`, `route print`, `arp -a`
- Runs `tracert -d` only in `private` mode
- Performs path MTU discovery using DF ICMP binary search only in `private` mode
- Selects an MTU-safe UDP payload size for private UDP ceiling tests
- Clamps private UDP payload size to a conservative minimum when MTU discovery returns a very small result
- Uses a conservative fixed UDP payload in `public` mode
- Detects whether the active interface is wired or Wi-Fi
- Prints live progress messages so the operator can see which evidence-collection step is active

### 3. Throughput Testing (iperf3)

#### TCP

- `private` mode runs parallel-stream uplink and reverse-mode downlink
- `public` mode skips authoritative uplink and runs reverse-mode TCP against the public TCP endpoint

#### UDP

- `private` mode starts at 2 Mbps and ramps up until loss or under-delivery appears
- `private` mode uses binary search to find the highest passing rate to 1 Mbps precision
- `private` mode runs a final full-duration confirmation at the discovered ceiling
- `private` mode records the first failing rate above the ceiling when observed
- `private` mode distinguishes between an exact confirmed ceiling and a lower bound when the maximum configured rate still passes
- `public` mode runs only a short informational UDP probe at the livestream target bitrate
- `public` mode never claims an authoritative UDP ceiling
- UDP text parsing is hardened to use the last receiver throughput line instead of relying on a fragile exact footer match
- An optional `IPERF_JSON=1` flag exists for future structured parsing work, but text parsing remains the current default

### 4. Logging

- Writes individual result files per test
- Captures a unified execution log (`run.log`)
- Writes a one-file `summary.txt` and prints it at the end of the run
- Shows timestamped live progress in the terminal during long-running steps

## How to Use

### 1. Save the Script

Ensure `iperf_uplink_test.sh` is saved in a working directory.

### 2. Make Executable (first run only)

```bash
chmod +x iperf_uplink_test.sh
```

### 3. Run the Full Test Suite

```bash
./iperf_uplink_test.sh
```

The script prompts for a test location and description, then runs the full characterization suite automatically. No bitrate target is needed — the script discovers the ceiling and reports which common streaming rates (5, 8, 10, 15, 20, 25 Mbps) are achievable. Runtime depends on how many UDP probe steps are needed, but a typical run is approximately **10-15 minutes**.

Before running in the field, set `SERVER_MODE` in `iperf_uplink_test.sh` to either `private` or `public` based on whether you want certification-style testing or estimation-style testing.

Optional config flags near the top of the script include:

- `IPERF_JSON=0|1` to prepare for future JSON-based parsing

Current bitrate tuning is intentionally conservative for cellular and fixed-wireless uplinks:

- `UDP_INITIAL_RATE_MBPS=2`
- `STREAMING_TEST_RATES=(5 8 10 15 20 25)` — rates checked for achievability in the summary

This means private mode proves the path starting at `2 Mbps`. Public mode performs its informational UDP check at 8 Mbps by default (first rate in `STREAMING_TEST_RATES`).

## Output Structure

After completion, you will have a directory similar to:

```
iperf_test_Home_2026-04-18_10-16-13/
├── test_metadata.txt
├── run.log
├── path_ipconfig.txt
├── path_wlan.txt
├── path_route.txt
├── path_arp.txt
├── path_traceroute.txt
├── path_summary.txt
├── tcp_uplink.txt
├── tcp_downlink.txt
├── udp_ceiling_search.txt
├── summary.txt
├── mtu_discovery.txt
├── udp_probe_20m.txt
├── udp_probe_40m.txt
├── udp_probe_80m.txt
├── udp_probe_160m.txt
├── udp_probe_plus161m.txt
└── udp_ceiling_confirm_160m.txt
```

Probe file names vary based on mode and the discovered result. In `public` mode you may instead see files like `udp_info_20m.txt`. The final summary is written to `summary.txt`.

These files can be:

- Attached directly to a carrier ticket
- Archived for historical comparison
- Referenced by escalation documentation

The script also prints a simple terminal report at the end of the run using the contents of `summary.txt`.

## Summary Output

The saved summary includes:

- Test location and detected interface type
- Server mode and selected TCP/UDP endpoints
- TCP uplink and downlink pass/fail status
- Discovery status and discovered UDP ceiling (Mbps)
- Achievable bitrates for common streaming tiers (5, 8, 10, 15, 20, 25 Mbps)
- A UDP mode note indicating whether the result came from a certified private ceiling test or a public informational probe
- UDP result semantics: `PASS` means an exact ceiling was confirmed with a longer validation probe in `private` mode
- UDP result semantics: `LOWER_BOUND` means the next proof probe above the discovered ceiling also passed in `private` mode, so the exact failure point was not observed within the configured precision
- UDP result semantics: `INFO_ONLY` means a public informational probe was run and no ceiling certification was attempted
- UDP result semantics: `INCONCLUSIVE` means the server was reachable enough to respond but the test could not complete reliably, such as a busy or policy-side refusal
- The UDP search artifact records search probes plus proof and confirmation outcomes so the summary can be audited directly
- Path MTU and the UDP payload size used for testing

## Failure Semantics

The script treats failures in two categories:

- Hard connectivity failures: examples include `unable to connect to server`, `connection refused`, `no route to host`. These abort the run immediately.
- Inconclusive failures: examples include `server is busy running a test` or similar server-side refusals. These stop later stages cleanly and mark the result as `INCONCLUSIVE` instead of `FAIL`.

## Recommended Usage Pattern

For root‑cause isolation, run this script from:

- ✅ The affected site (e.g., church)
- ✅ A known‑good location (e.g., home)

Using the same:

- Carrier
- Router
- Tunnel
- iperf server

This allows **location-dependent issues** to be conclusively identified.

## Notes

- Reduced MTU values are common with WireGuard over cellular and are expected
- UDP receive behavior depends on firewall policy at the iperf server
- TCP uplink acts as a prerequisite gate, but private-mode livestream readiness is certified from the proven UDP result
- In `private` mode, the UDP ceiling is considered a pass when packet loss is 0% and delivered bitrate is at least 99% of the offered rate
- In `public` mode, livestream readiness is reported as `ESTIMATED` because no authoritative private-style UDP ceiling is attempted, even if the configured host is your own VPS
- TCP downlink is informational for livestream readiness; readiness decisions are uplink-focused
- Inconclusive results are intentionally separated from real connectivity failures so server-side busy conditions are not mislabeled as network failures
- If you point both modes at the same VPS, the operational difference is still meaningful: `private` mode certifies a ceiling, `public` mode only estimates readiness

## License / Usage

Internal diagnostics and troubleshooting use.  
No warranty expressed or implied.

**Intended audience:** Network engineers, systems administrators, and carrier support escalation workflows.
