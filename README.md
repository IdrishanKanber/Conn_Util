# Ping Util

Monitor IP addresses in a terminal with Bash 3.2 or later, Windows PowerShell 5.1 (experimental), or PowerShell 7. No measurement history is saved between runs.

## Run the Bash version

Run the script directly or with Bash. The script uses Bash arrays and cannot run under POSIX `sh`. It uses `awk`, standard terminal utilities, and temporary named pipes for communication. macOS and Bash versions before 5 also require Perl with `Time::HiRes` for fractional timestamps.

| Platform | Ping implementation | Default interval |
| --- | --- | --- |
| Linux | iputils `ping` with `stdbuf` from coreutils | 1,000 ms |
| macOS | Native BSD `ping` for IPv4 and `ping6` for IPv6 | 1,000 ms |
| FreeBSD (experimental) | Native `ping` or `ping6`, one probe at a time per host | 1,000 ms |

Linux loopback tests with Bash 3.2 and 5 covered IPv4 and IPv6 with iputils. Both shells also ran tests on Linux with simulated macOS and FreeBSD commands and output. Native BSD flag support, output buffering and probe timing still need verification on those systems.

On macOS you can select the system Bash explicitly.

```bash
/bin/bash ./ping-util.sh 127.0.0.1 ::1
```

On FreeBSD install Bash if needed and keep the interval at least as long as the timeout. The following command also works on Linux and macOS.

```bash
./ping-util.sh -i 1000 -t 1000 127.0.0.1 ::1
```

## Run the PowerShell version

In Windows PowerShell 5.1 or PowerShell 7, run the same script from the project directory.

```powershell
.\ping-util.ps1 -IntervalMs 1000 -TimeoutMs 1000 127.0.0.1 ::1
```

The script uses the built-in .NET Ping class. PowerShell 7 has been tested on Linux. Native Windows validation is still pending. Use a virtual terminal for color and Unicode bars. Older consoles can fall back to plain text and ASCII bars. The script restores the console encoding on exit if it changed it.

For each probe a high-resolution stopwatch starts immediately before `SendPingAsync` and stops in the .NET completion handler. This includes local scheduling and .NET processing. Display refresh and waiting for earlier probes do not extend a completed measurement. The timeout, jitter and other statistics use the unrounded value. The display rounds milliseconds to two decimal places.

PowerShell loads a small embedded C# helper using the built-in `Add-Type` command. No administrator privileges, separate build step or installed module are required. If the helper or high-resolution clock is unavailable, the script warns and displays `[integer RTT]` while using the original whole-millisecond .NET measurement. Network and script execution policies still apply.

PowerShell checks unfinished probes against their own deadlines in send order. When exiting, the summary includes completed probes and expired timeouts. Unfinished probes still within their deadlines are excluded. Local exceptions and resource errors do not count as packet loss. A temporary error shows `WARN` and retries on the first scheduled send at least one second later. A permanent error such as denied access shows `ERROR` and stops new probes for that host.

## Select hosts

Pass individual IP addresses, IPv4 CIDRs, or IPv4 ranges directly to monitor all matching addresses (up to a safety expansion limit of 65,536 hosts). When combined with an inventory or saved results file, CIDR and range selectors filter only the addresses present in the file.

### Saved results

Use `./ping-util.sh -r results.txt` or `./ping-util.ps1 -Results results.txt` to import saved text lines such as `[+] Aktif: 192.168.1.10` and `[-] DOWN: 192.168.1.24`. The labels UP and Pasif also work. Add `-l` to preview addresses. Combine with `-f hosts.txt` to include known addresses absent from the report. Filters apply to the combined list.

Status comes from new measurements. Missing addresses in a positive-only report have unknown status. After five consecutive misses, the graph view replaces that host’s chart with a DOWN row and a miss count. Monitoring continues and five consecutive successful replies restore the chart. In compact mode press **f** twice from ALL to show only DOWN hosts.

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

Put options before addresses. The interval and timeout both default to 1,000 ms on all platforms. The examples above explicitly select a 100 ms interval. Probes can overlap on Linux, macOS and PowerShell when the interval is shorter than the timeout. Monitoring has no host limit by default (`0`). Use `-m` in Bash or `-MaxHosts` in PowerShell to enforce a cap. Preview is exempt.

## Controls

- **b** and **n** move to the previous and next page, wrapping at the ends. All targets continue to be monitored.
- **c** switches between Dashboard and Compact. Dashboard shows up to four targets per page. A panel needs 80 columns and 20 rows. Two columns fit at 161 columns and two rows fit at 37 terminal rows. Pages with two targets stack the plots when there are at least 38 rows and fewer than six columns per row. Short or very wide terminals keep them side by side when space permits. Above 12 targets or below the minimum panel size, only Compact is available.
- **t** cycles the dashboard graphs through 1 minute (default), 5 minutes, 15 minutes and 1 hour. The table always shows these four windows and the session.
- **f** cycles through All, Up, Down, Wait and Issue in Compact. Issue includes transient loss, warnings and local errors. Totals cover all targets. Compact shows host, state, last RTT and session loss, adding consecutive misses and time since last reply when space allows. `Never` means no successful reply this session.
- **p** freezes or resumes the display while monitoring continues. **q** and **Ctrl+C** exit and print a compact summary of all targets using the latest processed measurements. The summary ignores the current page, filter and pause state. Pending probes are not counted as lost.

## Dashboard

When Bash sees a gap between two sequence numbers, it estimates each missing probe’s send time from the next probe and the configured interval. A missing probe counts as lost once its timeout expires. A reply that arrives before the deadline fills the gap. These inferred losses count toward the five consecutive misses required for DOWN. Missing output from the ping process can therefore inflate the reported loss.

In Bash, `WARN` indicates unrecognized or stalled ping output. Silence without a later sequence number or a pending probe cannot establish how many packets were sent. `ERROR` indicates a local failure or a stopped worker.

Each host has an independent RTT scale in milliseconds. The newest data is at the right. A column shows the highest successful RTT in its time interval. Bar height follows the visible peak. Colors use fixed RTT thresholds. Replies below 30 ms stay green. Taller bars turn yellow at 30 ms, orange at 80 ms and red at 150 ms. A missed probe takes priority and fills the entire column in solid red. Panel dimensions adapt to terminal size and the number of hosts on the current page. The time axis always spans the selected window, including at startup. Unmeasured time stays blank on the left. Adjacent bars have equal widths and no separators. When each probe has its own slot, the chart rounds relative send times to the nearest probe interval to avoid gaps from small timing variations. Set NO_COLOR=1 to disable colors. Blank intervals have no completed samples. Peak refers to successful replies in the selected chart window.

After five consecutive misses, the graph is replaced in place with the current outage duration, last successful RTT, consecutive misses and last seen time. The session counters and statistics remain visible. The host stays DOWN until five consecutive successful replies restore the graph. A miss resets the successful reply count without starting a new outage. Successful replies still count toward RTT and packet statistics. Down only describes ICMP reachability.

The header shows current and worst consecutive misses as RUN. Probes counts completed measurements. Lost counts missed probes within each window. Min and Max use successful RTTs.

Each row covers the last 1 minute, 5 minutes, 15 minutes, 1 hour or the entire session. A window shows `...` until its duration has elapsed. A dash means insufficient data. Loss includes only completed probes. Average RTT, jitter and percentiles use successful replies only. Jitter averages the absolute differences between successive successful RTTs.

**P95** and **P99** use the nearest rank. Sort the successful RTTs in ascending order and take the value at position `ceil(N × 0.95)` or `ceil(N × 0.99)`, counting from one. With fewer than 100 replies, P99 equals the largest RTT. Session percentiles retain a count per distinct RTT in memory.

The counters next to the graph cover the session for that address.

| Field | Meaning |
|---|---|
| Sent | PowerShell counts submitted probes. Bash estimates the count from observed sequence numbers (`~`). Probes still in flight may be missing. |
| Received / Lost | Replies strictly below the timeout / completed misses, including replies at or above the timeout. |
| Late | Observed late replies, counted once within Lost. The underlying ping command or API may stop listening at the deadline, so some late replies are unobservable. |
| Last seen | Time since the most recent successful reply. |
| Outages | Confirmed transitions to DOWN. Fewer than five consecutive misses while UP do not start an outage. |
| Down / Longest | Total and longest outage in seconds, including any ongoing outage. On the fifth miss, the outage starts retroactively at the first missed probe. It ends when the fifth consecutive successful reply arrives, including recovery time. |
| Availability | Percentage of elapsed session time outside these outages. This estimates ICMP availability. |


## Compare with ping and mtr

For a local Linux baseline, run these commands in separate terminals. The iputils `-W 1` timeout is in seconds. The BSD commands used by the script take milliseconds. Stop Ping Util with **q** when the Session row reaches 10 completed probes. Pause first if you want to inspect that row. The exit summary shows the latest state, last RTT and session loss.

```bash
ping -n -c 10 -i 1 -W 1 127.0.0.1
mtr -n -r -c 10 -i 1 -Z 1 127.0.0.1
./ping-util.sh -i 1000 -t 1000 127.0.0.1
pwsh -NoProfile -File ./ping-util.ps1 -IntervalMs 1000 -TimeoutMs 1000 127.0.0.1
```

Compare loss and minimum, average and maximum RTT against the destination row of mtr and the ping summary. Each program sends its own probes. PowerShell measures elapsed time on the endpoint. Its readings include local processing overhead and can exceed the RTT reported by the system ping command. The jitter column measures successive RTT differences and is not equivalent to ping mdev or mtr StDev. Loopback tests do not simulate network congestion or outages.
