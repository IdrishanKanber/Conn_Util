#!/usr/bin/env bash
# Linux iputils ping, Bash 5 and awk. All durations on the command line are ms.
set -u
export LC_NUMERIC=C LC_MESSAGES=C
unset LC_ALL
usage() {
    echo "Usage: $0 [-i ms] [-t ms] [-m max_hosts] [-l] [-f hosts.txt] [-r results.txt] [IP | IPv4-CIDR | IPv4-range ...]"
    echo "-m limits the number of monitored hosts (default: unlimited). -l previews the selection without pinging."
}
fail() { echo "$*" >&2; exit 2; }
interval=100 timeout=1000 limit=0 file='' report='' preview=0 max_expand=65536
while getopts ':i:t:m:f:r:lh' opt; do
    case $opt in
        i) interval=$OPTARG ;;
        t) timeout=$OPTARG ;;
        m) limit=$OPTARG ;;
        f) file=$OPTARG; [[ $file ]] || fail 'Missing inventory path' ;;
        r) report=$OPTARG; [[ $report ]] || fail "Missing results path" ;;
        l) preview=1 ;;
        h) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
shift $((OPTIND-1))
for number in "$interval" "$timeout"; do
    [[ $number =~ ^[1-9][0-9]{0,9}$ ]] && (( number <= 2147483647 )) || fail "Invalid positive integer: $number"
done
[[ $limit =~ ^(0|[1-9][0-9]{0,9})$ ]] && (( limit <= 2147483647 )) || fail "Invalid non-negative integer: $limit"
if [[ ! $file && ! $report && $# == 0 ]]; then usage >&2; exit 2; fi

# Compare numeric IPv4 bounds against inventory entries, or expand ranges directly when no file is given.
ipv4() {
    local octet
    local -a parts
    [[ $1 =~ ^[0-9]{1,3}(\.[0-9]{1,3}){3}$ ]] || return 1
    IFS=. read -ra parts <<< "$1"
    value=0
    for octet in "${parts[@]}"; do
        [[ $octet != 0?* ]] && (( octet <= 255 )) || return 1
        value=$((value * 256 + octet))
    done
}
address_key() {
    if ipv4 "$1"; then key=$value; return; fi
    [[ $1 == *:* && $1 =~ ^[A-Fa-f0-9:.]+$ ]] || fail "Invalid IP: $1"
    local addr=${1,,}
    if [[ $addr == *.* ]]; then
        ipv4 "${addr##*:}" || fail "Invalid IP: $1"
        printf -v addr '%s:%x:%x' "${addr%:*}" "$((value>>16))" "$((value&65535))"
    fi
    key=$(awk -v ip="$addr" '
        function groups(s, a,   i,n) {
            if (!length(s)) return 0
            n=split(s,a,":")
            for(i=1;i<=n;i++) if(a[i]!~/^[0-9a-f]+$/ || length(a[i])>4) exit 1
            return n
        }
        BEGIN {
            sides=split(ip,p,"::")
            l=groups(p[1],left); r=groups(p[2],right)
            if(sides>2 || (sides==1 ? l!=8 : l+r>=8)) exit 1
            for(i=1;i<=8;i++) {
                s=i<=l?left[i]:(i<=8-r?"0":right[i-8+r])
                printf ":%s",substr("0000" s,length(s)+1)
            }
        }') || fail "Invalid IP: $1"
}

declare -A exact=() seen=()
declare -a lower=() upper=() selected=()
if [[ $file && ( ! -f $file || ! -r $file ) ]]; then fail "Cannot read inventory: $file"; fi
for selector; do
    case $selector in
        */*)
            bits=${selector#*/}
            [[ $bits =~ ^([0-9]|[12][0-9]|3[0-2])$ ]] && ipv4 "${selector%/*}" || fail "Invalid CIDR: $selector"
            block=$((1 << (32-bits)))
            low=$((value / block * block))
            lower+=("$low"); upper+=("$((low+block-1))") ;;
        *-*)
            left=${selector%%-*}; right=${selector#*-}
            ipv4 "$left" || fail "Invalid range: $selector"
            low=$value
            [[ $right == *.* ]] || right=${left%.*}.$right
            ipv4 "$right" && (( value >= low )) || fail "Invalid range: $selector"
            lower+=("$low"); upper+=("$value") ;;
        *) address_key "$selector"; exact[$key]=1 ;;
    esac
done
filters=$#
consider() {
    local ip=$1 j matched=0
    address_key "$ip"
    [[ ${seen[$key]+yes} ]] && return
    seen[$key]=1
    if [[ $filters != 0 && ! ${exact[$key]+yes} ]]; then
        if [[ $key != :* ]]; then
            for j in "${!lower[@]}"; do
                if (( key>=lower[j] && key<=upper[j] )); then matched=1; break; fi
            done
        fi
        (( matched )) || return
    fi
    selected+=("$ip")
}
# Import explicit addresses only. Historical labels never override live measurements.
if [[ $report ]]; then
    [[ -f $report && -r $report ]] || fail "Cannot read results: $report"
    pattern='^[[:space:]]*([[][^]]+[]])[[:space:]]*(Aktif|DOWN|UP|Pasif):[[:space:]]*([^[:space:]]+)[[:space:]]*$'
    while IFS= read -r line || [[ $line ]]; do
        if [[ $line =~ $pattern ]]; then
            consider "${BASH_REMATCH[3]}"
        fi
    done < "$report"
fi
if [[ $file ]]; then
    while IFS= read -r line || [[ $line ]]; do
        read -r ip extra <<< "${line%%#*}"
        ip=${ip%$'\r'}; extra=${extra%$'\r'}
        [[ ! $extra ]] || fail "Expected one IP per line: $line"
        [[ ! $ip ]] || consider "$ip"
    done < "$file"
elif [[ ! $report ]]; then
    expanded=0
    for selector; do
        case $selector in
            */*)
                bits=${selector#*/}
                [[ $bits =~ ^([0-9]|[12][0-9]|3[0-2])$ ]] && ipv4 "${selector%/*}" || fail "Invalid CIDR: $selector"
                block=$((1 << (32-bits)))
                low=$((value / block * block))
                high=$((low + block - 1)) ;;
            *-*)
                left=${selector%%-*}; right=${selector#*-}
                ipv4 "$left" || fail "Invalid range: $selector"
                low=$value
                [[ $right == *.* ]] || right=${left%.*}.$right
                ipv4 "$right" && (( value >= low )) || fail "Invalid range: $selector"
                high=$value ;;
            *)
                consider "$selector"
                continue ;;
        esac
        count=$((high - low + 1))
        (( expanded + count <= max_expand )) || fail "Expanded range exceeds safety limit of $max_expand hosts"
        expanded=$((expanded + count))
        for ((n=low; n<=high; n++)); do
            [[ ${seen[$n]+yes} ]] && continue
            seen[$n]=1
            printf -v ip '%d.%d.%d.%d' "$(((n>>24)&255))" "$(((n>>16)&255))" "$(((n>>8)&255))" "$((n&255))"
            selected+=("$ip")
        done
    done
fi
(( ${#selected[@]} )) || fail 'No matching hosts'
set -- "${selected[@]}"
if (( preview )); then printf '%s\n' "$@"; exit 0; fi
(( limit == 0 || $# <= limit )) || fail "Selected $# hosts, exceeding -m $limit. Narrow the selection."
command -v ping >/dev/null || { echo 'Install Linux iputils ping.' >&2; exit 1; }
printf -v seconds '%d.%03d' "$((interval/1000))" "$((interval%1000))"
opts=()
if awk -W version 2>&1 | grep -qi '^mawk'; then opts=(-W interactive); fi
tty=0
[[ -t 1 && ${TERM:-dumb} != dumb ]] && tty=1
width=$(tput cols 2>/dev/null || echo 100)
pids=()
cleanup() {
    trap - EXIT INT TERM HUP
    if (( ${#pids[@]} )); then
        kill "${pids[@]}" 2>/dev/null
        wait "${pids[@]}" 2>/dev/null
    fi
    exec 3>&-
    wait "$renderer" 2>/dev/null
    if (( tty && ! ${saved:-0} )); then printf '\033[0m\033[?25h\033[?1049l'; fi
}

# One event stream keeps all hosts on the same refresh clock.
exec 3> >(awk "${opts[@]}" -v targets="$*" -v interval="$interval" -v timeout="$timeout" \
    -v width="$width" -v tty="$tty" -v plain="${NO_COLOR:-}" '
BEGIN {
    split("ALL UP DOWN WAIT ISSUE",filters," "); filterId=1
    rows=24; preferred="g"; historyLimit=512
    hosts=split(targets,ip," ")
    interval/=1000; timeout/=1000
    split("10 60 300 900 3600",span)
    split("10s 1m 5m 15m 1h Session",labels)
    namewidth=15
    for(i=1;i<=hosts;i++) if(length(ip[i])>namewidth) namewidth=length(ip[i])
    if(tty && !plain) {
        green="\033[92m"; yellow="\033[93m"; orange="\033[38;5;208m"
        red="\033[91m"; cyan="\033[96m"; reset="\033[0m"
    }
}
function shade(v) { return v<0 || v>=150 ? red : v>=80 ? orange : v>=30 ? yellow : green }
function record(h,v,t,    n,j,d) {
    n=++count[h]
    stamp[h,n]=t
    rtt[h,n]=v
    if(v>=0) {
        if(!prev[h] || v<low[h]) low[h]=v
        if(v>peak[h]) peak[h]=v
        d=v-prior[h]
        if(d<0) d=-d
        # Store each change on its earlier sample so both ends must be in range.
        if(prev[h]>removed[h,5]) change[h,prev[h]]=d
    }
    for(j=1;j<=6;j++) {
        total[h,j]++
        lost[h,j]+=(v<0)
        if(v>=0) {
            sum[h,j]+=v
            if(prev[h]>removed[h,j]) variation[h,j]+=d
        }
    }
    if(v>=0) { prior[h]=v; prev[h]=n }
    last[h]=v
    run[h]=(v<0 ? run[h]+1 : 0)
    if(run[h]>worst[h]) worst[h]=run[h]
    recent[h,n%historyLimit]=v
}
# Each window advances its own cursor. Only session counters survive an hour.
function expire(h,now,    j,n) {
    for(j=1;j<=5;j++) {
        n=removed[h,j]+1
        while(n<=count[h] && stamp[h,n]<=now-span[j]+0.0000005) {
            if(rtt[h,n]<0) lost[h,j]--
            else {
                sum[h,j]-=rtt[h,n]
                variation[h,j]-=change[h,n]
            }
            total[h,j]--
            if(j==5) { delete stamp[h,n]; delete rtt[h,n]; delete change[h,n] }
            removed[h,j]=n++
        }
    }
}
function percent(h,j,    v,c) {
    if(!total[h,j]) return "       -"
    v=100*lost[h,j]/total[h,j]
    c=v>5?red:v>1?orange:v>0?yellow:green
    return c sprintf("%7.2f%%",v) reset
}
function cell(h,j,m,    n,v) {
    if(j<6 && elapsed<span[j]) return "     ..."
    if(m==1) return percent(h,j)
    n=total[h,j]-lost[h,j]
    if(n<1 || (m==3 && n<2)) return "       -"
    v=m==2?sum[h,j]/n:variation[h,j]/(n-1)
    return (m==2?shade(v):"") sprintf("%8.2f",v>0?v:0) reset
}
# Each chart gets 55 columns plus a gutter and 12 rows plus a blank line.
function layout(    across,down,h) {
    across=int((width+1)/57)
    down=int((rows-2)/13)
    locked=(hosts>12 || across*down<hosts || down<1)
    mode=locked?"c":preferred
    if(locked) return
    plotted=0
    downList=""
    for(h=1;h<=hosts;h++) {
        if(run[h]>=5 && !error[h] && !diagnostic[h])
            downList=downList sprintf("%sDOWN%s  %-*s  %d missed\n",red,reset,namewidth,ip[h],run[h])
        else plot[++plotted]=h
    }
    if(!plotted) return
    grids=1
    while(grids<across && (grids*down<plotted || (plotted>2 && grids*grids<plotted))) grids++
    bands=int((plotted+grids-1)/grids)
    tile=int((width+1)/grids)-2
}
function compactView(    across,depth,size,start,r,c,h,state,v,color,lat,entry,head,visible,num,status,tally,group) {
    num=0
    for(h=1;h<=hosts;h++) {
        state=error[h]?"ERROR":diagnostic[h]?"WARN":!count[h]?"WAIT":run[h]>=5?"DOWN":run[h]?"LOSS":"UP"
        status[h]=state
        group=state~/^(ERROR|WARN|LOSS)$/?"ISSUE":state
        tally[group]++
        if(filterId==1 || filters[filterId]==group) visible[++num]=h
    }
    across=int((width+1)/(namewidth+27))
    if(across<1) across=1
    if(across>hosts) across=hosts
    depth=rows-5
    if(depth<1) depth=1
    size=depth*across
    pages=num?int((num+size-1)/size):1
    page=(page+pages)%pages
    start=page*size
    frame=sprintf("COMPACT  %d hosts   [f] %s",hosts,filters[filterId])
    if(pages>1) frame=frame sprintf("   %d/%d [b/n]",page+1,pages)
    frame=frame "\n"
    frame=frame sprintf("UP %d  DOWN %d  WAIT %d  ISSUE %d\n",tally["UP"],tally["DOWN"],tally["WAIT"],tally["ISSUE"])
    if(!num) { frame=frame "No hosts match this filter\n"; return }
    head=sprintf("%-*s %-5s %8s %8s",namewidth,"HOST","STATE","LAST ms","LOSS")
    for(c=0;c<across;c++) frame=frame (c?"  ":"") head
    frame=frame "\n"
    for(r=0;r<depth && start+r*across<num;r++) {
        for(c=0;c<across;c++) {
            h=start+r*across+c+1
            if(h>num) break
            h=visible[h]
            v=last[h]
            state=status[h]
            color=state=="UP"?green:state=="WAIT"?cyan:(state=="WARN"||state=="LOSS")?yellow:red
            lat=state=="UP"?sprintf("%.2f",v):"-"
            entry=sprintf("%-*s %s%-5s%s %s%8s%s %s",namewidth,ip[h],color,state,reset,shade(v),lat,reset,percent(h,6))
            frame=frame (c?"  ":"") entry
        }
        frame=frame "\n"
    }
}
# Compose the row of charts without counting ANSI color codes as columns.
function gridBand(start,room,    h,end,r,n,lines,plainText,part,band) {
    end=start+grids-1
    if(end>plotted) end=plotted
    for(h=start;h<=end;h++) {
        frame=""
        chart(plot[h],room)
        n=split(frame,lines,"\n")
        for(r=1;r<=room;r++) {
            part=r<n?lines[r]:""
            plainText=part
            gsub(/\033\[[0-9;]*m/,"",plainText)
            if(length(plainText)>tile) { part=substr(plainText,1,tile); plainText=part }
            band[r]=band[r] part
            if(h<end) band[r]=band[r] sprintf("%*s",tile+2-length(plainText),"")
        }
    }
    frame=""
    for(r=1;r<=room;r++) frame=frame band[r] "\n"
    return frame
}
# One common scale for the visible probes of all destinations.
function charts(    h,i,n,v,peak,room,output,j) {
    if(!plotted) { frame=downList; return }
    room=int((rows-3-(hosts-plotted))/bands)
    cols=int((tile-12)/2)
    if(cols>historyLimit) cols=historyLimit
    if(cols<1) cols=1
    # Reserve the host label, baseline, latest readings and a separating row.
    height=room-2-(room>=4)-(room>=5)
    if(height<1) height=1
    for(j=1;j<=plotted;j++) {
        h=plot[j]
        n=count[h]<cols?count[h]:cols
        for(i=1;i<=n;i++) {
            v=recent[h,(count[h]-n+i)%historyLimit]
            if(v>peak) peak=v
        }
    }
    step=peak>0?0.01:1
    while(step*height*10<peak) step*=10
    if(step*height<peak) step*=(2*step*height>=peak?2:3*step*height>=peak?3:5*step*height>=peak?5:10)
    for(h=1;h<=plotted;h+=grids) output=output gridBand(h,room)
    frame=output downList
    frame=frame "            # latency   . reply   X loss" "\n"
}
function chart(h,room,    n,i,v,top,r,line,values,bar,good,k) {
    n=count[h]<cols?count[h]:cols
    if(room>=5) frame=frame "\n"
    frame=frame sprintf("%s%-*s%s  ",cyan,namewidth,ip[h],reset)
    if(error[h] || diagnostic[h]) { frame=frame red error[h] diagnostic[h] reset "\n"; return }
    if(!n) { frame=frame "Waiting for probes" "\n"; return }
    for(i=1;i<=n;i++) {
        v=recent[h,(count[h]-n+i)%historyLimit]
        values[i]=v
        if(v>=0) good++
        if(v>top) top=v
    }
    frame=frame sprintf("RTT (ms)   Peak %s   %d probes%s\n",good?sprintf("%.2f ms",top):"-",n,(tile>namewidth+57?", newest at right":""))
    for(r=height;r>=0;r--) {
        line=sprintf("%9.2f | ",step*r)
        for(i=1;i<=n;i++) {
            v=values[i]
            bar=r==0?(v<0?"X":"."):(v>(r-1)*step?"#":" ")
            line=line (bar==" "?" ":shade(v) bar reset) " "
        }
        frame=frame line "\n"
    }
    if(room>=4) {
        frame=frame sprintf("Latest (ms):")
        k=int((tile-12)/10)
        if(k>n) k=n
        for(i=n>k?n-k+1:1;i<=n;i++) frame=frame sprintf("%10s",values[i]<0?"LOSS":sprintf("%.2f",values[i]))
        frame=frame "\n"
    }
}
function draw(    h,j,v,state,c,cols,start,m,blocks,limit,firstHost,lastHost) {
    frame=""
    heading=sprintf("%sPING UTIL%s  %gms interval  %gms timeout  %02d:%02d:%02d",cyan,reset,interval*1000,timeout*1000,elapsed/3600,elapsed/60%60,elapsed%60)
    if(width<96) heading=sprintf("%sPING UTIL%s  %gms / %gms  %02d:%02d:%02d",cyan,reset,interval*1000,timeout*1000,elapsed/3600,elapsed/60%60,elapsed%60)
    layout()
    if(width<80) heading=sprintf("PING UTIL %02d:%02d:%02d",elapsed/3600,elapsed/60%60,elapsed%60)
    if(mode=="c") { compactView(); return }
    if(mode=="g") {
        charts()
        return
    }
    cols=int((width-namewidth-2)/8)
    if(cols<1) cols=1
    blocks=3*int((6+cols-1)/cols)
    limit=int((rows-5-2*blocks)/(blocks+1))
    if(limit<1) limit=1
    pages=int((hosts+limit-1)/limit)
    page=(page+pages)%pages
    firstHost=page*limit+1
    lastHost=firstHost+limit-1
    if(lastHost>hosts) lastHost=hosts
    frame=pages>1?sprintf("STATS   %d/%d [b/n]\n\n",page+1,pages):"... collecting   - insufficient data\n\n"
    frame=frame sprintf("%-*s  %-5s %9s %11s %8s",namewidth,"HOST","STATE","LAST ms","RUN/WORST","PROBES")
    if(width>=namewidth+57) frame=frame sprintf(" %8s %8s","MIN","MAX")
    frame=frame "\n"
    for(h=firstHost;h<=lastHost;h++) {
        frame=frame sprintf("%-*s  ",namewidth,ip[h])
        if(error[h]) { frame=frame red "ERROR " reset error[h] "\n"; continue }
        if(diagnostic[h]) { frame=frame yellow "WARN  " reset diagnostic[h] "\n"; continue }
        v=last[h]
        state=!count[h]?"WAIT":run[h]>=5?"DOWN":run[h]?"LOSS":"UP"
        c=!count[h]?cyan:run[h]>=5?red:run[h]?yellow:green
        frame=frame sprintf("%s%-5s%s %s%9s%s %11s %8d",c,state,reset,shade(v),(!count[h]||v<0?"-":sprintf("%.2f",v)),reset,(run[h]+0) "/" (worst[h]+0),count[h])
        if(width>=namewidth+57) frame=frame sprintf(" %8s %8s",prev[h]?sprintf("%.2f",low[h]):"-",prev[h]?sprintf("%.2f",peak[h]):"-")
        frame=frame "\n"
    }
    for(m=1;m<=3;m++) for(start=1;start<=6;start+=cols) {
        frame=frame sprintf("\n%-*s ",namewidth,(m==1?"PACKET LOSS":m==2?"AVG RTT ms":"JITTER ms"))
        for(j=start;j<=6 && j<start+cols;j++) frame=frame sprintf("%8s",labels[j])
        frame=frame "\n"
        for(h=firstHost;h<=lastHost;h++) {
            frame=frame sprintf("%-*s ",namewidth,ip[h])
            for(j=start;j<=6 && j<start+cols;j++) frame=frame sprintf("%s",cell(h,j,m))
            frame=frame "\n"
        }
    }

}
# Keep only the last displayed frame. Measurements continue while it is frozen.
function show(    keys) {
    keys=paused?"PAUSED  [p] resume  [q] quit":(locked?"":"[g] graph [s] stats [c] compact ") "[p] pause [q] quit"
    if(width<104 && !locked && !paused) keys="[g/s/c] [p] pause [q] quit"
    if(width<48) keys=paused?"PAUSED [p] [q]":"[p] [q]"
    if(tty) printf "\033[H\033[J"
    printf "%s  %s\n%s",heading,keys,frame
    fflush()
}
# Map 16-bit sequence numbers into the epoch nearest the latest probe.
function ingest(h,seq,t,rtt,    n,k,j,estimate) {
    if(!(h in first)) first[h]=high[h]=seq
    n=seq+65536*int((high[h]-seq+32768)/65536)
    if(n-high[h]>32768) n-=65536
    if(n<first[h]) return
    estimate=t-(rtt<0?interval:rtt/1000)
    # Bridge gaps from the next known timestamp, keeping late replies eligible.
    for(j=high[h]+1;j<n;j++) sent[h,j]=estimate-(n-j)*interval
    if(n>high[h]) high[h]=n
    k=h SUBSEP n
    if(!(k in sent)) sent[k]=estimate
    if(rtt>=0 && rtt/1000<timeout && !(k in reply)) reply[k]=rtt
}
function flushhost(h,now,    k) {
    while(h in first && first[h]<=high[h]){
        k=h SUBSEP first[h]
        if(!(k in reply) && now<sent[k]+timeout) break
        record(h,(k in reply)?reply[k]:-1,sent[k])
        delete reply[k]; delete sent[k]; first[h]++
    }
}
$1~/^[gsc]$/ { if(!paused && !locked) { preferred=$1; page=0 }; next }
$1=="f" { if(!paused && mode=="c") { filterId=filterId%5+1; page=0 }; next }
$1~/^[nb]$/ { if(!paused && mode!="g") page+=($1=="n"?1:-1); next }
$1=="p" { paused=!paused; if(paused) show(); next }
$1=="q" {
    if(tty) printf "\033[0m\033[?25h\033[?1049l%s\n%s",heading,frame
    fflush(); next
}
$1=="size" { if($2>0) width=$2; if($3>0) rows=$3; next }
$1=="tick" {
    if(!began) began=$2
    elapsed=$2-began
    for(i=1;i<=hosts;i++) { if(!error[i]) flushhost(i,$2); expire(i,$2) }
    if(!paused) { draw(); show() }
    next
}
$2=="ping:" {
    diagnostic[$1]=substr($0,length($1)+2)
    next
}
$2=="STOP" {
    error[$1]=diagnostic[$1]?diagnostic[$1]:"ping stopped"
    next
}
match($0,/icmp_seq=[0-9]+/) {
    seq=substr($0,RSTART+9,RLENGTH-9)+0
    t=substr($2,2)+0
    if(!t) next
    delete diagnostic[$1]
    if(match($0,/time[=<][0-9.]+ ms/)) ingest($1,seq,t,substr($0,RSTART+5)+0)
    else ingest($1,seq,t,-1)
}
')
renderer=$!
resize() { printf 'size %s %s\n' "$(tput cols 2>/dev/null || echo 100)" "$(tput lines 2>/dev/null || echo 24)" >&3; }
trap cleanup EXIT
trap resize WINCH
resize
trap 'exit 0' INT TERM HUP
if (( tty )); then printf '\033[?1049h\033[?25l'; fi
id=0
for ip; do
    ((++id))
    LC_ALL=C stdbuf -oL ping -n -D -O -i "$seconds" "$ip" \
        > >(while IFS= read -r line; do printf '%s %s\n' "$id" "$line" >&3; done
            printf '%s STOP ping stopped\n' "$id" >&3) 2>&1 3>&- &
    pids+=("$!")
done
while :; do
    printf 'tick %s\n' "$EPOCHREALTIME" >&3 || exit 1
    if IFS= read -rsn1 -t 0.5 key; then
        case ${key,,} in
            q) printf 'q\n' >&3; saved=1; break ;;
            g|s|c|p|n|b|f) printf '%s\n' "${key,,}" >&3 ;;
        esac
    elif (( $? == 1 )); then
        sleep 0.5
    fi
done
exit 0
