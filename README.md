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

- **g**, **s**, **c** select graphs, statistics or compact mode. Only compact mode is available above 12 targets or when graphs would be too small.
- **f** cycles through All, Up, Down, Wait and Issue in compact mode. Issue includes transient loss, warnings and local errors. Status totals cover the whole selection. Loss percentages cover the session.
- **b** and **n** move between pages.
- **p** freezes or resumes the display while monitoring continues. **q** exits and leaves the displayed results in the terminal.

Down means five consecutive missed replies. A device can be reachable even when ICMP replies are blocked.
