# Windows PowerShell 5.1 / PowerShell 7+. Example: ./conn-util.ps1 -i 100 -t 1000 127.0.0.1 ::1
#Requires -Version 5.1
[CmdletBinding()]
param(
    [switch]$Version,
    [ValidateNotNullOrEmpty()][string]$Csv,
    [ValidateNotNullOrEmpty()][string]$Report,
    [Alias('i')][ValidateRange(1,2147483647)][int]$IntervalMs=1000,
    [Alias('t')][ValidateRange(1,2147483647)][int]$TimeoutMs=1000,
    [Alias('f')][ValidateNotNullOrEmpty()][string]$Inventory,
    [Alias('r')][ValidateNotNullOrEmpty()][string]$Results,
    [Alias('m')][ValidateRange(0,2147483647)][int]$MaxHosts=0,
    [Alias('l')][switch]$ListOnly,
    [Parameter(Position=0,ValueFromRemainingArguments)]
    [string[]]$Targets
)
$ErrorActionPreference='Stop'
$release='v0.11.0'
if ($Version) { "conn-util $release"; return }

function Get-AddressKey([string]$Text) {
    $ip=$null
    if ($Text -notmatch '^[a-fA-F0-9:.]+$' -or ![ipaddress]::TryParse($Text,[ref]$ip)) {
        throw "Invalid IP: $Text"
    }
    if ($Text.Contains(':')) { return $ip.ToString() }
    if ($ip.ToString() -cne $Text) { throw "Invalid IPv4: $Text" }
    return $Text
}
function Get-IPv4Number([string]$Text) {
    $key=Get-AddressKey $Text
    if ($key.Contains(':')) { throw "Expected IPv4: $Text" }
    [long]$number=0
    foreach ($octet in $key.Split('.')) { $number=$number*256+[int]$octet }
    return $number
}
function Select-Inventory {
    $seen=[Collections.Generic.HashSet[string]]::new()
    $exact=[Collections.Generic.HashSet[string]]::new()
    $ranges=[Collections.Generic.List[object]]::new()
    if (!$Inventory -and !$Results) {
        $maxExpand=65536
        [long]$expanded=0
        foreach ($selector in $Targets) {
            if ($selector.Contains('/')) {
                $addr,$bits=$selector -split '/',2
                if ($bits -notmatch '^(0|[1-9]|[12][0-9]|3[0-2])$') { throw "Invalid CIDR: $selector" }
                $number=Get-IPv4Number $addr
                $block=1L -shl (32-[int]$bits)
                $low=$number-($number%$block)
                $high=$low+$block-1
            } elseif ($selector.Contains('-')) {
                $left,$right=$selector -split '-',2
                $low=Get-IPv4Number $left
                if (!$right.Contains('.')) { $right=$left.Substring(0,$left.LastIndexOf('.')+1)+$right }
                $high=Get-IPv4Number $right
                if ($high -lt $low) { throw "Reversed range: $selector" }
            } else {
                $key=Get-AddressKey $selector
                if ($seen.Add($key)) { $selector }
                continue
            }
            $count=$high-$low+1
            $expanded+=$count
            if ($expanded -gt $maxExpand) { throw "Expanded range exceeds safety limit of $maxExpand hosts" }
            for ([long]$n=$low; $n -le $high; $n++) {
                $ipText="$(($n -shr 24) -band 255).$(($n -shr 16) -band 255).$(($n -shr 8) -band 255).$($n -band 255)"
                if ($seen.Add($ipText)) { $ipText }
            }
        }
        return
    }
    foreach ($selector in $Targets) {
        if ($selector.Contains('/')) {
            $addr,$bits=$selector -split '/',2
            if ($bits -notmatch '^(0|[1-9]|[12][0-9]|3[0-2])$') { throw "Invalid CIDR: $selector" }
            $number=Get-IPv4Number $addr
            $block=1L -shl (32-[int]$bits)
            $low=$number-($number%$block)
            $ranges.Add(@{Low=$low;High=$low+$block-1})
        } elseif ($selector.Contains('-')) {
            $left,$right=$selector -split '-',2
            $low=Get-IPv4Number $left
            if (!$right.Contains('.')) { $right=$left.Substring(0,$left.LastIndexOf('.')+1)+$right }
            $high=Get-IPv4Number $right
            if ($high -lt $low) { throw "Reversed range: $selector" }
            $ranges.Add(@{Low=$low;High=$high})
        } else { [void]$exact.Add((Get-AddressKey $selector)) }
    }
    $source=@(
        if ($Results) {
            foreach ($entry in (Get-Content -LiteralPath $Results)) {
                if ($entry -cmatch '^\s*\[[^\]]+\]\s*(?:Aktif|DOWN|UP|Pasif):\s*(\S+)\s*$') {
                    $null=Get-AddressKey $Matches[1]
                    $Matches[1]
                }
            }
        }
        if ($Inventory) { Get-Content -LiteralPath $Inventory }
    )
    foreach ($line in $source) {
        $text=($line -split '#',2)[0].Trim()
        if (!$text) { continue }
        $key=Get-AddressKey $text
        if (!$seen.Add($key)) { continue }
        if (!$Targets.Count -or $exact.Contains($key)) { $text; continue }
        if ($key.Contains(':')) { continue }
        $number=Get-IPv4Number $key
        foreach ($range in $ranges) {
            if ($range.Low -le $number -and $number -le $range.High) { $text; break }
        }
    }
}
$chosen=@(Select-Inventory)
if (!$chosen.Count) { throw 'No matching hosts. Check the input file and filters or supply explicit addresses.' }
if ($ListOnly) { $chosen; return }
if ($MaxHosts -gt 0 -and $chosen.Count -gt $MaxHosts) { throw "Selected $($chosen.Count) hosts, exceeding -MaxHosts $MaxHosts. Narrow the selection." }
$Targets=$chosen

class PingWindow {
    [Collections.Generic.SortedDictionary[double,long]]$Frequencies = [Collections.Generic.SortedDictionary[double,long]]::new()
    [long]$LastAt
    [long]$Span
    [long]$Total
    [long]$Good
    [double]$Sum
    [double]$Variation
    [double]$Previous
    [long]$Pairs
    [bool]$CanPair
    [Collections.Generic.SortedDictionary[double,long]]$Jitter = [Collections.Generic.SortedDictionary[double,long]]::new()
    [System.Collections.Generic.Queue[object]]$Samples = [System.Collections.Generic.Queue[object]]::new()
    [System.Collections.Generic.Queue[double]]$Replies = [System.Collections.Generic.Queue[double]]::new()

    PingWindow([long]$ms) { $this.Span=$ms }
    [void] Add([object]$sample) {
        $this.LastAt=$sample.At
        $this.Total++
        if ($this.Span) { $this.Samples.Enqueue($sample) }
        if ($sample.Rtt -lt 0) { $this.CanPair=$false; return }
        $this.Frequencies[[double]$sample.Rtt]++
        if ($this.CanPair -and !$sample.BreakPair) {
            $diff=[Math]::Abs($sample.Rtt-$this.Previous)
            $this.Variation += $diff
            $this.Pairs++
            if (!$this.Span) { $this.Jitter[[double]$diff]++ }
        }
        $this.CanPair=$true
        $this.Previous=$sample.Rtt
        $this.Sum+=$sample.Rtt
        $this.Good++
        if ($this.Span) { $this.Replies.Enqueue($sample.Rtt) }
    }
    [double] Percentile([int]$percent) {
        $rank=[long][Math]::Ceiling($this.Good*$percent/100.0)
        if (!$percent) { $rank=1 } # Nearest rank for the minimum.
        foreach ($pair in $this.Frequencies.GetEnumerator()) {
            $rank-=$pair.Value
            if ($rank -le 0) { return $pair.Key }
        }
        throw 'Missing RTT sample'
    }
    [void] Expire([long]$now) {
        while ($this.Samples.Count -and $this.Samples.Peek().At -le $now-$this.Span) {
            $old=$this.Samples.Dequeue()
            $this.Total--
            if ($old.Rtt -lt 0) { continue }
            $this.Good--
            $key=[double]$old.Rtt
            $this.Frequencies[$key]--
            if (!$this.Frequencies[$key]) { [void]$this.Frequencies.Remove($key) }
            $this.Sum-=$this.Replies.Dequeue()
            if (!$this.Total) { $this.CanPair=$false }
            elseif ($this.Samples.Peek().Rtt -ge 0 -and !$this.Samples.Peek().BreakPair) {
                $this.Variation-=[Math]::Abs($this.Replies.Peek()-$old.Rtt)
                $this.Pairs--
            }
        }
    }
}

# Keep the source ASCII so Windows PowerShell can load it on any code page.
$esc=[char]27
function Get-ChartGlyphs([Text.Encoding]$encoding) {
    # Legacy console writers can encode the full block but replace its tips with '?'.
    $levels=' '+(-join [char[]](0x2581..0x2588))
    $solid=' '+([string][char]0x2588)*8
    foreach ($candidate in $levels,$solid) {
        if ($candidate -eq $levels -and $env:CONN_UTIL_SOLID -eq '1') { continue }
        try {
            if ($encoding.GetString($encoding.GetBytes($candidate)) -ceq $candidate) { return $candidate }
        } catch [Text.EncoderFallbackException] { continue }
    }
    return ' ########'
}
$glyphs=Get-ChartGlyphs ([Console]::Out.Encoding)

function Format-Cell($w,$metric,$now) {
    if ($now -lt $w.Span) { return '     ...' }
    $color=''
    if ($metric -eq 'PACKET LOSS' -and $w.Total) {
        $v=100*($w.Total-$w.Good)/$w.Total
        $text='{0,7:F2}%' -f $v
        $color=if ($v -gt 5) {91} elseif ($v -gt 1) {'38;5;208'} elseif ($v) {93} else {92}
    } elseif ($metric -eq 'AVG RTT ms' -and $w.Good) {
        $v=$w.Sum/$w.Good
        $text='{0,8:F2}' -f $v
        $color=Get-Shade $v
    } elseif ($metric -in 'P95 ms','P99 ms' -and $w.Good) {
        $text='{0,8:F0}' -f $w.Percentile([int]$metric.Substring(1,2))
    } elseif ($metric -in 'MIN','MAX' -and $w.Good) {
        $text='{0,8:F0}' -f $(if ($metric -eq 'MIN') { $w.Percentile(0) } else { $w.Percentile(100) })
    } elseif ($metric -eq 'JITTER ms' -and $w.Pairs -gt 0) {
        $text='{0,8:F2}' -f ($w.Variation/$w.Pairs)
    } else { return '       -' }
    if ($colors -and $color) { return "${esc}[${color}m$text${esc}[0m" }
    return $text
}
function Get-Shade($v) {
    if ($v -ge 150) {91} elseif ($v -ge 80) {'38;5;208'} elseif ($v -ge 30) {93} else {92}
}
function Get-State($s) {
    if ($s.Error) { if ($s.Fatal) {'ERROR'} else {'WARN'} } elseif (!$s.Windows[-1].Total) {'WAIT'} elseif ($s.Offline) {'DOWN'} elseif ($s.Run) {'LOSS'} else {'UP'}
}
function Get-Age($s,$now) {
    if ($s.Seen -lt 0) { return 'Never' }
    '{0:F2}s' -f ([Math]::Max([long]0,($now-$s.Seen))/1000)
}
function Get-Compact([long]$now,[switch]$Final) {
    $tally=@{UP=0; DOWN=0; WAIT=0; ISSUE=0}
    $visible=@(foreach ($s in $states) {
        $s.State=Get-State $s
        $group=if ($s.State -in 'LOSS','WARN','ERROR') {'ISSUE'} else {$s.State}
        $tally[$group]++
        if ($Final -or !$filterId -or $filters[$filterId] -eq $group) { $s }
    })
    $extra=$width -ge $nameWidth+43
    $across=[int][Math]::Floor(($width+1)/($nameWidth+27+16*[int]$extra))
    $across=[Math]::Max(1,[Math]::Min($across,$states.Count))
    $depth=if ($Final) { $states.Count } else { [Math]::Max(1,$rows-5) }
    $size=$across*$depth
    $pages=[Math]::Max(1,[int][Math]::Ceiling($visible.Count/$size))
    $script:page=($page+$pages)%$pages
    $start=$page*$size
    $title="COMPACT  $($states.Count) hosts"
    if (!$Final) { $title+="   [f] $($filters[$filterId])" }
    if ($pages -gt 1) { $title+="   $($page+1)/$pages [b/n]" }
    $title
    "UP $($tally.UP)  DOWN $($tally.DOWN)  WAIT $($tally.WAIT)  ISSUE $($tally.ISSUE)"
    if (!$visible.Count) { 'No hosts match this filter'; return }
    $head='{0} {1,-5} {2,8} {3,8}' -f 'HOST'.PadRight($nameWidth),'STATE','LAST ms','LOSS'
    if ($extra) { $head+='    RUN     SEEN' }
    (@($head)*$across) -join '  '
    for ($r=0; $r -lt $depth -and $start+$r*$across -lt $visible.Count; $r++) {
        $entries=for ($c=0; $c -lt $across; $c++) {
            $index=$start+$r*$across+$c
            if ($index -ge $visible.Count) { break }
            $s=$visible[$index]
            $state=$s.State
            $lat=if ($state -eq 'UP') {'{0,8:F0}' -f $s.Last} else {'       -'}
            $status=$state.PadRight(5)
            if ($colors) {
                $color=switch ($state) { 'UP' {92} 'WAIT' {96} 'LOSS' {93} 'WARN' {93} default {91} }
                $status="${esc}[${color}m$status${esc}[0m"
                if ($state -eq 'UP') { $lat="${esc}[$(Get-Shade $s.Last)m$lat${esc}[0m" }
            }
            $entry="$($s.Name.PadRight($nameWidth)) $status $lat $(Format-Cell $s.Windows[-1] 'PACKET LOSS' $now)"
            if ($extra) {
                $seen=if ($state -in 'UP','WAIT') { '-' } else { Get-Age $s $now }
                $run=if ($s.Windows[-1].Total) { $s.Run } else { '-' }
                $entry+=' {0,6} {1,8}' -f $run,$seen
            }
            $entry
        }
        $entries -join '  '
    }
}
$csvHeader='Timestamp,Target,Sequence,RTT_ms,IPDV_ms,TTL,Result,LossRun,State,ErrorReason'
function Open-Export([string]$path) {
    $full=$ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($path)
    $stream=[IO.File]::Open($full,[IO.FileMode]::CreateNew,[IO.FileAccess]::Write,[IO.FileShare]::Read)
    try { return [IO.StreamWriter]::new($stream,[Text.UTF8Encoding]::new($false)) }
    catch { $stream.Dispose(); throw }
}
function Format-Stamp($at) {
    $origin.AddMilliseconds($at).UtcDateTime.ToString("yyyy-MM-dd'T'HH:mm:ss.fff'Z'",[cultureinfo]::InvariantCulture)
}
function Write-CsvEvent($s,$seq,$at,$result,$ms,$delta,$ttl,$reason) {
    if (!$csvWriter) { return }
    if ($reason) { $reason='"'+$reason.Replace('"','""')+'"' }
    $csvWriter.WriteLine((@((Format-Stamp $at),$s.Name,$seq,$ms,$delta,$ttl,$result,$s.Run,(Get-State $s),$reason) -join ','))
}

function Add-Probe($s,[long]$at,[long]$ms,$ttl=$null,$reason='',$seq=$null) {
    if ($null -eq $seq) { $s.Sequence++; $seq=$s.Sequence }
    $w=$s.Windows[-1]
    $delta=$null
    $gap=$s.Broken -or $seq -ne ($s.PrevSeq+1)
    $s.PrevSeq=$seq
    $s.Broken=$false
    $v=-1
    if ($ms -ge 0 -and $ms -lt $TimeoutMs) {
        $v=$ms
        if (!$gap -and $w.CanPair) { $delta=$ms-$w.Previous }
        if (!$w.Good -or $ms -gt $s.Peak) { $s.Peak=$ms; $s.PeakAt=$at }
        if ($null -ne $ttl) {
            if ($null -ne $s.Ttl -and $s.Ttl -ne $ttl) { $s.Changes++ }
            $s.Ttl=$ttl
        }
        $s.Seen=$at+$ms
        if ($s.Offline) { $s.Recovery++ }
        if ($s.Recovery -eq 5) {
            $s.Offline=$false
            $s.Recovery=0
            $duration=$s.Seen-$s.OutageStart
            $s.History[-1].End=$s.Seen
            $s.Down+=$duration
            $s.Longest=[Math]::Max([long]$s.Longest,$duration)
        }
        $s.Run=0
    } else {
        if ($ms -ge $TimeoutMs) { $s.Late++ }
        $s.Recovery=0
        if (!$s.Offline -and !$s.Run) { $s.OutageStart=$at }
        $s.Run++; $s.Worst=[Math]::Max($s.Worst,$s.Run)
        if (!$s.Offline -and $s.Run -eq 5) {
            $s.Offline=$true
            $s.Outages++
            $s.History.Add(@{Start=$s.OutageStart;End=$null})
        }
    }
    $s.Last=$v
    $sample=@{At=$at; Rtt=[double]$v;BreakPair=$gap}
    foreach ($w in $s.Windows) { $w.Add($sample) }
    if ($v -ge 0) { Write-CsvEvent $s $seq ($at+$v) OK $v $delta $ttl '' }
    else {
        Write-CsvEvent $s $seq ($at+$TimeoutMs) TIMEOUT $null $null $null $reason
        if ($ms -ge $TimeoutMs) { Write-CsvEvent $s $seq ($at+$ms) LATE $ms $null $ttl '' }
    }
}
function Set-ProbeError($s,[long]$now,[string]$message,[switch]$Permanent) {
    if ($s.Fatal) { return }
    $s.Error=$message -replace '[\x00-\x1f]',' '
    $s.Fatal=[bool]$Permanent
    $s.RetryAt=$now+1000
    $s.Errors++
    $s.Broken=$true
    Write-CsvEvent $s $null $now LOCAL_ERROR $null $null $null $s.Error
}

function Set-ProbeException($s,[long]$now,[Exception]$exception) {
    $cause=$exception.GetBaseException()
    $fatal=$cause -is [ArgumentException] -or $cause -is [NotSupportedException] -or
        $cause -is [UnauthorizedAccessException] -or $cause -is [Security.SecurityException] -or
        ($cause -is [Net.Sockets.SocketException] -and $cause.SocketErrorCode -in 'AccessDenied','AddressFamilyNotSupported')
    Set-ProbeError $s $now $cause.Message -Permanent:$fatal
}

function Receive-Probes($s,[long]$now,[switch]$Final) {
    # Keep send order. At exit skip unfinished probes without hiding later results.
    while ($s.Pending.Count) {
        $p=$s.Pending.Peek()
        $expired=($now-$p.At) -ge $TimeoutMs
        if (!$Final -and !$expired -and !$p.Task.IsCompleted) { break }
        $null=$s.Pending.Dequeue()
        try {
            $ttl=$null
            $reason=''
            if (!$p.Task.IsCompleted) {
                if (!$expired) { $s.Unfinished++; continue }
                $ms=-1
            } else {
                try { $reply=$p.Task.GetAwaiter().GetResult() }
                catch { Set-ProbeException $s $now $_.Exception; continue }
                $status=[string]$reply.Status
                if ($status -in 'BadDestination','BadHeader','BadOption','BadRoute','HardwareError','NoResources','Unknown') {
                    $permanent=$status -in 'BadDestination','BadHeader','BadOption'
                    Set-ProbeError $s $now $status -Permanent:$permanent
                    continue
                }
                if ($status -eq 'Success') {
                    $ms=$reply.RoundtripTime
                    if ($reply.Options -and $reply.Options.Ttl -gt 0) { $ttl=$reply.Options.Ttl }
                    if ($null -ne $reply.Buffer) { $s.Payload=$reply.Buffer.Length }
                } else { $ms=-1; $reason=$status }
            }
            # An older outstanding request cannot clear a more recent send error.
            if (!$s.Fatal -and $p.At -ge $s.RetryAt) {
                $s.Error=''
                $s.RetryAt=0
            }
            Add-Probe $s $p.At $ms $ttl $reason $p.Sequence
        } finally {
            $p.Client.Dispose()
        }
    }
}

function Get-Rank($hist,$rank) {
    foreach ($entry in $hist.GetEnumerator()) {
        $rank-=$entry.Value
        if ($rank -le 0) { return $entry.Key }
    }
}
function Get-Median($hist,$n) {
    $lo=Get-Rank $hist ([Math]::Floor(($n+1)/2))
    $hi=Get-Rank $hist ([Math]::Floor(($n+2)/2))
    ($lo+$hi)/2
}
function Get-SessionStats($s,$now) {
    $w=$s.Windows[-1]
    $live=if ($s.Offline) { $now-$s.OutageStart } else { 0 }
    $down=$s.Down+$live
    $r=@{
        State=Get-State $s
        Lost=$w.Total-$w.Good
        Down=$down/1000
        Longest=[Math]::Max([long]$live,[long]$s.Longest)/1000
        Availability='-'; Loss='-'; Avg='-'; Min='-'; Max='-'; Median='-'; PeakAt='-'
        P95='-'; P99='-'; Jit='-'; MaxJ='-'; J95='-'; J99='-'
        Spikes='-'; Threshold='-'; Bins=@('-','-','-','-')
    }
    if ($w.Total) {
        $r.Loss='{0:F2}%' -f (100*$r.Lost/$w.Total)
        if ($now -gt 0 -and !$s.Error) { $r.Availability='{0:F2}%' -f (100*(1-$down/$now)) }
    }
    if ($w.Pairs) {
        $r.Jit='{0:F2}' -f ($w.Variation/$w.Pairs)
        $r.MaxJ=Get-Rank $w.Jitter $w.Pairs
        $r.J95=Get-Rank $w.Jitter ([Math]::Ceiling(.95*$w.Pairs))
        $r.J99=Get-Rank $w.Jitter ([Math]::Ceiling(.99*$w.Pairs))
    }
    if (!$w.Good) { return $r }
    $r.Avg='{0:F2}' -f ($w.Sum/$w.Good)
    $r.Min=$w.Percentile(0)
    $r.Max=$w.Percentile(100)
    $r.P95=$w.Percentile(95)
    $r.P99=$w.Percentile(99)
    $r.PeakAt=Format-Stamp $s.PeakAt
    $r.Median=Get-Median $w.Frequencies $w.Good
    $dev=[Collections.Generic.SortedDictionary[double,long]]::new()
    $bins=@(0,0,0,0)
    foreach ($entry in $w.Frequencies.GetEnumerator()) {
        $x=$entry.Key
        $dev[[Math]::Abs($x-$r.Median)]+=$entry.Value
        $i=if ($x -lt 30) {0} elseif ($x -lt 80) {1} elseif ($x -lt 150) {2} else {3}
        $bins[$i]+=$entry.Value
    }
    $cut=$r.Median+[Math]::Max(5.0,3.0*(Get-Median $dev $w.Good))
    $r.Threshold='{0:F2}' -f $cut
    $r.Spikes=0
    foreach ($entry in $w.Frequencies.GetEnumerator()) {
        if ($entry.Key -gt $cut) { $r.Spikes+=$entry.Value }
    }
    foreach ($i in 0..3) { $r.Bins[$i]='{0} ({1:F2}%)' -f $bins[$i],(100*$bins[$i]/$w.Good) }
    $r
}
function Format-SessionReport($now,$cols,$height,[switch]$Full) {
    $capacity=[Math]::Max(0,$height-1)
    $lines=[Collections.Generic.List[string]]::new()
    $platform=if ($IsLinux) {'Linux'} elseif ($IsMacOS) {'Darwin'} else {'Windows'}
    $lines.Add("CONN UTIL $release   SESSION REPORT   $platform")
    $lines.Add(('Duration {0:00}:{1:00}:{2:00}   Interval {3} ms   Timeout {4} ms' -f [Math]::Floor($now/3600000),[Math]::Floor($now/60000%60),[Math]::Floor($now/1000%60),$IntervalMs,$TimeoutMs))
    $lines.Add("Started $(Format-Stamp 0)   Finished $(Format-Stamp $now)")
    $table=!$Full -and $states.Count -gt 1
    if ($table) {
        $fmt="{0,-$nameWidth} {1,-5} {2,8} {3,9} {4,8} {5,9} {6,9} {7,8} {8,9} {9,8}"
        $lines.Add(($fmt -f 'HOST','STATE','LOSS','AVG','JIT','P95','P99','AVAIL','MAX','LOST'))
    }
    $left=$states.Count
    foreach ($s in $states) {
        if ($table -and $left -gt 1 -and $lines.Count -ge $capacity-1) {
            $lines.Add("+$left more targets")
            break
        }
        $left--
        $r=Get-SessionStats $s $now
        if ($table) {
            $lines.Add(($fmt -f $s.Name,$r.State,$r.Loss,$r.Avg,$r.Jit,$r.P95,$r.P99,$r.Availability,$r.Max,$r.Lost))
            continue
        }
        $ttl=if ($null -eq $s.Ttl) {'-'} else {$s.Changes}
        $size=if ($null -eq $s.Payload) {'-'} else {"$($s.Payload) B"}
        $recent=if ($r.State -eq 'UP') {$s.Last} else {'-'}
        $lines.Add("$($s.Name)  $($r.State)   Last $recent ms   Loss $($r.Loss)")
        $lines.Add("PACKETS  ---------------------------------------------------------")
        $lines.Add("  Sent $($s.Sent)   Received $($s.Windows[-1].Good)   Lost $($r.Lost)   Late $($s.Late)   Pending $($s.Unfinished)")
        $lines.Add("  Max loss run $($s.Worst)   Local errors $($s.Errors)   TTL changes $ttl   Payload $size")
        $lines.Add("REACHABILITY  ----------------------------------------------------")
        $lines.Add(('  Availability {0}   Outages {1}   Downtime {2:F2}s   Longest {3:F2}s' -f $r.Availability,$s.Outages,$r.Down,$r.Longest))
        $lines.Add("LATENCY  (ms)  ---------------------------------------------------")
        $lines.Add("  Min $($r.Min)   Avg $($r.Avg)   Median $($r.Median)   Max $($r.Max)")
        $lines.Add("  P95 $($r.P95)   P99 $($r.P99)   Max at $($r.PeakAt)")
        $lines.Add("  Spikes $($r.Spikes)   Threshold $($r.Threshold) ms")
        $lines.Add("Jitter ms  |  absolute RTT-IPDV  ---------------------------------")
        $lines.Add("  Avg $($r.Jit)   Max $($r.MaxJ)   P95 $($r.J95)   P99 $($r.J99)")
        $lines.Add("RTT DISTRIBUTION  (ms)  ------------------------------------------")
        $lines.Add("  <30    $($r.Bins[0].PadRight(21)) 30-79  $($r.Bins[1])")
        $lines.Add("  80-149 $($r.Bins[2].PadRight(21)) >=150  $($r.Bins[3])")
        if ($s.History.Count) {
            $lines.Add('OUTAGE HISTORY   Start UTC / End UTC / Duration')
            $first=if ($Full) {0} else {[Math]::Max(0,$s.History.Count-[Math]::Min(3,$capacity-$lines.Count))}
            for ($k=$first;$k -lt $s.History.Count;$k++) {
                $o=$s.History[$k]
                $end=$o.End
                if ($null -eq $end) { $end=$now; $label='ONGOING' } else { $label=Format-Stamp $end }
                $lines.Add(('{0}  {1}  {2}  {3:F2}s' -f ($k+1),(Format-Stamp $o.Start),$label,(($end-$o.Start)/1000)))
            }
        }
        else { $lines.Add('OUTAGE HISTORY   No outages') }
        if ($Full) { $lines.Add('') }
    }
    if ($Full) { return $lines -join [Environment]::NewLine }
    $visible=foreach ($line in ($lines | Select-Object -First $capacity)) {
        $line.Substring(0,[Math]::Min($line.Length,[Math]::Max(0,$cols-1)))
    }
    $visible -join [Environment]::NewLine
}

function Get-BarTint($ms) {
    if ($ms -ge 150) {196} elseif ($ms -ge 115) {202} elseif ($ms -ge 80) {208}
    elseif ($ms -ge 60) {214} elseif ($ms -ge 45) {220} elseif ($ms -ge 30) {226}
    elseif ($ms -ge 20) {118} elseif ($ms -ge 10) {82} else {46}
}
function Format-Counter([string]$label,[string]$value,[int]$size,[int]$tone=0) {
    $value=$value.PadLeft($size-$label.Length)
    if ($colors -and $tone) { $label="${esc}[38;5;$($tone)m$label${esc}[0m" }
    if ($colors) { return "$label${segmentBreak}${esc}[1m$value${esc}[0m" }
    return $label+$segmentBreak+$value
}
function Get-Panel($s,$tile,$room,[long]$now) {
    $margin=$room -ge 21
    $height=$room-7-[int]$margin
    $sw=[Math]::Max(24,[int][Math]::Floor($tile/5))
    $left=$tile-$sw-3
    $tableWidth=if ($left -ge 79) {$left} else {$tile}
    $sep=' '*[int][math]::Floor(($tableWidth-79)/9)
    $name=$s.Name
    $session=$s.Windows[-1]
    $live=if ($s.Offline) { $now-$s.OutageStart } else { 0 }
    $down=$s.Down+$live
    $avail=if ($now -and $session.Total -and !$s.Error) { '{0:F2}%' -f (100*(1-$down/$now)) } else { '-' }
    $seen=Get-Age $s $now
    $last=if ($s.State -eq 'UP') { '{0:F0}ms' -f $s.Last } else { '-' }
    $state=$s.State
    if ($colors) {
        $color=switch ($state) { 'UP' {92} 'WAIT' {96} 'LOSS' {93} 'WARN' {93} default {91} }
        $state="${esc}[${color}m$state${esc}[0m"
    }
    if ($colors) { $name="${esc}[1;96m$name${esc}[0m" }
    "$name  $state   LAST $last   LOSS$(Format-Cell $session 'PACKET LOSS' $now)   RUN $($s.Run)/$($s.Worst)"
    $reachStart=if ($height -ge 20) { [Math]::Floor(($height-11)/2)+2 }
        elseif ($height -ge 12) { [Math]::Floor(($height-11)/2)+5 } else { 5 }
    $side=@(
        if ($height -ge 11) { if ($colors) { "${esc}[1;96mPACKETS${esc}[0m" } else { 'PACKETS' } }
        Format-Counter Sent $s.Sent $sw
        Format-Counter Received $session.Good $sw
        Format-Counter Lost ($session.Total-$session.Good) $sw
        Format-Counter Late $s.Late $sw
        for ($i=5;$i -lt $reachStart;$i++) { '' }
        if ($height -ge 11) { if ($colors) { "${esc}[1;96mREACHABILITY${esc}[0m" } else { 'REACHABILITY' } }
        Format-Counter Availability $avail $sw
        Format-Counter Outages $s.Outages $sw
        Format-Counter Down ('{0:F2}s' -f ($down/1000)) $sw
        Format-Counter Longest ('{0:F2}s' -f ([Math]::Max([long]$s.Longest,[long]$live)/1000)) $sw
        Format-Counter 'Last seen' $seen $sw
    )
    if ($height -ge 20) {
        $side+=@(
            for ($i=$side.Count;$i -lt $height-6;$i++) { '' }
            if ($colors) { "${esc}[1;96mRTT (ms)${esc}[0m" } else { 'RTT (ms)' }
            Format-Counter Green '<30' $sw 46
            Format-Counter Yellow '30-79' $sw 226
            Format-Counter Orange '80-149' $sw 208
            Format-Counter Red '>=150' $sw 196
            Format-Counter Loss 'full height' $sw 196
        )
    }
    $info=[string[]]::new($height)
    if ($s.Error) {
        $info[1]=$s.Error.Substring(0,[Math]::Min($left,$s.Error.Length))
    } elseif ($s.Offline) {
        $info[1]='Connection lost   {0:F2}s' -f ($live/1000)
        $previous=if ($session.Good) { '{0:F0} ms' -f $session.Previous } else { '-' }
        $info[2]="Last successful RTT   $previous"
        $info[3]="Consecutive loss   $($s.Run)"
        $info[4]="Last seen   $seen"
    } else {
        $window=$s.Windows[$rangeId]
        $cols=$left-10
        $axis=$labels[$rangeId]
        $step=[Math]::Max([double]$IntervalMs,[double]($window.Span/$cols))
        $slots=[Math]::Min([int]$cols,[int][Math]::Ceiling($window.Span/$IntervalMs))
        # Keep all bars equally wide, including the first one.
        $pitch=[int][Math]::Floor($cols/$slots)
        $inset=' '*[int][Math]::Floor(($cols-$slots*$pitch)/2)
        $cols=$slots*$pitch
        $blank=' '*$pitch
        $offset=[Math]::Floor(($now-$window.LastAt)/$step)
        $bins=[double[]]::new($slots)
        for ($x=0;$x -lt $slots;$x++) { $bins[$x]=-2 }
        $top=-1.0
        foreach ($sample in $window.Samples) {
            # Align to the latest send when each probe has its own slot.
            $age=if ($step -eq $IntervalMs) {
                $offset+[Math]::Floor(($window.LastAt-$sample.At)/$step+0.5)
            } else { [Math]::Floor(($now-$sample.At)/$step) }
            $x=[Math]::Max(0,[Math]::Min([int]$age,$slots-1))
            $v=$sample.Rtt
            if ($v -gt $top) { $top=$v }
            if ($v -lt 0 -or ($bins[$x] -ne -1 -and $bins[$x] -lt $v)) { $bins[$x]=$v }
        }
        $scale=if ($top -gt 0) { $top*1.1 } else { 1 }
        $peak=if ($top -ge 0) { '{0:F0} ms' -f $top } else { '-' }
        $info[0]="RTT $($labels[$rangeId])   Peak $peak"
        $info[$height-1]=$inset+'        -'+$axis.PadRight([Math]::Max(0,$cols-3))+'now'
        $bars=$height-2
        # Heights are fixed for this panel, in eighths of a cell.
        $units=[int[]]::new($slots)
        for ($x=0;$x -lt $slots;$x++) {
            $v=$bins[$x]
            # Empty slots stay at zero. A reply always occupies at least one eighth.
            if ($v -ge 0) {
                $units[$x]=[Math]::Floor($v/$scale*$bars*8+0.5)
                if (!$units[$x]) { $units[$x]=1 }
            } elseif ($v -eq -1) { $units[$x]=$bars*8 }
        }
        $blocks=[string[]]::new(9)
        for ($i=1;$i -le 8;$i++) { $blocks[$i]=([string]$glyphs[$i]) * $pitch }
        $ticks=[Math]::Ceiling($bars/10)
        for ($r=1;$r -le $bars;$r++) {
            $tint=Get-BarTint ($scale*($r-1)/$bars)
            $line=if ($r -eq $bars -or $r%$ticks -eq 0) { '{0,7:F2} |' -f ($scale*$r/$bars) } else { '        |' }
            $line=$inset+$line
            $active=0
            $base=($r-1)*8
            for ($x=$slots-1;$x -ge 0;$x--) {
                $u=$units[$x]-$base
                if ($u -le 0) {
                    if ($active) { $line+="${esc}[0m"; $active=0 }
                    $line+=$blank
                    continue
                }
                if ($colors) {
                    $color=$tint
                    if ($bins[$x] -lt 0) { $color=196 }
                    elseif ($u -le 8) { $color=Get-BarTint $bins[$x] }
                    if ($color -ne $active) {
                        if ($active) { $line+="${esc}[0m" }
                        $line+="${esc}[38;5;${color}m"
                        $active=$color
                    }
                }
                $line+=$blocks[[Math]::Min(8,[int]$u)]
            }
            if ($active) { $line+="${esc}[0m" }
            $info[$height-1-$r]=$line
        }
    }
    for ($i=0;$i -lt $height;$i++) { (Format-Width "$($info[$i])" $left)+"${segmentBreak}   $($side[$i])" }
    if ($margin) { '' }
    $header='Window ','   Probes','   Lost','    Loss','     Min','     Avg','     Max','  Jitter','     P95','     P99' -join $sep
    if ($colors) { "${esc}[1m$header${esc}[0m" } else { $header }
    for ($j=0;$j -lt $s.Windows.Count;$j++) {
        $w=$s.Windows[$j]
        $row=$labels[$j].PadRight(7)+$sep
        if ($now -lt $w.Span) { $row+'      ...'+$sep+'    ...'+(($sep+'     ...')*7); continue }
        $row+=('{0,9}{1}{2,7}' -f $w.Total,$sep,($w.Total-$w.Good))
        foreach ($metric in 'PACKET LOSS','MIN','AVG RTT ms','MAX','JITTER ms','P95 ms','P99 ms') {
            $row+=$sep+(Format-Cell $w $metric $now)
        }
        $row
    }
}
function Format-Width([string]$text,$size) {
    $plain=$text.Replace([string][char]31,'') -replace '\x1b\[[0-9;]*m',''
    if ($plain.Length -gt $size) { return $plain.Substring(0,$size) }
    $text.PadRight($size+$text.Length-$plain.Length)
}
function Get-Dashboard([long]$now) {
    if ($mode -eq 'C') { return (Get-Compact $now) -join "`n" }
    $across=if ($width -ge 161 -and $states.Count -gt 1) {2} else {1}
    $bands=if ($rows -ge 37 -and $states.Count -gt $across) {2} else {1}
    $capacity=$across*$bands
    $pages=[int][Math]::Ceiling($states.Count/$capacity)
    $script:page=(($page%$pages)+$pages)%$pages
    $start=$page*$capacity
    $visible=[Math]::Min([int]$capacity,[int]($states.Count-$start))
    # Decide orientation after pagination so a final pair can also stack.
    if ($visible -eq 2 -and $rows -ge 38 -and $width -lt 6*$rows) { $across=1 }
    $bands=[int][Math]::Ceiling($visible/$across)
    $tally=@{UP=0;DOWN=0;WAIT=0;ISSUE=0}
    foreach ($s in $states) {
        $s.State=Get-State $s
        $group=if ($s.State -in 'LOSS','WARN','ERROR') {'ISSUE'} else {$s.State}
        $tally[$group]++
    }
    $lines=@(
        "DASHBOARD  $($page+1)/$pages [b/n]   UP $($tally.UP)  DOWN $($tally.DOWN)  WAIT $($tally.WAIT)  ISSUE $($tally.ISSUE)   [t] $($labels[$rangeId])"
        for ($b=0;$b -lt $bands -and $start+$b*$across -lt $states.Count;$b++) {
            if ($b) { '' }
            $room=[int][Math]::Floor(($rows-3-($bands-1)+$b)/$bands)
            $columns=[Math]::Min([int]$across,[int]($visible-$b*$across))
            $tile=[int][Math]::Floor(($width-1-2*($columns-1))/$columns)
            $band=[string[]]::new($room)
            for ($c=0;$c -lt $columns;$c++) {
                $h=$start+$b*$across+$c
                if ($h -ge $states.Count) { break }
                $card=@(Get-Panel $states[$h] $tile $room $now)
                for ($i=0;$i -lt $room;$i++) {
                    if ($c) { $band[$i]+="${segmentBreak}  " }
                    $band[$i]+=Format-Width $card[$i] $tile
                }
            }
            $band
        }
    )
    $lines -join "`n"
}

$labels='1m','5m','15m','1h','Session'
$nameWidth=15
$filters='ALL','UP','DOWN','WAIT','ISSUE'
$filterId=0
$preferred='G'
$mode='G'
$locked=$false
$page=0
$rangeId=0
$states=@(foreach ($target in $Targets) {
    $address=[ipaddress]::Parse($target)
    $nameWidth=[Math]::Max($nameWidth,$target.Length)
    @{
        Name=$target; Address=$address; Pending=[Collections.Generic.Queue[object]]::new()
        Windows=@(foreach ($ms in 60000,300000,900000,3600000,0) { [PingWindow]::new($ms) })
        Sequence=0; PrevSeq=0; Changes=0; Errors=0; Unfinished=0
        History=[Collections.Generic.List[object]]::new()
        Sent=0; Late=0; Seen=-1; Outages=0; OutageStart=0; Down=0; Longest=0
        Offline=$false; Recovery=0; Run=0; Worst=0; Last=-1; Error=''; Fatal=$false; RetryAt=0
    }
})
function Write-Frame([string]$text) {
    if (!$screen) { [Console]::WriteLine($text); return }
    $lines=$text.Split([char]10)
    $output=[Text.StringBuilder]::new()
    if (!$vt) { $pendingWrites=[Collections.Generic.List[object]]::new() }
    if ($cache.Width -ne $width -or $cache.Height -ne $rows) {
        $cache.Clear()
        $cache.Width=$width
        $cache.Height=$rows
        if ($vt) { [void]$output.Append("${esc}[H${esc}[J") } else { [Console]::Clear() }
    }
    $limit=[Math]::Min($rows,[Math]::Max($lines.Length,$cache.Lines.Length))
    for ($i=0;$i -lt $limit;$i++) {
        $old=if ($i -lt $cache.Lines.Length) { $cache.Lines[$i] } else { '' }
        $line=if ($i -lt $lines.Length) { $lines[$i] } else { '' }
        if ([string]::Equals($line,$old)) { continue }

        # Panel boundaries separate fixed-width chart, sidebar and adjacent tiles.
        $parts=$line.Split([char]31)
        $before=$old.Split([char]31)
        $whole=$parts.Length -eq 1 -or $parts.Length -ne $before.Length
        if ($whole) { $parts=@($parts -join '') }
        $x=0
        for ($k=0;$k -lt $parts.Length;$k++) {
            $part=$parts[$k]
            $plain=$part -replace '\x1b\[[0-9;]*m',''
            if ($x+$plain.Length -ge $width) {
                $keep=[Math]::Max(0,$width-$x-1)
                if ($plain.Length -gt $keep) { $part=$plain.Substring(0,$keep) }
            }
            if ($whole -or ![string]::Equals($part,$before[$k])) {
                if ($vt) {
                    [void]$output.Append("${esc}[$($i+1);$($x+1)H$part")
                    if ($whole) { [void]$output.Append("${esc}[K") }
                } else {
                    if ($whole) { $part=$part.PadRight($width-1) }
                    $pendingWrites.Add(@($x,$i,$part))
                }
            }
            $x+=$plain.Length
            if ($x -ge $width-1) { break }
        }
    }
    # Present only after every changed row is ready. DEC 2026 terminals
    # defer painting until the final marker, even if the write is split.
    if ($vt) {
        if ($output.Length) { [Console]::Write("${esc}[?2026h$output${esc}[?2026l") }
    } else {
        foreach ($op in $pendingWrites) {
            [Console]::SetCursorPosition($op[0],$op[1])
            [Console]::Write([string]$op[2])
        }
    }
    $cache.Lines=$lines
}

$screen=![Console]::IsOutputRedirected -and $Host.Name -eq 'ConsoleHost'
$cache=@{}
$segmentBreak=if ($screen) { [char]31 } else { '' }
$vt=$screen -and $Host.UI.SupportsVirtualTerminal
$colors=$vt -and !$env:NO_COLOR
$width=if ($screen) { [Console]::WindowWidth } else {100}
# Session clock for scheduling and deadlines only. RTT comes from PingReply.
$clock=[Diagnostics.Stopwatch]::StartNew()
$sendAt=$refreshAt=0
$paused=$false
$interactive=![Console]::IsInputRedirected
if ($interactive) { $priorCtrlC=[Console]::TreatControlCAsInput }
$frame=$heading=''
$csvWriter=$reportWriter=$null
try {
    if ($Csv) { $csvWriter=Open-Export $Csv }
    if ($Report) { $reportWriter=Open-Export $Report }
    if ($csvWriter) {
        $csvWriter.AutoFlush=$true
        $csvWriter.WriteLine($csvHeader)
    }
} catch {
    if ($csvWriter) {
        $csvWriter.Dispose()
        if (!$reportWriter) { [IO.File]::Delete($ExecutionContext.SessionState.Path.GetUnresolvedProviderPathFromPSPath($Csv)) }
    }
    if ($reportWriter) { $reportWriter.Dispose() }
    throw
}
$origin=[DateTimeOffset]::UtcNow
$clock.Restart()
try {
    if ($interactive) { [Console]::TreatControlCAsInput=$true }
    if ($vt) { [Console]::Write("${esc}[?1049h${esc}[?25l") }
    while ($true) {
        if ($interactive -and [Console]::KeyAvailable) {
            $inputKey=[Console]::ReadKey($true)
            $key=$inputKey.Key
            if ($key -eq 'Q' -or $inputKey.KeyChar -eq [char]3 -or
                ($key -eq 'C' -and ($inputKey.Modifiers -band [ConsoleModifiers]::Control))) { break }
            if ($key -eq 'P') {
                $paused=!$paused
                if ($paused) {
                    Write-Frame "$heading  PAUSED  [p] resume  [q] quit`n$frame"
                } else { $refreshAt=0 }
            }
            if (!$paused -and !$locked -and $key -eq 'C') {
                $preferred=if ($mode -eq 'C') {'G'} else {'C'}
                $page=0; $refreshAt=0
            }
            if (!$paused -and $mode -eq 'G' -and $key -eq 'T') {
                $rangeId=($rangeId+1)%($labels.Count-1); $refreshAt=0
            }
            if (!$paused -and $mode -eq 'C' -and $key -eq 'F') {
                $filterId=($filterId+1)%$filters.Count; $page=0; $refreshAt=0
            }
            if (!$paused -and $key -in 'N','B') {
                if ($key -eq 'N') { $page++ } else { $page-- }
                $refreshAt=0
            }
        }
        $now=$clock.ElapsedMilliseconds
        $send=$now -ge $sendAt
        if ($send) { $sendAt+=$IntervalMs; if ($sendAt -le $now) { $sendAt=$now+$IntervalMs } }
        foreach ($s in $states) {
            if ($send -and !$s.Fatal -and $now -ge $s.RetryAt) {
                $client=$null
                try {
                    $client=[Net.NetworkInformation.Ping]::new()
                    $at=$clock.ElapsedMilliseconds
                    $task=$client.SendPingAsync($s.Address,$TimeoutMs)
                    $s.Sent++
                    $s.Sequence++
                    $s.Pending.Enqueue(@{Sequence=$s.Sequence;At=$at; Client=$client; Task=$task})
                } catch {
                    if ($client) { $client.Dispose() }
                    Set-ProbeException $s $clock.ElapsedMilliseconds $_.Exception
                }
            }
            if ($s.Pending.Count) { Receive-Probes $s $clock.ElapsedMilliseconds }
        }
        $now=$clock.ElapsedMilliseconds
        if ($now -ge $refreshAt) {
            foreach ($s in $states) { foreach ($w in $s.Windows) { $w.Expire($now) } }
            if ($screen) { $width=[Console]::WindowWidth }
            if (!$paused) {
                $rows=if ($screen) { [Console]::WindowHeight } else {24}
                $locked=$states.Count -gt 12 -or $width -lt 80 -or $rows -lt 20
                $mode=if ($locked) {'C'} else {$preferred}
                $keys=if ($locked) {''} elseif ($mode -eq 'C') {'[c] dashboard '} else {'[c] compact '}
                $timing=if ($width -lt 100) { "${IntervalMs}ms / ${TimeoutMs}ms" } else { "${IntervalMs}ms interval  ${TimeoutMs}ms timeout" }
                $heading="CONN UTIL $release  $timing  $('{0:00}:{1:00}:{2:00}' -f [math]::Floor($now/3600000),[math]::Floor($now/60000%60),[math]::Floor($now/1000%60))"
                if ($width -lt 86) { $heading="CONN UTIL $release "+$heading.Substring($heading.Length-8) }
                $frame=Get-Dashboard $now
                Write-Frame "$heading  ${keys}[p] pause [q] quit`n$frame"
            }
            $refreshAt=$now+500
        }
        [Threading.Thread]::Sleep([int][Math]::Max(1L,[Math]::Min(10L,$sendAt-$clock.ElapsedMilliseconds)))
    }
} finally {
    if ($vt) { [Console]::Write("${esc}[0m${esc}[?25h${esc}[?1049l") }
    elseif ($screen) { [Console]::Clear() }
    if ($interactive) { [Console]::TreatControlCAsInput=$priorCtrlC }
    $now=$clock.ElapsedMilliseconds
    try {
        foreach ($s in $states) { Receive-Probes $s $now -Final }
        $cols=if ($screen) { [Console]::WindowWidth } else {100}
        $height=if ($screen) { [Console]::WindowHeight } else {24}
        [Console]::WriteLine((Format-SessionReport $now $cols $height))
        if ($reportWriter) { $reportWriter.WriteLine((Format-SessionReport $now $cols $height -Full)) }
    } finally {
        try { if ($csvWriter) { $csvWriter.Dispose() } }
        finally { if ($reportWriter) { $reportWriter.Dispose() } }
    }
}
