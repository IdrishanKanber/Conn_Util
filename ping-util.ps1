# Windows PowerShell 5.1 / PowerShell 7+. Example: ./ping-util.ps1 -i 100 -t 1000 127.0.0.1 ::1
#Requires -Version 5.1
[CmdletBinding()]
param(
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
    [System.Collections.Generic.Queue[object]]$Samples = [System.Collections.Generic.Queue[object]]::new()
    [System.Collections.Generic.Queue[double]]$Replies = [System.Collections.Generic.Queue[double]]::new()

    PingWindow([long]$ms) { $this.Span=$ms }
    [void] Add([object]$sample) {
        $this.LastAt=$sample.At
        $this.Total++
        if ($this.Span) { $this.Samples.Enqueue($sample) }
        if ($sample.Rtt -lt 0) { return }
        $this.Frequencies[[double]$sample.Rtt]++
        if ($this.Good) { $this.Variation += [Math]::Abs($sample.Rtt-$this.Previous) }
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
            if ($this.Good) { $this.Variation-=[Math]::Abs($this.Replies.Peek()-$old.Rtt) }
        }
    }
}

# Keep the source ASCII so Windows PowerShell can load it on any code page.
$esc=[char]27
$glyphs=' '+(-join [char[]](0x2581..0x2588))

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
        $text='{0,8:F2}' -f $w.Percentile([int]$metric.Substring(1,2))
    } elseif ($metric -in 'MIN','MAX' -and $w.Good) {
        $text='{0,8:F2}' -f $(if ($metric -eq 'MIN') { $w.Percentile(0) } else { $w.Percentile(100) })
    } elseif ($metric -eq 'JITTER ms' -and $w.Good -ge 2) {
        $text='{0,8:F2}' -f ($w.Variation/($w.Good-1))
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
    '{0:F2}s' -f ([Math]::Max(0.0,[double]($now-$s.Seen))/1000)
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
            $lat=if ($state -eq 'UP') {'{0,8:F2}' -f $s.Last} else {'       -'}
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
function Add-Probe($s,[long]$at,[double]$ms) {
    $v=-1
    if ($ms -ge 0 -and $ms -lt $TimeoutMs) {
        $v=$ms
        $s.Seen=$at+$ms
        if ($s.Offline) { $s.Recovery++ }
        if ($s.Recovery -eq 5) {
            $s.Offline=$false
            $s.Recovery=0
            $duration=$s.Seen-$s.OutageStart
            $s.Down+=$duration
            $s.Longest=[Math]::Max([double]$s.Longest,[double]$duration)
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
        }
    }
    $s.Last=$v
    $sample=@{At=$at; Rtt=[double]$v}
    foreach ($w in $s.Windows) { $w.Add($sample) }
}
function Set-ProbeError($s,[long]$now,[string]$message,[switch]$Permanent) {
    if ($s.Fatal) { return }
    $s.Error=$message -replace '[\x00-\x1f]',' '
    $s.Fatal=[bool]$Permanent
    $s.RetryAt=$now+1000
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
        $expired=if ($p.Timer) { $p.Timer.ElapsedMilliseconds -ge $TimeoutMs }
            else { ($now-$p.At) -ge $TimeoutMs }
        if (!$Final -and !$expired -and !$p.Task.IsCompleted) { break }
        $null=$s.Pending.Dequeue()
        try {
            if (!$p.Task.IsCompleted) {
                if (!$expired) { continue }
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
                $ms=if ($status -ne 'Success') { -1 }
                    elseif ($p.Timer) { $p.Timer.ElapsedTicks * 1000.0 / [Diagnostics.Stopwatch]::Frequency }
                    else { $reply.RoundtripTime }
            }
            # An older outstanding request cannot clear a more recent send error.
            if (!$s.Fatal -and $p.At -ge $s.RetryAt) {
                $s.Error=''
                $s.RetryAt=0
            }
            Add-Probe $s $p.At $ms
        } finally {
            $p.Client.Dispose()
        }
    }
}

function Get-BarTint($ms) {
    if ($ms -ge 150) {196} elseif ($ms -ge 115) {202} elseif ($ms -ge 80) {208}
    elseif ($ms -ge 60) {214} elseif ($ms -ge 45) {220} elseif ($ms -ge 30) {226}
    elseif ($ms -ge 20) {118} elseif ($ms -ge 10) {82} else {46}
}
function Format-Counter([string]$label,[string]$value,[int]$size,[int]$tone=0) {
    $value=$value.PadLeft($size-$label.Length)
    if ($colors -and $tone) { $label="${esc}[38;5;$($tone)m$label${esc}[0m" }
    if ($colors) { return "$label${esc}[1m$value${esc}[0m" }
    return $label+$value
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
    $last=if ($s.State -eq 'UP') { '{0:F2}ms' -f $s.Last } else { '-' }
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
        Format-Counter Longest ('{0:F2}s' -f ([Math]::Max([double]$s.Longest,[double]$live)/1000)) $sw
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
        $previous=if ($session.Good) { '{0:F2} ms' -f $session.Previous } else { '-' }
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
        $peak=if ($top -ge 0) { '{0:F2} ms' -f $top } else { '-' }
        $info[0]="RTT $($labels[$rangeId])   Peak $peak"
        $info[$height-1]=$inset+'         -'+$axis.PadRight($cols-4)+'now'
        $bars=$height-2
        $ticks=[Math]::Ceiling($bars/10)
        for ($r=1;$r -le $bars;$r++) {
            $tint=Get-BarTint ($scale*($r-1)/$bars)
            $line=if ($r -eq $bars -or $r%$ticks -eq 0) { '{0,7:F2} |' -f ($scale*$r/$bars) } else { '        |' }
            $line=$inset+$line
            for ($x=$slots-1;$x -ge 0;$x--) {
                $v=$bins[$x]
                if ($v -eq -2) { $line+=$blank; continue }
                $u=if ($v -lt 0) { 8 } else { [Math]::Floor($v/$scale*$bars*8+0.5)-($r-1)*8 }
                if ($r -eq 1 -and $u -lt 1) { $u=1 }
                if ($u -le 0) { $line+=$blank; continue }
                $block=([string]$glyphs[[Math]::Min(8,[int]$u)]) * $pitch
                if ($colors) {
                    $color=if ($v -lt 0) { 196 } elseif ($u -le 8) { Get-BarTint $v } else { $tint }
                    $line+="${esc}[38;5;${color}m$block${esc}[0m"
                } else { $line+=$block }
            }
            $info[$height-1-$r]=$line
        }
    }
    for ($i=0;$i -lt $height;$i++) { (Format-Width "$($info[$i])" $left)+"   $($side[$i])" }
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
    $plain=$text -replace '\x1b\[[0-9;]*m',''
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
                    if ($c) { $band[$i]+='  ' }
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
        Sent=0; Late=0; Seen=-1; Outages=0; OutageStart=0; Down=0; Longest=0
        Offline=$false; Recovery=0; Run=0; Worst=0; Last=-1; Error=''; Fatal=$false; RetryAt=0
    }
})
# A PowerShell script block cannot run on an arbitrary completion thread.
# Stop the clock in .NET, before the UI or the ordered queue observes the task.
$preciseTiming=[Diagnostics.Stopwatch]::IsHighResolution
if ($preciseTiming -and !('PingUtil.EndpointClock' -as [type])) {
    try {
        Add-Type -ErrorAction Stop -TypeDefinition @'
using System.Diagnostics;
using System.Net;
using System.Net.NetworkInformation;
using System.Threading.Tasks;

namespace PingUtil {
    public static class EndpointClock {
        public static async Task<PingReply> SendAsync(Ping client, IPAddress address,
                                                      int timeout, Stopwatch timer) {
            timer.Start();
            try {
                return await client.SendPingAsync(address, timeout).ConfigureAwait(false);
            } finally {
                timer.Stop();
            }
        }
    }
}
'@
    } catch {
        $preciseTiming=$false
    }
}
if (!$preciseTiming) {
    Write-Warning 'High-resolution timing unavailable. Using whole-millisecond .NET RTT.'
}
$screen=![Console]::IsOutputRedirected -and $Host.Name -eq 'ConsoleHost'
$vt=$screen -and $Host.UI.SupportsVirtualTerminal
$colors=$vt -and !$env:NO_COLOR
$priorEncoding=$null
$width=if ($screen) { [Console]::WindowWidth } else {100}
$clock=[Diagnostics.Stopwatch]::StartNew()
$sendAt=$refreshAt=0
$paused=$false
$interactive=![Console]::IsInputRedirected
if ($interactive) { $priorCtrlC=[Console]::TreatControlCAsInput }
$frame=$heading=''
try {
    if ($screen -and [Console]::OutputEncoding.CodePage -notin 65001,1200,1201) {
        if ($vt) {
            $priorEncoding=[Console]::OutputEncoding
            try { [Console]::OutputEncoding=[Text.UTF8Encoding]::new($false) }
            catch { $priorEncoding=$null; $glyphs=' ########' }
        } else { $glyphs=' ########' }
    }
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
                    if ($vt) { [Console]::Write("${esc}[H${esc}[J") } elseif ($screen) { [Console]::Clear() }
                    [Console]::WriteLine("$heading  PAUSED  [p] resume  [q] quit`n$frame")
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
                    $timer=if ($preciseTiming) { [Diagnostics.Stopwatch]::new() } else { $null }
                    $at=$clock.ElapsedMilliseconds
                    $task=if ($preciseTiming) {
                        [PingUtil.EndpointClock]::SendAsync($client,$s.Address,$TimeoutMs,$timer)
                    } else {
                        $client.SendPingAsync($s.Address,$TimeoutMs)
                    }
                    $s.Sent++
                    $s.Pending.Enqueue(@{At=$at; Client=$client; Task=$task; Timer=$timer})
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
                $timing=if ($width -lt 88) { "${IntervalMs}ms / ${TimeoutMs}ms" } else { "${IntervalMs}ms interval  ${TimeoutMs}ms timeout" }
                $heading="PING UTIL  $timing  $('{0:00}:{1:00}:{2:00}' -f [math]::Floor($now/3600000),[math]::Floor($now/60000%60),[math]::Floor($now/1000%60))"
                if ($width -lt 80) { $heading="PING UTIL "+$heading.Substring($heading.Length-8) }
                if (!$preciseTiming) { $heading+=" [integer RTT]" }
                $frame=Get-Dashboard $now
                if ($vt) { [Console]::Write("${esc}[H${esc}[J") } elseif ($screen) { [Console]::Clear() }
                [Console]::WriteLine("$heading  ${keys}[p] pause [q] quit`n$frame")
            }
            $refreshAt=$now+500
        }
        [Threading.Thread]::Sleep([int][Math]::Max(1L,[Math]::Min(10L,$sendAt-$clock.ElapsedMilliseconds)))
    }
} finally {
    if ($vt) { [Console]::Write("${esc}[0m${esc}[?25h${esc}[?1049l") }
    if ($interactive) { [Console]::TreatControlCAsInput=$priorCtrlC }
    if ($priorEncoding) { [Console]::OutputEncoding=$priorEncoding }
    $now=$clock.ElapsedMilliseconds
    foreach ($s in $states) { Receive-Probes $s $now -Final }
    $duration='{0:00}:{1:00}:{2:00}' -f [Math]::Floor($now/3600000),[Math]::Floor($now/60000%60),[Math]::Floor($now/1000%60)
    [Console]::WriteLine("PING UTIL  ${IntervalMs}ms / ${TimeoutMs}ms  $duration")
    [Console]::WriteLine((Get-Compact $now -Final) -join "`n")
}
