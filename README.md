# Ping Util

Monitor known IP addresses in a terminal with Bash 5 and Linux iputils, or PowerShell 7. No measurement history is saved between runs.

## Select hosts

Pass individual IP addresses, IPv4 CIDRs, or IPv4 ranges directly to monitor all matching addresses (up to a safety expansion limit of 65,536 hosts). When combined with an inventory or saved results file, CIDR and range selectors filter only the addresses present in the file.

### Saved results

Use `./ping-util.sh -r results.txt` or `./ping-util.ps1 -Results results.txt` to import saved text lines such as `[+] Aktif: 192.168.1.10` and `[-] DOWN: 192.168.1.24`. The labels UP and Pasif also work. Add `-l` to preview addresses. Combine with `-f hosts.txt` to include known addresses absent from the report. Filters apply to the combined list.

Status comes from new measurements. Missing addresses in a positive-only report have unknown status. After five consecutive misses, the graph view replaces that host’s chart with a DOWN row and a miss count. Monitoring continues and the next reply restores the chart. In compact mode press **f** twice from ALL to show only DOWN hosts.

### File inventory

Pass literal addresses directly or use a text inventory with one address per line. Blank lines and comments starting with `#` are ignored.

Example `hosts.txt`

```text
192.168.1.10  # router
192.168.1.24
192.168.1.70
192.168.2.10
```

Preview a selection without sending pings. Both commands below print only the first two entries.

```bash
./ping-util.sh -l -f hosts.txt 192.168.1.10-50
```

```powershell
./ping-util.ps1 -ListOnly -Inventory hosts.txt 192.168.1.10-50
```

Omit the preview switch to monitor. With an inventory, all selectors match only entries in the file. A selector never generates additional targets. Omit selectors to use the entire file. Multiple selectors are combined, keeping the first occurrence of each matching address in file order.

| Selector | Example |
|---|---|
| IPv4 or IPv6 address | `192.168.1.24` or `::1` |
| IPv4 CIDR | `192.168.1.0/24` |
| Inclusive final-octet range | `192.168.1.10-50` |
| Inclusive full range | `192.168.1.70-192.168.2.10` |

## Run

```bash
./ping-util.sh -i 100 -t 1000 -f hosts.txt 192.168.1.0/24
```

```powershell
./ping-util.ps1 -IntervalMs 100 -TimeoutMs 1000 -Inventory hosts.txt 192.168.1.0/24
```

Put options before addresses. The defaults are 100 ms between probes per host and 1,000 ms for a reply. Probes can overlap. Monitoring has no host limit by default (`0`); use `-m` in Bash or `-MaxHosts` in PowerShell to enforce a cap. Preview is exempt.

## Controls

- **b** and **n** move to the previous and next page, wrapping at the ends. All targets continue to be monitored.
- **c** switches between Dashboard and Compact. Dashboard shows up to four targets per page. A panel needs 80 columns and 20 rows. Two columns fit at 161 columns and two rows fit at 37 terminal rows. Above 12 targets or below the minimum panel size, only Compact is available.
- **t** cycles the dashboard graphs through 10 seconds, 1 minute (default), 5 minutes, 15 minutes and 1 hour. The table always shows all six windows.
- **f** cycles through All, Up, Down, Wait and Issue in Compact. Issue includes transient loss, warnings and local errors. Totals cover all targets. Compact shows host, state, last RTT and session loss, adding consecutive misses and time since last reply when space allows. `Never` means no successful reply this session.
- **p** freezes or resumes the display while monitoring continues. **q** exits and leaves the displayed results in the terminal.

## Dashboard

Each host has an independent RTT scale in milliseconds. The newest data is at the right. A column shows the highest successful RTT in its time interval. A missed probe takes priority and fills the column in red. Blank intervals have no completed samples. Peak refers to successful replies in the selected chart window.

After five consecutive misses, the graph is replaced in place with the current outage duration, last successful RTT, consecutive misses and last seen time. The session counters and statistics remain visible. The first successful reply restores the graph. Down only describes ICMP reachability.

The header shows current and worst consecutive misses as RUN. Probes counts completed measurements. Lost counts missed probes within each window. Min and Max use successful RTTs.

Each row covers the last 10 seconds, 1 minute, 5 minutes, 15 minutes, 1 hour or the entire session. A window shows `...` until its duration has elapsed. A dash means insufficient data. Loss includes only completed probes. Average RTT, jitter and percentiles use successful replies only. Jitter averages the absolute differences between successive successful RTTs.

**P95** and **P99** use the nearest rank. Sort the successful RTTs in ascending order and take the value at position `ceil(N × 0.95)` or `ceil(N × 0.99)`, counting from one. With fewer than 100 replies, P99 equals the largest RTT. Session percentiles retain a count per distinct RTT in memory.

The counters next to the graph cover the session for that address.

| Field | Meaning |
|---|---|
| Sent | PowerShell counts submitted probes. Bash estimates the count from observed sequence numbers (`~`). Probes still in flight may be missing. |
| Received / Lost | Replies strictly below the timeout / completed misses, including replies at or above the timeout. |
| Late | Observed late replies, counted once within Lost. The underlying ping command or API may stop listening at the deadline, so some late replies are unobservable. |
| Last seen | Time since the most recent successful reply. |
| Outages | Runs of at least five consecutive misses. Shorter runs affect packet loss only. |
| Down / Longest | Total and longest outage in seconds, including any ongoing outage. On the fifth miss, the outage starts retroactively at the first missed probe. It ends at the send time of the first successful probe after the outage. |
| Availability | Percentage of elapsed session time outside these outages. This estimates ICMP availability. |
