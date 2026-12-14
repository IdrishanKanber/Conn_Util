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
function Show-Dashboard([long]$now) {
    $lines=[Collections.Generic.List[string]]::new()
    $lines.Add("PING UTIL   $IntervalMs ms interval   $TimeoutMs ms timeout   $('{0:00}:{1:00}:{2:00}' -f [math]::Floor($now/3600000),[math]::Floor($now/60000%60),[math]::Floor($now/1000%60))   [q] quit")
    $lines.Add("... collecting   - insufficient data   min/max in ms since start`n")
    $heading='HOST'.PadRight($nameWidth)+'  STATE   LAST ms  RUN/WORST   PROBES      MIN      MAX'
    if ($width -ge $nameWidth+77) { $heading+='   RECENT' }
    $lines.Add($heading)
    foreach ($s in $states) {
        $name=$s.Name.PadRight($nameWidth)
        if ($s.Error) { $lines.Add("$name  ERROR $($s.Error)"); continue }
        $state=if (!$s.Windows[5].Total) {'WAIT'} elseif ($s.Run -ge 5) {'DOWN'} elseif ($s.Run) {'LOSS'} else {'UP'}
        $last=if ($s.Last -lt 0) {'        -'} else {'{0,9:F2}' -f $s.Last}
        if ($colors -and $s.Last -ge 0) { $last="`e[$(Get-Shade $s.Last)m$last`e[0m" }
        $row='{0}  {1,-5} {2} {3,10} {4,8} {5,8:F2} {6,8:F2}' -f $name,$state,$last,"$($s.Run)/$($s.Worst)",$s.Windows[5].Total,$s.Min,$s.Max
        if ($width -ge $nameWidth+77) { $row+="   $($s.Graph)" }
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
$states=foreach ($target in $Targets) {
    $address=[ipaddress]::Parse($target)
    $nameWidth=[Math]::Max($nameWidth,$target.Length)
    @{
        Name=$target; Address=$address; Pending=[Collections.Generic.Queue[object]]::new()
        Windows=@(foreach ($ms in 10000,60000,300000,900000,3600000,0) { [PingWindow]::new($ms) })
        Run=0; Worst=0; Last=-1; Graph=''; Min='-'; Max='-'; Error=''
    }
}
$screen=![Console]::IsOutputRedirected -and $Host.UI.SupportsVirtualTerminal
$colors=$screen -and !$env:NO_COLOR
$width=if ($screen) { [Console]::WindowWidth } else {100}
$clock=[Diagnostics.Stopwatch]::StartNew()
$sendAt=$refreshAt=0
try {
    if ($screen) { [Console]::Write("`e[?1049h`e[?25l") }
    while ($true) {
        if (![Console]::IsInputRedirected -and [Console]::KeyAvailable -and [Console]::ReadKey($true).Key -eq 'Q') { break }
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
                    $bar='._-=+*#@'[[Math]::Min(7,[int][Math]::Floor($v/20))]
                } else {
                    $bar='x'; $s.Run++; $s.Worst=[Math]::Max($s.Worst,$s.Run)
                }
                $s.Last=$v
                $s.Graph=($s.Graph+$bar) -replace '^.(?=.{16}$)',''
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
