# iperf3 Uplink Characterization Tool (Windows Git Bash)

This repository provides a **Git Bash–friendly automation script** for running a complete, carrier‑grade network diagnostic test suite using `iperf3` on **Windows**. The script executes TCP, reverse‑TCP, and UDP tests, along with routing and MTU diagnostics, and saves all results in a clean, timestamped directory suitable for **carrier escalation**.

The canonical script in this repository is `iperf_uplink_test.sh`.

---

## Overview

The script is designed to:

- ✅ Run all required **iperf3 tests in one execution**
- ✅ Capture **routing, path, and MTU evidence** using Windows‑native tools
- ✅ Produce **repeatable, timestamped outputs**
- ✅ Find the **exact UDP ceiling** to 1 Mbps precision
- ✅ Support **location comparison testing** (e.g., Church vs Home)
- ✅ Generate artifacts appropriate for **Tier 2 / Network Engineering review**

---

## Prerequisites

Before running the script, ensure the following are installed:

1. **Git for Windows** (includes Git Bash)  
   https://gitforwindows.org/

2. **iperf3 for Windows**  
   - Download precompiled binary from: https://iperf.fr/
   - Ensure `iperf3.exe` is in your system `PATH`

3. **Network connectivity** to the iperf server endpoint

---

## Files Provided

- `iperf_uplink_test.sh` – Main automation script
- `README.md` – This documentation

---

## What the Script Does

When executed, the script performs the following steps:

### 1. Environment Setup
- Prompts for a test location and short description
- Creates a timestamped output directory:  
  `iperf_test_<Location>_YYYY-MM-DD_HH-MM-SS/`

### 2. Routing & Path Diagnostics
- Captures `route print`
- Runs `tracert -d` to the iperf server
- Performs path MTU discovery using DF ICMP binary search
- Selects an MTU-safe UDP payload size for the UDP ceiling tests

### 3. Throughput Testing (iperf3)

#### TCP
- Uplink test (`-P 4`, 60 seconds)
- Downlink test using reverse mode (`-R`)

#### UDP
- Starts at 20 Mbps and ramps up until loss or under-delivery appears
- Uses binary search to find the highest passing rate to 1 Mbps precision
- Runs a final full-duration confirmation at the discovered ceiling
- Records the first failing rate above the ceiling when observed

### 4. Logging
- Writes individual result files per test
- Captures a unified execution log (`run.log`)

---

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

The script prompts for a test location and description, then runs the full characterization suite. Runtime depends on how many UDP probe steps are needed, but a typical run is approximately **10–15 minutes**.

---

## Output Structure

After completion, you will have a directory similar to:

```
iperf_test_Home_2026-04-18_10-16-13/
├── test_metadata.txt
├── run.log
├── route_print.txt
├── tracert.txt
├── mtu_discovery.txt
├── tcp_uplink.txt
├── tcp_downlink.txt
├── udp_ceiling_search.txt
├── udp_ceiling_summary.txt
├── summary.env
├── summary.txt
├── udp_probe_20m.txt
├── udp_probe_10m.txt
├── udp_ceiling_fail_4m.txt
└── udp_ceiling_confirm_3m.txt
```

Probe file names vary based on the discovered ceiling. The final summary is written to `udp_ceiling_summary.txt`.

These files can be:
- Attached directly to a carrier ticket
- Archived for historical comparison
- Referenced by escalation documentation

---

## Recommended Usage Pattern

For root‑cause isolation, run this script from:

- ✅ The affected site (e.g., church)
- ✅ A known‑good location (e.g., home)

Using the same:
- Carrier
- Router
- Tunnel
- iperf server

This allows **location‑dependent issues** to be conclusively identified.

---

## Notes

- Reduced MTU values are common with WireGuard over cellular and are expected
- UDP receive behavior depends on firewall policy at the iperf server
- TCP results are the authoritative indicator of uplink health
- The UDP ceiling is considered a pass when packet loss is 0% and delivered bitrate is at least 99% of the offered rate

---

## License / Usage

Internal diagnostics and troubleshooting use.  
No warranty expressed or implied.

---

**Intended audience:** Network engineers, systems administrators, and carrier support escalation workflows.
