# PowerShell 7+. Example: ./ping-util.ps1 -i 100 -t 1000 127.0.0.1 ::1
#Requires -Version 7.0
[CmdletBinding()]
param(
    [Alias('i')][ValidateRange(1,2147483647)][int]$IntervalMs=100,
    [Alias('t')][ValidateRange(1,2147483647)][int]$TimeoutMs=1000,
    [Parameter(Mandatory,Position=0,ValueFromRemainingArguments)]
    [string[]]$Targets
)
$ErrorActionPreference='Stop'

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
function Show-Graph($s,$index,$total) {
    $cols=[Math]::Clamp([int][Math]::Floor(($width-14)/2),1,30)
    $values=$s.Recent.ToArray()
    $n=[Math]::Min($cols,$values.Length)
    "`n$($s.Name)   [$index/$total]   [n] next host"
    if ($s.Error) { $s.Error }
    if (!$n) { 'Waiting for completed probes'; return }
    $offset=$values.Length-$n
    $peak=-1.0
    for ($i=$offset; $i -lt $values.Length; $i++) { $peak=[Math]::Max($peak,$values[$i]) }
    $peakLabel=if ($peak -lt 0) {'-'} else {'{0:F2} ms' -f $peak}
    $latest=if ($values[-1] -lt 0) {'LOSS'} else {'{0:F2} ms' -f $values[-1]}
    $lost=0
    for ($i=$offset; $i -lt $values.Length; $i++) { if ($values[$i] -lt 0) { $lost++ } }
    "`nNow $latest    Peak $peakLabel    Loss $lost/$n`n"
    # Four interpolated dot columns per probe. Break the trace at losses.
    $dots='⠀ ⢀ ⢠ ⢰ ⢸ ⡀ ⣀ ⣠ ⣰ ⣸ ⡄ ⣄ ⣤ ⣴ ⣼ ⡆ ⣆ ⣦ ⣶ ⣾ ⡇ ⣇ ⣧ ⣷ ⣿'.Split(' ')
    $heights=[int[]]::new(4*$n)
    for ($i=$offset; $i -lt $values.Length; $i++) {
        $v=$values[$i]
        $y=1+[Math]::Floor(35*$v/($v+80)+0.5)
        if ($i -eq $offset -or $values[$i-1] -lt 0 -or $v -lt 0) { $base=$y }
        for ($x=1; $x -le 4; $x++) {
            $heights[4*($i-$offset)+$x-1]=[Math]::Floor($base+($y-$base)*$x/4+0.5)
        }
        $base=$y
    }
    for ($r=9; $r -ge 0; $r--) {
        $line=''
        for ($i=$offset; $i -lt $values.Length; $i++) {
            $v=$values[$i]
            $bar=''
            if ($v -lt 0) { $bar='┃┃' }
            else {
                for ($x=0; $x -lt 4; $x+=2) {
                    $pos=4*($i-$offset)+$x
                    $a=[Math]::Clamp($heights[$pos]-4*$r,0,4)
                    $b=[Math]::Clamp($heights[$pos+1]-4*$r,0,4)
                    if ($a+$b) { $bar+=$dots[5*$a+$b] } else { $bar+=' ' }
                }
            }
            if ($colors -and $bar -ne '  ') {
                $color=if ($v -lt 0) {91} else {Get-Shade $v}
                $bar="`e[${color}m$bar`e[0m"
            }
            $line+=$bar
        }
        $line
    }
    "`nOldest → newest    ┃┃ loss"
}
function Show-Dashboard([long]$now) {
    $lines=[Collections.Generic.List[string]]::new()
    $view=if ($graphs) {"stats"} else {"graph"}
    $lines.Add("PING UTIL  ${IntervalMs}ms interval  ${TimeoutMs}ms timeout  $('{0:00}:{1:00}:{2:00}' -f [math]::Floor($now/3600000),[math]::Floor($now/60000%60),[math]::Floor($now/1000%60))   [g] $view   [q] quit")
    if ($graphs) {
        if ($screen) { [Console]::Write("`e[H`e[J") }
        [Console]::WriteLine($lines[0])
        [Console]::WriteLine(((Show-Graph $states[$selected] ($selected+1) $states.Count) -join "`n"))
        return
    }
    $lines.Add("... collecting   - insufficient data   min/max in ms since start`n")
    $heading='HOST'.PadRight($nameWidth)+'  STATE   LAST ms  RUN/WORST   PROBES      MIN      MAX'
    $lines.Add($heading)
    foreach ($s in $states) {
        $name=$s.Name.PadRight($nameWidth)
        if ($s.Error) { $lines.Add("$name  ERROR $($s.Error)"); continue }
        $state=if (!$s.Windows[5].Total) {'WAIT'} elseif ($s.Run -ge 5) {'DOWN'} elseif ($s.Run) {'LOSS'} else {'UP'}
        $last=if ($s.Last -lt 0) {'        -'} else {'{0,9:F2}' -f $s.Last}
        if ($colors -and $s.Last -ge 0) { $last="`e[$(Get-Shade $s.Last)m$last`e[0m" }
        $row='{0}  {1,-5} {2} {3,10} {4,8} {5,8:F2} {6,8:F2}' -f $name,$state,$last,"$($s.Run)/$($s.Worst)",$s.Windows[5].Total,$s.Min,$s.Max
        $lines.Add($row)
    }
    $columns=[Math]::Max(1,[int][Math]::Floor(($width-$nameWidth-2)/8))
    foreach ($metric in 'PACKET LOSS','AVG RTT ms','JITTER ms') {
        for ($start=0;$start -lt 6;$start+=$columns) {
            $indices=$start..([Math]::Min(5,$start+$columns-1))
            $row=$metric.PadRight($nameWidth+1)
            foreach ($j in $indices) { $row+=$labels[$j].PadLeft(8) }
            $lines.Add("`n$row")
            foreach ($s in $states) {
                $row=$s.Name.PadRight($nameWidth+1)
                foreach ($j in $indices) { $row+=Format-Cell $s.Windows[$j] $metric $now }
                $lines.Add($row)
            }
        }
    }
    if ($screen) { [Console]::Write("`e[H`e[J") }
    [Console]::WriteLine(($lines -join "`n"))
}

$labels='10s','1m','5m','15m','1h','Session'
$nameWidth=15
$selected=0
$graphs=$false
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
try {
    if ($screen) { [Console]::Write("`e[?1049h`e[?25l") }
    while ($true) {
        if (![Console]::IsInputRedirected -and [Console]::KeyAvailable) {
            $key=[Console]::ReadKey($true).Key
            if ($key -eq 'Q') { break }
            if ($key -eq 'G') { $graphs=!$graphs; $refreshAt=0 }
            if ($key -eq 'N') { $selected=($selected+1)%$states.Count; $graphs=$true; $refreshAt=0 }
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
                if ($s.Recent.Count -eq 30) { [void]$s.Recent.Dequeue() }
                $s.Recent.Enqueue($v)
                $sample=@{At=$p.At; Rtt=[double]$v}
                foreach ($w in $s.Windows) { $w.Add($sample) }
            }
        }
        if ($now -ge $refreshAt) {
            foreach ($s in $states) { foreach ($w in $s.Windows) { $w.Expire($now) } }
            Show-Dashboard $now
            $refreshAt=$now+500
        }
        [Threading.Thread]::Sleep([int][Math]::Clamp([long]($sendAt-$clock.ElapsedMilliseconds),[long]1,[long]10))
    }
} finally {
    if ($screen) { [Console]::Write("`e[0m`e[?25h`e[?1049l") }
    foreach ($s in $states) { foreach ($p in $s.Pending) { $p.Client.Dispose() } }
}
