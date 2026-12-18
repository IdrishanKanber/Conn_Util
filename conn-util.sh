#!/usr/bin/env bash
# Bash 3.2+, awk and native ping. All durations on the command line are ms.
set -u
release=v0.11.0
if [[ ${1:-} == --version ]]; then
    echo "conn-util $release"
    exit 0
fi
export LC_NUMERIC=C LC_MESSAGES=C
unset LC_ALL
usage() {
    echo "conn-util $release  (--version)"
    echo "Usage: $0 [--csv PATH] [--report PATH] [-i ms] [-t ms] [-m max_hosts] [-l] [-f hosts.txt] [-r results.txt] [IP | IPv4-CIDR | IPv4-range ...]"
    echo "-m limits the number of monitored hosts (default: unlimited). -l previews the selection without pinging."
}
fail() { echo "$*" >&2; exit 2; }
platform=$(uname -s)
interval=1000 timeout=1000 limit=0 file='' report='' preview=0 max_expand=65536
csvPath='' txtPath=''
while getopts ':i:t:m:f:r:lh-:' opt; do
    case $opt in
        -)
            [[ $OPTARG == csv || $OPTARG == report ]] || fail "Unknown option --$OPTARG"
            (( OPTIND <= $# )) && [[ -n ${!OPTIND} ]] || fail "Missing --$OPTARG path"
            if [[ $OPTARG == csv ]]; then csvPath=${!OPTIND}; else txtPath=${!OPTIND}; fi
            (( OPTIND++ )) ;;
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
    local addr=$1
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
            ip=tolower(ip)
            sides=split(ip,p,"::")
            l=groups(p[1],left); r=groups(p[2],right)
            if(sides>2 || (sides==1 ? l!=8 : l+r>=8)) exit 1
            for(i=1;i<=8;i++) {
                s=i<=l?left[i]:(i<=8-r?"0":right[i-8+r])
                printf ":%s",substr("0000" s,length(s)+1)
            }
        }') || fail "Invalid IP: $1"
}

# Bash 3.2 has no associative arrays. Only canonical numeric/hex keys
# reach these variable names. A per-process prefix avoids inherited flags.
mark="conn_util_$$_"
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
        *) address_key "$selector"; printf -v "${mark}exact_${key//:/_}" %s 1 ;;
    esac
done
filters=$#
consider() {
    local ip=$1 j matched=0
    address_key "$ip"
    local seen="${mark}seen_${key//:/_}" exact="${mark}exact_${key//:/_}"
    [[ ${!seen-} ]] && return
    printf -v "$seen" %s 1
    if [[ $filters != 0 && ! ${!exact-} ]]; then
        if [[ $key != :* ]]; then
            for ((j=0; j<${#lower[@]}; j++)); do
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
            seen="${mark}seen_$n"
            [[ ${!seen-} ]] && continue
            printf -v "$seen" %s 1
            printf -v ip '%d.%d.%d.%d' "$(((n>>24)&255))" "$(((n>>16)&255))" "$(((n>>8)&255))" "$((n&255))"
            selected+=("$ip")
        done
    done
fi
(( ${#selected[@]} )) || fail 'No matching hosts'
set -- "${selected[@]}"
if (( preview )); then printf '%s\n' "$@"; exit 0; fi
(( limit == 0 || $# <= limit )) || fail "Selected $# hosts, exceeding -m $limit. Narrow the selection."
configure_ping() {
    local ip
    mode=continuous cmd6=ping
    (( interval > timeout )) && mode=single
    printf -v seconds '%d.%03d' "$((interval/1000))" "$((interval%1000))"
    case $platform in
        Linux)
            printf -v deadline '%d.%03d' "$((timeout/1000))" "$((timeout%1000))"
            miss=1
            if [[ $mode == continuous ]]; then
                command -v stdbuf >/dev/null || fail 'Install coreutils (stdbuf) and iputils ping.'
            fi ;;
        Darwin|FreeBSD)
            deadline=$timeout miss=2
            if [[ $platform == FreeBSD ]]; then
                (( interval >= timeout )) || fail 'FreeBSD requires interval >= timeout. Try -i 1000 -t 1000.'
                mode=single
            fi
            if [[ $platform == Darwin ]] || command -v ping6 >/dev/null; then cmd6=ping6; fi ;;
        *) fail "Unsupported ping implementation on $platform" ;;
    esac
    for ip; do
        if [[ $ip == *:* ]]; then
            command -v "$cmd6" >/dev/null || fail "IPv6 requires $cmd6 on $platform"
        else
            command -v ping >/dev/null || fail 'ping is required'
        fi
    done
    if (( BASH_VERSINFO[0] < 5 )) || [[ $platform == Darwin ]]; then
        perl -MTime::HiRes -e 1 2>/dev/null || fail 'Perl with Time::HiRes is required for timestamps'
    fi
}
configure_ping "$@"
now() {
    if (( BASH_VERSINFO[0] >= 5 )); then
        timestamp=$EPOCHREALTIME
    else
        timestamp=$(perl -MTime::HiRes=time -e 'printf "%.6f", time')
    fi
}
# Only mawk needs interactive mode. Some BSD awks interpret version as a program.
awk_flags=''
if awk -W version </dev/null 2>&1 | grep -qi '^mawk'; then awk_flags='-W interactive'; fi
tty=0
[[ -t 1 && ${TERM:-dumb} != dumb ]] && tty=1
width=100
pids=()
csvOut='' txtOut=''
for path in "$csvPath" "$txtPath"; do
    [[ ! $path || ( ! -e $path && ! -L $path ) ]] || fail "Output already exists: $path"
done
[[ ! $csvPath || $csvPath != "$txtPath" ]] || fail 'Use separate output files'
# Pass reserved files by descriptor. Never interpolate user paths into awk.
set -C
if [[ $csvPath ]]; then
    exec 5>"$csvPath" || fail "Cannot create $csvPath"
    csvOut=/dev/fd/5
fi
if [[ $txtPath ]]; then
    if ! exec 6>"$txtPath"; then
        if [[ $csvPath && ! -s $csvPath ]]; then rm -f -- "$csvPath"; fi
        fail "Cannot create $txtPath"
    fi
    txtOut=/dev/fd/6
fi
set +C
work=$(mktemp -d "${TMPDIR:-/tmp}/conn-util.XXXXXXXX") || fail 'Cannot create temporary directory'
mkfifo "$work/events" || { rmdir "$work"; fail 'Cannot create event pipe'; }
cleanup() {
    trap - EXIT
    trap '' INT TERM HUP PIPE
    if [[ ${terminal_state:-} ]]; then stty "$terminal_state"; fi
    # Queue the snapshot before shutting down workers, which emit STOP on exit.
    if [[ ${summary:-0} == 1 ]]; then
        now
        printf 'q %s\n' "$timestamp" >&3
    fi
    if (( ${#pids[@]} )); then
        kill "${pids[@]}" 2>/dev/null
        wait "${pids[@]}" 2>/dev/null
    fi
    exec 3>&-
    local renderStatus=0
    wait "$renderer" 2>/dev/null || renderStatus=$?
    rm -f "$work/events" "$work"/probe.*
    rmdir "$work"
    if (( renderStatus )); then
        if (( tty )); then printf '\033[0m\033[?25h\033[?1049l'; fi
        fail "Renderer or export failed"
    fi
    if (( tty && ! ${summary:-0} )); then printf '\033[0m\033[?25h\033[?1049l'; fi
}

# One event stream keeps all hosts on the same refresh clock.
# Bash 3 cannot wait for a process substitution. Use a waitable background job.
# Keep the output terminal on fd 4 since awk reads events from a pipe.
now
(trap '' INT; exec awk $awk_flags -v startTime="$timestamp" -v csv="$csvOut" -v txt="$txtOut" -v osName="$platform" -v release="$release" -v targets="$*" -v interval="$interval" -v timeout="$timeout" \
    -v width="$width" -v tty="$tty" -v plain="${NO_COLOR:-}" '
BEGIN {
    began=startTime+0
    split("ALL UP DOWN WAIT ISSUE",filters," "); filterId=1
    if(csv!="") {
        print "Timestamp,Target,Sequence,RTT_ms,IPDV_ms,TTL,Result,LossRun,State,ErrorReason" > csv
        if(fflush(csv)!=0) exit 2
    }
    rows=24; preferred="g"; rangeId=1; split("▁ ▂ ▃ ▄ ▅ ▆ ▇ █",glyph," ")
    hosts=split(targets,ip," ")
    interval/=1000; timeout/=1000
    ranges=split("60 300 900 3600",span)
    session=split("1m 5m 15m 1h Session",labels)
    namewidth=15
    for(i=1;i<=hosts;i++) if(length(ip[i])>namewidth) namewidth=length(ip[i])
    if(tty && !plain) {
        split("46 82 118 226 220 214 208 202 196",palette," ")
        for(i=1;i<=9;i++) gradient[i]=sprintf("\033[38;5;%dm",palette[i])
        bold="\033[1m"
        green="\033[92m"; yellow="\033[93m"; orange="\033[38;5;208m"
        red="\033[91m"; cyan="\033[96m"; reset="\033[0m"
    }
}
# UTC calendar from Unix days, including on BSD awk without strftime.
function iso(t,    ms,day,yr,days,m,len,s) {
    ms=int(t*1000+0.5)
    day=int(ms/86400000)
    if(day!=cacheDay || !cacheDate) {
        cacheDay=day
        for(yr=1970;;yr++) {
            days=365+(yr%4==0 && (yr%100!=0 || yr%400==0))
            if(day<days) break
            day-=days
        }
        for(m=1;m<=12;m++) {
            len=(m==2?days-337:(m==4 || m==6 || m==9 || m==11)?30:31)
            if(day<len) break
            day-=len
        }
        cacheDate=sprintf("%04d-%02d-%02d",yr,m,day+1)
    }
    s=int(ms/1000)
    return cacheDate sprintf("T%02d:%02d:%02d.%03dZ",int(s/3600)%24,int(s/60)%60,s%60,ms%1000)
}
function stateOf(h) {
    return error[h]?"ERROR":diagnostic[h]?"WARN":!count[h]?"WAIT":offline[h]?"DOWN":run[h]?"LOSS":"UP"
}
function event(h,n,t,result,v,d,ttl,reason) {
    if(csv=="") return
    if(!t) t=startTime
    if(reason!="") {
        gsub(/"/,"\"\"",reason)
        reason="\"" reason "\""
    }
    printf "%s,%s,%s,%s,%s,%s,%s,%d,%s,%s\n",iso(t),ip[h],n,v,d==""?"":sprintf("%.9g",d),ttl,result,run[h],stateOf(h),reason > csv
    if(fflush(csv)!=0) exit 2
}
function localError(h,msg) {
    errors[h]++; broken[h]=1
    event(h,"",clockNow,"LOCAL_ERROR","","","",msg)
}

function shade(v) { return v<0 || v>=150 ? red : v>=80 ? orange : v>=30 ? yellow : green }
function record(h,v,t,    n,j,d,duration,pair,delta) {
    n=++count[h]
    stamp[h,n]=t
    rtt[h,n]=v
    pair=(v>=0 && prev[h] && prev[h]==n-1 && !broken[h])
    broken[h]=0
    delta=pair?v-prior[h]:""
    if(pair) {
        d=v-prior[h]
        if(d<0) d=-d
        # Store each change on its earlier sample so both ends must be in range.
        if(prev[h]>removed[h,ranges]) change[h,prev[h]]=d
    }
    for(j=1;j<=session;j++) {
        total[h,j]++
        lost[h,j]+=(v<0)
        if(v>=0) {
            # Dense frequency buckets keep percentile work proportional to distinct RTTs.
            if((hosts<=12 || j==session) && !frequency[h,j,v]++) {
                bucket[h,j,++distinct[h,j]]=v
                position[h,j,v]=distinct[h,j]
            }
            sum[h,j]+=v
            if(pair && prev[h]>removed[h,j]) { variation[h,j]+=d; pairs[h,j]++ }
        }
    }
    if(v>=0) {
        if(!prev[h] || v>peakRTT[h]) { peakRTT[h]=v; peakAt[h]=t }
        if(pair) addBucket(h,"jit",sprintf("%.9f",d)+0,1)
        prior[h]=v; prev[h]=n
    }
    signedDelta[h]=delta
    last[h]=v
    # The outage remains active across partial recoveries, even when RUN is zero.
    if(v<0) {
        recovery[h]=0
        if(!offline[h] && !run[h]) outageStart[h]=t
        run[h]++
        if(run[h]>worst[h]) worst[h]=run[h]
        if(!offline[h] && run[h]==5) {
            offline[h]=1
            outages[h]++; starts[h,outages[h]]=outageStart[h]
        }
    } else {
        run[h]=0
        lastSeen[h]=t+v/1000
        if(offline[h] && ++recovery[h]==5) {
            duration=lastSeen[h]-outageStart[h]
            ends[h,outages[h]]=lastSeen[h]; downtime[h]+=duration
            if(duration>longest[h]) longest[h]=duration
            offline[h]=0
            recovery[h]=0
        }
    }
}
# Each window advances its own cursor. Only session counters survive an hour.
function expire(h,now,    j,n,v,pos,tail) {
    for(j=1;j<=ranges;j++) {
        n=removed[h,j]+1
        while(n<=count[h] && stamp[h,n]<=now-span[j]+0.0000005) {
            if(rtt[h,n]<0) lost[h,j]--
            else {
                v=rtt[h,n]
                if(hosts<=12 && --frequency[h,j,v]==0) {
                    pos=position[h,j,v]
                    tail=bucket[h,j,distinct[h,j]]
                    bucket[h,j,pos]=tail
                    position[h,j,tail]=pos
                    delete bucket[h,j,distinct[h,j]--]
                    delete position[h,j,v]
                    delete frequency[h,j,v]
                }
                sum[h,j]-=v
                if((h SUBSEP n) in change) { variation[h,j]-=change[h,n]; pairs[h,j]-- }
            }
            total[h,j]--
            if(j==ranges) { delete stamp[h,n]; delete rtt[h,n]; delete change[h,n] }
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
# Select a weighted rank without a non-portable awk sorting extension.
function addBucket(h,j,v,num) {
    if(!frequency[h,j,v]) bucket[h,j,++distinct[h,j]]=v
    frequency[h,j,v]+=num
    samples[h,j]+=num
}
function rankRTT(h,j,rank,    i,n,v,pivot,below,equal,keep,values,weights) {
    for(i=1;i<=distinct[h,j];i++) {
        v=bucket[h,j,i]
        values[++n]=v
        weights[n]=frequency[h,j,v]
    }
    while(n>0) {
        pivot=values[1+int(rand()*n)]
        below=equal=0
        for(i=1;i<=n;i++) {
            if(values[i]<pivot) below+=weights[i]
            else if(values[i]==pivot) equal+=weights[i]
        }
        if(rank>below && rank<=below+equal) return pivot
        keep=0
        for(i=1;i<=n;i++) {
            if(rank<=below ? values[i]<pivot : values[i]>pivot) {
                values[++keep]=values[i]
                weights[keep]=weights[i]
            }
        }
        if(rank>below) rank-=below+equal
        n=keep
    }
}
function cell(h,j,m,    n,v) {
    if(j<session && elapsed<span[j]) return "     ..."
    if(m==1) return percent(h,j)
    n=total[h,j]-lost[h,j]
    if(n<1 || (m==3 && !pairs[h,j])) return "       -"
    if(m==6 || m==7) return sprintf("%8.2f",rankRTT(h,j,m==6?1:n))
    if(m==4 || m==5) return sprintf("%8.2f",rankRTT(h,j,int((n*(m==4?95:99)+99)/100)))
    v=m==2?sum[h,j]/n:variation[h,j]/pairs[h,j]
    return (m==2?shade(v):"") sprintf("%8.2f",v>0?v:0) reset
}
function median(h,j,n) {
    return (rankRTT(h,j,int((n+1)/2))+rankRTT(h,j,int((n+2)/2)))/2
}
function fmt(x) { return sprintf("%.2f",x) }
function distribution(n,total) {
    return sprintf("%d (%s)",n,total?fmt(100*n/total) "%":"-")
}
function stats(h,    j,n,i,v,c,d,md,cut,spikes,a,b,e,f,p,live,down,avail,st,loss,jit,avg,peak,p95,p99) {
    j=session
    n=total[h,j]-lost[h,j]
    st=stateOf(h)
    loss=total[h,j]?fmt(100*lost[h,j]/total[h,j]) "%":"-"
    p=(h in first)?high[h]-first[h]+1:0
    live=offline[h]?clockNow-outageStart[h]:0
    down=downtime[h]+live
    avail=elapsed>0 && count[h] && !error[h]?fmt(100*(1-(down>elapsed?elapsed:down)/elapsed)) "%":"-"
    jit=pairs[h,j]?fmt(variation[h,j]/pairs[h,j]):"-"
    avg=n?fmt(sum[h,j]/n):"-"
    p95=n?fmt(rankRTT(h,j,int((95*n+99)/100))):"-"
    p99=n?fmt(rankRTT(h,j,int((99*n+99)/100))):"-"
    peak=n?fmt(peakRTT[h]):"-"
    summary=sprintf("%-*s %-5s %8s %9s %8s %9s %9s %8s %9s %8s",namewidth,ip[h],st,loss,avg,jit,p95,p99,avail,peak,lost[h,j]+0)
    if(hosts>1 && txt=="") return
    if(n) {
        md=median(h,j,n)
        for(i=1;i<=distinct[h,j];i++) {
            v=bucket[h,j,i]; c=frequency[h,j,v]
            d=v-md
            addBucket(h,"mad",d<0?-d:d,c)
            if(v<30) a+=c
            else if(v<80) b+=c
            else if(v<150) e+=c
            else f+=c
        }
        d=3*median(h,"mad",n)
        cut=md+(d>5?d:5)
        for(i=1;i<=distinct[h,j];i++) {
            v=bucket[h,j,i]
            if(v>cut+1e-9) spikes+=frequency[h,j,v]
        }
    }
    lines=0
    if(h>1) detail[++lines]=""
    detail[++lines]=sprintf("%s  %s   Last %s ms   Loss %s",ip[h],st,st=="UP"?fmt(last[h]):"-",loss)
    detail[++lines]="PACKETS  ---------------------------------------------------------"
    detail[++lines]=sprintf("  Sent ~%d   Received %d   Lost %d   Late %d   Pending ~%d",count[h]+p,n,lost[h,j],late[h],p)
    detail[++lines]=sprintf("  Max loss run %d   Local errors %d   TTL changes %s   Payload %s",worst[h],errors[h],lastTTL[h]!=""?ttlChanges[h]+0:"-",payload[h]!=""?payload[h] " B":"-")
    detail[++lines]="REACHABILITY  ----------------------------------------------------"
    detail[++lines]=sprintf("  Availability %s   Outages %d   Downtime %.2fs   Longest %.2fs",avail,outages[h],down,live>longest[h]?live:longest[h])
    detail[++lines]="LATENCY  (ms)  ---------------------------------------------------"
    detail[++lines]="  Min " (n?fmt(rankRTT(h,j,1)):"-") "   Avg " avg "   Median " (n?fmt(md):"-") "   Max " peak
    detail[++lines]="  P95 " p95 "   P99 " p99 "   Max at " (n?iso(peakAt[h]):"-")
    detail[++lines]="  Spikes " (n?spikes+0:"-") "   Threshold " (n?fmt(cut) " ms":"-")
    detail[++lines]="Jitter ms  |  absolute RTT-IPDV  ---------------------------------"
    c=pairs[h,j]
    detail[++lines]="  Avg " jit "   Max " (c?fmt(rankRTT(h,"jit",c)):"-") "   P95 " (c?fmt(rankRTT(h,"jit",int((95*c+99)/100))):"-") "   P99 " (c?fmt(rankRTT(h,"jit",int((99*c+99)/100))):"-")
    detail[++lines]="RTT DISTRIBUTION  (ms)  ------------------------------------------"
    detail[++lines]=sprintf("  <30    %-21s 30-79  %s",distribution(a,n),distribution(b,n))
    detail[++lines]=sprintf("  80-149 %-21s >=150  %s",distribution(e,n),distribution(f,n))
    if(outages[h]) detail[++lines]="OUTAGE HISTORY   Start UTC / End UTC / Duration"
    else detail[++lines]="OUTAGE HISTORY   No outages"
}
function emit(s) {
    if(txt!="") print s > txt
    if(room>0) { print substr(s,1,width-1); room-- }
}
function reportSession(    h,i,k,start,end,roomLeft,shown) {
    if(width<2) width=100
    room=rows-1
    emit("CONN UTIL " release "   SESSION REPORT   " osName)
    emit(sprintf("Duration %02d:%02d:%02d   Interval %g ms   Timeout %g ms",elapsed/3600,elapsed/60%60,elapsed%60,interval*1000,timeout*1000))
    emit("Started " iso(began) "   Finished " iso(clockNow))
    roomLeft=room
    if(hosts>1) {
        room=0
        shown=roomLeft-1
        if(shown<hosts) shown--
        if(shown<0) shown=0
        if(roomLeft>1) print substr(sprintf("%-*s %-5s %8s %9s %8s %9s %9s %8s %9s %8s",namewidth,"HOST","STATE","LOSS","AVG","JIT","P95","P99","AVAIL","MAX","LOST"),1,width-1)
    }
    for(h=1;h<=hosts;h++) {
        stats(h)
        if(hosts>1 && h<=shown) print substr(summary,1,width-1)
        if(hosts>1 && txt=="") continue
        for(i=1;i<=lines;i++) emit(detail[i])
        for(k=1;k<=outages[h];k++) {
            start=starts[h,k]; end=ends[h,k]
            roomLeft=room
            if(k<=outages[h]-3 || k<=outages[h]-room) room=0
            else roomLeft=-1
            emit(sprintf("%d  %s  %s  %.2fs",k,iso(start),end?iso(end):"ONGOING",(end?end:clockNow)-start))
            if(roomLeft>=0) room=roomLeft
        }
    }
    if(hosts>1 && hosts>shown && rows>=5) print substr("+" (hosts-shown) " more targets",1,width-1)
    if(txt!="" && close(txt)!=0) exit 2
    if(csv!="" && close(csv)!=0) exit 2
}

function compactView(final,    across,depth,size,start,r,c,h,state,v,color,lat,entry,head,visible,num,status,tally,group,extra) {
    num=0
    for(h=1;h<=hosts;h++) {
        state=error[h]?"ERROR":diagnostic[h]?"WARN":!count[h]?"WAIT":offline[h]?"DOWN":run[h]?"LOSS":"UP"
        status[h]=state
        group=state~/^(ERROR|WARN|LOSS)$/?"ISSUE":state
        tally[group]++
        if(filterId==1 || filters[filterId]==group) visible[++num]=h
    }
    extra=(width>=namewidth+43)
    across=int((width+1)/(namewidth+27+extra*16))
    if(across<1) across=1
    if(across>hosts) across=hosts
    depth=final?hosts:rows-5
    if(depth<1) depth=1
    size=depth*across
    pages=num?int((num+size-1)/size):1
    page=(page+pages)%pages
    start=page*size
    frame=sprintf("COMPACT  %d hosts",hosts) (final?"":"   [f] " filters[filterId])
    if(pages>1) frame=frame sprintf("   %d/%d [b/n]",page+1,pages)
    frame=frame "\n"
    frame=frame sprintf("UP %d  DOWN %d  WAIT %d  ISSUE %d\n",tally["UP"],tally["DOWN"],tally["WAIT"],tally["ISSUE"])
    if(!num) { frame=frame "No hosts match this filter\n"; return }
    head=sprintf("%-*s %-5s %8s %8s",namewidth,"HOST","STATE","LAST ms","LOSS")
    if(extra) head=head "    RUN     SEEN"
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
            entry=sprintf("%-*s %s%-5s%s %s%8s%s %s",namewidth,ip[h],color,state,reset,shade(v),lat,reset,percent(h,session))
            if(extra) entry=entry sprintf(" %6s %8s",count[h]?run[h]:"-",state=="UP"||state=="WAIT"?"-":age(h))
            frame=frame (c?"  ":"") entry
        }
        frame=frame "\n"
    }
}
function age(h,    a) {
    if(!(h in lastSeen)) return "Never"
    a=clockNow-lastSeen[h]
    return sprintf("%.2fs",a>0?a:0)
}
function statsRow(h,j,sep,    line,m) {
    if(!j) return bold "Window " sep "   Probes" sep "   Lost" sep "    Loss" sep "     Min" sep "     Avg" sep "     Max" sep "  Jitter" sep "     P95" sep "     P99" reset
    line=sprintf("%-7s",labels[j]) sep
    if(j<session && elapsed<span[j]) {
        line=line "      ..." sep "    ..."
        for(m=1;m<=7;m++) line=line sep "     ..."
        return line
    }
    line=line sprintf("%9d",total[h,j]) sep sprintf("%7d",lost[h,j]) sep cell(h,j,1)
    return line sep cell(h,j,6) sep cell(h,j,2) sep cell(h,j,7) sep cell(h,j,3) sep cell(h,j,4) sep cell(h,j,5)
}
# Use absolute milliseconds for color even when the y axis rescales.
function barTint(ms) {
    return gradient[ms>=150?9:ms>=115?8:ms>=80?7:ms>=60?6:ms>=45?5:ms>=30?4:ms>=20?3:ms>=10?2:1]
}
function counter(label,value,w,tone) {
    return (tone? tone label reset:label) bold sprintf("%*s",w-length(label),value) reset
}
# Chart columns represent equal periods. Any loss takes precedence over the highest RTT.
function panel(h,w,room,    height,margin,sep,pos,tint,live,down,avail,sends,state,color,side,sw,left,cols,top,i,x,v,bins,scale,r,line,u,seen,bar,info,step,slots,ticks,axis,fill,pitch,inset,anchor,offset,blank,shadeCode,units,active) {
    margin=(room>=21)
    height=room-7-margin
    sw=int(w/5)
    if(sw<24) sw=24
    left=w-sw-3
    sep=sprintf("%*s",int(((left>=79?left:w)-79)/9),"")
    live=offline[h]?clockNow-outageStart[h]:0
    down=downtime[h]+live
    avail=elapsed>0 && count[h] && !error[h]?sprintf("%.2f%%",100*(1-(down>elapsed?elapsed:down)/elapsed)):"-"
    sends=count[h]+((h in first)?high[h]-first[h]+1:0)
    seen=age(h)
    state=error[h]?"ERROR":diagnostic[h]?"WARN":!count[h]?"WAIT":offline[h]?"DOWN":run[h]?"LOSS":"UP"
    color=state=="UP"?green:state=="WAIT"?cyan:state=="LOSS"?yellow:red
    card[1]=bold cyan ip[h] reset "  " color state reset "   LAST " (state=="UP"?sprintf("%.2fms",last[h]):"-") "   LOSS" percent(h,session) "   RUN " (run[h]+0) "/" (worst[h]+0)
    pos=0
    if(height>=11) side[++pos]=bold cyan "PACKETS" reset
    side[++pos]=counter("Sent",sprintf("~%d",sends),sw)
    side[++pos]=counter("Received",sprintf("%d",count[h]-lost[h,session]),sw)
    side[++pos]=counter("Lost",sprintf("%d",lost[h,session]),sw)
    side[++pos]=counter("Late",sprintf("%d",late[h]),sw)
    # Keep related counters together. Give the color key its own group on tall panels.
    if(height>=20) pos=int((height-11)/2)+2
    else if(height>=12) pos=int((height-11)/2)+5
    if(height>=11) side[++pos]=bold cyan "REACHABILITY" reset
    side[++pos]=counter("Availability",avail,sw)
    side[++pos]=counter("Outages",sprintf("%d",outages[h]),sw)
    side[++pos]=counter("Down",sprintf("%.2fs",down),sw)
    side[++pos]=counter("Longest",sprintf("%.2fs",live>longest[h]?live:longest[h]),sw)
    side[++pos]=counter("Last seen",seen,sw)
    if(height>=20) {
        side[height-5]=bold cyan "RTT (ms)" reset
        side[height-4]=counter("Green","<30",sw,gradient[1])
        side[height-3]=counter("Yellow","30-79",sw,gradient[4])
        side[height-2]=counter("Orange","80-149",sw,gradient[7])
        side[height-1]=counter("Red",">=150",sw,gradient[9])
        side[height]=counter("Loss","full height",sw,gradient[9])
    }
    cols=left-10
    if(error[h] || diagnostic[h]) info[2]=substr(error[h] diagnostic[h],1,left)
    else if(offline[h]) {
        info[2]=sprintf("Connection lost   %.2fs",live)
        info[3]="Last successful RTT   " (prev[h]?sprintf("%.2f ms",prior[h]):"-")
        info[4]="Consecutive loss   " run[h]
        info[5]="Last seen   " seen
    } else {
        # Use whole cells per interval. Leave the remainder outside the axis.
        axis=labels[rangeId]
        step=span[rangeId]/cols
        if(step<interval) step=interval
        slots=int(span[rangeId]/step+0.999999)
        if(slots>cols) slots=cols
        pitch=int(cols/slots)
        inset=sprintf("%*s",int((cols-slots*pitch)/2),"")
        cols=slots*pitch
        blank=sprintf("%*s",pitch,"")
        top=-1
        # At probe resolution, align to the latest send to avoid a phantom
        # empty slot when a reply falls just across a clock boundary.
        anchor=stamp[h,count[h]]
        offset=int((clockNow-anchor)/step)
        for(i=removed[h,rangeId]+1;i<=count[h];i++) {
            x=step==interval ? offset+int((anchor-stamp[h,i])/step+0.5) : int((clockNow-stamp[h,i])/step)
            if(x<0) x=0
            if(x>=slots) x=slots-1
            v=rtt[h,i]
            if(v>top) top=v
            if(!(x in bins) || v<0 || (bins[x]>=0 && v>bins[x])) bins[x]=v
        }
        scale=top>0?top*1.1:1
        info[1]="RTT " labels[rangeId] "   Peak " (top>=0?sprintf("%.2f ms",top):"-")
        # Heights are fixed for this panel, in eighths of a cell.
        for(x in bins) {
            v=bins[x]
            if(v>=0) units[x]=int(v/scale*(height-2)*8+0.5)
        }
        ticks=int((height-2+9)/10)
        for(r=height-2;r>=1;r--) {
            tint=barTint(scale*(r-1)/(height-2))
            line=inset ((r==height-2 || r%ticks==0)?sprintf("%7.2f |",scale*r/(height-2)):"        |")
            for(x=slots-1;x>=0;x--) {
                fill=blank
                shadeCode=""
                if(x in bins) {
                    v=bins[x]
                    u=v<0?8:units[x]-(r-1)*8
                    if(r==1 && u<1) u=1
                    if(u>0) {
                        bar=v<0?"█":glyph[u>8?8:u]
                        shadeCode=v<0?gradient[9]:u<=8?barTint(v):tint
                        gsub(/ /,bar,fill)
                    }
                }
                if(shadeCode!=active) {
                    line=line (active!=""?reset:"") shadeCode
                    active=shadeCode
                }
                line=line fill
            }
            if(active!="") { line=line reset; active="" }
            info[height-r]=line
        }
        info[height]=inset sprintf("         -%-*snow",cols-4,axis)
    }
    pos=1
    for(i=1;i<=height;i++) card[++pos]=pad(info[i],left) "   " side[i]
    if(margin) card[++pos]=""
    card[++pos]=statsRow(h,0,sep)
    for(i=1;i<=session;i++) card[++pos]=statsRow(h,i,sep)
}
# mawk counts UTF-8 bytes. Normalize blocks before measuring terminal cells.
function pad(line,w,    plainText) {
    plainText=line
    gsub(/\033\[[0-9;]*m/,"",plainText)
    gsub(/▁|▂|▃|▄|▅|▆|▇|█/,"x",plainText)
    if(length(plainText)>w) return substr(plainText,1,w)
    return line sprintf("%*s",w-length(plainText),"")
}
function draw(    across,bands,capacity,pages,start,room,tile,i,j,h,b,c,band,tally,state,visible,columns) {
    heading=sprintf("%sCONN UTIL %s%s  %gms / %gms  %02d:%02d:%02d",cyan,release,reset,interval*1000,timeout*1000,elapsed/3600,elapsed/60%60,elapsed%60)
    if(width<84) heading="CONN UTIL " release
    locked=hosts>12 || width<80 || rows<20
    mode=locked?"c":preferred
    if(mode=="c") { compactView(); return }
    across=(width>=161 && hosts>1)?2:1
    bands=(rows>=37 && hosts>across)?2:1
    capacity=across*bands
    pages=int((hosts+capacity-1)/capacity)
    page=(page%pages+pages)%pages
    start=page*capacity+1
    for(i=1;i<=hosts;i++) {
        state=error[i]||diagnostic[i]?"ISSUE":!count[i]?"WAIT":offline[i]?"DOWN":run[i]?"ISSUE":"UP"
        tally[state]++
    }
    frame=sprintf("DASHBOARD  %d/%d [b/n]   UP %d  DOWN %d  WAIT %d  ISSUE %d   [t] %s\n",page+1,pages,tally["UP"],tally["DOWN"],tally["WAIT"],tally["ISSUE"],labels[rangeId])
    # Page capacity stays fixed, but the last page uses all available space.
    visible=hosts-start+1
    if(visible>capacity) visible=capacity
    # Stack pairs unless the terminal is short or unusually wide. Keep pagination stable.
    if(visible==2 && rows>=38 && width<6*rows) across=1
    bands=int((visible+across-1)/across)
    for(b=0;b<bands;b++) {
        if(b) frame=frame "\n"
        room=int((rows-3-(bands-1)+b)/bands)
        columns=visible-b*across
        if(columns>across) columns=across
        tile=int((width-1-2*(columns-1))/columns)
        for(c=0;c<columns;c++) {
            h=start+b*across+c
            panel(h,tile,room)
            for(i=1;i<=room;i++) band[i]=(c?band[i] "  ":"") pad(card[i],tile)
        }
        for(i=1;i<=room;i++) frame=frame band[i] "\n"
    }
}
# Keep only the last displayed frame. Measurements continue while it is frozen.
function show(    keys) {
    keys=paused?"PAUSED  [p] resume  [q] quit":(locked?"":mode=="c"?"[c] dashboard ":"[c] compact ") "[p] pause [q] quit"
    if(width<48) keys=paused?"PAUSED [p] [q]":"[p] [q]"
    if(tty) printf "\033[H\033[J"
    printf "%s  %s\n%s",heading,keys,frame
    fflush()
}
# Map 16-bit sequence numbers into the epoch nearest the latest probe.
function sequence(h,seq,    n) {
    n=seq+65536*int((high[h]-seq+32768)/65536)
    if(n-high[h]>32768) n-=65536
    return n
}
function ingest(h,seq,estimate,rtt,ttl,reason,    n,k,j) {
    if(!(h in first)) first[h]=high[h]=seq
    n=sequence(h,seq)
    # A late echo can arrive after its loss was finalized. Count it once.
    if(n<first[h]) {
        if(rtt>=0 && ((h SUBSEP seq) in missedSeq) && missedSeq[h,seq]==n) {
            late[h]++
            event(h,n,estimate+rtt/1000,"LATE",rtt,"",ttl,"")
            delete missedSeq[h,seq]
        }
        return
    }
    # Infer only gaps bounded by observed sequences. Use the next send as
    # the anchor and let each missing probe follow the normal timeout path.
    for(j=high[h]+1;j<n;j++) {
        sent[h,j]=estimate-(n-j)*interval
        gap[h,j]=1
    }
    if(n>high[h]) high[h]=n
    k=h SUBSEP n
    if(k in gap || !(k in sent) || (rtt>=0 && !(k in reply))) sent[k]=estimate
    delete gap[k]
    if(ttl!="") hop[k]=ttl
    if(reason!="") why[k]=reason
    if(rtt>=0 && rtt/1000>=timeout) delayed[k]=rtt
    if(rtt>=0 && rtt/1000<timeout && !(k in reply)) reply[k]=rtt
}
function flushhost(h,now,    k,u) {
    while(h in first && first[h]<=high[h]){
        k=h SUBSEP first[h]
        u=h SUBSEP (first[h]%65536)
        # Do not turn an interrupted or unreadable probe into a loss.
        if((error[h] || (k in sent && u in uncertain && uncertain[u]>=sent[k])) && !(k in reply) && !(k in delayed) && !(k in completed)) {
            if(!error[h] && now<sent[k]+timeout) break
            delete sent[k]
            delete uncertain[u]
            delete gap[k]; delete hop[k]; delete why[k]; broken[h]=1
            first[h]++
            continue
        }
        if(!(k in reply) && now+0.0000005<sent[k]+timeout) break
        if(!(k in reply)) {
            if(k in delayed) late[h]++
            else missedSeq[h,first[h]%65536]=first[h]
        }
        record(h,(k in reply)?reply[k]:-1,sent[k])
        if(k in reply) {
            if(hop[k]!="") {
                if(lastTTL[h]!="" && lastTTL[h]!=hop[k]) ttlChanges[h]++
                lastTTL[h]=hop[k]
            }
            event(h,first[h],sent[k]+reply[k]/1000,"OK",reply[k],signedDelta[h],hop[k],"")
        } else {
            event(h,first[h],sent[k]+timeout,"TIMEOUT","","","",why[k])
            if(k in delayed) event(h,first[h],sent[k]+delayed[k]/1000,"LATE",delayed[k],"",hop[k],"")
        }
        delete gap[k]; delete delayed[k]; delete uncertain[u]; delete completed[k]; delete hop[k]; delete why[k]
        delete reply[k]; delete sent[k]; first[h]++
    }
}
function advance(h,now) {
    flushhost(h,now)
    if(!error[h] && now-(seen[h]?seen[h]:began)>interval+timeout+0.5)
        diagnostic[h]="no ping output"
}
NF==1 { $1=tolower($1) }
$1=="c" { if(!paused && !locked) { preferred=preferred=="g"?"c":"g"; page=0 }; next }
$1=="t" { if(!paused && mode=="g") rangeId=rangeId%ranges+1; next }
$1=="f" { if(!paused && mode=="c") { filterId=filterId%5+1; page=0 }; next }
$1~/^[nb]$/ { if(!paused) page+=($1=="n"?1:-1); next }
$1=="p" { paused=!paused; if(paused) show(); next }
$1=="q" {
    clockNow=$2
    if(!began) began=$2
    if(tty) terminalSize()
    elapsed=began?clockNow-began:0
    for(i=1;i<=hosts;i++) advance(i,clockNow)
    filterId=1
    page=0
    if(tty) printf "\033[0m\033[?25h\033[?1049l"
    reportSession()
    fflush()
    exit
}
function terminalSize(    cmd,line,dims) {
    cmd="stty size 2>/dev/null <&4"
    if ((cmd | getline line)>0 && split(line,dims," ")==2 &&
        dims[1]+0>0 && dims[2]+0>0 && (rows!=dims[1] || width!=dims[2])) {
        rows=dims[1]+0
        width=dims[2]+0
    }
    close(cmd)
}
$1=="resize" { nextSizeCheck=0; next }
$1=="size" { if($2>0) width=$2; if($3>0) rows=$3; next }
$1=="tick" {
    clockNow=$2
    # Coalesce resize bursts and recover even if WINCH never reaches Bash.
    if(tty && clockNow>=nextSizeCheck) {
        terminalSize()
        nextSizeCheck=clockNow+2
    }
    if(!began) began=$2
    elapsed=$2-began
    for(i=1;i<=hosts;i++) { advance(i,$2); expire(i,$2) }
    if(!paused) { draw(); show() }
    next
}
# Continuous adapters use the timestamp of the line, not the next screen tick.
function sample(h,seq,t,estimate,ms,ttl,reason) {
    seen[h]=t
    if(diagnostic[h]=="no ping output") delete diagnostic[h]
    ingest(h,seq,estimate,ms,ttl,reason)
}
function parse_stream(h,t,    seq,ms,ttl,i) {
    # Both iputils -O and Darwin report the previous probe at the next send.
    if(NF==7 && $3=="Request" && $4=="timeout" && $5=="for" && $6~/^(icmp_)?seq$/ && $7~/^[0-9]+$/) {
        sample(h,$7+0,t,t-interval,-1)
        return
    }
    if(match($0,/ icmp_seq=[0-9]+([,[:space:]]|$)/)) {
        seq=substr($0,RSTART+10,RLENGTH-10)+0
        if($3~/^[0-9]+$/ && $4=="bytes" && $5=="from" && match($0,/ time[=<][0-9]+([.][0-9]+)? ms/)) {
            ms=substr($0,RSTART+6)+0
            for(i=6;i<=NF;i++) if($i~/^(ttl|hlim)=[0-9]+$/) { split($i,fields,"="); ttl=fields[2] }
            if(ip[h]!~/:/ && $3>=8) payload[h]=$3-8
            sample(h,seq,t,t-ms/1000,ms,ttl)
            return
        }
        if(NF==7 && $3=="no" && $4=="answer" && $5=="yet" && $6=="for") {
            sample(h,seq,t,t-interval,-1)
            return
        }
        if($3=="From" && match($0,/(Destination .* Unreachable|Time to live exceeded|Hop limit exceeded|Packet too big|Frag needed)/)) {
            # ICMP errors may arrive before a valid echo.
            sample(h,seq,t,t,-1,"",substr($0,RSTART,RLENGTH))
            return
        }
    }
    # Unrecognized output may precede the pending notice. Keep one timestamp
    # per wire sequence so a stale warning cannot mask a loss after wrap.
    if(match($0,/(icmp_)?seq[=[:space:]]+[0-9]+/)) {
        seq=substr($0,RSTART,RLENGTH)
        sub(/^[^0-9]+/,"",seq)
        if(seq+0<65536) uncertain[h,seq+0]=t
    }
    diagnostic[h]="unsupported ping output"
}
$2=="RESULT" {
    if(ip[$1]!~/:/ && $7+0>=8) payload[$1]=$7-8
    sample($1,$3+0,$4+0,$4+0,$5+0,($6=="-"?"":$6))
    completed[$1,sequence($1,$3+0)]=1
    next
}
$2=="ping:" || $2=="ping6:" { error[$1]=substr($0,length($1)+2); localError($1,error[$1]); next }
$2=="STOP" { if(!error[$1]) { error[$1]="ping stopped"; localError($1,error[$1]) }; next }
$2~/^PING6?$/ || $3~/^PING6?$/ { next }
$2~/^\[[0-9]+([.][0-9]+)?\]$/ { parse_stream($1,substr($2,2)+0); next }
{ diagnostic[$1]="unsupported ping output" }
') 4>&1 < "$work/events" &
renderer=$!
exec 3> "$work/events"
trap cleanup EXIT
trap 'summary=0; exit 1' PIPE
# Read Ctrl+C as a key so the terminal does not interrupt the renderer or ping workers.
if [[ -t 0 ]]; then
    terminal_state=$(stty -g) && stty intr undef
fi
trap 'printf "resize\n" >&3' WINCH
trap 'summary=1; exit 0' INT
trap 'exit 0' TERM HUP
if (( tty )); then printf '\033[?1049h\033[?25l'; fi
# With a long interval, -O would report a missing probe too late. Use
# an explicit per-probe deadline and sleep only the remainder of the interval.
spaced_probes() {
    local id=$1 ip=$2 cmd=$3 seq=0 child='' start remaining delay line ms reason rc summary_seen ttl bytes
    trap 'if [[ $child ]]; then kill "$child" 2>/dev/null; wait "$child" 2>/dev/null; fi; exit 0' TERM INT HUP
    mkfifo "$work/probe.$id" || { printf '%s STOP\n' "$id" >&3; return; }
    while :; do
        seq=$(((seq+1)%65536))
        ms=-1 reason='' summary_seen=0 ttl=- bytes=-
        now; start=$timestamp
        LC_ALL=C "$cmd" -n -c 1 -W "$deadline" "$ip" > "$work/probe.$id" 2>&1 3>&- &
        child=$!
        while IFS= read -r line; do
            if [[ $line == *" bytes from "*" icmp_seq="* &&
                  $line =~ [[:space:]]time[=\<]([0-9]+([.][0-9]+)?)[[:space:]]ms ]]; then
                ms=${BASH_REMATCH[1]}
                if [[ $line =~ (ttl|hlim)=([0-9]+) ]]; then ttl=${BASH_REMATCH[2]}; fi
                if [[ $line =~ ^([0-9]+)[[:space:]]bytes ]]; then bytes=${BASH_REMATCH[1]}; fi
            elif [[ $line == ping:* || $line == ping6:* ]]; then
                reason=${line#*: }
            # A miss exit code alone can also mean an unsupported option.
            elif [[ $line == "1 packets transmitted, 0 received,"* ||
                    $line == "1 packets transmitted, 0 packets received,"* ||
                    $line == "1 packets transmitted, 1 packets received,"*"1 packets out of wait time"* ]]; then
                summary_seen=1
            fi
        done < "$work/probe.$id"
        wait "$child"; rc=$?; child=''
        if [[ $reason || ( $rc != 0 && $rc != "$miss" ) ||
              ( $ms == -1 && $summary_seen == 0 ) || ( $rc == "$miss" && $ms != -1 ) ]]; then
            printf '%s ping: %s\n%s STOP\n' "$id" "${reason:-invalid ping result}" "$id" >&3
            return
        fi
        printf '%s RESULT %d %s %s %s %s\n' "$id" "$seq" "$start" "$ms" "$ttl" "$bytes" >&3
        now
        remaining=$((interval*1000 - (${timestamp/./} - ${start/./})))
        if (( remaining>0 )); then
            printf -v delay '%d.%06d' "$((remaining/1000000))" "$((remaining%1000000))"
            sleep "$delay" 3>&- &
            child=$!
            wait "$child"; child=''
        fi
    done
}
start_probe_worker() {
    local id=$1 ip=$2 cmd=ping
    [[ $ip == *:* ]] && cmd=$cmd6
    if [[ $mode == single ]]; then
        spaced_probes "$id" "$ip" "$cmd" &
    elif [[ $platform == Darwin ]]; then
        # Native BSD ping has no iputils -D timestamps. Stamp each line once
        # in a persistent reader, without starting a clock process per packet.
        LC_ALL=C "$cmd" -n -i "$seconds" "$ip" \
            > >(perl -MTime::HiRes=time -e '
                $|=1; my $id=shift;
                while (<STDIN>) {
                    if (/^ping6?:/) { print "$id $_" }
                    else { printf "%s [%.6f] %s", $id, time, $_ }
                }
                print "$id STOP\n"
            ' "$id" >&3) 2>&1 3>&- &
    else
        LC_ALL=C stdbuf -oL ping -n -D -O -i "$seconds" "$ip" \
            > >(while IFS= read -r line; do printf '%s %s\n' "$id" "$line" >&3; done
                printf '%s STOP ping stopped\n' "$id" >&3) 2>&1 3>&- &
    fi
    pids+=("$!")
}
id=0
for ip; do start_probe_worker "$((++id))" "$ip"; done
# Bash 3 only accepts whole seconds for read -t. Keep the refresh clock
# independent of keyboard input on older shells.
if (( BASH_VERSINFO[0] < 5 )); then
    perl -MTime::HiRes=time,sleep -e '$|=1; while (1) {printf "tick %.6f\n",time; sleep 0.5}' >&3 &
    pids+=("$!")
    read_key() { IFS= read -rsn1 key; }
else
    read_key() {
        printf 'tick %s\n' "$EPOCHREALTIME" >&3 || exit 1
        IFS= read -rsn1 -t 0.5 key
    }
fi
while :; do
    if read_key; then
        case $key in
            q|Q|$'\003') summary=1; break ;;
            [tTcCpPnNbBfF]) printf '%s\n' "$key" >&3 ;;
        esac
    elif (( $? == 1 )); then
        sleep 0.5
    fi
done
exit 0
