# Conn Util

**v0.10.1** — Terminal-based IPv4/IPv6 connectivity, latency, and packet-loss monitor for **Bash 3.2+** (Linux, macOS, FreeBSD) and **PowerShell 5.1 / 7+**. No measurement history is saved between runs unless you explicitly enable CSV or report exports.

## Installation

```bash
git clone https://github.com/IdrishanKanber/Conn_Util.git
cd Conn_Util
chmod +x conn-util.sh
```

On Windows, if script execution is restricted in PowerShell, allow local scripts for your user:

```powershell
Set-ExecutionPolicy -Scope CurrentUser RemoteSigned
```

## Quick Start

**Bash (Linux / macOS / FreeBSD):**

```bash
./conn-util.sh 1.1.1.1 8.8.8.8
```

**PowerShell (Windows PowerShell 5.1 / PowerShell 7+):**

```powershell
.\conn-util.ps1 1.1.1.1 8.8.8.8
```

Check your local version without sending probes:

```bash
./conn-util.sh --version
```

```powershell
.\conn-util.ps1 -Version
```

## Options

Place options before target addresses. Both scripts share the same short aliases.

| Bash | PowerShell | Default | Description |
| --- | --- | --- | --- |
| `-i <ms>` | `-IntervalMs <ms>` (`-i`) | `1000` | Probe interval in milliseconds |
| `-t <ms>` | `-TimeoutMs <ms>` (`-t`) | `1000` | Probe timeout in milliseconds |
| `-f <file>` | `-Inventory <file>` (`-f`) | — | Load targets from a text file (one per line, `#` comments allowed) |
| `-r <file>` | `-Results <file>` (`-r`) | — | Import saved result lines (`[+] Aktif:`, `[-] DOWN:`, `UP`, `Pasif`) |
| `-m <n>` | `-MaxHosts <n>` (`-m`) | `0` | Maximum monitored hosts (`0` = unlimited; ignored with `-l`) |
| `-l` | `-ListOnly` (`-l`) | off | Preview resolved targets without sending probes |
| `--csv <file>` | `-Csv <file>` | — | Stream probe events to a new UTF-8 CSV file |
| `--report <file>` | `-Report <file>` | — | Write a full UTF-8 session report on exit |
| `--version` | `-Version` | — | Print version and exit |

## Target Selection

Pass individual IPv4/IPv6 addresses, IPv4 CIDRs, or IPv4 ranges directly (up to 65,536 expanded hosts):

| Selector | Example |
| --- | --- |
| IPv4 or IPv6 address | `192.168.1.24` or `::1` |
| IPv4 CIDR | `192.168.1.0/24` |
| Final-octet range | `192.168.1.10-50` |
| Full IPv4 range | `192.168.1.70-192.168.2.10` |

When combined with `-f`/`-Inventory` or `-r`/`-Results`, selectors filter the entries in the file instead of generating new targets.

```bash
./conn-util.sh -l -f hosts.txt 192.168.1.10-50
```

```powershell
.\conn-util.ps1 -ListOnly -Inventory hosts.txt 192.168.1.10-50
```

## Interactive Controls

- **b** / **n**: Previous / next page (monitoring continues for all targets).
- **c**: Switch between **Dashboard** (up to 4 targets per page, requires >= 80x20 terminal; >12 targets uses Compact only) and **Compact** view.
- **t**: Cycle Dashboard graph window (`1m` default, `5m`, `15m`, `1h`).
- **f**: Cycle Compact filter (`All`, `Up`, `Down`, `Wait`, `Issue`).
- **p**: Pause or resume display updates while monitoring continues.
- **q** or **Ctrl+C**: Exit and print the session summary report.

## Dashboard & Metrics

- **RTT colors**: `< 30 ms` green, `>= 30 ms` yellow, `>= 80 ms` orange, `>= 150 ms` red. Missed probes fill the column in solid red. Set `NO_COLOR=1` to disable colors.
- **DOWN & Recovery**: 5 consecutive misses mark a host `DOWN` (retroactively from the first miss) and replace its graph with an outage timer. 5 consecutive successful replies restore the graph.
- **Statistics**: Windows show `1m`, `5m`, `15m`, `1h`, and `Session`. Jitter is the mean absolute RTT difference between consecutive successful probes. `P95` and `P99` use nearest-rank percentiles.
- **Counters**: `Sent` (submitted in PowerShell, sequence-estimated `~` in Bash), `Received / Lost`, `Late` (observed late replies, counted once in `Lost`), `Last seen`, `Outages`, `Down / Longest`, and `Availability`.

## Session Reports & CSV

Both `--csv`/`-Csv` and `--report`/`-Report` refuse to overwrite existing files.

```bash
./conn-util.sh --csv samples.csv --report session.txt 127.0.0.1
```

```powershell
.\conn-util.ps1 -Csv samples.csv -Report session.txt 127.0.0.1
```

CSV columns: `Timestamp,Target,Sequence,RTT_ms,IPDV_ms,TTL,Result,LossRun,State,ErrorReason` (UTC timestamps, comma-separated, decimal points). `OK` and `TIMEOUT` count toward packet loss; `LOCAL_ERROR` and in-flight probes do not.

## Platform Notes

- **Bash**: Requires Bash 3.2+, `awk`, standard terminal utilities, and named pipes. macOS and Bash < 5 also require Perl with `Time::HiRes` for fractional timestamps. Linux uses iputils `ping` with `stdbuf`; macOS/FreeBSD use native BSD `ping`/`ping6`.
- **PowerShell**: Uses .NET `Ping` (`PingReply.RoundtripTime` in whole milliseconds). If your terminal font renders partial block characters as `?`, set `$env:CONN_UTIL_SOLID = '1'` before running.
