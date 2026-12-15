# PowerShell 7+. Example: ./ping-util.ps1 -i 100 -t 1000 127.0.0.1 ::1
#Requires -Version 7.0
[CmdletBinding()]
param(
    [Alias('i')][ValidateRange(1,2147483647)][int]$IntervalMs=100,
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
                $addr,$bits=$selector.Split('/',2)
                if ($bits -notmatch '^(0|[1-9]|[12][0-9]|3[0-2])$') { throw "Invalid CIDR: $selector" }
                $number=Get-IPv4Number $addr
                $block=1L -shl (32-[int]$bits)
                $low=$number-($number%$block)
                $high=$low+$block-1
            } elseif ($selector.Contains('-')) {
                $left,$right=$selector.Split('-',2)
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
            $addr,$bits=$selector.Split('/',2)
            if ($bits -notmatch '^(0|[1-9]|[12][0-9]|3[0-2])$') { throw "Invalid CIDR: $selector" }
            $number=Get-IPv4Number $addr
            $block=1L -shl (32-[int]$bits)
            $low=$number-($number%$block)
            $ranges.Add(@{Low=$low;High=$low+$block-1})
        } elseif ($selector.Contains('-')) {
            $left,$right=$selector.Split('-',2)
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
        $this.Total++
        if ($this.Span) { $this.Samples.Enqueue($sample) }
        if ($sample.Rtt -lt 0) { return }
        if ($this.Good) { $this.Variation += [Math]::Abs($sample.Rtt-$this.Previous) }
        $this.Previous=$sample.Rtt
        $this.Sum+=$sample.Rtt
        $this.Good++
        if ($this.Span) { $this.Replies.Enqueue($sample.Rtt) }
    }
    [void] Expire([long]$now) {
        while ($this.Samples.Count -and $this.Samples.Peek().At -le $now-$this.Span) {
            $old=$this.Samples.Dequeue()
            $this.Total--
            if ($old.Rtt -lt 0) { continue }
            $this.Good--
            $this.Sum-=$this.Replies.Dequeue()
            if ($this.Good) { $this.Variation-=[Math]::Abs($this.Replies.Peek()-$old.Rtt) }
        }
    }
}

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
    } elseif ($metric -eq 'JITTER ms' -and $w.Good -ge 2) {
        $text='{0,8:F2}' -f ($w.Variation/($w.Good-1))
    } else { return '       -' }
    if ($colors -and $color) { return "`e[${color}m$text`e[0m" }
    return $text
}
function Get-Shade($v) {
    if ($v -ge 150) {91} elseif ($v -ge 80) {'38;5;208'} elseif ($v -ge 30) {93} else {92}
}
function Show-Graph($s,$room,$height,$step,$cols) {
    $name=$s.Name.PadRight($nameWidth)
    if ($colors) { $name="`e[96m$name`e[0m" }
    if ($room -ge 5) { '' }
    if ($s.Error) { "$name  ERROR $($s.Error)"; return }
    $values=$s.Recent.ToArray()
    $n=[Math]::Min($cols,$values.Length)
    if (!$n) { "$name  Waiting for probes"; return }
    $offset=$values.Length-$n
    $peak=-1.0
    for ($i=$offset; $i -lt $values.Length; $i++) { $peak=[Math]::Max($peak,$values[$i]) }
    $peakLabel=if ($peak -lt 0) {'-'} else {'{0:F2} ms' -f $peak}
    if ($room -ge 3) {
        $prefix="$name  "
        $hint=if ($tile -gt $nameWidth+57) { ', newest at right' } else { '' }
        "${prefix}RTT (ms)   Peak $peakLabel   $n probes$hint"
    }
    for ($r=$height; $r -ge 0; $r--) {
        $line=if ($room -lt 3) { "$name  " } else { '{0,9:F2} | ' -f ($step*$r) }
        for ($i=$offset; $i -lt $values.Length; $i++) {
            $v=$values[$i]
            $bar=if (!$r) {
                if ($v -lt 0) {'X'} else {'.'}
            } elseif ($v -gt ($r-1)*$step) {'#'} else {' '}
            if ($colors -and $bar -ne ' ') {
                $color=if ($v -lt 0) {91} else {Get-Shade $v}
                $bar="`e[${color}m$bar`e[0m"
            }
            $line+="$bar "
        }
        $line
    }
    if ($room -ge 4) {
        $k=[Math]::Clamp([int][Math]::Floor(($tile-12)/10),0,$n)
        $line='Latest (ms):'
        for ($i=[Math]::Max($offset,$values.Length-$k); $i -lt $values.Length; $i++) {
            $line+=if ($values[$i] -lt 0) {'      LOSS'} else {'{0,10:F2}' -f $values[$i]}
        }
        $line
    }
}
function Get-Compact([long]$now) {
    $tally=@{UP=0; DOWN=0; WAIT=0; ISSUE=0}
    $visible=@(foreach ($s in $states) {
        $s.State=if ($s.Error) {'ERROR'} elseif (!$s.Windows[5].Total) {'WAIT'} elseif ($s.Run -ge 5) {'DOWN'} elseif ($s.Run) {'LOSS'} else {'UP'}
        $group=if ($s.State -in 'LOSS','ERROR') {'ISSUE'} else {$s.State}
        $tally[$group]++
        if (!$filterId -or $filters[$filterId] -eq $group) { $s }
    })
    $across=[Math]::Clamp([int][Math]::Floor(($width+1)/($nameWidth+27)),1,$states.Count)
    $depth=[Math]::Max(1,$rows-5)
    $size=$across*$depth
    $pages=[Math]::Max(1,[int][Math]::Ceiling($visible.Count/$size))
    $script:page=($page+$pages)%$pages
    $start=$page*$size
    $title="COMPACT  $($states.Count) hosts   [f] $($filters[$filterId])"
    if ($pages -gt 1) { $title+="   $($page+1)/$pages [b/n]" }
    $title
    "UP $($tally.UP)  DOWN $($tally.DOWN)  WAIT $($tally.WAIT)  ISSUE $($tally.ISSUE)"
    if (!$visible.Count) { 'No hosts match this filter'; return }
    $head='{0} {1,-5} {2,8} {3,8}' -f 'HOST'.PadRight($nameWidth),'STATE','LAST ms','LOSS'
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
                $color=switch ($state) { 'UP' {92} 'WAIT' {96} 'LOSS' {93} default {91} }
                $status="`e[${color}m$status`e[0m"
                if ($state -eq 'UP') { $lat="`e[$(Get-Shade $s.Last)m$lat`e[0m" }
            }
            "$($s.Name.PadRight($nameWidth)) $status $lat $(Format-Cell $s.Windows[5] 'PACKET LOSS' $now)"
        }
        $entries -join '  '
    }
}
function Get-Dashboard([long]$now) {
    $lines=[Collections.Generic.List[string]]::new()
    if ($mode -eq 'C') { return (Get-Compact $now) -join "`n" }
    if ($mode -eq 'G') {
        $offline=[Collections.Generic.List[string]]::new()
        $plotted=@(foreach ($s in $states) {
            if (!$s.Error -and $s.Run -ge 5) {
                $label=if ($colors) { "`e[91mDOWN`e[0m" } else { 'DOWN' }
                $offline.Add("$label  $($s.Name.PadRight($nameWidth))  $($s.Run) missed")
            } else { $s }
        })
        if (!$plotted.Count) { return $offline -join "`n" }
        $grids=1
        while ($grids -lt $across -and ($grids*$down -lt $plotted.Count -or ($plotted.Count -gt 2 -and $grids*$grids -lt $plotted.Count))) { $grids++ }
        $bands=[Math]::Ceiling($plotted.Count/$grids)
        $room=[int][Math]::Floor(($rows-3-$offline.Count)/$bands)
        $tile=[int][Math]::Floor(($width+1)/$grids)-2
        $cols=[Math]::Clamp([int][Math]::Floor(($tile-12)/2),1,$historyLimit)
        # Reserve the host label, baseline, latest readings and a separating row.
        $height=[Math]::Max(0,$room-2-[int]($room -ge 4)-[int]($room -ge 5))
        # Use one scale across hosts so equal RTTs draw equal bars.
        $peak=0.0
        foreach ($s in $plotted) {
            $values=$s.Recent.ToArray()
            for ($i=[Math]::Max(0,$values.Length-$cols); $i -lt $values.Length; $i++) {
                $peak=[Math]::Max($peak,$values[$i])
            }
        }
        $step=if ($peak -gt 0) {0.01} else {1.0}
        if ($height) {
            while ($step*$height*10 -lt $peak) { $step*=10 }
            foreach ($factor in 1,2,3,5,10) {
                if ($step*$height*$factor -ge $peak) { $step*=$factor; break }
            }
        }
        for ($start=0; $start -lt $plotted.Count; $start+=$grids) {
            $band=[string[]]::new($room)
            $end=[Math]::Min($plotted.Count,$start+$grids)
            for ($i=$start; $i -lt $end; $i++) {
                $chart=@(Show-Graph $plotted[$i] $room $height $step $cols)
                for ($r=0; $r -lt $room; $r++) {
                    $part=[string]$chart[$r]
                    $plain=$part -replace '\x1b\[[0-9;]*m',''
                    if ($plain.Length -gt $tile) { $part=$plain=$plain.Substring(0,$tile) }
                    $band[$r]+=$part
                    if ($i+1 -lt $end) { $band[$r]+=' '*($tile+2-$plain.Length) }
                }
            }
            $lines.AddRange($band)
        }
        $lines.AddRange($offline)
        $lines.Add('            # latency   . reply   X loss')
        return ($lines -join "`n")
    }
    $columns=[Math]::Max(1,[int][Math]::Floor(($width-$nameWidth-2)/8))
    $blocks=3*[Math]::Ceiling(6/$columns)
    $limit=[Math]::Max(1,[int][Math]::Floor(($rows-5-2*$blocks)/($blocks+1)))
    $pages=[int][Math]::Ceiling($states.Count/$limit)
    $script:page=($page+$pages)%$pages
    $first=$page*$limit
    $visible=$states[$first..([Math]::Min($states.Count,$first+$limit)-1)]
    if ($pages -gt 1) { $lines.Add("STATS   $($page+1)/$pages [b/n]`n") }
    else { $lines.Add("... collecting   - insufficient data`n") }
    $heading='HOST'.PadRight($nameWidth)+'  STATE   LAST ms  RUN/WORST   PROBES      MIN      MAX'
    $lines.Add($heading.Substring(0,[Math]::Min($heading.Length,$width-1)))
    foreach ($s in $visible) {
        $name=$s.Name.PadRight($nameWidth)
        if ($s.Error) { $lines.Add("$name  ERROR $($s.Error)"); continue }
        $state=if (!$s.Windows[5].Total) {'WAIT'} elseif ($s.Run -ge 5) {'DOWN'} elseif ($s.Run) {'LOSS'} else {'UP'}
        $last=if ($s.Last -lt 0) {'        -'} else {'{0,9:F2}' -f $s.Last}
        if ($colors -and $s.Last -ge 0) { $last="`e[$(Get-Shade $s.Last)m$last`e[0m" }
        $row='{0}  {1,-5} {2} {3,10} {4,8} {5,8:F2} {6,8:F2}' -f $name,$state,$last,"$($s.Run)/$($s.Worst)",$s.Windows[5].Total,$s.Min,$s.Max
        if ($width -lt $nameWidth+57) { $row=($row -replace '\x1b\[[0-9;]*m','').Substring(0,$nameWidth+38) }
        $lines.Add($row)
    }
    foreach ($metric in 'PACKET LOSS','AVG RTT ms','JITTER ms') {
        for ($start=0;$start -lt 6;$start+=$columns) {
            $indices=$start..([Math]::Min(5,$start+$columns-1))
            $row=$metric.PadRight($nameWidth+1)
            foreach ($j in $indices) { $row+=$labels[$j].PadLeft(8) }
            $lines.Add("`n$row")
            foreach ($s in $visible) {
                $row=$s.Name.PadRight($nameWidth+1)
                foreach ($j in $indices) { $row+=Format-Cell $s.Windows[$j] $metric $now }
                $lines.Add($row)
            }
        }
    }
    return ($lines -join "`n")
}

$labels='10s','1m','5m','15m','1h','Session'
$nameWidth=15
$filters='ALL','UP','DOWN','WAIT','ISSUE'
$filterId=0
$preferred='G'
$mode='G'
$locked=$false
$page=0
$historyLimit=512
$states=@(foreach ($target in $Targets) {
    $address=[ipaddress]::Parse($target)
    $nameWidth=[Math]::Max($nameWidth,$target.Length)
    @{
        Name=$target; Address=$address; Pending=[Collections.Generic.Queue[object]]::new()
        Windows=@(foreach ($ms in 10000,60000,300000,900000,3600000,0) { [PingWindow]::new($ms) })
        Run=0; Worst=0; Last=-1; Recent=[Collections.Generic.Queue[double]]::new(); Min='-'; Max='-'; Error=''
    }
})
$screen=![Console]::IsOutputRedirected -and $Host.UI.SupportsVirtualTerminal
$colors=$screen -and !$env:NO_COLOR
$width=if ($screen) { [Console]::WindowWidth } else {100}
$clock=[Diagnostics.Stopwatch]::StartNew()
$sendAt=$refreshAt=0
$paused=$keepFrame=$false
$frame=$heading=''
try {
    if ($screen) { [Console]::Write("`e[?1049h`e[?25l") }
    while ($true) {
        if (![Console]::IsInputRedirected -and [Console]::KeyAvailable) {
            $key=[Console]::ReadKey($true).Key
            if ($key -eq 'Q') { $keepFrame=$true; break }
            if ($key -eq 'P') {
                $paused=!$paused
                if ($paused) {
                    [Console]::WriteLine("`e[H`e[J$heading  PAUSED  [p] resume  [q] quit`n$frame")
                } else { $refreshAt=0 }
            }
            if (!$paused -and !$locked -and $key -in 'G','S','C') {
                $preferred=$key.ToString(); $page=0; $refreshAt=0
            }
            if (!$paused -and $mode -eq 'C' -and $key -eq 'F') {
                $filterId=($filterId+1)%$filters.Count; $page=0; $refreshAt=0
            }
            if (!$paused -and $mode -ne 'G' -and $key -in 'N','B') {
                if ($key -eq 'N') { $page++ } else { $page-- }
                $refreshAt=0
            }
        }
        $now=$clock.ElapsedMilliseconds
        $send=$now -ge $sendAt
        if ($send) { $sendAt+=$IntervalMs; if ($sendAt -le $now) { $sendAt=$now+$IntervalMs } }
        foreach ($s in $states) {
            if ($send -and !$s.Error) {
                $client=[Net.NetworkInformation.Ping]::new()
                try {
                    $task=$client.SendPingAsync($s.Address,$TimeoutMs)
                    $s.Pending.Enqueue(@{At=$now; Client=$client; Task=$task})
                } catch { $client.Dispose(); $s.Error=$_.Exception.GetBaseException().Message }
            }
            # Drain in send order, even when later requests finish first.
            while ($s.Pending.Count -and $s.Pending.Peek().Task.IsCompleted) {
                $p=$s.Pending.Dequeue()
                try { $reply=$p.Task.GetAwaiter().GetResult() }
                catch { $s.Error=$_.Exception.GetBaseException().Message; continue }
                finally { $p.Client.Dispose() }
                $v=-1
                if ($reply.Status -eq 'Success' -and $reply.RoundtripTime -lt $TimeoutMs) {
                    $v=$reply.RoundtripTime
                    if (!$s.Windows[5].Good -or $v -lt $s.Min) { $s.Min=$v }
                    if (!$s.Windows[5].Good -or $v -gt $s.Max) { $s.Max=$v }
                    $s.Run=0
                } else {
                    $s.Run++; $s.Worst=[Math]::Max($s.Worst,$s.Run)
                }
                $s.Last=$v
                if ($s.Recent.Count -eq $historyLimit) { [void]$s.Recent.Dequeue() }
                $s.Recent.Enqueue($v)
                $sample=@{At=$p.At; Rtt=[double]$v}
                foreach ($w in $s.Windows) { $w.Add($sample) }
            }
        }
        if ($now -ge $refreshAt) {
            foreach ($s in $states) { foreach ($w in $s.Windows) { $w.Expire($now) } }
            if ($screen) { $width=[Console]::WindowWidth }
            if (!$paused) {
                $rows=if ($screen) { [Console]::WindowHeight } else {24}
                $across=[int][Math]::Floor(($width+1)/57)
                $down=[int][Math]::Floor(($rows-2)/13)
                $locked=$states.Count -gt 12 -or $states.Count -gt $across*$down
                $mode=if ($locked) {'C'} else {$preferred}
                $keys=if ($locked) {''} elseif ($width -lt 104) {'[g/s/c] '} else {'[g] graph [s] stats [c] compact '}
                $timing=if ($width -lt 88) { "${IntervalMs}ms / ${TimeoutMs}ms" } else { "${IntervalMs}ms interval  ${TimeoutMs}ms timeout" }
                $heading="PING UTIL  $timing  $('{0:00}:{1:00}:{2:00}' -f [math]::Floor($now/3600000),[math]::Floor($now/60000%60),[math]::Floor($now/1000%60))"
                if ($width -lt 80) { $heading="PING UTIL "+$heading.Substring($heading.Length-8) }
                $frame=Get-Dashboard $now
                if ($screen) { [Console]::Write("`e[H`e[J") }
                [Console]::WriteLine("$heading  ${keys}[p] pause [q] quit`n$frame")
            }
            $refreshAt=$now+500
        }
        [Threading.Thread]::Sleep([int][Math]::Clamp([long]($sendAt-$clock.ElapsedMilliseconds),[long]1,[long]10))
    }
} finally {
    if ($screen) { [Console]::Write("`e[0m`e[?25h`e[?1049l") }
    if ($keepFrame -and $frame) { [Console]::WriteLine("$heading`n$frame") }
    foreach ($s in $states) { foreach ($p in $s.Pending) { $p.Client.Dispose() } }
}
