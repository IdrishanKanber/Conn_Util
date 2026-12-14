#!/usr/bin/env bash
# Linux iputils ping, Bash 5 and awk. All durations on the command line are ms.
set -u
export LC_NUMERIC=C LC_MESSAGES=C
unset LC_ALL
usage() { echo "Usage: $0 [-i interval_ms] [-t timeout_ms] IP [IP ...]   (defaults 100, 1000)"; }
interval=100 timeout=1000
while getopts ':i:t:h' opt; do
    case $opt in
        i) interval=$OPTARG ;;
        t) timeout=$OPTARG ;;
        h) usage; exit 0 ;;
        *) usage >&2; exit 2 ;;
    esac
done
shift $((OPTIND-1))
if (( !$# )) || ! [[ $interval =~ ^[1-9][0-9]*$ && $timeout =~ ^[1-9][0-9]*$ ]]; then
    usage >&2; exit 2
fi
for ip; do
    if ! [[ $ip =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ || ( $ip == *:* && $ip =~ ^[a-fA-F0-9:.]+$ ) ]]; then
        echo "Expected an IP address: $ip" >&2; exit 2
    fi
done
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
    if (( tty )); then printf '\033[0m\033[?25h\033[?1049l'; fi
}

# One event stream keeps all hosts on the same refresh clock.
exec 3> >(awk "${opts[@]}" -v targets="$*" -v interval="$interval" -v timeout="$timeout" \
    -v width="$width" -v tty="$tty" -v plain="${NO_COLOR:-}" '
BEGIN {
    selected=1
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
    recent[h,n%30]=v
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
# Render a separate view so adding hosts never squeezes the graph.
function chart(h,    cols,n,i,v,top,dots,r,line,values,bar,good,x,y,a,b,heights,base) {
    cols=int((width-14)/2)
    if(cols>30) cols=30
    if(cols<1) cols=1
    n=count[h]<cols?count[h]:cols
    printf "\n%s%s%s   [%d/%d]   [n] next host\n",cyan,ip[h],reset,h,hosts
    if(error[h] || diagnostic[h]) print red error[h] diagnostic[h] reset
    if(!n) { print "Waiting for completed probes"; return }
    for(i=1;i<=n;i++) {
        v=recent[h,(count[h]-n+i)%30]
        values[i]=v
        if(v>=0) good++
        if(v>top) top=v
    }
    v=values[n]
    printf "\nNow %s%s%s    Peak %s    Loss %d/%d\n\n", shade(v),(v<0?"LOSS":sprintf("%.2f ms",v)),reset,(good?sprintf("%.2f ms",top):"-"),n-good,n
    # Braille cells contain two columns, each filled from 0 to 4 dots.
    split("⠀ ⢀ ⢠ ⢰ ⢸ ⡀ ⣀ ⣠ ⣰ ⣸ ⡄ ⣄ ⣤ ⣴ ⣼ ⡆ ⣆ ⣦ ⣶ ⣾ ⡇ ⣇ ⣧ ⣷ ⣿",dots," ")
    for(i=1;i<=n;i++) {
        v=values[i]
        y=1+int(35*v/(v+80)+0.5)
        if(i==1 || values[i-1]<0 || v<0) base=y
        for(x=1;x<=4;x++) heights[i,x]=int(base+(y-base)*x/4+0.5)
        base=y
    }
    for(r=9;r>=0;r--) {
        line=""
        for(i=1;i<=n;i++) {
            v=values[i]
            bar=""
            if(v<0) bar="┃┃"
            else for(x=1;x<=4;x+=2) {
                a=heights[i,x]-4*r
                b=heights[i,x+1]-4*r
                a=a<0?0:(a>4?4:a)
                b=b<0?0:(b>4?4:b)
                bar=bar (a+b?dots[1+a*5+b]:" ")
            }
            line=line (bar=="  "?bar:shade(v) bar reset)
        }
        print line
    }
    print "\nOldest → newest    ┃┃ loss"
}
function draw(    h,j,v,state,c,cols,start,m) {
    if(tty) printf "\033[H\033[J"
    printf "%sPING UTIL%s  %gms interval  %gms timeout  %02d:%02d:%02d   [g] %s   [q] quit\n",cyan,reset,interval*1000,timeout*1000,elapsed/3600,elapsed/60%60,elapsed%60,(graphs?"stats":"graph")
    if(graphs) { chart(selected); fflush(); return }
    print "... collecting   - insufficient data   min/max in ms since start\n"
    printf "%-*s  %-5s %9s %11s %8s",namewidth,"HOST","STATE","LAST ms","RUN/WORST","PROBES"
    if(width>=namewidth+57) printf " %8s %8s","MIN","MAX"
    print ""
    for(h=1;h<=hosts;h++) {
        printf "%-*s  ",namewidth,ip[h]
        if(error[h]) { print red "ERROR " reset error[h]; continue }
        if(diagnostic[h]) { print yellow "WARN  " reset diagnostic[h]; continue }
        v=last[h]
        state=!count[h]?"WAIT":run[h]>=5?"DOWN":run[h]?"LOSS":"UP"
        c=!count[h]?cyan:run[h]>=5?red:run[h]?yellow:green
        printf "%s%-5s%s %s%9s%s %11s %8d",c,state,reset,shade(v),(!count[h]||v<0?"-":sprintf("%.2f",v)),reset,(run[h]+0) "/" (worst[h]+0),count[h]
        if(width>=namewidth+57) printf " %8s %8s",prev[h]?sprintf("%.2f",low[h]):"-",prev[h]?sprintf("%.2f",peak[h]):"-"
        print ""
    }
    cols=int((width-namewidth-2)/8)
    if(cols<1) cols=1
    for(m=1;m<=3;m++) for(start=1;start<=6;start+=cols) {
        printf "\n%-*s ",namewidth,(m==1?"PACKET LOSS":m==2?"AVG RTT ms":"JITTER ms")
        for(j=start;j<=6 && j<start+cols;j++) printf "%8s",labels[j]
        print ""
        for(h=1;h<=hosts;h++) {
            printf "%-*s ",namewidth,ip[h]
            for(j=start;j<=6 && j<start+cols;j++) printf "%s",cell(h,j,m)
            print ""
        }
    }
    if(tty) printf "\033[J"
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
$1=="g" { graphs=!graphs; next }
$1=="n" { selected=selected%hosts+1; graphs=1; next }
$1=="tick" {
    if(!began) began=$2
    elapsed=$2-began
    for(i=1;i<=hosts;i++) { if(!error[i]) flushhost(i,$2); expire(i,$2) }
    draw(); next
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
trap cleanup EXIT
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
            q) break ;;
            g|n) printf '%s\n' "${key,,}" >&3 ;;
        esac
    elif (( $? == 1 )); then
        sleep 0.5
    fi
done
exit 0
