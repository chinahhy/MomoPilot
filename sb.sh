#!/bin/sh
# MomoPilot 运维工具 v1.9.0 — ImmortalWrt / Momo 仅核心模式
# 默认只读；显式确认后才执行受管写操作；回程全新安装限测试设备。
VERSION=1.9.0
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH
umask 077
BASE=/etc/sb
BACKUPS=$BASE/backups
LOCK=$BASE/lock
INIT=/etc/init.d/momo
RUN=/etc/momo/run/config.json
RUNDIR=/etc/momo/run
CORELOG=/var/log/momo/core.log
EXPECTED=ba868f21150b6427a9e856e7320f89e26a079999e5e2e6c033f856bd89858b7c
say() { printf '%s\n' "$*"; }
fail() { say "[失败] $*" >&2; return 1; }
confirm() { printf '%s [输入 YES 确认]：' "$1"; IFS= read -r ans && [ "$ans" = YES ]; }
record() { printf '%s %s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$*" >> "$BASE/operations.log"; }
profile() {
    [ "$(uci -q get momo.config.core_only)" = 1 ] || { fail '不是 Momo 仅核心模式'; return 1; }
    PROFILE=$(uci -q get momo.config.profile) || return 1
    case "$PROFILE" in subscription:*) ID=${PROFILE#subscription:};; *) fail '当前不是订阅配置'; return 1;; esac
    case "$ID" in ''|*[!A-Za-z0-9_]*) fail '订阅 ID 异常'; return 1;; esac
    SUB=/etc/momo/subscriptions/$ID.json
    [ -s "$SUB" ] && [ -s "$RUN" ] || { fail '订阅或运行配置不存在'; return 1; }
}
get_hash() { sha256sum "$1" | awk '{print $1}'; }
private_dir() {
    [ "$(id -u)" = 0 ] || { fail '需要 root 权限'; return 1; }
    [ ! -L "$BASE" ] && [ ! -L "$BACKUPS" ] || { fail '数据目录不可为符号链接'; return 1; }
    mkdir -p "$BACKUPS" && chmod 700 "$BASE" "$BACKUPS" || return 1
}
# curl 配置通过 stdin 提供秘密，不在命令参数或日志里输出。
quote_curl() { printf '%s' "$1" | sed 's/\\/\\\\/g; s/"/\\"/g'; }
no_control() { [ "$(printf '%s' "$1" | tr -d '\000-\037\177')" = "$1" ]; }
fetch() {
    local url ua
    url=$(uci -q get "momo.$ID.url") || return 1
    ua=$(uci -q get "momo.$ID.user_agent") || ua=''
    case "$url" in http://*|https://*) ;; *) fail '订阅 URL 不是 HTTP(S)'; return 1;; esac
    no_control "$url" && no_control "$ua" || { fail '订阅参数含控制字符'; return 1; }
    { printf 'url = "%s"\n' "$(quote_curl "$url")"; [ -z "$ua" ] || printf 'user-agent = "%s"\n' "$(quote_curl "$ua")"; } |
        curl -q --config - --noproxy '*' --proto '=http,https' --proto-redir '=http,https' \
        --fail --silent --location --connect-timeout 15 --max-time 90 --max-filesize 4194304 \
        --output "$1" 2>/dev/null || { fail '订阅下载失败（地址未输出）'; return 1; }
    [ -s "$1" ] && [ "$(wc -c < "$1")" -le 4194304 ] || { fail '订阅为空或超过 4 MiB'; return 1; }
}
# 通过独立的候选文件校验；不输出可能包含秘密的内核错误详情。
check_file() { sing-box -D "$RUNDIR" -c "$1" check >/dev/null 2>&1; }
normalize() { cp "$1" "$2" && sing-box -D "$RUNDIR" -c "$2" format -w >/dev/null 2>&1; }
api_get() {
    local controller port secret endpoint
    endpoint=$1
    case "$endpoint" in version|proxies) ;; *) return 1;; esac
    controller=$(jsonfilter -i "$RUN" -e '@.experimental.clash_api.external_controller' 2>/dev/null) || return 1
    port=${controller##*:}
    case "$port" in ''|*[!0-9]*) return 1;; esac
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
    secret=$(jsonfilter -i "$RUN" -e '@.experimental.clash_api.secret' 2>/dev/null) || secret=''
    no_control "$secret" || return 1
    { printf 'url = "http://127.0.0.1:%s/%s"\n' "$port" "$endpoint"; [ -z "$secret" ] || printf 'header = "Authorization: Bearer %s"\n' "$(quote_curl "$secret")"; } |
        curl -q --config - --noproxy '*' --fail --silent --connect-timeout 2 --max-time 4 2>/dev/null
}
healthy() {
    local p1 p2 version
    p1=$(core_pid) || return 1
    version=$(api_get version | jsonfilter -e '@.version' 2>/dev/null) || return 1
    [ -n "$version" ] || return 1
    sleep 3
    p2=$(core_pid) || return 1
    [ "$p1" = "$p2" ] || return 1
    version=$(api_get version | jsonfilter -e '@.version' 2>/dev/null) && [ -n "$version" ]
}
wait_health() { local n=0; while [ "$n" -lt 8 ]; do healthy && return 0; n=$((n+1)); sleep 2; done; return 1; }
status() {
    say "===== Hoya sb $VERSION ====="
    printf '系统：'; sed -n "s/^DISTRIB_RELEASE='\(.*\)'/\1/p" /etc/openwrt_release 2>/dev/null
    printf '架构：'; uname -m
    sing-box version 2>/dev/null | head -n 1
    printf 'Momo：'; "$INIT" status 2>/dev/null || :
    printf 'Momo 核心 PID：'; core_pid || say '未检测到'
    printf 'MosDNS：'; if [ -x /etc/init.d/mosdns ]; then /etc/init.d/mosdns status 2>/dev/null || :; else say '未安装'; fi
    if profile; then say "订阅：$ID（地址隐藏）"; ls -lh "$SUB" "$RUN"; fi
    printf 'Clash API：'; if api_get version | jsonfilter -e '@.version' 2>/dev/null | grep -q .; then say '正常'; else say '未确认'; fi
    say '存储：'; df -h /overlay /tmp 2>/dev/null
}
checks() {
    profile || return 1
    if check_file "$SUB" && check_file "$RUN"; then say '[通过] 订阅及运行配置检查'; else fail '至少一份配置检查未通过（未输出敏感详情）'; return 1; fi
}
# UTC offset-aware timestamp parsing; works with BusyBox awk without mktime.
# Scan only the existing core log, never imply retained logs cover an entire window.
log_stats() {
    local file="$1" seconds="$2" now="$3"
    LC_ALL=C awk -v seconds="$seconds" -v now="$now" '
    function leap(y){return y%4==0 && (y%100!=0 || y%400==0)}
    function epoch(z,d,t, a,b,y,m,day,h,mi,ss,days,i,off,zh,zm,lim){
        if(z !~ /^[+-][0-9][0-9][0-9][0-9]$/ || length(d)!=10 || length(t)!=8) return -1
        if(d !~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ || t !~ /^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]$/) return -1
        split(d,a,"-");split(t,b,":");y=a[1]+0;m=a[2]+0;day=a[3]+0;h=b[1]+0;mi=b[2]+0;ss=b[3]+0
        zh=substr(z,2,2)+0;zm=substr(z,4,2)+0
        if(y<1970 || y>2199 || m<1 || m>12 || h>23 || mi>59 || ss>59 || zh>23 || zm>59) return -1
        lim=md[m]+(m==2 && leap(y));if(day<1 || day>lim)return -1
        days=365*(y-1970)+int((y-1)/4)-int(1969/4)-int((y-1)/100)+int(1969/100)+int((y-1)/400)-int(1969/400)
        for(i=1;i<m;i++)days+=md[i]+(i==2 && leap(y))
        off=(zh*60+zm)*60;if(substr(z,1,1)=="-")off=-off
        return (days+day-1)*86400+h*3600+mi*60+ss-off
    }
    function top(kind,arr, i,k,best,n){
        for(i=1;i<=10;i++){best="";n=0;for(k in arr) if(arr[k]>n || (arr[k]==n && n>0 && k<best)){best=k;n=arr[k]}
            if(!n)break;print kind "|" n "|" best;delete arr[best]}
    }
    BEGIN{split("31 28 31 30 31 30 31 31 30 31 30 31",md," ");cut=now-seconds;first=-1;last=-1}
    {
        ts=epoch($1,$2,$3);if(ts<0){bad++;next}if(ts>now){future++;next}
        if(first<0 || ts<first)first=ts;if(last<0 || ts>last)last=ts
        if(ts<cut || ts>now)next
        rows++;level=$4;if(level!="ERROR" && level!="WARN" && level!="FATAL")next
        if(level=="ERROR")e++;else if(level=="WARN")w++;else f++
        msg=tolower($0);is_tmo=(msg~/timeout|deadline exceeded/)
        if(is_tmo)tmo++;if(msg~/dns|lookup|resolve/)dns++;if(msg~/tls|certificate|handshake/)tls++
        if(msg~/operation was canceled|context canceled|context cancelled/)cancel++
        if(msg~/connection refused|connection reset/)reset++
        if(!is_tmo)next
        # Only explicit outbound tags and dial tcp IP:port, not target websites or credentials.
        pos=index($0,"using outbound/");if(!pos)next
        part=substr($0,pos+length("using outbound/"));br=index(part,"[");if(!br)next
        typ=substr(part,1,br-1);if(typ=="direct" || typ=="block" || typ=="dns")next
        part=substr(part,br+1);stop=index(part,"]: ");if(!stop)next
        tag=substr(part,1,stop-1);gsub(/[|[:cntrl:]]/,"?",tag);if(length(tag)>0)nodes[tag]++
        part=substr(part,stop+3);if(part !~ /^dial tcp /)next
        sub(/^dial tcp /,"",part);sub(/: .*/,"",part)
        if(part ~ /^[0-9.]+:[0-9]+$/ || part ~ /^\[[0-9a-fA-F:.]+\]:[0-9]+$/)ips[part]++
    }
    END{printf "summary|%d|%d|%d|%d|%d|%d|%d|%d|%d|%.0f|%.0f|%d|%d\n",rows,e,w,f,tmo,dns,tls,cancel,reset,first,last,bad,future;top("node",nodes);top("ip",ips)}' "$file"
}
# Capture a fixed-size prefix before selecting the cutoff. New log writes cannot race the scan.
log_snapshot() {
    local size inode
    [ -r "$CORELOG" ] || return 1
    inode=$(ls -id "$CORELOG" | awk '{print $1}')
    [ -n "$inode" ] || return 1
    size=$(wc -c < "$CORELOG") || return 1
    case "$size" in ''|*[!0-9]*) return 1;; esac
    [ "$size" -le 33554432 ] || { fail '核心日志超过 32 MiB；为保护路由器内存，暂停统计'; return 1; }
    head -c "$size" "$CORELOG" > "$1" || return 1
    [ "$(wc -c < "$1")" -eq "$size" ] && [ "$(ls -id "$CORELOG" | awk '{print $1}')" = "$inode" ] || { fail '日志截取期间发生轮转，建议重试'; return 1; }
}
log_window() {
    case "$1" in 5m) say 300;; 1h) say 3600;; 24h) say 86400;; *) return 1;; esac
}
log_show() (
    local window="$1" secs now stats kind n label rows e w f tmo dns tls cancel reset first last bad future
    secs=$(log_window "$window") || exit 2
    now=$3
    case "$now" in ''|*[!0-9]*) exit 1;; esac
    stats=$(log_stats "$2" "$secs" "$now") || { fail '日志读取或统计失败'; exit 1; }
    IFS='|' read -r kind rows e w f tmo dns tls cancel reset first last bad future <<EOF
$stats
EOF
    [ "$kind" = summary ] || exit 1
    say "===== 最近 $window（当前保留日志） ====="
    say "有效日志行 $rows；ERROR $e / WARN $w / FATAL $f"
    say "超时 $tmo / DNS $dns / TLS $tls / 取消 $cancel / 拒绝或重置 $reset（类别可重叠）"
    if [ "$first" -lt 0 ]; then say '无可解析时间戳，不能判断本时段是否正常';
    else
        say "现存日志时间范围（本地时间）：$(date -d "@$first" '+%F %T %z' 2>/dev/null || say "epoch $first") ～ $(date -d "@$last" '+%F %T %z' 2>/dev/null || say "epoch $last")"
        [ "$first" -le "$((now-secs))" ] || say '[提示] 日志起点晚于窗口起点，统计仅覆盖部分时段。'
    fi
    [ "$((bad+future))" -eq 0 ] || say "未纳入统计：无法解析 $bad 行，未来时间 $future 行"
    say '超时节点排行（最多10项，仅明确代理出站）：'
    printf '%s\n' "$stats" | awk -F '|' '$1=="node"{printf "  %s 次  %s\n",$2,$3;n++} END{if(!n) print "  无可归类记录"}'
    say '超时入口 IP:端口排行（最多10项，仅明确 dial tcp）：'
    printf '%s\n' "$stats" | awk -F '|' '$1=="ip"{printf "  %s 次  %s\n",$2,$3;n++} END{if(!n) print "  无可归类记录"}'
    say '计数为日志事件，不等于独立故障或失败率；日志清理/轮转可能造成缺失。'
)
errors() (
    local d now
    d=$(mktemp -d /tmp/sb.logs.XXXXXX) || exit 1
    trap 'rm -rf "$d"' EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    log_snapshot "$d/log" || { fail '无法截取日志'; exit 1; }
    now=$(date +%s) || exit 1
    case "${1:-1h}" in
        5m|1h|24h) log_show "${1:-1h}" "$d/log" "$now";;
        all) log_show 5m "$d/log" "$now" && log_show 1h "$d/log" "$now" && log_show 24h "$d/log" "$now";;
        *) fail '用法：sb errors [5m|1h|24h|all]'; exit 2;;
    esac
)

node_status() {
    local response
    response=$(api_get proxies) || { fail 'Clash API 不可用'; return 1; }
    say '当前选择器及 URLTest 出口（只读，不触发测速）：'
    printf '%s\n' "$response" | jsonfilter -e '@.proxies.*' 2>/dev/null | while IFS= read -r obj; do
        local typ name now
        typ=$(printf '%s' "$obj" | jsonfilter -e '@.type' 2>/dev/null) || continue
        case "$typ" in Selector|URLTest|UrlTest) ;; *) continue;; esac
        name=$(printf '%s' "$obj" | jsonfilter -e '@.name' 2>/dev/null) || continue
        now=$(printf '%s' "$obj" | jsonfilter -e '@.now' 2>/dev/null) || now=''
        printf '%s -> %s\n' "$name" "${now:-未确认}"
    done
    say '若无代理组输出，请使用 Momo 面板核实 API 格式。'
}
# 写入前检查实际 init 版本及系统状态，外部 LuCI/Cron 不共享锁。
preflight() {
    profile || return 1
    no_other_core || { fail '发现独立或重复核心'; return 1; }
    [ "$(get_hash "$INIT")" = "$EXPECTED" ] || { fail 'Momo init 版本与已核验版本不同，写操作暂停'; return 1; }
    [ "$(uci -q get momo.config.test_profile)" = 1 ] && [ "$(uci -q get momo.procd.fast_reload)" = 0 ] || { fail '配置检查或快速重载设置与核验环境不符'; return 1; }
    [ -z "$(uci changes momo 2>/dev/null)" ] || { fail 'Momo 有未提交的 UCI 修改'; return 1; }
    case "$(date +%H%M)" in 235[5-9]|115[5-9]|000[0-5]|120[0-5]) fail '临近现有 Momo 定时重启，请避开该时段'; return 1;; esac
    [ ! -L "$SUB" ] && [ ! -L "$RUN" ] || { fail '配置路径为符号链接'; return 1; }
}
# backup is staged in a private dir; name chosen automatically, no user paths.
make_backup() {
    local b
    b=$(mktemp -d "$BACKUPS/$(date +%Y%m%d-%H%M%S).XXXXXX") || return 1
    if cp "$SUB" "$b/subscription.json" && cp "$RUN" "$b/runtime.json" && printf '%s\n' "$ID" > "$b/profile.id" && chmod 600 "$b/"*; then
        say "$b"
    else rm -rf "$b"; return 1; fi
}
atomic_install() {
    local t
    t=$(mktemp "${SUB}.sb.XXXXXX") || return 1
    if cp "$1" "$t" && chmod 600 "$t" && mv -f "$t" "$SUB"; then return 0; fi
    rm -f "$t"; return 1
}
# Only operate on the subscription that was active when the transaction began.
unchanged() {
    [ "$(uci -q get momo.config.profile)" = "$PROFILE" ] &&
    [ "$(uci -q get momo.config.core_only)" = 1 ] &&
    [ -z "$(uci changes momo 2>/dev/null)" ] &&
    cmp -s "$SUB" "$1"
}
# Recovery uses the previously running, validated config, not a possibly stale download.
recover() {
    say '[回滚] 尝试恢复此前配置并重启 Momo。' >&2
    if ! unchanged "$WORK/new.json"; then
        fail "订阅或模式已被外部操作改变，停止自动回滚。备份：$B"; record '回滚冲突'; return 1
    fi
    if atomic_install "$B/subscription.json" && "$INIT" restart >/dev/null 2>&1 && wait_health && normalize "$RUN" "$WORK/restored.json" && cmp -s "$WORK/restored.json" "$WORK/old.norm"; then
        say '[回滚成功] 旧配置已恢复，核心和 API 可用。' >&2; record '自动回滚成功'; return 0
    fi
    fail "自动回滚未通过验收。备份：$B"; record '自动回滚失败'; return 1
}
# Inventory uses actual server/server_port outbounds, not selector/group tags.
# Provider attribution follows the existing [provider] node naming convention.
subscription_inventory() (
    local cfg="$1" dest="$2" obj typ tag server port provider
    [ -s "$cfg" ] || exit 1
    jsonfilter -i "$cfg" -e '@.outbounds[*]' > "$dest.objects" 2>/dev/null || exit 1
    [ -s "$dest.objects" ] || exit 1
    : > "$dest"
    while IFS= read -r obj; do
        [ -n "$obj" ] || continue
        typ=$(printf '%s\n' "$obj" | jsonfilter -e '@.type' 2>/dev/null) || exit 1
        tag=$(printf '%s\n' "$obj" | jsonfilter -e '@.tag' 2>/dev/null) || tag=''
        case "$typ" in direct|block|dns|selector|urltest) continue;; esac
        server=$(printf '%s\n' "$obj" | jsonfilter -e '@.server' 2>/dev/null) || server=''
        port=$(printf '%s\n' "$obj" | jsonfilter -e '@.server_port' 2>/dev/null) || port=''
        [ -n "$server" ] && [ -n "$port" ] || continue
        case "$port" in *[!0-9]*) exit 1;; esac
        [ "$port" -ge 1 ] && [ "$port" -le 65535 ] && [ -n "$tag" ] && no_control "$tag" || exit 1
        provider='其他（无机场前缀）'
        case "$tag" in
            \[*\]*) provider=${tag%%]*}; provider=${provider#\[}; [ -n "$provider" ] || provider='其他（无机场前缀）';;
        esac
        case "$provider" in *'|'*) exit 1;; esac
        printf '%s\n' "$provider" >> "$dest" || exit 1
    done < "$dest.objects"
    rm -f "$dest.objects"
)
# Baseline is a private per-profile provider inventory, not a copy of subscription secrets.
baseline_path() {
    case "${ID:-}" in ''|*[!A-Za-z0-9_]*) return 1;; esac
    printf '%s/baseline.%s\n' "$BASE" "$ID"
}
baseline_validate() {
    [ -f "$1" ] && [ ! -L "$1" ] && [ -s "$1" ] &&
    awk 'length($0)==0 || /[|[:cntrl:]]/{bad=1} END{exit (bad || NR==0 || NR>100000)}' "$1"
}
baseline_compare() {
    baseline_validate "$1" || { fail '持久基准无效，拒绝更新；请核实 sb baseline-show'; return 1; }
    awk -v base="$1" '
      FILENAME==base{a[$0]++;na++;next}{b[$0]++;nb++}
      END{
        printf "持久基准：%d → %d 个节点\n",na,nb
        for(k in a){printf "  %s: %d → %d\n",k,a[k],b[k]+0;if(k!="其他（无机场前缀）"&&!b[k]){printf "[高风险] 基准机场缺失：%s\n",k;loss=1}}
        if(na>0&&(na-nb)*100>=na*20){printf "[高风险] 较持久基准减少 %.1f%%\n",(na-nb)*100/na;loss=1}
        if(loss)exit 3
      }' "$1" "$2"
}
baseline_show() (
    profile || exit 1
    local p d rc
    p=$(baseline_path) || exit 1
    if [ ! -e "$p" ] && [ ! -L "$p" ]; then say '尚未建立持久基准；使用 sb baseline-set current 或指定历史备份。'; exit 0; fi
    baseline_validate "$p" || { fail '持久基准文件无效'; exit 1; }
    d=$(mktemp -d /tmp/sb.base.XXXXXX) || exit 1; trap 'rm -rf "$d"' EXIT
    subscription_inventory "$SUB" "$d/current" || exit 1
    baseline_compare "$p" "$d/current"; rc=$?; exit "$rc"
)
baseline_set() (
    private_dir && profile || exit 1
    exec 9>"$LOCK" || exit 1; flock -n 9 || { fail '其他 sb 写操作正在执行'; exit 1; }
    local source="${1:-}" p d cfg
    p=$(baseline_path) || exit 1
    [ ! -L "$p" ] || { fail '基准路径为符号链接'; exit 1; }
    case "$source" in
        current) cfg=$SUB;;
        ''|*[!A-Za-z0-9._-]*|.*) fail '用法：sb baseline-set current 或备份名称'; exit 2;;
        *) d=$BACKUPS/$source; [ -d "$d" ] && [ ! -L "$d" ] && [ "$(cat "$d/profile.id" 2>/dev/null)" = "$ID" ] || { fail '备份不存在或订阅 ID 不匹配'; exit 1; }; cfg=$d/subscription.json;;
    esac
    [ -s "$cfg" ] && [ ! -L "$cfg" ] || exit 1
    d=$(mktemp -d "$BASE/.baseline.XXXXXX") || exit 1; trap 'rm -rf "$d"' EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    cp "$cfg" "$d/source.json" && check_file "$d/source.json" && subscription_inventory "$d/source.json" "$d/inventory" && baseline_validate "$d/inventory" || { fail '基准配置或节点清单无效'; exit 1; }
    say "基准来源：$source；节点数：$(wc -l < "$d/inventory")"
    LC_ALL=C sort "$d/inventory" | uniq -c
    if [ -e "$p" ]; then say '[注意] 将替换已有持久基准；更新订阅不会自动降低基准。'; fi
    confirm '建立上述持久基准？只保存机场清单，不修改 Momo' || exit 0
    [ "$(uci -q get momo.config.profile)" = "$PROFILE" ] && cmp -s "$cfg" "$d/source.json" && [ ! -L "$p" ] || { fail '配置来源已变化'; exit 1; }
    chmod 600 "$d/inventory" && mv -f "$d/inventory" "$p" || exit 1
    record "持久订阅基准已设置：$ID，来源 $source"; say '[成功] 持久基准已保存。'
)
# Returns 0 normal, 3 high risk (explicit override possible), 1 invalid/zero nodes.
subscription_guard() (
    local a="$1" b="$2" d result p brc
    d=$(mktemp -d /tmp/sb.inventory.XXXXXX) || exit 1
    trap 'rm -rf "$d"' EXIT
    subscription_inventory "$a" "$d/old" && subscription_inventory "$b" "$d/new" || { fail '无法可靠统计代理节点，拒绝应用'; exit 1; }
    awk -v old="$d/old" '
        FILENAME==old{a[$0]++;na++;next}{b[$0]++;nb++}
        END{
            printf "实际代理节点：%d → %d（不含代理组）\n",na,nb
            for(k in a){printf "  %s: %d → %d\n",k,a[k],b[k]+0;if(k!="其他（无机场前缀）" && !b[k]){printf "[高风险] 整个机场消失：%s\n",k;loss=1}}
            for(k in b)if(!(k in a))printf "  %s: 0 → %d\n",k,b[k]
            if(nb==0){print "[拒绝] 候选配置没有可识别的代理节点";exit 1}
            if(na>0 && (na-nb)*100>=na*20){printf "[高风险] 节点减少 %.1f%%（阈值 20%%）\n",(na-nb)*100/na;loss=1}
            if(loss)exit 3
        }' "$d/old" "$d/new"
    result=$?
    [ "$result" -eq 0 ] || [ "$result" -eq 3 ] || exit 1
    if p=$(baseline_path); then
        if [ -e "$p" ] || [ -L "$p" ]; then
            baseline_compare "$p" "$d/new"; brc=$?
            case "$brc" in 0) :;; 3) result=3;; *) exit 1;; esac
        else say '[提示] 尚未设置持久基准，仅与当前订阅比较。'; fi
    fi
    exit "$result"
)
subscription_authorize() {
    local guard_rc allow
    subscription_guard "$1" "$2"; guard_rc=$?
    case "$guard_rc" in
        0) return 0;;
        3) record '订阅保护：候选节点缩减或机场消失'
           say '[默认拒绝] 建议检查 Sub-Store 或稍后重新下载；旧配置未修改。'
           printf '只有确认是主动调整时才输入 ALLOW-LOSS 继续（其他输入取消）：'
           IFS= read -r allow && [ "$allow" = ALLOW-LOSS ] || { say '已拦截，未应用。'; return 3; }
           record '订阅保护：用户明确授权缩减'; return 0;;
        *) record '订阅保护：候选统计失败或零节点'; return 1;;
    esac
}
subscription_preview() (
    profile || exit 1
    local d rc
    d=$(mktemp -d /tmp/sb.preview.XXXXXX) || exit 1
    trap 'rm -rf "$d"' EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    cp "$SUB" "$d/old.json" && check_file "$d/old.json" || { fail '无法读取或校验当前订阅'; exit 1; }
    say '只下载并校验候选订阅，不应用、不重启。'
    fetch "$d/new.json" && check_file "$d/new.json" || { fail '候选配置下载或校验失败'; exit 1; }
    unchanged "$d/old.json" || { fail '预览期间当前订阅变化，请重新检查'; exit 1; }
    config_diff "$d/old.json" "$d/new.json" || exit 1
    subscription_guard "$d/old.json" "$d/new.json"; rc=$?
    case "$rc" in 0) say '[通过] 未发现节点大幅减少或整机场消失';; 3) say '[拦截预览] 正常更新需额外授权；未修改任何配置';; *) fail '候选不符合订阅保护条件';; esac
    exit "$rc"
)
transaction() (
    AUTO=0; AUTO_STAGE=preflight-failed; WORK=''; PENDING=0; B=''
    [ "$1" != auto-update ] || AUTO=1
    trap 'rc=$?; trap - EXIT HUP INT TERM
        if [ "$PENDING" = 1 ]; then
            if { [ "$AUTO" = 0 ] || schedule_local; } && recover && { [ "$AUTO" = 0 ] || proxy_wait; }; then
                if [ "$AUTO" = 1 ]; then
                    AUTO_STAGE=rollback-succeeded
                    rm -f "$B/scheduled.pending" || { AUTO_STAGE=marker-cleanup-failed; rc=1; }
                fi
            else
                rc=1
                [ "$AUTO" = 0 ] || AUTO_STAGE=rollback-failed
            fi
        fi
        if [ -n "$WORK" ]; then rm -rf "$WORK"; fi
        if [ "$AUTO" = 1 ]; then schedule_log_result "$AUTO_STAGE" "$rc"; fi
        exit "$rc"' EXIT
    trap 'exit 129' HUP
    trap 'exit 130' INT
    trap 'exit 143' TERM
    private_dir || exit 1
    [ ! -L "$LOCK" ] || exit 1
    exec 9>>"$LOCK" || exit 1
    flock -n 9 || { AUTO_STAGE=busy; fail '已有 sb 写操作运行'; exit 1; }
    WORK=$(mktemp -d /tmp/sb.XXXXXX) || exit 1
    preflight || exit 1
    if [ "$AUTO" = 1 ]; then
        AUTO_STAGE=policy-rejected
        schedule_ready "${2:-}" "$WORK/cron" || exit 1
        AUTO_STAGE=preflight-failed
    fi
    # Baseline verified before any change. Fail closed if API or configuration mismatch.
    healthy || { fail '当前核心/API 未通过基线验收；先排查，不自动修改'; exit 1; }
    check_file "$SUB" && check_file "$RUN" || { fail '现有配置校验失败'; exit 1; }
    normalize "$SUB" "$WORK/old.norm" && normalize "$RUN" "$WORK/run.norm" && cmp -s "$WORK/old.norm" "$WORK/run.norm" || { fail '现有订阅与运行配置不一致；先在 Momo 核实，不覆盖'; exit 1; }
    ORIGINAL_PROFILE=$PROFILE
    cp "$SUB" "$WORK/old.raw" && normalize "$WORK/old.raw" "$WORK/old.recheck" && cmp -s "$WORK/old.recheck" "$WORK/old.norm" || { fail '订阅读取期间发生变化'; exit 1; }
    if [ "$1" = update ] || [ "$AUTO" = 1 ]; then
        AUTO_STAGE=download-failed
        say '下载当前 Momo 订阅到私有临时文件……'
        fetch "$WORK/new.json" || exit 1
    else
        # Historical ID must match; restore does not overwrite UCI or entire Momo tree.
        name=$2
        case "$name" in ''|*[!A-Za-z0-9._-]*|.*) fail '备份名称不合法'; exit 1;; esac
        src=$BACKUPS/$name
        [ -d "$src" ] && [ ! -L "$src" ] && [ "$(cat "$src/profile.id" 2>/dev/null)" = "$ID" ] && [ -s "$src/subscription.json" ] || { fail '备份不存在或订阅 ID 不匹配'; exit 1; }
        cp "$src/subscription.json" "$WORK/new.json" || exit 1
    fi
    AUTO_STAGE=validation-failed
    check_file "$WORK/new.json" && normalize "$WORK/new.json" "$WORK/new.norm" || { fail '候选配置未通过内核校验，旧文件未修改'; record '候选校验失败'; exit 1; }
    # Reject candidate without expected TUN/proxy API; preserve current controller and inbound list shape.
    oldapi=$(jsonfilter -i "$RUN" -e '@.experimental.clash_api.external_controller' 2>/dev/null)
    newapi=$(jsonfilter -i "$WORK/new.json" -e '@.experimental.clash_api.external_controller' 2>/dev/null)
    [ -n "$oldapi" ] && [ "$oldapi" = "$newapi" ] || { fail '候选 API 监听地址变更，需人工审查'; exit 1; }
    for key in type tag listen listen_port interface_name; do
        jsonfilter -i "$WORK/run.norm" -e "@.inbounds[*].$key" > "$WORK/in.old" 2>/dev/null || :
        jsonfilter -i "$WORK/new.norm" -e "@.inbounds[*].$key" > "$WORK/in.new" 2>/dev/null || :
        cmp -s "$WORK/in.old" "$WORK/in.new" || { fail '候选入站结构变更，需人工审查'; exit 1; }
    done
    if [ "$AUTO" = 1 ]; then
        # Complete inbound/API shape check in unattended mode (normalized JSON).
        for key in '@.inbounds[*]' '@.experimental.clash_api'; do
            jsonfilter -i "$WORK/run.norm" -e "$key" > "$WORK/shape.old" 2>/dev/null &&
            jsonfilter -i "$WORK/new.norm" -e "$key" > "$WORK/shape.new" 2>/dev/null &&
            [ -s "$WORK/shape.old" ] && cmp -s "$WORK/shape.old" "$WORK/shape.new" ||
                { fail '自动更新不允许变更入站或 Clash API 完整定义'; exit 1; }
        done
        AUTO_STAGE=inventory-rejected
        schedule_inventory_guard "$WORK/old.raw" "$WORK/new.json" || exit $?
    fi
    if cmp -s "$WORK/old.norm" "$WORK/new.norm"; then
        AUTO_STAGE=no-change
        if [ "$1" = update ]; then subscription_guard "$WORK/old.raw" "$WORK/new.json" || { rc=$?; say '[未应用] 配置无变化，但订阅保护未通过。'; exit "$rc"; }; fi
        say '[正常] 配置无变化，跳过重启。'; record '配置无变化'; exit 0
    fi
    config_diff "$WORK/old.raw" "$WORK/new.json" || exit 1
    if [ "$1" = update ]; then
        subscription_authorize "$WORK/old.raw" "$WORK/new.json" || exit $?
    fi
    if [ "$AUTO" = 0 ]; then
        say "[通过] 候选配置检查。确认后将先创建本地备份。"
        confirm '应用配置将短暂中断本设备代理；确认未在 LuCI 更新且无其他维护操作' || { say '已取消，未应用。'; exit 0; }
    else
        AUTO_STAGE=proxy-baseline-failed
        proxy_wait || { fail '当前 Mixed 代理样本不可用，不自动更换配置'; exit 1; }
    fi
    AUTO_STAGE=external-change
    preflight && [ "$PROFILE" = "$ORIGINAL_PROFILE" ] && unchanged "$WORK/old.raw" && normalize "$RUN" "$WORK/recheck.norm" && cmp -s "$WORK/recheck.norm" "$WORK/old.norm" || { fail '外部配置发生变化，取消'; exit 1; }
    if [ "$AUTO" = 1 ]; then
        AUTO_STAGE=policy-rejected
        schedule_ready "${2:-}" "$WORK/cron" || exit 1
    fi
    AUTO_STAGE=backup-failed
    B=$(make_backup) || { fail '备份失败'; exit 1; }
    say "备份：${B##*/}"
    if [ "$AUTO" = 1 ]; then
        # Marker survives unclean shutdown and protects this backup from pruning.
        printf 'pending\n' > "$B/scheduled.pending" || exit 1
    fi
    AUTO_STAGE=install-failed
    # Save recovery record before installing; signal recovery trap active after atomic rename.
    PENDING=1
    if ! atomic_install "$WORK/new.json"; then PENDING=0; [ "$AUTO" = 0 ] || rm -f "$B/scheduled.pending"; fail '替换失败'; exit 1; fi
    AUTO_STAGE=apply-failed
    if "$INIT" restart >/dev/null 2>&1 && wait_health && normalize "$RUN" "$WORK/applied.json" && cmp -s "$WORK/applied.json" "$WORK/new.norm" && unchanged "$WORK/new.json" &&
        { [ "$AUTO" = 0 ] || { schedule_local && proxy_wait && unchanged "$WORK/new.json"; }; }; then
        PENDING=0
        if [ "$AUTO" = 1 ]; then
            AUTO_STAGE=marker-cleanup-failed
            rm -f "$B/scheduled.pending" || exit 1
        fi
        AUTO_STAGE=updated; chmod 600 "$SUB" "$RUN" || :; record "$1 成功，备份 ${B##*/}"; say '[成功] 新配置已加载，核心和 API 验收通过。请继续实际业务验证。'; exit 0
    fi
    fail '新配置未通过启动或内容验收'; exit 1
)
backup_only() (
    private_dir && profile || exit 1
    exec 9>"$LOCK" || exit 1
    flock -n 9 || { fail '已有 sb 写操作运行'; exit 1; }
    make_backup
)
list_backups() { local b; for b in "$BACKUPS"/*; do [ -d "$b" ] && [ ! -L "$b" ] || continue; say "${b##*/}  订阅ID：$(cat "$b/profile.id" 2>/dev/null)"; done; }
# Service ownership: only cgroup-confirmed sing-box processes belong to Momo.
standalone=/etc/init.d/sing-box
proc_list() {
    local p cg kind
    for p in /proc/[0-9]*; do
        [ "$(cat "$p/comm" 2>/dev/null)" = sing-box ] || continue
        cg=$(cat "$p/cgroup" 2>/dev/null) || continue
        case "$cg" in */services/momo/*) kind=momo;; */services/sing-box/*) kind=standalone;; *) kind=unknown;; esac
        printf '%s %s\n' "${p##*/}" "$kind"
    done
}
core_pid() { proc_list | awk '$2=="momo" {p=$1;n++} END {if(n==1) print p; else exit 1}'; }
core_identity() {
    local p t
    p=$(core_pid) || return 1
    t=$(sed 's/.*) //' "/proc/$p/stat" 2>/dev/null | awk '{print $20}')
    [ -n "$t" ] || return 1
    printf '%s:%s\n' "$p" "$t"
}
conflicts() {
    local ps flag boot
    ps=$(proc_list)
    flag=$(uci -q get sing-box.main.enabled 2>/dev/null) || flag=unknown
    boot=关闭; "$standalone" enabled >/dev/null 2>&1 && boot=开启
    say '===== 服务冲突检查 ====='
    printf '独立 sing-box：'; "$standalone" status 2>/dev/null || :
    say "独立服务自启：$boot；UCI enabled：$flag"
    say 'PID / 所属服务：'; printf '%s\n' "${ps:-无核心进程}"
    if printf '%s\n' "$ps" | grep -Eq ' (standalone|unknown)$' || [ "$(printf '%s\n' "$ps" | grep -c ' momo$')" -gt 1 ]; then
        fail '发现非 Momo 或重复核心进程；请检查归属，不自动杀进程'; return 1
    fi
    if [ "$boot" != 关闭 ] || [ "$flag" != 0 ]; then
        say '[警告] 独立服务仍存在启用风险；可执行 sb conflict-fix。'; return 1
    fi
    say '[通过] 未发现独立服务启用或多核心冲突。'
}
no_other_core() {
    local p
    p=$(proc_list)
    ! printf '%s\n' "$p" | grep -Eq ' (standalone|unknown)$' &&
    [ "$(printf '%s\n' "$p" | grep -c ' momo$')" -le 1 ]
}
service_guard() {
    [ "$(get_hash "$INIT")" = "$EXPECTED" ] || { fail 'Momo init 版本变化，暂停写操作'; return 1; }
    [ "$(uci -q get momo.config.core_only)" = 1 ] || { fail '不是仅核心模式'; return 1; }
    [ -z "$(uci changes momo 2>/dev/null)" ] && [ -z "$(uci changes sing-box 2>/dev/null)" ] || { fail '存在未提交 UCI 修改'; return 1; }
    case "$(date +%H%M)" in 235[5-9]|115[5-9]|000[0-5]|120[0-5]) fail '临近 Momo 定时重启，请稍后操作'; return 1;; esac
    no_other_core || { fail '存在独立、未知或重复核心，停止服务操作'; return 1; }
}
conflict_fix() (
    private_dir || exit 1; exec 9>"$LOCK" || exit 1; flock -n 9 || { fail '其他 sb 写操作正在执行'; exit 1; }
    service_guard || exit 1
    [ -x "$standalone" ] && [ -f /etc/config/sing-box ] || { fail '独立服务配置不存在'; exit 1; }
    case "$(uci -q get sing-box.main.enabled)" in 0|1) ;; *) fail '独立服务 UCI 结构不符合预期'; exit 1;; esac
    conflicts && exit 0
    confirm '仅关闭独立 sing-box 的 UCI 启用及开机自启；不停止 Momo，不杀进程' || exit 0
    service_guard || exit 1
    b=$(mktemp "$BASE/sing-box.uci.XXXXXX") || exit 1
    cp -p /etc/config/sing-box "$b" || exit 1; chmod 600 "$b" || exit 1
    if uci set sing-box.main.enabled=0 && uci commit sing-box && "$standalone" disable && conflicts; then
        record '已关闭独立 sing-box 启用'; say "[成功] 原 UCI 文件备份：$b"
    else fail "未通过验收，检查 UCI 和自启状态；备份：$b"; exit 1; fi
)
wait_stopped() {
    local i=0
    while [ "$i" -lt 15 ]; do
        [ -z "$(proc_list | awk '$2=="momo" {print $1}')" ] && no_other_core && return 0
        i=$((i+1)); sleep 1
    done
    return 1
}
wait_new_core() {
    local old="$1" new i=0
    while [ "$i" -lt 10 ]; do
        new=$(core_identity) || new=''
        if [ -n "$new" ] && [ "$new" != "$old" ] && no_other_core && healthy && [ "$(core_identity)" = "$new" ]; then
            say "[通过] 新核心 $new；Clash API 连续检查通过。"; return 0
        fi
        i=$((i+1)); sleep 2
    done
    return 1
}
service_action() (
    private_dir || exit 1; exec 9>"$LOCK" || exit 1; flock -n 9 || { fail '其他 sb 写操作正在执行'; exit 1; }
    service_guard || exit 1
    action=$1
    old=$(core_identity) || old=''
    case "$action" in
      stop) [ -n "$old" ] || { say 'Momo 已无运行核心'; exit 0; };;
      start|restart|reload|recover)
        [ "$(uci -q get sing-box.main.enabled)" = 0 ] && ! "$standalone" enabled >/dev/null 2>&1 || { fail '独立服务仍可启用，先执行 sb conflict-fix'; exit 1; }
        # Momo runs only the selected subscription; runtime file may be absent when stopped.
        p=$(uci -q get momo.config.profile); case "$p" in subscription:*) sid=${p#subscription:};; *) fail '不是订阅模式'; exit 1;; esac
        case "$sid" in ''|*[!A-Za-z0-9_]*) exit 1;; esac
        check_file "/etc/momo/subscriptions/$sid.json" || { fail '当前订阅内核校验失败'; exit 1; }
        if [ "$action" = start ] && [ -n "$old" ]; then healthy && { say 'Momo 已正常运行'; exit 0; }; fail 'Momo 已有进程但未通过验收，请使用 recover'; exit 1; fi;;
      *) exit 2;;
    esac
    confirm "执行 $action？代理可能中断；请确保不在 LuCI 或其他终端维护" || exit 0
    service_guard || exit 1
    case "$action" in
        stop) "$INIT" stop >/dev/null 2>&1 && wait_stopped && { record 'Momo 停止'; say '[成功] Momo 核心已退出'; exit 0; };;
        recover) "$INIT" stop >/dev/null 2>&1 && wait_stopped || { fail '停止后仍有核心或出现冲突；不强杀、不启动第二实例'; exit 1; }; "$INIT" start >/dev/null 2>&1 && wait_new_core "$old" && { record '分步恢复成功'; exit 0; };;
        start|restart|reload) "$INIT" "$action" >/dev/null 2>&1 && wait_new_core "$old" && { record "Momo $action 成功"; exit 0; };;
    esac
    record "Momo $action 验收失败"; fail '操作未通过；请查看 sb status、sb errors；不盲目重启或杀进程'; exit 1
)
service_restart() { service_action restart; }
# Official release metadata; never trust the older distro feed as upstream latest.
KDIR=$BASE/kernels
# BEGIN GITHUB TOKEN MODULE
# Local root-owned PAT; never export it, accept it as CLI arguments, or follow
# redirects with an Authorization header. Public assets remain unauthenticated.
github_token_file() { printf '%s\n' "$BASE/github_token"; }
github_token_valid() {
    case "$1" in ''|*[!A-Za-z0-9_]*) return 1;; esac
    [ "${#1}" -ge 20 ] && [ "${#1}" -le 255 ]
}
github_token_safe_file() {
    local meta uid
    [ ! -L "$BASE" ] && [ -d "$BASE" ] && [ -f "$1" ] && [ ! -L "$1" ] ||
        { fail 'Token 文件或数据目录类型异常（必须为普通文件，不能是符号链接）'; return 1; }
    uid=$(id -u) || return 1
    # Some minimal OpenWrt images omit the stat applet. Use portable numeric
    # long listing as a fail-closed fallback, never weaken owner/mode/link checks.
    meta=$(LC_ALL=C stat -c '%u:%a:%h' "$1" 2>/dev/null) || meta=''
    if [ -z "$meta" ]; then
        meta=$(LC_ALL=C ls -ldn "$1" 2>/dev/null | LC_ALL=C awk '
            NR==1 && $1=="-rw-------" && $2~/^[0-9]+$/ && $3~/^[0-9]+$/ {print $3 ":600:" $2}
            END{if(NR!=1)exit 1}') || meta=''
    fi
    [ "$meta" = "$uid:600:1" ] ||
        { fail 'Token 文件所有者、600 权限或硬链接数量检查未通过（或系统无法读取文件属性）'; return 1; }
}
github_token_read() {
    # Called only in a tracing-disabled subshell. No stdout.
    local lines bytes
    github_token_safe_file "$1" || return 1
    lines=$(wc -l < "$1") && bytes=$(wc -c < "$1") ||
        { fail '无法读取 Token 文件长度'; return 1; }
    [ "$lines" -eq 1 ] && [ "$bytes" -ge 21 ] && [ "$bytes" -le 256 ] ||
        { fail 'Token 文件必须为一行，且长度为 20 至 255 字符'; return 1; }
    IFS= read -r github_secret < "$1" && github_token_valid "$github_secret" ||
        { fail 'Token 内容格式异常（不显示原文）'; return 1; }
}
github_header() {
    awk -v key="$2" 'tolower($1)==key":" {v=$2;sub(/\r$/,"",v)} END{if(v~/^[0-9]+$/)print v}' "$1"
}
github_api_diagnostic() {
    local code="$1" headers="$2" left reset retry human
    left=$(github_header "$headers" x-ratelimit-remaining)
    reset=$(github_header "$headers" x-ratelimit-reset)
    retry=$(github_header "$headers" retry-after)
    case "$code" in
        401) fail 'GitHub Token 无效、已过期或已撤销；请重新配置 sb github-token set';;
        403|429)
            if [ "$left" = 0 ]; then
                human=''
                [ -z "$reset" ] || human=$(date -d "@$reset" '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null) || human=''
                fail "GitHub API 额度耗尽（HTTP $code）；恢复：${human:-${reset:-未知}}。未自动重复请求。"
                [ -n "$github_secret" ] || say '建议通过 sb github-token set 配置个人访问令牌。' >&2
            else
                fail "GitHub API 拒绝请求或触发次级限流（HTTP $code）${retry:+；Retry-After=$retry 秒}；请核实权限或稍后重试。"
            fi;;
        404) fail 'GitHub API HTTP 404：仓库、Release 或访问权限异常';;
        *) fail "GitHub API HTTP $code；未采用未经核实的版本信息";;
    esac
    return 1
}
github_api_request() {
    local rc=0
    api_code=$(
        { [ -z "$github_secret" ] || printf 'header = "Authorization: Bearer %s"\n' "$github_secret"; } |
        curl -q --config - "$@" --proto '=https' --silent \
            --connect-timeout 10 --max-time "$api_max" --max-filesize 16777216 \
            --header 'Accept: application/vnd.github+json' \
            --user-agent "MomoPilot/$VERSION" \
            --dump-header "$api_headers" --output "$api_out" --write-out '%{http_code}' "$api_url" 2>/dev/null
    ) || rc=$?
    case "$api_code" in [0-9][0-9][0-9]) :;; *) api_code=000;; esac
    return "$rc"
}
github_api() (
    set +x
    local api_url="$1" api_out="$2" api_max="$3" file="${4:-$(github_token_file)}"
    local github_secret='' api_headers api_code=000 port rc=0
    # Explicit origin and allowed endpoints; no authenticated redirects.
    case "$api_url" in
        https://api.github.com/rate_limit|https://api.github.com/repos/SagerNet/sing-box/releases/latest|https://api.github.com/repos/SagerNet/sing-box/releases/tags/v[0-9]*|https://api.github.com/repos/chinahhy/MomoPilot/releases/latest|https://api.github.com/repos/chinahhy/MomoPilot/releases/tags/sync-v[0-9]*-1) ;;
        *) fail '不允许的 GitHub API 地址'; exit 1;;
    esac
    if [ -e "$file" ] || [ -L "$file" ]; then
        github_token_read "$file" || { fail 'GitHub Token 文件格式或权限异常；未发送认证请求'; exit 1; }
    fi
    api_headers=$(mktemp /tmp/sb.github-headers.XXXXXX) || exit 1
    trap 'rm -f "$api_headers"' EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    github_api_request --noproxy '*' || rc=$?
    if [ "$rc" -eq 0 ] && [ "$api_code" = 200 ]; then exit 0; fi
    # Never retry authentication errors or rate limits via another route.
    if [ "$rc" -ne 0 ] || [ "$api_code" = 000 ] || [ "${api_code#5}" != "$api_code" ]; then
        port=$(jsonfilter -i "$RUN" -e '@.inbounds[@.type="mixed"].listen_port' 2>/dev/null | head -n 1)
        case "$port" in ''|*[!0-9]*) port=0;; esac
        if [ "$port" -ge 1 ] && [ "$port" -le 65535 ]; then
            : > "$api_headers"
            rc=0
            github_api_request --proxy "http://127.0.0.1:$port" --noproxy '' || rc=$?
            if [ "$rc" -eq 0 ] && [ "$api_code" = 200 ]; then exit 0; fi
        fi
    fi
    if [ "$rc" -ne 0 ] || [ "$api_code" = 000 ]; then
        fail "GitHub API 网络请求失败（curl rc=$rc，HTTP $api_code）；请检查出口、DNS 或 TLS。"
        exit 1
    fi
    github_api_diagnostic "$api_code" "$api_headers"
)
github_token_status() (
    set +x
    local file github_secret=''
    file=$(github_token_file)
    if [ ! -e "$file" ] && [ ! -L "$file" ]; then say 'GitHub Token：未配置（匿名访问）'; exit 0; fi
    github_token_read "$file" || { fail 'GitHub Token 文件格式或权限异常'; exit 1; }
    say '[通过] GitHub Token 本地配置检查（已配置，内容隐藏）'
)
github_token_verify() (
    set +x
    local file="$1" d limit remaining reset human
    d=$(mktemp -d /tmp/sb.github-test.XXXXXX) || exit 1
    trap 'rm -rf "$d"' EXIT
    github_api 'https://api.github.com/rate_limit' "$d/rate.json" 30 "$file" || exit 1
    limit=$(jsonfilter -i "$d/rate.json" -e '@.resources.core.limit' 2>/dev/null) || exit 1
    remaining=$(jsonfilter -i "$d/rate.json" -e '@.resources.core.remaining' 2>/dev/null) || exit 1
    reset=$(jsonfilter -i "$d/rate.json" -e '@.resources.core.reset' 2>/dev/null) || exit 1
    for v in "$limit" "$remaining" "$reset"; do case "$v" in ''|*[!0-9]*) fail 'GitHub API 额度响应异常'; exit 1;; esac; done
    [ "$limit" -gt 60 ] || { fail '未确认认证额度（仍为匿名或受限额度）；不保存候选 Token'; exit 1; }
    human=$(date -d "@$reset" '+%Y-%m-%d %H:%M:%S %z' 2>/dev/null) || human="$reset"
    say "[通过] GitHub Token 在线认证"
    say "API 剩余额度：$remaining / $limit"
    say "额度恢复时间：$human"
)
github_token_set() (
    set +x
    local file candidate='' tty='' github_secret=''
    [ -t 0 ] && [ -t 1 ] || { fail '请使用 SSH 交互终端（ssh -t）隐藏输入 Token；不接受命令行参数'; exit 1; }
    private_dir || exit 1
    [ ! -L "$LOCK" ] || exit 1
    exec 9>>"$LOCK" || exit 1
    flock -n 9 || { fail '其他 sb 写操作正在执行'; exit 1; }
    file=$(github_token_file)
    if [ -e "$file" ] || [ -L "$file" ]; then
        github_token_safe_file "$file" || { fail '现有 Token 文件权限或类型异常，拒绝覆盖'; exit 1; }
    fi
    command -v stty >/dev/null 2>&1 || { fail '缺少 stty，无法安全隐藏输入；请执行 apk add coreutils-stty 后重试'; exit 1; }
    tty=$(stty -g) || { fail '无法读取终端状态，未读取 Token'; exit 1; }
    trap '[ -z "$tty" ] || stty "$tty" 2>/dev/null; [ -z "$candidate" ] || rm -f "$candidate"' EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    say '请输入 GitHub Token（输入内容不回显）。'
    printf '粘贴后按回车验证；直接空回车取消：'
    stty -echo || exit 1
    IFS= read -r github_secret || exit 1
    stty "$tty" || exit 1
    tty=''
    printf '\n'
    [ -n "$github_secret" ] || { say '已取消；原设置保留。'; exit 0; }
    github_token_valid "$github_secret" || { fail 'Token 格式不符；原设置保留'; exit 1; }
    candidate=$(mktemp "$BASE/.github-token.XXXXXX") || exit 1
    printf '%s\n' "$github_secret" > "$candidate" && chmod 600 "$candidate" || exit 1
    unset github_secret
    github_token_verify "$candidate" || { fail '认证验证失败；原设置保留'; exit 1; }
    printf '认证成功，保存 Token？[YES 确认 / 空回车取消]：'
    IFS= read -r ans && [ "$ans" = YES ] || { say '已取消；原设置保留。'; exit 0; }
    if [ -e "$file" ] || [ -L "$file" ]; then github_token_safe_file "$file" || exit 1; fi
    mv -f "$candidate" "$file" || exit 1
    candidate=''
    say '[成功] GitHub Token 已保存；不重启 Momo，不修改订阅。'
)
github_token_clear() (
    set +x
    local file
    private_dir || exit 1
    [ ! -L "$LOCK" ] || exit 1
    exec 9>>"$LOCK" || exit 1
    flock -n 9 || { fail '其他 sb 写操作正在执行'; exit 1; }
    file=$(github_token_file)
    if [ ! -e "$file" ] && [ ! -L "$file" ]; then say '未配置 Token'; exit 0; fi
    github_token_safe_file "$file" || { fail 'Token 文件权限或类型异常，拒绝删除'; exit 1; }
    confirm '删除本机 Token，恢复匿名 API 访问？' || exit 0
    github_token_safe_file "$file" && rm -f "$file" || exit 1
    say '[成功] 已清除本机 Token；若需撤销令牌请在 GitHub 操作。'
)
github_token_dispatch() {
    [ "$#" -le 1 ] || { fail '禁止通过命令行参数传递 Token'; return 2; }
    case "${1:-status}" in
        status) github_token_status;;
        set) github_token_set;;
        test) github_token_status && { [ -f "$(github_token_file)" ] || { fail '请先配置 Token'; return 1; }; } && github_token_verify "$(github_token_file)";;
        clear) github_token_clear;;
        *) fail '用法：sb github-token status|set|test|clear'; return 2;;
    esac
}
# END GITHUB TOKEN MODULE
release_get() {
    # First try direct/system routing; optionally retry over the local Momo mixed port.
    local url="$1" out="$2" max="${3:-120}" port
    case "$url" in https://api.github.com/*) github_api "$url" "$out" "$max"; return $?;; esac
    if curl -q --noproxy '*' --proto '=https' --proto-redir '=https' --fail --silent --location --connect-timeout 10 --max-time "$max" --output "$out" "$url" 2>/dev/null; then return 0; fi
    port=$(jsonfilter -i "$RUN" -e '@.inbounds[@.type="mixed"].listen_port' 2>/dev/null | head -n 1)
    case "$port" in ''|*[!0-9]*) return 1;; esac
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
    curl -q --proxy "http://127.0.0.1:$port" --noproxy '' --proto '=https' --proto-redir '=https' --fail --silent --location --connect-timeout 10 --max-time "$max" --output "$out" "$url" 2>/dev/null
}
valid_version() { case "$1" in ''|*[!0-9.]*) return 1;; esac; printf '%s\n' "$1" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'; }
installed_version() { sing-box version 2>/dev/null | awk 'NR==1 && $1=="sing-box" && $2=="version" {print $3}'; }
latest_tag() {
    release_get 'https://api.github.com/repos/SagerNet/sing-box/releases/latest' "$1" 30 || return 1
    tag=$(jsonfilter -i "$1" -e '@.tag_name' 2>/dev/null) || return 1
    [ "$(jsonfilter -i "$1" -e '@.prerelease' 2>/dev/null)" = false ] || return 1
    [ "$(jsonfilter -i "$1" -e '@.draft' 2>/dev/null)" = false ] || return 1
    valid_version "${tag#v}" || return 1
    printf '%s\n' "${tag#v}"
}
kernel_info() { sing-box version; say '===== APK policy ====='; apk policy sing-box; say '===== installed package ====='; apk list --installed sing-box 2>/dev/null || :; }
# Both inputs are validated x.y.z releases. Compare numeric components.
version_cmp() {
    awk -v a="$1" -v b="$2" 'BEGIN {
        split(a,x,"."); split(b,y,".");
        for(i=1;i<=3;i++) {
            if(x[i]+0<y[i]+0){print -1;exit}
            if(x[i]+0>y[i]+0){print 1;exit}
        }
        print 0
    }'
}
# The Sync channel is opt-in through a locally pinned installation. Never
# relax the release/APK version grammar or infer trust from a version suffix.
sync_base() {
    local b="${1%-sync.*}" n="${1##*-sync.}"
    case "$n" in ''|0*|*[!0-9]*) return 1;; esac
    valid_version "$b" && [ "$1" = "$b-sync.$n" ] && say "$b"
}
sync_private() {
    [ -d "$1" ] && [ ! -L "$1" ] &&
    ls -ldn "$1" | awk 'NR==1 && $1=="drwx------" && $3==0 {ok=1} END{exit !ok}'
}
sync_hash() {
    [ -f "$1" ] && [ ! -L "$1" ] && [ "${#2}" -eq 64 ] &&
    [ "$(get_hash "$1")" = "$2" ]
}
sync_live() {
    local pid
    pid=$(core_pid) && [ -n "$pid" ] && [ "${#1}" = 64 ] &&
    [ "$(get_hash "/proc/$pid/exe")" = "$1" ] && [ "$(core_pid)" = "$pid" ]
}
sync_pin() {
    sync_private "$BASE" && sync_private "$1" &&
    [ ! -L "$1/version" ] && [ "$(cat "$1/version")" = "$2" ] &&
    [ ! -L "$1/candidate.sha256" ] && [ "$(cat "$1/candidate.sha256")" = "$3" ]
}
sync_current() {
    local b sha
    b=$(sync_base "$1") || return 1
    [ "$(pkg_db_version)" = "$b-r0" ] || return 1
    sha=$(cat "$BASE/sync-$b/candidate.sha256" 2>/dev/null) || return 1
    sync_pin "$BASE/sync-$b" "$1" "$sha" && sync_hash /usr/bin/sing-box "$sha"
}
sync_meta() {
    local tag="sync-v$1-1"
    valid_version "$1" &&
    release_get "https://api.github.com/repos/$SELF_REPO/releases/tags/$tag" "$2" 35 &&
    [ "$(jsonfilter -i "$2" -e '@.tag_name')" = "$tag" ] &&
    [ "$(jsonfilter -i "$2" -e '@.prerelease')" = true ] &&
    [ "$(jsonfilter -i "$2" -e '@.draft')" = false ]
}
sync_asset() {
    local info hash url size
    info=$(asset_info "$2" "$3")
    hash=$(printf '%s\n' "$info" | sed -n '1s/^sha256://p')
    url=$(printf '%s\n' "$info" | sed -n '2p')
    size=$(printf '%s\n' "$info" | sed -n '3p')
    case "$size" in ''|*[!0-9]*) return 1;; esac
    [ "$size" -gt 0 ] && [ "$size" -le "$5" ] &&
    [ "$url" = "https://github.com/$SELF_REPO/releases/download/sync-v$1-1/$3" ] &&
    [ "${#hash}" = 64 ] && (ulimit -f "$(($5 / 512 + 1))" && release_get "$url" "$4" 360) &&
    [ "$(wc -c < "$4")" -eq "$size" ] && sync_hash "$4" "$hash"
}
sync_fetch() {
    local v="$1" dir="$2" m="$2/manifest" name="MomoPilot-Sync-v$1-1" rev tags bytes hash
    sync_meta "$v" "$dir/sync.json" || { fail '未取得对应 Sync 发布信息，保留现有核心'; return 1; }
    sync_asset "$v" "$dir/sync.json" "$name.json" "$m" 16384 || return 1
    [ "$(jsonfilter -i "$m" -e '@.version')" = "$v-sync.1" ] &&
    [ "$(jsonfilter -i "$m" -e '@.platform')" = linux-amd64-musl ] || return 1
    rev=$(jsonfilter -i "$m" -e '@.revision') || return 1
    tags=$(jsonfilter -i "$m" -e '@.tags') || return 1
    bytes=$(jsonfilter -i "$m" -e '@.bytes') || return 1
    hash=$(jsonfilter -i "$m" -e '@.sha256') || return 1
    case "$rev" in *[!0-9a-f]*) return 1;; esac
    case "$bytes" in ''|*[!0-9]*) return 1;; esac
    [ "${#rev}" = 40 ] && [ "$bytes" -gt 0 ] && [ "$bytes" -lt 160000000 ] &&
    [ -n "$tags" ] && [ "$tags" = "$(sing-box version | sed -n 's/^Tags: //p')" ] ||
        { fail '构建信息或功能标签变化，需重新核验'; return 1; }
    say "正在验证 Sync $v 及其 GitHub 资产摘要……"
    sync_asset "$v" "$dir/sync.json" "$name-linux-amd64.gz" "$dir/core.gz" 80000000 &&
    (ulimit -f 320000 && gzip -dc "$dir/core.gz" > "$dir/candidate") &&
    [ "$(wc -c < "$dir/candidate")" -eq "$bytes" ] && sync_hash "$dir/candidate" "$hash" &&
    chmod 700 "$dir/candidate" && "$dir/candidate" version > "$dir/version.out" &&
    grep -Fxq "sing-box version $v-sync.1" "$dir/version.out" &&
    grep -Fxq "Revision: $rev" "$dir/version.out" &&
    grep -Fxq "Tags: $tags" "$dir/version.out" &&
    grep -Fxq 'CGO: enabled' "$dir/version.out" || return 1
    say "[通过] Sync $v-sync.1 SHA256 $hash"
}
sync_check() {
    local raw="$1" b latest
    b=$(sync_base "$raw") && sync_current "$raw" || { fail '当前定制核心 SHA256 或 APK 基线校验失败'; return 1; }
    latest=$(latest_tag "$t/release.json") && valid_version "$latest" || { fail '查询官方版本失败，未更新'; return 1; }
    say "当前定制核心：$raw，APK 基线：$b-r0，官方最新正式版：$latest"
    case "$(version_cmp "$b" "$latest")" in
        0) say '[正常] 已基于最新正式版，保留共享测速修复。';;
        1) say '当前基线更高，不自动降级。';;
        -1)
            if [ "$2" = prepare ]; then sync_run apply "$latest" "$raw"
            elif sync_meta "$latest" "$t/sync.json"; then say "[发现更新] 运行 sb kernel-update 预检 $latest-sync.1 并确认安装。"
            else fail "未查到匹配的 Sync 版本或 GitHub 请求失败，保留 $raw。"; return 2; fi;;
        *) return 1;;
    esac
}
# Read legacy checksum assignments as data only. Do not source or execute a
# device-specific controller. New snapshots carry both official release records.
sync_recovery() {
    local b="$1" d="$BASE/sync-$1" c="$BASE/sync-$1/control.sh" expected tool oldpkg newpkg
    valid_version "$b" && sync_private "$BASE" && sync_private "$d" || return 1
    if [ -f "$d/from" ] && [ ! -L "$d/from" ]; then
        PREV_RAW=$(cat "$d/from") || return 1
        PREV_BASE=$(sync_base "$PREV_RAW") || return 1
        expected=$(cat "$d/previous.sha256") && tool=$(cat "$d/sb.sha256") || return 1
        PREV_APK=$(pkg_path "$d" "$PREV_BASE")
        verify_saved_pkg "$d" "$PREV_BASE" && verify_saved_pkg "$d" "$b" || return 1
    else
        sync_hash "$c" "$(cat "$d/control.sha256" 2>/dev/null)" || return 1
        expected=$(sed -n 's/^OLD=//p' "$c")
        tool=$(sed -n 's/^OLD_SB=//p' "$c")
        oldpkg=$(sed -n 's/^OLD_PKG=//p' "$c")
        newpkg=$(sed -n 's/^NEW_PKG=//p' "$c")
        PREV_APK=$(sed -n 's/^OLD_APK=//p' "$c")
        case "$PREV_APK" in *..*) return 1;; "$KDIR"/*/sing-box_*_openwrt_x86_64.apk) :;; *) return 1;; esac
        PREV_BASE=${PREV_APK##*/sing-box_}; PREV_BASE=${PREV_BASE%_openwrt_x86_64.apk}
        valid_version "$PREV_BASE" && verify_saved_pkg "${PREV_APK%/*}" "$PREV_BASE" &&
        sync_hash "$PREV_APK" "$oldpkg" && sync_hash "$(pkg_path "$d" "$b")" "$newpkg" &&
        sync_hash "$d/previous" "$expected" || return 1
        PREV_RAW=$("$d/previous" version | awk 'NR==1 && $1=="sing-box" && $2=="version"{print $3}')
        [ "$(sync_base "$PREV_RAW")" = "$PREV_BASE" ] || return 1
    fi
    [ "$(version_cmp "$PREV_BASE" "$b")" = -1 ] && sync_hash "$d/previous" "$expected" &&
    sync_hash "$d/sb.previous" "$tool" || return 1
    PREV_HASH=$expected
}
# Persist a verified snapshot before the first disruptive action. A retry may
# reuse it only when both ends still match. Never replace an old snapshot.
sync_save() (
    local dest="$BASE/sync-$TO" stage v p
    if [ -e "$dest" ] || [ -L "$dest" ]; then
        sync_pin "$dest" "$NEWRAW" "$NEWHASH" || exit 1
        if [ "$mode" = apply ]; then
            sync_recovery "$TO" && [ "$PREV_RAW" = "$OLDRAW" ] && [ "$PREV_HASH" = "$OLDHASH" ] || exit 1
        fi
        exit 0
    fi
    stage=$(mktemp -d "$BASE/.sync.XXXXXX") || exit 1
    trap '[ -z "$stage" ] || rm -rf "$stage"' EXIT
    printf '%s\n' "$NEWRAW" > "$stage/version" && printf '%s\n' "$NEWHASH" > "$stage/candidate.sha256" || exit 1
    if [ "$mode" = apply ]; then
        for v in "$FROM" "$TO"; do
            p=$(pkg_path "$BASE/sync-$v" "$v")
            if sync_hash "$p" "$(get_hash "$(pkg_path "$KW" "$v")")" && link_cached "$p" "$(pkg_path "$stage" "$v")"; then :
            else cp "$(pkg_path "$KW" "$v")" "$stage/" || exit 1; fi
            cp "$KW/release-$v.json" "$stage/" && verify_saved_pkg "$stage" "$v" || exit 1
        done
        cp "$KW/manifest" "$stage/" &&
        cp /usr/bin/sing-box "$stage/previous" && chmod 700 "$stage/previous" &&
        cp "$SELF_PATH" "$stage/sb.previous" && printf '%s\n' "$OLDRAW" > "$stage/from" &&
        printf '%s\n' "$OLDHASH" > "$stage/previous.sha256" &&
        get_hash "$SELF_PATH" > "$stage/sb.sha256" &&
        sync_hash "$stage/previous" "$OLDHASH" &&
        sync_hash "$stage/sb.previous" "$(cat "$stage/sb.sha256")" || exit 1
    else
        # A rollback into a legacy installation may have no earlier snapshot.
        printf '%s\n' "$FROM" > "$stage/restored-from" || exit 1
    fi
    mv "$stage" "$dest" || exit 1
    stage=''
)
sync_install() {
    local src="$1" sha="$2" tmp
    tmp=$(mktemp /usr/bin/.sing-box.sync.XXXXXX) || return 1
    if cp "$src" "$tmp" && chmod 755 "$tmp" && sync_hash "$tmp" "$sha" &&
        mv -f "$tmp" /usr/bin/sing-box; then return 0; fi
    rm -f "$tmp"; return 1
}
sync_start() {
    sync_current "$2" && [ "$(installed_version)" = "$2" ] && standalone_disabled &&
    check_file "$SUB" && "$INIT" start >/dev/null 2>&1 && wait_new_core '' && kernel_accept "$1" "$2"
}
sync_restore() {
    local now
    say '[回退] 正在恢复原 APK 与原定制核心……' >&2
    unchanged "$KB/subscription.json" && no_other_core && sync_hash "$RESCUE" "$OLDHASH" &&
    sync_hash "$OLDAPK" "$OLDPKG" || return 1
    "$INIT" stop >/dev/null 2>&1 && wait_stopped || return 1
    now=$(pkg_db_version) || return 1
    if [ "$now" != "$FROM-r0" ]; then
        [ "$now" = "$TO-r0" ] && simulate_one "$OLDAPK" "$now" "$FROM-r0" "$KW/revert.sim" &&
        apk add --no-network --no-scripts --allow-untrusted "$OLDAPK" || return 1
    fi
    sync_install "$RESCUE" "$OLDHASH" && sync_start "$FROM" "$OLDRAW" || return 1
    record "Sync 已自动恢复 $OLDRAW，备份 $KB"
    say "[回退成功] $OLDRAW 及代理验收通过" >&2
}
sync_switch() (
    local KB RESCUE PENDING=0
    trap 'rc=$?; trap - EXIT; trap "" INT TERM HUP; if [ "$PENDING" = 1 ]; then
        sync_restore || { fail "自动恢复未通过，保留快照与配置备份 $KB"; record "Sync 回退失败 $OLDRAW $NEWRAW $KB"; }
        rc=1
    fi; exit "$rc"' EXIT
    trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
    local reserve=350000
    [ "$mode" != rollback ] || reserve=290000
    [ "$(df -Pk /overlay | awk 'NR==2{print $4}')" -gt "$reserve" ] || { fail "overlay 可用空间不足 $reserve KiB"; exit 1; }
    healthy && proxy_wait && normalize "$SUB" "$KW/base.norm" && normalize "$RUN" "$KW/run.norm" &&
    cmp -s "$KW/base.norm" "$KW/run.norm" || { fail '当前配置、服务或代理基线不通过'; exit 1; }
    KB=$(make_backup) && cp -p /etc/config/sing-box "$KB/standalone.uci" &&
    cp -p /etc/apk/world "$KB/apk.world" && sync_save || { fail '配置或定制快照备份失败'; exit 1; }
    if [ "$mode" = apply ]; then
        RESCUE="$BASE/sync-$TO/previous"
    else
        RESCUE="$BASE/sync-$FROM/rescue.$(basename "$KB")"
        cp /usr/bin/sing-box "$RESCUE" && chmod 700 "$RESCUE" &&
        printf '%s\n' "$OLDHASH" > "$RESCUE.sha256" || exit 1
    fi
    say "[通过] 备份 $KB，定制记录 $BASE/sync-$TO"
    preflight && service_guard && standalone_disabled && [ "$PROFILE" = "$ORIG_PROFILE" ] &&
    unchanged "$KB/subscription.json" && cmp -s "$KB/runtime.json" "$RUN" &&
    [ "$(get_hash "$SUB")" = "$SUBHASH" ] && [ "$(get_hash "$RUN")" = "$RUNHASH" ] &&
    sync_current "$OLDRAW" && sync_live "$OLDHASH" &&
    sync_hash "$RESCUE" "$OLDHASH" && sync_hash "$NEWBIN" "$NEWHASH" &&
    sync_hash "$OLDAPK" "$OLDPKG" && sync_hash "$NEWAPK" "$NEWPKG" &&
    [ "$(df -Pk /overlay | awk 'NR==2{print $4}')" -gt 200000 ] &&
    simulate_one "$NEWAPK" "$FROM-r0" "$TO-r0" "$KW/final.sim" ||
        { fail '切换前校验失败或剩余空间不足，未停服务'; exit 1; }
    trap '' INT TERM HUP
    PENDING=1
    "$INIT" stop >/dev/null 2>&1 && wait_stopped &&
    apk add --no-network --no-scripts --allow-untrusted "$NEWAPK" &&
    [ "$(pkg_db_version)" = "$TO-r0" ] && [ "$(installed_version)" = "$TO" ] &&
    sync_install "$NEWBIN" "$NEWHASH" && sync_start "$TO" "$NEWRAW" ||
        { fail '定制切换或运行验收未通过'; exit 1; }
    PENDING=0
    record "Sync 切换成功 $OLDRAW -> $NEWRAW，备份 $KB"
    say "[成功] $OLDRAW → $NEWRAW，运行核心、APK、配置、API 与代理探测通过。"
)
sync_run() (
    local mode="$1" TO="${2:-}" FROM OLDRAW NEWRAW NEWBIN OLDHASH NEWHASH OLDAPK NEWAPK OLDPKG NEWPKG
    local KW ORIG_PROFILE SUBHASH RUNHASH PREV_BASE PREV_RAW PREV_APK PREV_HASH
    [ "$(uname -m)" = x86_64 ] && sync_private "$BASE" && [ ! -L "$LOCK" ] || exit 1
    exec 9>>"$LOCK" || exit 1
    flock -n 9 || { fail '其他 sb 操作正在执行'; exit 1; }
    OLDRAW=$(installed_version); FROM=$(sync_base "$OLDRAW") && sync_current "$OLDRAW" &&
    [ "${3:-$OLDRAW}" = "$OLDRAW" ] && preflight && service_guard && standalone_disabled ||
        { fail '定制核心、软件包或服务基线检查失败'; exit 1; }
    OLDHASH=$(get_hash /usr/bin/sing-box)
    sync_live "$OLDHASH" || { fail '运行核心与磁盘不一致'; exit 1; }
    ORIG_PROFILE=$PROFILE; SUBHASH=$(get_hash "$SUB"); RUNHASH=$(get_hash "$RUN")
    KW=$(mktemp -d /tmp/sb.sync.XXXXXX) || exit 1
    trap 'rm -rf "$KW"' EXIT
    trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
    case "$mode" in
        rollback)
            sync_recovery "$FROM" || { fail '未找到已校验的上一份定制快照'; exit 1; }
            NEWRAW=$PREV_RAW; TO=$PREV_BASE; NEWAPK=$PREV_APK; NEWHASH=$PREV_HASH
            NEWBIN="$BASE/sync-$FROM/previous"; OLDAPK=$(pkg_path "$BASE/sync-$FROM" "$FROM");;
        preview|apply)
            [ -n "$TO" ] || TO=$(latest_tag "$KW/latest") || exit 1
            valid_version "$TO" || { fail '指定版本仅支持 x.y.z'; exit 1; }
            if [ "$mode" = apply ] || [ "$TO" != "$FROM" ]; then
                [ "$(version_cmp "$FROM" "$TO")" = -1 ] || { fail '拒绝降级或重装'; exit 1; }
            fi
            [ "$(df -Pk /tmp | awk 'NR==2{print $4}')" -gt 350000 ] || { fail '临时空间不足 350 MB'; exit 1; }
            sync_fetch "$TO" "$KW" || { fail '定制包下载或验证失败，保留原核心'; exit 1; }
            NEWRAW="$TO-sync.1"; NEWBIN="$KW/candidate"; NEWHASH=$(get_hash "$NEWBIN")
            OLDAPK=$(pkg_path "$KW" "$FROM"); NEWAPK=$(pkg_path "$KW" "$TO");;
        *) exit 2;;
    esac
    "$NEWBIN" -D "$RUNDIR" -c "$SUB" check >/dev/null 2>&1 &&
    "$NEWBIN" -D "$RUNDIR" -c "$RUN" check >/dev/null 2>&1 ||
        { fail '候选核心无法通过当前配置检查'; exit 1; }
    if [ "$TO" = "$FROM" ]; then
        [ "$NEWHASH" = "$OLDHASH" ] || { fail '同版本构建与当前核心摘要不同，未安装'; exit 1; }
        say '[通过] 发布资产、磁盘和运行核心一致，配置检查通过，未安装。'; exit 0
    fi
    if [ "$mode" != rollback ]; then
        prepare_pkg "$FROM" "$KW" && prepare_pkg "$TO" "$KW" &&
        verify_saved_pkg "$KW" "$FROM" && verify_saved_pkg "$KW" "$TO" || exit 1
    fi
    OLDPKG=$(get_hash "$OLDAPK"); NEWPKG=$(get_hash "$NEWAPK")
    simulate_one "$NEWAPK" "$FROM-r0" "$TO-r0" "$KW/change.sim" || exit 1
    if [ "$mode" = preview ]; then say '[通过] 定制升级预检完成，未安装。'; exit 0; fi
    confirm "定制核心 $OLDRAW → $NEWRAW，代理会短暂中断，保留现有 sb 工具。继续？" ||
        { say '已取消，核心保持不变。'; exit 0; }
    private_dir && sync_switch
)

kernel_check() (
    t=$(mktemp -d /tmp/sb.release.XXXXXX) || exit 1; trap 'rm -rf "$t"' EXIT
    installed=$(installed_version)
    case "$installed" in *-sync.*) sync_check "$installed" "${1:-check}"; exit $?;; esac
    valid_version "$installed" || { fail '当前核心不是标准正式版本'; exit 1; }
    latest=$(latest_tag "$t/release.json") || { fail '官方 GitHub API 查询失败，未推断最新版本'; exit 1; }
    say "当前内核：$installed；官方最新正式版：$latest"
    case "$(version_cmp "$installed" "$latest")" in
        0) say '[正常] 已是最新版本，无需更新。'; exit 0;;
        1) say '[正常] 当前版本高于官方最新正式版，不自动降级。'; exit 0;;
        -1) say "[发现更新] v$installed → v$latest";;
        *) fail '版本比较失败'; exit 1;;
    esac
    [ "${1:-}" = prepare ] || { say '运行 sb kernel-update 可检查并安装更新。'; exit 0; }
    say '更新会验证本地新旧 APK、备份、短暂停止 Momo、实际安装并验收；失败尝试回滚。'
    while :; do
        printf '是否更新内核？[Y/n]：'
        IFS= read -r ans || { say '已取消（输入结束）。'; exit 0; }
        case "$ans" in
            ''|[Yy]|[Yy][Ee][Ss]) break;;
            [Nn]|[Nn][Oo]) say '已取消，内核保持不变。'; exit 0;;
            *) say '请输入 Y 或 N，直接回车默认 Y。';;
        esac
    done
    kernel_prepare "$latest" "$installed" apply
)
asset_info() {
    local meta="$1" name="$2" obj n digest url size
    jsonfilter -i "$meta" -e '@.assets[*]' 2>/dev/null | while IFS= read -r obj; do
        n=$(printf '%s' "$obj" | jsonfilter -e '@.name' 2>/dev/null) || continue
        [ "$n" = "$name" ] || continue
        digest=$(printf '%s' "$obj" | jsonfilter -e '@.digest' 2>/dev/null) || continue
        url=$(printf '%s' "$obj" | jsonfilter -e '@.browser_download_url' 2>/dev/null) || continue
        size=$(printf '%s' "$obj" | jsonfilter -e '@.size' 2>/dev/null) || continue
        printf '%s\n%s\n%s\n' "$digest" "$url" "$size"; break
    done
}
prepare_pkg() {
    local v="$1" d="$2" name meta info hash url size out cached
    valid_version "$v" || return 1
    name="sing-box_${v}_openwrt_x86_64.apk"
    meta="$d/release-$v.json"
    release_get "https://api.github.com/repos/SagerNet/sing-box/releases/tags/v$v" "$meta" 30 || { fail "无法获取 v$v 发布信息"; return 1; }
    [ "$(jsonfilter -i "$meta" -e '@.tag_name')" = "v$v" ] && [ "$(jsonfilter -i "$meta" -e '@.prerelease')" = false ] && [ "$(jsonfilter -i "$meta" -e '@.draft')" = false ] || { fail '非正式发布或发布信息不匹配'; return 1; }
    info=$(asset_info "$meta" "$name")
    hash=$(printf '%s\n' "$info" | sed -n '1s/^sha256://p'); url=$(printf '%s\n' "$info" | sed -n '2p'); size=$(printf '%s\n' "$info" | sed -n '3p')
    printf '%s\n' "$hash" | grep -Eq '^[0-9a-f]{64}$' || { fail "v$v 缺少可验证的官方 SHA256"; return 1; }
    [ "$url" = "https://github.com/SagerNet/sing-box/releases/download/v$v/$name" ] || { fail '官方 APK 下载地址不匹配'; return 1; }
    case "$size" in ''|*[!0-9]*) return 1;; esac
    [ "$size" -gt 0 ] && [ "$size" -lt 200000000 ] || { fail 'APK 文件大小异常'; return 1; }
    out="$d/$name"
    # Use earlier prepared files only after independently fetching official digest and checking bytes.
    for cached in "$BASE/sync-$v/$name" "$KDIR"/*/"$name"; do
        [ -s "$cached" ] && [ ! -L "$cached" ] && [ ! -L "${cached%/*}" ] || continue
        [ "$(wc -c < "$cached")" -eq "$size" ] && [ "$(get_hash "$cached")" = "$hash" ] || continue
        if ! link_cached "$cached" "$out"; then
            say "[警告] 文件系统不支持硬链接，安全回退为复制"
            cp "$cached" "$out" || return 1
        fi
        say "复用已校验 v$v APK：${cached%/*}"
        break
    done
    if [ ! -s "$out" ]; then
        say "下载官方 v$v APK（$size 字节）……"
        release_get "$url" "$out" 300 || { fail 'APK 下载失败'; return 1; }
    fi
    [ "$(wc -c < "$out")" -eq "$size" ] && [ "$(get_hash "$out")" = "$hash" ] || { fail 'APK 大小或 SHA256 校验不匹配'; return 1; }
    printf '%s  %s\n' "$hash" "$name" > "$d/$name.sha256"
    say "[通过] v$v APK SHA256 验证"
}
kernel_prepare() (
    case "$(installed_version)" in *-sync.*) sync_run preview "${1:-}"; exit $?;; esac
    private_dir || exit 1; exec 9>"$LOCK" || exit 1; flock -n 9 || { fail '其他 sb 写操作正在执行'; exit 1; }
    if [ "${3:-}" = apply ]; then
        preflight && service_guard && standalone_disabled || { fail '先执行 sb conflict-fix（关闭独立 sing-box UCI 启用），并确认服务状态'; exit 1; }
    fi
    [ "$(uname -m)" = x86_64 ] || { fail '只支持已核验的 x86_64'; exit 1; }
    current=$(installed_version); valid_version "$current" || { fail '当前内核不是标准正式版本'; exit 1; }
    [ -z "${2:-}" ] || [ "$current" = "$2" ] || { fail '检查后内核版本发生变化，请重新检查'; exit 1; }
    [ "$(df -Pk /overlay | awk 'NR==2{print $4}')" -gt 350000 ] || { fail 'overlay 可用空间不足 350 MB'; exit 1; }
    [ ! -L "$KDIR" ] && mkdir -p "$KDIR" && chmod 700 "$KDIR" || exit 1
    d=$(mktemp -d "$KDIR/.prepare.XXXXXX") || exit 1; keep=0
    trap '[ "$keep" = 1 ] || rm -rf "$d"' EXIT
    target=${1:-}; [ -n "$target" ] || target=$(latest_tag "$d/latest.json") || { fail '无法读取官方最新版本'; exit 1; }
    valid_version "$target" || { fail '指定版本只支持 x.y.z 正式版'; exit 1; }
    [ "$target" != "$current" ] || { say '当前版本与目标一致，无需升级'; exit 0; }
    prepare_pkg "$current" "$d" && prepare_pkg "$target" "$d" || exit 1
    say '===== APK 离线模拟安装（不执行） ====='
    simulate_one "$d/sing-box_${target}_openwrt_x86_64.apk" "$current-r0" "$target-r0" "$d/simulate.log" || exit 1
    dest="$KDIR/${current}-to-${target}-$(date +%Y%m%d-%H%M%S)"
    [ ! -e "$dest" ] && mv "$d" "$dest" || exit 1; keep=1
    say "[通过] 两个 APK 已保存：$dest"
    if [ "${3:-}" = apply ]; then
        kernel_switch "$current" "$target" "$dest"
    else
        say '仅准备 APK，未执行安装。'
    fi
)

# Kernel transactions: actual APK install, offline rollback, runtime/data-plane acceptance.
# No independent service is started. Package install is scoped to a verified local file.
pkg_path() { printf '%s/sing-box_%s_openwrt_x86_64.apk\n' "$1" "$2"; }
pkg_db_version() {
    apk list --installed sing-box 2>/dev/null | awk '$1 ~ /^sing-box-[0-9]+\.[0-9]+\.[0-9]+-r[0-9]+$/ {sub(/^sing-box-/,"",$1); print $1; n++} END{if(n!=1)exit 1}'
}
verify_saved_pkg() {
    local d="$1" v="$2" meta info hash url size name p
    valid_version "$v" || return 1
    name="sing-box_${v}_openwrt_x86_64.apk"; meta="$d/release-$v.json"; p="$d/$name"
    [ -f "$meta" ] && [ ! -L "$meta" ] && [ -s "$p" ] && [ ! -L "$p" ] || return 1
    [ "$(jsonfilter -i "$meta" -e '@.tag_name' 2>/dev/null)" = "v$v" ] &&
    [ "$(jsonfilter -i "$meta" -e '@.prerelease' 2>/dev/null)" = false ] &&
    [ "$(jsonfilter -i "$meta" -e '@.draft' 2>/dev/null)" = false ] || return 1
    info=$(asset_info "$meta" "$name")
    hash=$(printf '%s\n' "$info" | sed -n '1s/^sha256://p'); url=$(printf '%s\n' "$info" | sed -n '2p'); size=$(printf '%s\n' "$info" | sed -n '3p')
    printf '%s\n' "$hash" | grep -Eq '^[0-9a-f]{64}$' || return 1
    [ "$url" = "https://github.com/SagerNet/sing-box/releases/download/v$v/$name" ] || return 1
    case "$size" in ''|*[!0-9]*) return 1;; esac
    [ "$size" -gt 0 ] && [ "$size" -lt 200000000 ] && [ "$(wc -c < "$p")" -eq "$size" ] && [ "$(get_hash "$p")" = "$hash" ]
}
# Strictly permit a one-package transaction. Fail closed if apk output changes or a dependency is required.
simulate_one() {
    local p="$1" from="$2" to="$3" out="$4" actions
    apk add --simulate --no-network --allow-untrusted "$p" > "$out" 2>&1 || { cat "$out"; fail 'APK 模拟失败'; return 1; }
    cat "$out"
    actions=$(grep -E '^\([0-9]+/[0-9]+\)' "$out" || :)
    if [ "$from" = "$to" ]; then
        [ -z "$actions" ] || { fail '模拟出现非预期软件包操作'; return 1; }
    else
        [ "$actions" = "(1/1) Upgrading sing-box ($from -> $to)" ] ||
        [ "$actions" = "(1/1) Downgrading sing-box ($from -> $to)" ] ||
        { fail '模拟不是单一 sing-box 版本切换；拒绝执行'; return 1; }
    fi
}
standalone_disabled() {
    [ "$(uci -q get sing-box.main.enabled)" = 0 ] && ! "$standalone" enabled >/dev/null 2>&1 && no_other_core
}
# Recheck disabled state after APK hooks; never automatically start the standalone service.
ensure_standalone_disabled() {
    no_other_core || { fail '安装后发现非 Momo 核心；停止操作，不强杀'; return 1; }
    [ -z "$(uci changes sing-box 2>/dev/null)" ] || { fail '独立服务存在未提交的 UCI 修改'; return 1; }
    [ "$(uci -q get sing-box.main.enabled)" = 0 ] || { uci set sing-box.main.enabled=0 && uci commit sing-box || return 1; }
    "$standalone" disable >/dev/null 2>&1 && standalone_disabled
}
proxy_probe() {
    local port code
    port=$(jsonfilter -i "$RUN" -e '@.inbounds[@.type="mixed"].listen_port' 2>/dev/null | head -n 1)
    case "$port" in ''|*[!0-9]*) return 1;; esac
    [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || return 1
    code=$(curl -q --proxy "http://127.0.0.1:$port" --noproxy '' --proto '=https' --fail --silent --connect-timeout 8 --max-time 15 -o /dev/null -w '%{http_code}' https://clients1.google.com/generate_204 2>/dev/null) || return 1
    [ "$code" = 204 ]
}
proxy_wait() { local n=0; while [ "$n" -lt 3 ]; do proxy_probe && return 0; n=$((n+1)); sleep 2; done; return 1; }
kernel_accept() {
    local v="$1" pid disk live
    [ "$(installed_version)" = "${2:-$v}" ] && [ "$(pkg_db_version)" = "$v-r0" ] || return 1
    standalone_disabled && healthy || return 1
    pid=$(core_pid) || return 1
    disk=$(get_hash /usr/bin/sing-box); live=$(get_hash "/proc/$pid/exe")
    [ -n "$disk" ] && [ "$disk" = "$live" ] || return 1
    check_file "$SUB" && check_file "$RUN" || return 1
    normalize "$RUN" "$KW/current.norm" && normalize "$SUB" "$KW/sub.current.norm" && cmp -s "$KW/current.norm" "$KW/sub.current.norm" && cmp -s "$SUB" "$KB/subscription.json" || return 1
    proxy_wait && [ "$(core_pid)" = "$pid" ]
}
# Recovery uses the old verified APK, not a copied standalone binary. Keep package DB consistent.
kernel_restore() {
    local now
    say '[回滚] 正在恢复此前核心与 Momo……' >&2
    [ "$(uci -q get momo.config.profile)" = "$ORIG_PROFILE" ] && cmp -s "$SUB" "$KB/subscription.json" && no_other_core || { fail '外部配置或核心归属变化，停止自动回滚'; return 1; }
    "$INIT" stop >/dev/null 2>&1 && wait_stopped || { fail '回滚前无法确认 Momo 已退出'; return 1; }
    verify_saved_pkg "$KD" "$FROM" || { fail '回滚包校验失败'; return 1; }
    now=$(pkg_db_version) || return 1
    if [ "$now" != "$FROM-r0" ]; then
        simulate_one "$OLDAPK" "$now" "$FROM-r0" "$KW/rollback.sim" || return 1
        apk add --no-network --allow-untrusted "$OLDAPK" || return 1
    elif [ "$(get_hash /usr/bin/sing-box)" != "$OLDHASH" ]; then
        fail '旧版本登记仍在但二进制不一致；拒绝假装已恢复，请人工重装已校验的旧 APK'; return 1
    fi
    [ "$(get_hash /usr/bin/sing-box)" = "$OLDHASH" ] && [ "$(installed_version)" = "$FROM" ] && [ "$(pkg_db_version)" = "$FROM-r0" ] || { fail '回滚后的版本或二进制校验不一致'; return 1; }
    ensure_standalone_disabled && check_file "$SUB" && "$INIT" start >/dev/null 2>&1 && wait_new_core '' && kernel_accept "$FROM" || return 1
    say '[回滚成功] 旧 APK、运行核心、配置及代理探测均通过。' >&2
    record "内核回滚成功 $FROM"; return 0
}
# Upgrade or manual rollback with both packages already available. Only called under the sb lock.
kernel_switch() (
    FROM=$1; TO=$2; KD=$3
    OLDAPK=$(pkg_path "$KD" "$FROM"); NEWAPK=$(pkg_path "$KD" "$TO")
    [ "$(uname -m)" = x86_64 ] || { fail '只支持已核验的 x86_64'; exit 1; }
    [ "$(df -Pk /overlay | awk 'NR==2{print $4}')" -gt 200000 ] || { fail 'overlay 可用空间不足 200 MB'; exit 1; }
    preflight && service_guard && standalone_disabled || { fail '请先用 sb conflict-fix 关闭独立服务启用风险，并确认当前配置'; exit 1; }
    [ "$(installed_version)" = "$FROM" ] && [ "$(pkg_db_version)" = "$FROM-r0" ] || { fail '二进制版本与 APK 数据库不一致，暂停升级'; exit 1; }
    verify_saved_pkg "$KD" "$FROM" && verify_saved_pkg "$KD" "$TO" || { fail '新旧 APK 与发布元数据校验未通过'; exit 1; }
    KW=$(mktemp -d /tmp/sb.kernel.XXXXXX) || exit 1
    PENDING=0; KB=''; ORIG_PROFILE=$PROFILE
    trap 'rc=$?; trap - EXIT; trap "" HUP INT TERM; if [ "$PENDING" = 1 ]; then if kernel_restore; then PENDING=0; else fail "自动回滚未通过。APK目录：$KD；配置备份：$KB。请保留现场。"; record "内核自动回滚失败 $FROM $TO"; rc=1; fi; fi; rm -rf "$KW"; exit "$rc"' EXIT
    trap 'exit 129' HUP; trap 'exit 130' INT; trap 'exit 143' TERM
    say '[1/5] 检查当前配置、核心、API 与代理基线……'
    check_file "$SUB" && check_file "$RUN" && healthy && normalize "$SUB" "$KW/base.norm" && normalize "$RUN" "$KW/run.norm" && cmp -s "$KW/base.norm" "$KW/run.norm" || { fail '基线配置或服务不一致；未执行安装'; exit 1; }
    proxy_wait || { fail '当前代理未通过 Google 204 基线，不能可靠判断升级后的网络故障；未安装'; exit 1; }
    say '[2/5] 离线模拟，仅允许 sing-box 版本切换……'
    simulate_one "$NEWAPK" "$FROM-r0" "$TO-r0" "$KW/install.sim" || exit 1
    OLDHASH=$(get_hash /usr/bin/sing-box); [ -n "$OLDHASH" ] || exit 1
    KB=$(make_backup) || { fail '配置备份失败'; exit 1; }
    cp -p /etc/config/sing-box "$KB/standalone.uci" && cp -p /etc/apk/world "$KB/apk.world" && printf '%s\n' "$OLDHASH" > "$KB/kernel.sha256" || exit 1
    say "[通过] 配置备份：$KB；APK：$KD"
    # Recheck after slow downloads and immediately before disruption.
    preflight && service_guard && standalone_disabled && [ "$PROFILE" = "$ORIG_PROFILE" ] && cmp -s "$SUB" "$KB/subscription.json" && cmp -s "$RUN" "$KB/runtime.json" && [ "$(installed_version)" = "$FROM" ] && [ "$(pkg_db_version)" = "$FROM-r0" ] || { fail '准备期间外部状态变化，未安装'; exit 1; }
    say '[3/5] 停止 Momo 并确认核心退出（网络短暂中断）……'
    # Do not allow terminal Ctrl+C / SSH HUP to interrupt an apk commit. Power loss remains outside this protection.
    trap '' HUP INT TERM
    PENDING=1
    "$INIT" stop >/dev/null 2>&1 && wait_stopped || { fail 'Momo 未完全停止'; exit 1; }
    say '[4/5] 安装已校验的本地 APK（离线）……'
    apk add --no-network --allow-untrusted "$NEWAPK" || { fail 'APK 安装失败'; exit 1; }
    [ "$(installed_version)" = "$TO" ] && [ "$(pkg_db_version)" = "$TO-r0" ] && ensure_standalone_disabled && check_file "$SUB" || { fail '新内核、软件包或配置校验未通过'; exit 1; }
    say '[5/5] 启动 Momo，验证进程、配置、API 和 Google 204……'
    "$INIT" start >/dev/null 2>&1 && wait_new_core '' && kernel_accept "$TO" || { fail '新内核未通过服务/代理验收'; exit 1; }
    PENDING=0
    say "===== 升级前后订阅配置比较 ====="
    config_diff "$KB/subscription.json" "$SUB" || say "[警告] 差异报告未生成；此前验收已通过"
    record "内核切换成功 $FROM -> $TO；APK $KD；备份 $KB"
    say "[成功] sing-box $FROM → $TO；实际运行二进制、APK、API、配置及代理探测通过。"
    say '请继续验证实际使用的业务；本次探测不能证明所有节点可用。'
)
kernel_rollback() (
    case "$(installed_version)" in
        *-sync.*)
            [ -z "${1:-}${2:-}" ] || { fail '定制核心仅接受 sb kernel-rollback，不指定目录或版本'; exit 1; }
            sync_run rollback; exit $?;;
    esac
    private_dir || exit 1; exec 9>"$LOCK" || exit 1; flock -n 9 || { fail '其他 sb 写操作正在执行'; exit 1; }
    current=$(installed_version); valid_version "$current" || { fail '无法识别当前正式内核'; exit 1; }
    say "当前内核：$current；可用本地 APK 目录："
    for d in "$KDIR"/*; do
        [ -d "$d" ] && [ ! -L "$d" ] || continue
        [ -s "$(pkg_path "$d" "$current")" ] || continue
        say "  ${d##*/}"
    done
    name=${1:-}; if [ -z "$name" ]; then printf '输入目录名称（回车取消）：'; IFS= read -r name || exit 0; fi
    [ -n "$name" ] || exit 0
    case "$name" in ''|*[!A-Za-z0-9._-]*|.*) fail '目录名称不合法'; exit 1;; esac
    d=$KDIR/$name; [ -d "$d" ] && [ ! -L "$d" ] || { fail '目录不存在'; exit 1; }
    target=${2:-}; if [ -z "$target" ]; then printf '输入要恢复的旧版本（如 1.14.6）：'; IFS= read -r target || exit 0; fi
    valid_version "$target" && [ "$(version_cmp "$target" "$current")" = -1 ] || { fail '仅允许明确指定低于当前的正式版本'; exit 1; }
    verify_saved_pkg "$d" "$current" && verify_saved_pkg "$d" "$target" || { fail '该目录缺少可校验的新旧 APK'; exit 1; }
    confirm "回滚 $current → $target 将短暂中断 Momo；确认" || exit 0
    kernel_switch "$current" "$target" "$d"
)

# Compare normalized JSON without disclosing passwords, URLs, or node names.
config_diff() (
    local a="$1" b="$2" d field na nb add removed
    d=$(mktemp -d /tmp/sb.diff.XXXXXX) || exit 1
    trap 'rm -rf "$d"' EXIT
    [ -s "$a" ] && [ -s "$b" ] || { fail '配置文件不存在'; exit 1; }
    normalize "$a" "$d/a" && normalize "$b" "$d/b" || { fail '无法规范化配置'; exit 1; }
    if cmp -s "$d/a" "$d/b"; then say '[通过] 规范化配置内容完全一致。'; else say '[提示] 规范化配置内容存在差异（不显示敏感原文）。'; fi
    for field in outbounds inbounds; do
        jsonfilter -i "$d/a" -e "@.$field[*].tag" > "$d/a.tags" 2>/dev/null || :
        jsonfilter -i "$d/b" -e "@.$field[*].tag" > "$d/b.tags" 2>/dev/null || :
        na=$(wc -l < "$d/a.tags"); nb=$(wc -l < "$d/b.tags")
        add=$(awk 'FILENAME==ARGV[1]{x[$0]=1;next} !($0 in x){n++} END{print n+0}' "$d/a.tags" "$d/b.tags")
        removed=$(awk 'FILENAME==ARGV[1]{x[$0]=1;next} !($0 in x){n++} END{print n+0}' "$d/b.tags" "$d/a.tags")
        say "$field 标签：$na → $nb（新增 $add，移除 $removed）"
    done
)
latest_config_diff() (
    profile || exit 1
    local d last=''
    for d in "$BACKUPS"/*; do
        [ -d "$d" ] && [ ! -L "$d" ] && [ "$(cat "$d/profile.id" 2>/dev/null)" = "$ID" ] && [ -s "$d/subscription.json" ] || continue
        last=$d
    done
    [ -n "$last" ] || { fail '没有匹配当前订阅的备份'; exit 1; }
    say "最近匹配备份：${last##*/}"
    config_diff "$last/subscription.json" "$SUB" || exit 1
    say '当前订阅与运行文件：'; config_diff "$SUB" "$RUN"
)
# Hard-link identical verified APKs; retain original directory names for old history/rollback.
# Atomic rename of the duplicate only after creating the replacement link.
link_cached() {
    local src="$1" dst="$2" t
    [ -f "$src" ] && [ ! -L "$src" ] && [ ! -L "$dst" ] || return 1
    [ "$src" != "$dst" ] || return 0
    [ ! -e "$dst" ] && { ln "$src" "$dst"; return $?; }
    cmp -s "$src" "$dst" || return 1
    [ "$(ls -id "$src" | awk '{print $1}')" != "$(ls -id "$dst" | awk '{print $1}')" ] || return 0
    t=$(mktemp "${dst}.link.XXXXXX") || return 1
    rm -f "$t" && ln "$src" "$t" && mv -f "$t" "$dst" && return 0
    rm -f "$t"; return 1
}
operation_history() { [ -r "$BASE/operations.log" ] && tail -n 80 "$BASE/operations.log" || say '暂无操作记录'; }
storage_info() {
    say '===== 运维工具存储 ====='
    for d in "$BASE" "$KDIR" "$BACKUPS"; do [ ! -d "$d" ] || du -sh "$d" 2>/dev/null || :; done
    df -h /overlay 2>/dev/null || :
    say '内核目录保留用于回滚；相同 APK 可去重，唯一版本不自动删除。'
}
# Deduplicate only files backed by matching official-release metadata stored when downloaded.
# Config pruning is explicit, protects every kernel transaction/emergency backup; only ordinary backups count toward 10.
storage_maintain() (
    private_dir || exit 1; exec 9>"$LOCK" || exit 1; flock -n 9 || { fail '其他 sb 写操作正在执行'; exit 1; }
    [ ! -L "$KDIR" ] || { fail '内核目录为符号链接'; exit 1; }
    storage_info
    say '去重保留所有目录与回滚 APK；普通配置备份保留最近 10 份，旧 sb 保留最近 3 份。内核事务/紧急备份不删除。'
    confirm '执行存储整理？不会重启 Momo' || exit 0
    local d f v prev p count=0 rc=0 n i
    for d in "$KDIR"/*; do
        [ -d "$d" ] && [ ! -L "$d" ] || continue
        for f in "$d"/sing-box_*_openwrt_x86_64.apk; do
            [ -f "$f" ] && [ ! -L "$f" ] || continue
            v=${f##*/sing-box_}; v=${v%_openwrt_x86_64.apk}
            verify_saved_pkg "$d" "$v" || { say "[跳过] 无法校验 ${d##*/}/v$v"; continue; }
            for prev in "$KDIR"/*; do
                [ "$prev" != "$d" ] || break
                [ -d "$prev" ] && [ ! -L "$prev" ] || continue
                p=$(pkg_path "$prev" "$v")
                verify_saved_pkg "$prev" "$v" && cmp -s "$p" "$f" || continue
                if link_cached "$p" "$f"; then count=$((count+1)); say "[通过] v$v 共用存储：${d##*/}"; else say "[警告] v$v 硬链接失败，原文件保留"; rc=1; fi
                break
            done
        done
    done
    # Only ordinary backups created by this tool; skip anything unexpected and all kernel-related backups.
    n=0
    for d in "$BACKUPS"/*; do
        ordinary_backup "$d" && n=$((n+1))
    done
    i=0
    for d in "$BACKUPS"/*; do
        ordinary_backup "$d" || continue
        i=$((i+1)); [ "$i" -le "$((n-10))" ] || continue
        rm -f "$d/subscription.json" "$d/runtime.json" "$d/profile.id" && rmdir "$d" || rc=1
        say "普通备份整理：${d##*/}"
    done
    n=0; for f in "$BASE"/sb.previous.*; do old_script "$f" && n=$((n+1)); done
    i=0; for f in "$BASE"/sb.previous.*; do
        old_script "$f" || continue; i=$((i+1)); [ "$i" -le "$((n-3))" ] || continue
        rm -f "$f" || rc=1
    done
    record "存储整理，重复 APK 核对/合并 $count 项，返回码 $rc"
    storage_info; exit "$rc"
)
ordinary_backup() {
    local d="$1" f
    printf '%s\n' "${d##*/}" | grep -Eq '^[0-9]{8}-[0-9]{6}\.[A-Za-z0-9]+$' || return 1
    [ -d "$d" ] && [ ! -L "$d" ] || return 1
    [ -f "$d/profile.id" ] && [ -f "$d/subscription.json" ] && [ -f "$d/runtime.json" ] || return 1
    for f in "$d"/* "$d"/.[!.]* "$d"/..?*; do
        [ -e "$f" ] || [ -L "$f" ] || continue
        [ ! -L "$f" ] || return 1
        case "${f##*/}" in profile.id|subscription.json|runtime.json) [ -f "$f" ] || return 1;; *) return 1;; esac
    done
    return 0
}
old_script() { [ -f "$1" ] && [ ! -L "$1" ] && printf '%s\n' "${1##*/}" | grep -Eq '^sb\.previous\.[0-9]{8}-[0-9]{6}$'; }
# Emergency recovery intentionally does not require a functioning current core or API.
# It uses only an older verified local package and current selected subscription; it never downloads in an outage.
emergency_rollback() (
    case "$(installed_version)" in
        *-sync.*) confirm '紧急恢复会安装官方原版并失去共享测速修复。正常回退请用菜单 14。仍进入紧急模式？' || exit 0;;
    esac
    private_dir || exit 1; exec 9>"$LOCK" || exit 1; flock -n 9 || { fail '其他 sb 写操作正在执行'; exit 1; }
    [ "$(uname -m)" = x86_64 ] && service_guard && standalone_disabled || { fail '环境或服务归属不符合恢复条件'; exit 1; }
    [ ! -L "$KDIR" ] && [ "$(uci -q get momo.config.test_profile)" = 1 ] || exit 1
    db=$(pkg_db_version) || { fail '无法识别 APK 数据库，需人工恢复'; exit 1; }
    current=${db%-r0}; valid_version "$current" && [ "$db" = "$current-r0" ] || { fail '当前登记版本不符合预期'; exit 1; }
    profile_id=$(uci -q get momo.config.profile); case "$profile_id" in subscription:*) sid=${profile_id#subscription:};; *) fail '仅支持订阅模式'; exit 1;; esac
    case "$sid" in ''|*[!A-Za-z0-9_]*) exit 1;; esac
    sub=/etc/momo/subscriptions/$sid.json
    [ -s "$sub" ] && [ ! -L "$sub" ] && [ ! -L "$RUN" ] || { fail '当前订阅缺失或路径异常；先恢复配置'; exit 1; }
    say "当前 APK 登记：$db（不依赖当前核心能否启动）"
    say '可用本地版本（只列出已通过本地发布元数据校验的较旧 APK）：'
    found=0
    for d in "$KDIR"/*; do
        [ -d "$d" ] && [ ! -L "$d" ] || continue
        for f in "$d"/sing-box_*_openwrt_x86_64.apk; do
            [ -f "$f" ] || continue; v=${f##*/sing-box_}; v=${v%_openwrt_x86_64.apk}
            if valid_version "$v" && [ "$(version_cmp "$v" "$current")" = -1 ] && verify_saved_pkg "$d" "$v"; then say "  ${d##*/}  $v"; found=1; fi
        done
    done
    [ "$found" = 1 ] || { fail '没有可校验且低于当前版本的本地 APK；不进入回滚选择'; exit 1; }
    name=${1:-}; target=${2:-}
    if [ -z "$name" ]; then printf '输入 APK 目录名（回车取消）：'; IFS= read -r name || exit 0; fi
    [ -n "$name" ] || exit 0
    case "$name" in *[!A-Za-z0-9._-]*|.*) fail '目录名异常'; exit 1;; esac
    if [ -z "$target" ]; then printf '输入目标旧版本：'; IFS= read -r target || exit 0; fi
    valid_version "$target" && [ "$(version_cmp "$target" "$current")" = -1 ] || { fail '只能选择低于当前 APK 登记的正式版本'; exit 1; }
    d=$KDIR/$name; [ -d "$d" ] && [ ! -L "$d" ] && verify_saved_pkg "$d" "$target" || { fail '旧包校验失败'; exit 1; }
    [ "$(df -Pk /overlay | awk 'NR==2{print $4}')" -gt 200000 ] || { fail 'overlay 可用空间不足 200 MB'; exit 1; }
    t=$(mktemp -d /tmp/sb.emergency.XXXXXX) || exit 1; trap 'rm -rf "$t"' EXIT
    p=$(pkg_path "$d" "$target")
    simulate_one "$p" "$db" "$target-r0" "$t/sim" || exit 1
    say '紧急模式不要求现有代理正常；不自动改订阅，不保证旧内核兼容当前订阅。恢复失败时保留现场，不自动装回已故障版本。'
    confirm "紧急回滚 $current → $target，停止 Momo 并离线安装" || exit 0
    service_guard && standalone_disabled && [ "$(pkg_db_version)" = "$db" ] && [ "$(uci -q get momo.config.profile)" = "$profile_id" ] && verify_saved_pkg "$d" "$target" || exit 1
    b=$(mktemp -d "$BACKUPS/$(date +%Y%m%d-%H%M%S).emergency.XXXXXX") || exit 1
    cp "$sub" "$b/subscription.json" && cp /etc/config/sing-box "$b/standalone.uci" && cp /etc/apk/world "$b/apk.world" && printf '%s\n' "$sid" > "$b/profile.id" && printf '%s -> %s\n' "$db" "$target-r0" > "$b/emergency.txt" || exit 1
    if [ -f "$RUN" ]; then cp "$RUN" "$b/runtime.json" || exit 1; fi
    chmod 600 "$b/"* || exit 1
    say "恢复前快照：$b"; record "紧急回滚开始 $db -> $target-r0；备份 $b"
    trap '' HUP INT TERM
    if ! "$INIT" stop >/dev/null 2>&1 || ! wait_stopped; then fail '无法确认 Momo 已退出，不安装'; record '紧急回滚停止阶段失败'; exit 1; fi
    if ! apk add --no-network --allow-untrusted "$p" || [ "$(pkg_db_version)" != "$target-r0" ] || [ "$(installed_version)" != "$target" ] || ! ensure_standalone_disabled; then
        fail "紧急回滚安装或验收失败；保留 $b 和 APK，不启动第二核心"; record '紧急回滚安装失败'; exit 1
    fi
    if ! cmp -s "$sub" "$b/subscription.json" || ! check_file "$sub"; then fail "旧版已安装，但订阅未通过校验或发生变化；Momo 保持停止，备份 $b"; record '紧急回滚配置不兼容'; exit 1; fi
    if "$INIT" start >/dev/null 2>&1 && wait_new_core '' && check_file "$RUN" && normalize "$sub" "$t/sub" && normalize "$RUN" "$t/run" && cmp -s "$t/sub" "$t/run"; then
        pid=$(core_pid) || exit 1
        [ "$(get_hash /usr/bin/sing-box)" = "$(get_hash "/proc/$pid/exe")" ] || { fail '实际运行二进制未通过校验'; exit 1; }
        if proxy_wait; then record "紧急回滚成功 $target"; say '[成功] 旧版 APK、运行核心、配置、API 和代理探测通过。'; exit 0; fi
        record "紧急回滚 $target 核心/API 正常但代理探测失败"; fail '旧内核和 API 已恢复，但代理探测未通过；不重复重启'; exit 1
    fi
    record '紧急回滚启动验收失败'; fail "旧版已安装但 Momo 启动/配置验收失败；保留现场，备份 $b"; exit 1
)

# Read-only one-key health report. No UCI writes, service actions, update or cleanup.
health_line() {
    local state="$1" msg="$2"
    case "$state" in
        pass) hp=$((hp+1));;
        warn) hw=$((hw+1));;
        fail) hf=$((hf+1));;
        skip) hs=$((hs+1));;
        *) return 1;;
    esac
    printf '%s|%s|%s\n' "$hg" "$state" "$msg" >> "$htmp/items"
}
health_section() { hg=$1; }
health_note() { printf '%s|note|%s\n' "$hg" "$1" >> "$htmp/items"; }
health_label() {
    case "$1" in
        1) say '服务与内核';; 2) say '配置与接口';; 3) say '代理与 DNS';;
        4) say '系统资源';; 5) say '备份与恢复';; 6) say '核心日志';;
        *) say '整体检查';;
    esac
}
health_mode() {
    # stat may not be present on a stripped BusyBox build; read ls mode as fallback.
    local m
    m=$(stat -c '%a' "$1" 2>/dev/null) || m=''
    case "$m" in [0-7][0-7][0-7]|[0-7][0-7][0-7][0-7]) say "$m"; return 0;; esac
    m=$(LC_ALL=C ls -ld "$1" 2>/dev/null | awk 'NR==1{print $1}')
    case "$m" in
        -rw-------) say 600;;
        -?????????) say "$m";;
        *) say '未知'; return 1;;
    esac
}
health_render() {
    local g row label p w f k color desc sep='----------------------------------------' key
    printf '\n'
    menu_color '1;36' '========== MomoPilot · 一键体检 =========='
    if [ "$hf" -gt 0 ]; then menu_color '1;31' '结论：存在故障，建议优先排查'
    elif [ "$hw" -gt 0 ]; then menu_color '1;33' '结论：未发现明确故障，有事项需关注'
    elif [ "$hp" -gt 0 ]; then menu_color '1;32' '结论：已检查项目全部通过'
    else menu_color '1;33' '结论：未完成检查'; fi
    say "通过 $hp  |  警告 $hw  |  失败 $hf  |  跳过 $hs"
    say "内核：${hversion:-未知}  |  Momo PID：${hpid:-未检测到}"
    say "$sep"
    for g in 1 2 3 4 5 6; do
        row=$(awk -F '|' -v g="$g" '$1==g{if($2=="pass")p++;else if($2=="warn")w++;else if($2=="fail")f++;else if($2=="skip")s++} END{print p+0,w+0,f+0,s+0}' "$htmp/items")
        set -- $row; p=$1; w=$2; f=$3; k=$4
        [ "$((p+w+f+k))" -gt 0 ] || continue
        label=$(health_label "$g")
        if [ "$f" -gt 0 ]; then color=31; desc="故障 $f 项"
        elif [ "$w" -gt 0 ]; then color=33; desc="关注 $w 项"
        elif [ "$p" -gt 0 ]; then color=32; desc='通过'
        else color=37; desc='未检查'; fi
        [ "$f" -eq 0 ] || [ "$w" -eq 0 ] || desc="$desc，警告 $w 项"
        if [ "$k" -gt 0 ] && [ "$((p+w+f))" -gt 0 ]; then desc="$desc（跳过 $k 项）"; fi
        menu_color "$color" "  $label：$desc"
    done
    key=$(awk -F '|' '$1==4 && $2!="note" && ($3~/^overlay 剩余/ || $3~/^可用内存/){sub(/^overlay 剩余/,"磁盘剩余",$3); print "  " $3}' "$htmp/items")
    [ -z "$key" ] || { say "$sep"; say "$key"; }
    if [ "$((hw+hf))" -gt 0 ]; then
        say "$sep"; say '需要关注（按严重程度）：'
        for key in fail warn; do
            while IFS='|' read -r g row desc; do
                [ "$row" = "$key" ] || continue
                if [ "$row" = fail ]; then menu_color 31 "  [故障] $desc"; else menu_color 33 "  [警告] $desc"; fi
            done < "$htmp/items"
        done
    fi
    if [ "$hs" -gt 0 ]; then
        say '未检查 / 不适用：'
        while IFS='|' read -r g row desc; do [ "$row" != skip ] || say "  - $desc"; done < "$htmp/items"
    fi
    if [ "$hdetail" = 1 ]; then
        say "$sep"; menu_color '1;36' '详细检查记录'
        for g in 1 2 3 4 5 6; do
            say "── $(health_label "$g") ──"
            while IFS='|' read -r label row desc; do
                [ "$label" = "$g" ] || continue
                case "$row" in pass) menu_color 32 "[通过] $desc";; warn) menu_color 33 "[警告] $desc";; fail) menu_color 31 "[失败] $desc";; skip) say "[跳过] $desc";; note) say "  $desc";; esac
            done < "$htmp/items"
        done
    else
        say "$sep"; say '详细报告：sb health detail（菜单内可输入 health-detail）'
    fi
    say '日志：当前警告按最近5分钟现存日志计算；24小时历史见 detail / sb errors all。'
    say '范围：本机服务及抽样网络探测，不代表所有节点或全屋 DNS；未查询最新内核。'
}
health_dns_answer() {
    # Accept only answers after Name:, not the DNS server's own address.
    awk '/^[[:space:]]*Name:/ {answer=1;next} answer && /^[[:space:]]*Address([[:space:]]+[0-9]+)?:/ {for(i=2;i<=NF;i++) if($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $i!="0.0.0.0") ok=1} END{exit !ok}' "$1"
}
health_dns_probe() {
    # BusyBox nslookup options vary; use an explicit watchdog for this child only.
    local p n=0 rc
    nslookup "$1" > "$2" 2>&1 & p=$!
    while kill -0 "$p" 2>/dev/null && [ "$n" -lt 6 ]; do sleep 1; n=$((n+1)); done
    if kill -0 "$p" 2>/dev/null; then
        kill -TERM "$p" 2>/dev/null || :
        wait "$p" 2>/dev/null || :
        return 1
    fi
    wait "$p" 2>/dev/null; rc=$?
    [ "$rc" -eq 0 ] && health_dns_answer "$2"
}
health_resources() {
    local pct available total used fdc fdm ctc ctm load
    available=$(df -Pk /overlay 2>/dev/null | awk 'NR==2{print $4}'); pct=$(df -Pk /overlay 2>/dev/null | awk 'NR==2{gsub(/%/,"",$5);print $5}')
    case "$available:$pct" in *[!0-9:]*|:*|*:) health_line skip '无法读取 overlay 空间';; *)
        if [ "$available" -lt 102400 ] || [ "$pct" -ge 95 ]; then health_line fail "overlay 剩余 $((available/1024)) MiB，使用率 $pct%；检查 sb storage";
        elif [ "$available" -lt 204800 ] || [ "$pct" -ge 80 ]; then health_line warn "overlay 剩余 $((available/1024)) MiB，使用率 $pct%；可能不足以升级";
        else health_line pass "overlay 剩余 $((available/1024)) MiB，使用率 $pct%"; fi;; esac
    total=$(awk '/^MemTotal:/{print $2}' /proc/meminfo); available=$(awk '/^MemAvailable:/{print $2}' /proc/meminfo)
    case "$total:$available" in *[!0-9:]*|:*|*:) health_line skip '无法读取可用内存';; *)
        if [ "$total" -gt 0 ]; then
            pct=$((available*100/total)); if [ "$pct" -lt 10 ]; then health_line fail "可用内存仅 $((available/1024)) MiB ($pct%)"; elif [ "$pct" -lt 20 ]; then health_line warn "可用内存 $((available/1024)) MiB ($pct%)"; else health_line pass "可用内存 $((available/1024)) MiB ($pct%)"; fi
        else health_line skip '内存数据无效'; fi;; esac
    load=$(awk '{print $1 "/" $2 "/" $3}' /proc/loadavg 2>/dev/null); health_note "系统负载 1/5/15 分钟：${load:-未知}（仅参考）"
    if [ -r /proc/sys/net/netfilter/nf_conntrack_count ] && [ -r /proc/sys/net/netfilter/nf_conntrack_max ]; then
        ctc=$(cat /proc/sys/net/netfilter/nf_conntrack_count); ctm=$(cat /proc/sys/net/netfilter/nf_conntrack_max)
        case "$ctc:$ctm" in *[!0-9:]*|:*|*:) health_line skip '连接追踪数据无效';; *)
            if [ "$ctm" -gt 0 ]; then pct=$((ctc*100/ctm)); if [ "$pct" -ge 95 ]; then health_line fail "连接追踪 $ctc/$ctm ($pct%)"; elif [ "$pct" -ge 80 ]; then health_line warn "连接追踪 $ctc/$ctm ($pct%)"; else health_line pass "连接追踪 $ctc/$ctm ($pct%)"; fi; else health_line skip '连接追踪上限为零'; fi;; esac
    else health_line skip '内核未公开连接追踪统计'; fi
    if [ -n "$hpid" ] && [ -r "/proc/$hpid/limits" ] && [ -d "/proc/$hpid/fd" ]; then
        fdc=$(ls -1 "/proc/$hpid/fd" 2>/dev/null | wc -l); fdm=$(awk '/^Max open files/{print $4}' "/proc/$hpid/limits" 2>/dev/null)
        case "$fdc:$fdm" in *[!0-9:]*|:*|*:) health_line skip '无法计算核心 FD 使用率';; *)
            if [ "$fdm" -gt 0 ]; then pct=$((fdc*100/fdm)); if [ "$pct" -ge 95 ]; then health_line fail "核心 FD $fdc/$fdm ($pct%)"; elif [ "$pct" -ge 80 ]; then health_line warn "核心 FD $fdc/$fdm ($pct%)"; else health_line pass "核心 FD $fdc/$fdm ($pct%)"; fi; else health_line skip 'FD 上限无效'; fi;; esac
    else health_line skip '核心 FD 未检查'; fi
}
health_recovery() {
    local d f v b='' candidate='' seen=0 bad=0
    if [ "$hprofile" = 1 ]; then
        for d in "$BACKUPS"/*; do
            [ -d "$d" ] && [ ! -L "$d" ] && [ -s "$d/subscription.json" ] && [ ! -L "$d/subscription.json" ] && [ "$(cat "$d/profile.id" 2>/dev/null)" = "$ID" ] || continue
            b=$d
        done
        if [ -z "$b" ]; then health_line warn '没有当前订阅的本地备份；建议 sb backup';
        elif check_file "$b/subscription.json"; then health_line pass "最新匹配备份可通过当前内核校验：${b##*/}";
        else health_line warn '最新匹配备份未通过当前内核校验；请核实版本兼容性'; fi
    else health_line skip '无法识别当前订阅，未检查匹配备份'; fi
    local hbase="$hversion" PREV_RAW PREV_BASE PREV_HASH PREV_APK
    if sync_base "$hversion" >/dev/null; then
        hbase=$(sync_base "$hversion")
        if sync_recovery "$hbase" >/dev/null 2>&1; then
            health_line pass "上一版定制核心 $PREV_RAW、工具与回退 APK 的 SHA256 均通过"
        elif [ -f "$BASE/sync-$hbase/restored-from" ]; then
            health_line warn '已回到旧版定制核心，未找到更早的定制快照'
        else health_line fail '定制回退文件不完整或校验失败'; fi
    fi
    if ! valid_version "$hbase"; then health_line skip '无法识别当前内核版本，未检查旧版 APK'; return; fi
    # Cap the number of candidate hash checks; don't hash every historical duplicate.
    for d in "$KDIR"/*; do
        [ -d "$d" ] && [ ! -L "$d" ] || continue
        for f in "$d"/sing-box_*_openwrt_x86_64.apk; do
            [ -f "$f" ] && [ ! -L "$f" ] || continue
            v=${f##*/sing-box_}; v=${v%_openwrt_x86_64.apk}
            valid_version "$v" && [ "$(version_cmp "$v" "$hbase")" = -1 ] || continue
            seen=$((seen+1)); if verify_saved_pkg "$d" "$v"; then candidate=$v; break 2; fi
            bad=$((bad+1)); [ "$seen" -lt 4 ] || break 2
        done
    done
    if [ -n "$candidate" ]; then health_line pass "至少一个旧版 APK 已通过本地发布元数据及 SHA256 校验：$candidate";
    elif [ "$bad" -gt 0 ]; then health_line warn "已检查 $bad 个旧版候选，未找到通过校验的回滚包（最多检查 4 个）";
    else health_line warn '未发现本地旧版 APK；首次升级前须准备回滚包'; fi
}
health_report() (
    local hp=0 hw=0 hf=0 hs=0 hpid='' hversion='' hprofile=0 htmp ps db live disk
    local flag boot state first last nerr nwarn ntmo ndns ntls nfatal count port submode runmode hg=0 hdetail=0
    case "${1:-}" in detail|--detail) hdetail=1;; "") :;; *) fail "用法：sb health [detail]"; exit 2;; esac
    htmp=$(mktemp -d /tmp/sb.health.XXXXXX) || { fail '无法创建私有临时目录'; exit 1; }
    trap 'rm -rf "$htmp"' EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    : > "$htmp/items"
    say '正在体检（只读，不重启服务）……'
    say "检查时间：$(date '+%Y-%m-%d %H:%M:%S %z')"
    if [ -e "$LOCK" ]; then
        if [ ! -L "$LOCK" ] && exec 8<"$LOCK" && flock -s -n 8; then :; else menu_color 33 '其他 sb 写操作正在进行或锁不可读；本次未体检。'; exit 2; fi
    fi
    health_section 1
    ps=$(proc_list); hpid=$(printf '%s\n' "$ps" | awk '$2=="momo"{p=$1;n++} END{if(n==1)print p}')
    if [ -n "$hpid" ]; then health_line pass "Momo 核心 PID：$hpid"; else health_line fail '未找到唯一 Momo 核心'; fi
    if printf '%s\n' "$ps" | grep -Eq ' (standalone|unknown)$' || [ "$(printf '%s\n' "$ps" | grep -c ' momo$')" -gt 1 ]; then health_line fail '存在独立、未知或重复核心进程；使用 sb conflicts 核实'; else health_line pass '未发现非 Momo 或重复核心'; fi
    if [ -x "$INIT" ]; then
        state=$("$INIT" status 2>/dev/null); case "$state" in running) health_line pass 'Momo 服务 running';; *) health_line fail 'Momo 状态不是 running';; esac
        if "$INIT" enabled >/dev/null 2>&1; then health_line pass 'Momo 开机自启已开启'; else health_line warn 'Momo 开机自启未开启'; fi
        if [ "$(get_hash "$INIT")" = "$EXPECTED" ]; then health_line pass 'Momo init 与已核验版本一致'; else health_line warn 'Momo init 版本变化；现有写操作保护可能拒绝执行'; fi
    else health_line fail 'Momo init 缺失'; fi
    flag=$(uci -q get sing-box.main.enabled 2>/dev/null); boot=0; [ ! -x "$standalone" ] || { "$standalone" enabled >/dev/null 2>&1 && boot=1; }
    if [ "$flag" = 0 ] && [ "$boot" = 0 ]; then health_line pass '独立 sing-box UCI 与自启均关闭'; else health_line warn '独立服务启用状态未确认或有风险；使用 sb conflicts'; fi
    hversion=$(installed_version); db=$(pkg_db_version)
    if sync_base "$hversion" >/dev/null; then
        if sync_current "$hversion"; then health_line pass "定制核心 $hversion 校验通过，APK 基线 $db"
        else health_line fail '定制核心校验失败，请核对二进制与 APK 基线'; fi
    elif valid_version "$hversion"; then
        if [ "$db" = "$hversion-r0" ]; then health_line pass "内核与 APK 登记一致：$hversion / $db"; else health_line warn "内核 $hversion 与 APK 登记不一致或非预期包版本"; fi
    else health_line fail '无法获取标准正式版内核版本'; fi
    if [ -n "$hpid" ]; then disk=$(get_hash /usr/bin/sing-box 2>/dev/null); live=$(get_hash "/proc/$hpid/exe" 2>/dev/null); if [ -n "$disk" ] && [ "$disk" = "$live" ]; then health_line pass '实际运行核心与磁盘二进制 SHA256 一致'; else health_line fail '运行核心与磁盘不一致或无法读取'; fi; else health_line skip '运行二进制校验'; fi
    health_section 2
    if profile >/dev/null 2>&1; then
        hprofile=1; health_line pass "已识别仅核心模式订阅：$ID（地址隐藏）"
        if check_file "$SUB"; then health_line pass '订阅配置通过 sing-box check'; else health_line fail '订阅配置校验失败'; fi
        if check_file "$RUN"; then health_line pass '运行配置通过 sing-box check'; else health_line fail '运行配置校验失败'; fi
        if normalize "$SUB" "$htmp/sub" && normalize "$RUN" "$htmp/run"; then
            if cmp -s "$htmp/sub" "$htmp/run"; then health_line pass '订阅与运行配置规范化后完全一致'; else health_line warn '订阅与运行配置存在差异；检查是否尚未应用'; fi
        else health_line warn '无法规范化比较配置'; fi
        submode=$(health_mode "$SUB"); runmode=$(health_mode "$RUN")
        if [ "$submode" = 600 ] && [ "$runmode" = 600 ]; then health_line pass '敏感配置权限均为 600';
        elif [ "$submode" = 未知 ] || [ "$runmode" = 未知 ]; then health_line warn "配置权限未能完整核实（订阅 $submode，运行 $runmode）；检查凭据保护";
        else health_line warn "配置权限不是 600（订阅 $submode，运行 $runmode）；检查凭据保护"; fi
    else health_line fail '当前订阅模式或配置文件不完整'; fi
    if [ "$(uci -q get momo.config.test_profile)" = 1 ] && [ "$(uci -q get momo.procd.fast_reload)" = 0 ]; then health_line pass 'Momo 配置检查开启、快速重载关闭'; else health_line warn 'Momo 配置检查/快速重载设置与核验环境不同'; fi
    if [ -z "$(uci changes momo 2>/dev/null)" ] && [ -z "$(uci changes sing-box 2>/dev/null)" ]; then health_line pass '未发现待提交的 Momo/sing-box UCI 修改'; else health_line warn '存在待提交的 UCI 修改；体检仅反映当前现场'; fi
    if [ -n "$hpid" ] && api_get version | jsonfilter -e '@.version' 2>/dev/null | grep -q .; then health_line pass 'Clash API 正常'; else health_line fail 'Clash API 未通过探测'; fi
    health_section 3
    if [ -n "$hpid" ]; then
        port=$(jsonfilter -i "$RUN" -e '@.inbounds[@.type="mixed"].listen_port' 2>/dev/null | head -n 1)
        if [ -z "$port" ]; then health_line skip '没有可识别的 mixed 入站；不测试 Google 204'; elif proxy_probe; then health_line pass '通过本机 mixed 代理访问 Google 204 成功'; else health_line warn 'Google 204 单次代理探测失败；检查当前出口与日志（不自动切换）'; fi
    else health_line skip '核心未运行，不进行代理探测'; fi
    if command -v nslookup >/dev/null 2>&1; then
        if health_dns_probe www.baidu.com "$htmp/dns"; then health_line pass '路由器系统默认 DNS 返回国内域名 IPv4'; else health_line warn '系统默认 DNS 探测未确认成功（6 秒上限）'; fi
    else health_line skip '本机没有 nslookup'; fi
    if [ -x /etc/init.d/mosdns ]; then
        state=$(/etc/init.d/mosdns status 2>/dev/null); case "$state" in running) health_line pass 'MosDNS 服务 running';; *) health_line fail '已安装 MosDNS，但服务状态非 running';; esac
        if /etc/init.d/mosdns enabled >/dev/null 2>&1; then health_line pass 'MosDNS 开机自启开启'; else health_line warn 'MosDNS 开机自启未开启'; fi
    else health_line skip '本机未安装 MosDNS（不适用）'; fi
    health_note 'DNS 探测仅覆盖本机系统解析。'
    if rp_present; then
        if rp_status >/dev/null 2>&1; then health_line pass '旁路由 IPv4 HTTPS 回程组件抽查通过';
        else health_line warn '检测到回程组件但未通过检查；使用 sb return doctor 核实'; fi
    else health_note '未启用可选回程组件（不影响普通代理部署）'; fi
    health_section 4
    health_resources
    health_section 5
    health_recovery
    if [ "$hprofile" = 1 ]; then
        bp=$(baseline_path) || bp=''
        if [ -n "$bp" ] && { [ -e "$bp" ] || [ -L "$bp" ]; }; then
            if subscription_inventory "$SUB" "$htmp/baseline.current" && baseline_compare "$bp" "$htmp/baseline.current" > "$htmp/baseline.report"; then health_line pass '持久订阅基准检查通过';
            else health_line warn '持久订阅基准未通过；请执行 sb baseline-show'; fi
        else health_note '未设置持久订阅基准；可执行 sb baseline-set current 或指定历史备份'; fi
    fi
    health_section 6
    if log_snapshot "$htmp/core.log" && now=$(date +%s) && log_stats "$htmp/core.log" 300 "$now" > "$htmp/log5" && log_stats "$htmp/core.log" 86400 "$now" > "$htmp/log24"; then
        IFS='|' read -r kind rows e w f tmo dns tls cancel reset first last bad future < "$htmp/log5"
        if [ "$kind" != summary ] || [ "$first" -lt 0 ]; then health_line skip '核心日志无可解析时间戳';
        elif [ "$rows" -eq 0 ]; then health_line skip '最近5分钟现存日志无记录，不能确认完整覆盖';
        elif [ "$((e+w+f))" -eq 0 ]; then if [ "$first" -gt "$((now-300))" ]; then health_line pass "最近5分钟现存 $rows 行未发现 ERROR/WARN/FATAL（窗口覆盖不完整）"; else health_line pass "最近5分钟现存 $rows 行未发现 ERROR/WARN/FATAL"; fi;
        else health_line warn "最近5分钟现存 $rows 行：ERROR $e / WARN $w / FATAL $f；超时 $tmo / DNS $dns / TLS $tls / 取消 $cancel（类别可重叠）"; fi
        if [ "$first" -ge 0 ] && [ "$first" -gt "$((now-300))" ]; then health_note '最近5分钟日志覆盖不完整（起点晚于窗口起点）'; fi
        [ "$((bad+future))" -eq 0 ] || health_note "未统计：无法解析 $bad 行，未来时间 $future 行"
        IFS='|' read -r kind rows e w f tmo dns tls cancel reset first last bad future < "$htmp/log24"
        if [ "$kind" = summary ] && [ "$first" -ge 0 ]; then
            health_note "最近24小时现存日志：ERROR $e / WARN $w / FATAL $f；超时 $tmo / DNS $dns / TLS $tls / 取消 $cancel（含最近5分钟，不计入当前警告）"
            [ "$first" -le "$((now-86400))" ] || health_note '24小时日志覆盖不完整（可能已清理/轮转）'
        fi
        health_note '日志统计仅覆盖当前文件；详细统计：sb errors all'
    else health_line skip '无法读取或统计核心日志'; fi
    if [ -n "$hpid" ] && [ "$(core_pid)" != "$hpid" ]; then health_line warn '体检期间核心 PID 发生变化；建议重新检查'; fi
    health_render
    if [ "$hf" -gt 0 ]; then exit 1; fi
    exit 0
)

# Self-update only replaces /usr/bin/sb, never touches Momo or the kernel.
SELF_REPO=chinahhy/MomoPilot
SELF_PATH=/usr/bin/sb
SELF_DIR=$BASE/self
self_version() {
    [ -f "$1" ] && [ ! -L "$1" ] || return 1
    awk '/^VERSION=[0-9]+\.[0-9]+\.[0-9]+$/{v=substr($0,9);n++} END{if(n==1)print v;else exit 1}' "$1"
}
self_validate() {
    local file="$1" expected="$2"
    [ -s "$file" ] && [ ! -L "$file" ] && [ "$(head -n 1 "$file")" = '#!/bin/sh' ] &&
    [ "$(wc -c < "$file")" -le 1048576 ] && [ "$(self_version "$file")" = "$expected" ] && sh -n "$file"
}
self_release() {
    local d="$1" tag name info
    release_get "https://api.github.com/repos/$SELF_REPO/releases/latest" "$d/release.json" 30 || { fail '无法读取 sb 正式 Release（仓库未发布、网络或访问权限问题）'; return 1; }
    tag=$(jsonfilter -i "$d/release.json" -e '@.tag_name' 2>/dev/null) || return 1
    [ "$(jsonfilter -i "$d/release.json" -e '@.prerelease' 2>/dev/null)" = false ] && [ "$(jsonfilter -i "$d/release.json" -e '@.draft' 2>/dev/null)" = false ] || return 1
    SELF_TARGET=${tag#v}; valid_version "$SELF_TARGET" && [ "$tag" = "v$SELF_TARGET" ] || return 1
    name=MomoPilot-v$SELF_TARGET.sh
    info=$(asset_info "$d/release.json" "$name")
    SELF_HASH=$(printf '%s\n' "$info" | sed -n '1s/^sha256://p'); SELF_URL=$(printf '%s\n' "$info" | sed -n '2p'); SELF_SIZE=$(printf '%s\n' "$info" | sed -n '3p')
    printf '%s\n' "$SELF_HASH" | grep -Eq '^[0-9a-f]{64}$' && [ "$SELF_URL" = "https://github.com/$SELF_REPO/releases/download/$tag/$name" ] || { fail '正式 Release 缺少可验证的脚本资产或 SHA256'; return 1; }
    case "$SELF_SIZE" in ''|*[!0-9]*) return 1;; esac
    [ "$SELF_SIZE" -gt 0 ] && [ "$SELF_SIZE" -le 1048576 ]
}
self_check() (
    local d
    d=$(mktemp -d /tmp/sb.selfcheck.XXXXXX) || exit 1; trap 'rm -rf "$d"' EXIT
    self_release "$d" || exit 1
    say "当前 sb：v$VERSION；正式 Release：v$SELF_TARGET"
    case "$(version_cmp "$VERSION" "$SELF_TARGET")" in -1) say '可执行 sb self-update 更新';; 0) say '已是最新正式版';; 1) say '本机版本更高，不自动降级';; *) exit 1;; esac
)
self_backup() {
    local d hash v
    v=$(self_version "$SELF_PATH") && [ "$v" = "$VERSION" ] && self_validate "$SELF_PATH" "$VERSION" || return 1
    [ ! -L "$SELF_DIR" ] && mkdir -p "$SELF_DIR" && chmod 700 "$SELF_DIR" || return 1
    d=$(mktemp -d "$SELF_DIR/$(date +%Y%m%d-%H%M%S).XXXXXX") || return 1
    if cp "$SELF_PATH" "$d/sb" && hash=$(get_hash "$d/sb") && [ -n "$hash" ] && [ "$hash" = "$(get_hash "$SELF_PATH")" ] && printf '%s\n' "$hash" > "$d/sha256" && chmod 600 "$d/sb" "$d/sha256"; then say "$d"; else rm -rf "$d"; return 1; fi
}
self_replace() {
    local file="$1" expected="$2" hash="$3" tmp backup
    self_validate "$file" "$expected" && [ "$(get_hash "$file")" = "$hash" ] || { fail '候选脚本版本、语法或 SHA256 不符'; return 1; }
    backup=$(self_backup) || { fail '无法备份当前工具'; return 1; }
    tmp=$(mktemp "${SELF_PATH%/*}/.sb.self.XXXXXX") || return 1
    if cp "$file" "$tmp" && chmod 755 "$tmp" && self_validate "$tmp" "$expected" && [ "$(get_hash "$tmp")" = "$hash" ] && [ "$(get_hash "$SELF_PATH")" = "$(cat "$backup/sha256")" ] && mv -f "$tmp" "$SELF_PATH"; then
        record "sb 自身切换 $VERSION → $expected；备份 ${backup##*/}"
        say "[成功] sb v$expected 已原子安装；旧版备份：$backup"
        say '不重启 Momo；退出当前菜单后重新运行 sb version / sb health。'; return 0
    fi
    rm -f "$tmp"; fail "工具替换失败，备份：$backup"
}
self_update() (
    private_dir || exit 1; exec 9>"$LOCK" || exit 1; flock -n 9 || { fail '其他 sb 写操作正在执行'; exit 1; }
    local d
    d=$(mktemp -d /tmp/sb.selfupdate.XXXXXX) || exit 1; trap 'rm -rf "$d"' EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    self_release "$d" || exit 1
    [ "$(version_cmp "$VERSION" "$SELF_TARGET")" = -1 ] || { say '没有可升级的正式版本；不自动降级'; exit 0; }
    say "sb v$VERSION → v$SELF_TARGET；正式 Release SHA256：$SELF_HASH"
    release_get "$SELF_URL" "$d/new.sh" 60 || { fail '下载脚本失败'; exit 1; }
    [ "$(wc -c < "$d/new.sh")" -eq "$SELF_SIZE" ] && [ "$(get_hash "$d/new.sh")" = "$SELF_HASH" ] && self_validate "$d/new.sh" "$SELF_TARGET" || { fail '脚本校验失败'; exit 1; }
    say '已校验 GitHub Release 资产摘要、大小、版本及 Shell 语法；未执行候选脚本。'
    say 'SHA256 来自同一 GitHub 仓库，并非独立数字签名；请确保信任发布者。'
    confirm '替换 sb 自身？不重启 Momo' || exit 0
    self_replace "$d/new.sh" "$SELF_TARGET" "$SELF_HASH"
)
self_rollback() (
    private_dir || exit 1; exec 9>"$LOCK" || exit 1; flock -n 9 || { fail '其他 sb 写操作正在执行'; exit 1; }
    local name="${1:-}" d hash v found=''
    [ ! -L "$SELF_DIR" ] || exit 1
    for d in "$SELF_DIR"/*; do
        [ -d "$d" ] && [ ! -L "$d" ] && [ -f "$d/sha256" ] && [ ! -L "$d/sha256" ] || continue
        hash=$(cat "$d/sha256"); v=$(self_version "$d/sb") || continue
        valid_version "$v" && printf '%s\n' "$hash" | grep -Eq '^[0-9a-f]{64}$' && [ "$(get_hash "$d/sb")" = "$hash" ] && self_validate "$d/sb" "$v" || continue
        say "  ${d##*/}  v$v"; found=1
    done
    [ -n "$found" ] || { fail '没有已校验的自更新备份；旧版手工安装备份仍可人工恢复'; exit 1; }
    if [ -z "$name" ]; then printf '输入要恢复的备份名称（回车取消）：'; IFS= read -r name || exit 0; fi
    [ -n "$name" ] || exit 0
    case "$name" in *[!A-Za-z0-9._-]*|.*) exit 1;; esac
    d=$SELF_DIR/$name
    [ -d "$d" ] && [ ! -L "$d" ] && [ -f "$d/sha256" ] && [ ! -L "$d/sha256" ] || exit 1
    hash=$(cat "$d/sha256"); v=$(self_version "$d/sb") || exit 1
    valid_version "$v" && printf '%s\n' "$hash" | grep -Eq '^[0-9a-f]{64}$' && [ "$(get_hash "$d/sb")" = "$hash" ] && self_validate "$d/sb" "$v" || { fail '备份校验失败'; exit 1; }
    confirm "恢复 sb v$v？不重启 Momo" || exit 0
    self_replace "$d/sb" "$v" "$hash"
)

help_text() { cat <<'EOF'
MomoPilot — Momo 仅核心运维
sb health [detail]    一键体检（默认简报，detail 显示全部明细，只读）
sb status             状态、版本、API
sb check              检查当前订阅及运行配置
sb update             下载、校验、节点完整性保护、确认后应用；启动异常自动回滚
sb schedule status    查看安全定时订阅更新
sb schedule enable HH:MM  确认后每天定时安全更新（local + 有效基准）
sb schedule disable   确认后关闭专属计划
sb schedule run       已启用时立即执行同一无人值守策略
sb schedule logs      查看最近 80 条定时更新结果
sb subscription-check  只下载、校验并比较节点，不应用（高风险返回3）
sb baseline-show      查看当前订阅与持久基准
sb baseline-set current|备份名称  明确确认后建立或替换持久基准
sb github-token status|set|test|clear  GitHub API 认证管理（status 仅本地，test 在线验证）
sb self-check         查询 sb 正式 Release
sb self-update        确认后校验并原子替换 sb，不重启 Momo
sb self-rollback [备份名称]  恢复已校验的自更新备份
sb start/stop/reload   启动/停止/重载 Momo（需确认）
sb restart             安全重启，验证新核心身份及 API
sb recover             分步停止并启动；残留进程时拒绝盲目强杀
sb conflicts           检查服务进程归属、UCI 与自启
sb conflict-fix        确认后修正独立服务启用（仅无冲突进程时）
sb kernel-info         内核与 APK 信息
sb kernel-update       官方核心默认 Y，Sync 核心需 YES 确认，失败尝试回退
sb kernel-rollback [目录] [版本]  使用本地已校验 APK 回滚（需确认）
sb kernel-check        对比官方正式版，定制核心另查对应 Sync 发布
sb kernel-prepare [版本] 仅预检。Sync 从 GitHub 验证匹配资产，临时文件自动清理
Sync 模式下菜单 13 仅升级已登记的定制核心，菜单 14 仅回退上一份定制核心并保留 sb。
sb log                本机查看最近 80 行原始日志（可能含敏感内容）
sb follow             本机跟踪日志，Ctrl+C 退出
sb errors [5m|1h|24h|all]  按时间窗口统计错误、超时节点及入口（默认1h）
sb nodes              只读代理组出口
sb diagnose           状态、配置检查、错误统计、代理组
sb backup             备份当前订阅及运行配置
sb backups            列出备份
sb rollback NAME      恢复同订阅 ID 历史备份，需通过当前基线检查
sb kernel-emergency [目录] [版本]  无健康基线时紧急离线回滚（需确认）
sb config-diff        对比最新匹配备份与当前配置
sb storage            查看存储占用
sb storage-clean      确认后去重和保留普通备份/旧脚本
sb history            最近操作记录
sb version            工具及内核版本
sb return doctor      回程环境只读检查（开发候选）
sb return status      识别现有 V3 回程服务
sb return compare     精确对比规则，不写入
sb return stats       查看回程计数
sb return plan        预览候选规则，不写入
sb return bundle      在 /tmp 生成候选服务包，不安装
sb return install --test-device  仅备用设备，确认后全新安装
sb return adopt       无损登记已有 V3
sb return backup      备份已登记组件
sb return backups     列出回程备份
sb return update --test-device  更新受管测试设备持久脚本
sb return rollback NAME  回滚受管持久脚本（规则不变）
sb return preserve    确认后加入固件升级保留名单
sb return uninstall [--test-device]  解除登记或卸载测试设备
sb help               帮助
说明：不修改原生 UCI 订阅统计、仅显式启用时管理专属 Cron。存储整理需确认，唯一 APK 和内核备份永久保留。
新版本应先在测试设备验证；自更新依赖 chinahhy/MomoPilot 正式 Release。订阅无人值守更新默认关闭；不会自动升级内核或 sb。
EOF
}
# Menu-only presentation; no changes to service/update/rollback routines.
menu_color() {
    if [ -t 1 ] && [ "${TERM:-dumb}" != dumb ] && [ -z "${NO_COLOR:-}" ]; then
        printf '\033[%sm%s\033[0m\n' "$1" "$2"
    else
        say "$2"
    fi
}
menu_header() {
    local release kernel pid
    release=$(sed -n "s/^DISTRIB_RELEASE='\(.*\)'/\1/p" /etc/openwrt_release 2>/dev/null)
    kernel=$(sing-box version 2>/dev/null | head -n 1)
    printf '\n'
    menu_color '1;36' '========================================'
    menu_color '1;36' '       MomoPilot · Momo 运维管理工具'
    menu_color '1;36' '========================================'
    say "  工具版本：v$VERSION"
    say "  系统版本：ImmortalWrt ${release:-未知}"
    say "  内核版本：${kernel:-未检测到}"
    if pid=$(core_pid); then
        menu_color '32' "  核心状态：● 运行中（PID $pid）"
    else
        menu_color '31' '  核心状态：● 未检测到运行进程'
    fi
    menu_color '1;36' '  ─────── 日常管理 ───────'
    say '  01. 一键体检（简报）'
    say '  02. 查看运行状态'
    say '  03. 安全更新订阅'
    say '  04. 校验配置文件'
    menu_color '1;36' '  ─────── 服务管理 ───────'
    say '  05. 启动 Momo'
    say '  06. 停止 Momo'
    say '  07. 重载服务'
    say '  08. 安全重启服务'
    say '  09. 分步恢复服务（不盲目杀进程）'
    say '  10. 检测服务冲突'
    say '  11. 修正独立服务启用风险'
    menu_color '1;36' '  ─────── 内核管理 ───────'
    say '  12. 查看内核详细信息'
    say '  13. 检查并更新 sing-box 内核'
    say '  14. 回滚 sing-box 内核'
    menu_color '1;36' '  ─────── 故障诊断 ───────'
    say '  15. 查看历史日志'
    say '  16. 实时跟踪日志'
    say '  17. 分析连接异常（5分钟/1小时/24小时）'
    say '  18. 查看代理组及节点'
    say '  19. 综合网络诊断'
    menu_color '1;36' '  ─────── 备份恢复 ───────'
    say '  20. 创建配置备份'
    say '  21. 查看历史备份'
    say '  22. 恢复历史备份'
    menu_color '1;36' '  ─────── 其他功能 ───────'
    say '  23. 版本信息及帮助'
    say '  24. 紧急内核回滚（无需当前核心正常）'
    say '  25. 配置差异检查'
    say '  26. 查看存储占用'
    say '  27. 整理 APK 与历史备份'
    say '  28. 查看操作历史'
    say '  29. 预检订阅完整性（不应用）'
    say '  30. 查看持久订阅基准'
    say '  31. 建立或替换订阅基准'
    menu_color '1;36' '  ─────── 工具维护 ───────'
    say '  32. 检查 sb 新版本'
    say '  33. 安全更新 sb 工具'
    say '  34. 回滚 sb 工具'
    say '  35. 回程环境检测（只读）'
    say '  36. 回程统计'
    say '  37. 安全定时订阅更新状态'
    say '  38. 设置每日安全订阅更新'
    say '  39. 关闭安全定时订阅更新'
    say '  40. 立即执行安全定时更新'
    say '  41. 安全定时更新日志'
    say '  42. 配置或更换 GitHub Token（隐藏输入）'
    say '  43. 验证 GitHub Token 与剩余额度'
    say '  44. 清除 GitHub Token'
    say '  00. 退出工具'
    printf '\n'
    say '  支持数字、status 或 sb status 等命令。'
}
menu_follow() {
    # Keep Ctrl+C in the interactive menu instead of exiting sb.
    trap ':' INT
    tail -n 30 -f "$CORELOG"
    local rc=$?
    trap - INT
    case "$rc" in 0|130) return 0;; *) return "$rc";; esac
}
menu_rollback() {
    local name
    list_backups
    printf '备份名称（回车取消）：'
    IFS= read -r name || return 0
    [ -n "$name" ] || { say '已取消。'; return 0; }
    transaction rollback "$name"
}
menu() {
    local choice rc pause
    while :; do
        menu_header
        printf '  请输入操作编号：'
        IFS= read -r choice || return 0
        choice=$(printf '%s' "$choice" | sed 's/^[[:space:]]*//; s/[[:space:]]*$//; s/^sb[[:space:]][[:space:]]*//')
        [ -n "$choice" ] || continue
        printf '\n'
        rc=0
        case "$choice" in
            1|01|health) health_report || rc=$?;;
            health-detail|"health detail"|"health --detail") health_report detail || rc=$?;;
            2|02|status) status || rc=$?;;
            3|03|update) transaction update || rc=$?;;
            4|04|check) checks || rc=$?;;
            5|05|start) service_action start || rc=$?;;
            6|06|stop) service_action stop || rc=$?;;
            7|07|reload) service_action reload || rc=$?;;
            8|08|restart) service_restart || rc=$?;;
            9|09|recover) service_action recover || rc=$?;;
            10|conflicts) conflicts || rc=$?;;
            11|conflict-fix) conflict_fix || rc=$?;;
            12|kernel-info) kernel_info || rc=$?;;
            13|kernel-update) kernel_check prepare || rc=$?;;
            14|kernel-rollback) kernel_rollback || rc=$?;;
            kernel-check) kernel_check || rc=$?;;
            15|log) tail -n 80 "$CORELOG" || rc=$?;;
            16|follow) menu_follow || rc=$?;;
            17|errors) errors all || rc=$?;;
            "errors 5m") errors 5m || rc=$?;;
            "errors 1h") errors 1h || rc=$?;;
            "errors 24h") errors 24h || rc=$?;;
            18|nodes) node_status || rc=$?;;
            19|diagnose) status || rc=1; checks || rc=1; errors || rc=1; node_status || rc=1; conflicts || rc=1;;
            20|backup) backup_only || rc=$?;;
            21|backups) list_backups || rc=$?;;
            22|rollback) menu_rollback || rc=$?;;
            23|help|-h|--help) help_text;;
            24|kernel-emergency) emergency_rollback || rc=$?;;
            25|config-diff) latest_config_diff || rc=$?;;
            26|storage) storage_info || rc=$?;;
            27|storage-clean) storage_maintain || rc=$?;;
            28|history) operation_history || rc=$?;;
            29|subscription-check) subscription_preview || rc=$?;;
            30|baseline-show) baseline_show || rc=$?;;
            31|baseline-set) say '输入 current 或同订阅 ID 的历史备份名称：'; IFS= read -r source && baseline_set "$source" || rc=$?;;
            32|self-check) self_check || rc=$?;;
            33|self-update) self_update || rc=$?; [ "$rc" -ne 0 ] || return 0;;
            34|self-rollback) self_rollback || rc=$?; [ "$rc" -ne 0 ] || return 0;;
            35|"return doctor") rp_dispatch doctor || rc=$?;;
            36|"return stats") rp_dispatch stats || rc=$?;;
            37|"schedule status") schedule_dispatch status || rc=$?;;
            38) printf "输入每日时间 HH:MM："; IFS= read -r when && schedule_dispatch enable "$when" || rc=$?;;
            39|"schedule disable") schedule_dispatch disable || rc=$?;;
            40|"schedule run") schedule_dispatch run || rc=$?;;
            41|"schedule logs") schedule_dispatch logs || rc=$?;;
            42|"github-token set") github_token_dispatch set || rc=$?;;
            43|"github-token test") github_token_dispatch test || rc=$?;;
            44|"github-token clear") github_token_dispatch clear || rc=$?;;
            "github-token status") github_token_dispatch status || rc=$?;;
            "return status") rp_dispatch status || rc=$?;;
            "return plan") rp_dispatch plan || rc=$?;;
            version) say "sb $VERSION"; sing-box version 2>/dev/null | head -n 1;;
            0|00|exit|quit|q) return 0;;
            *) menu_color '33' '无效选项，请输入菜单编号或命令。'; rc=2;;
        esac
        printf '\n'
        if [ "$rc" -eq 0 ]; then
            menu_color '32' '[操作结束]'
        elif [ "$rc" -ne 2 ]; then
            menu_color '31' "[操作未通过] 返回码：$rc，请查看上方提示。"
        fi
        printf '按回车返回主菜单……'
        IFS= read -r pause || return 0
    done
}
# BEGIN RETURN MODULE (read-only candidate)
# Only the observed single-LAN IPv4 TCP/443 DNAT path is in scope.
RP_TABLE=19914
RP_PREF=8996
RP_MARK=0x40000000
RP_NFT=hoya_ikuai_return
RP_INIT=/etc/init.d/hoya-ikuai-return
RP_CONFIG=/etc/hoya-ikuai-return.nft
RP_HOTPLUG=/etc/hotplug.d/iface/92-hoya-ikuai-return

rp_fail() { printf '[回程] %s\n' "$*" >&2; return 1; }
rp_ipv4() {
    printf '%s\n' "$1" | awk -F. '
        NF!=4 {exit 1}
        {for(i=1;i<=4;i++)if($i!~/^[0-9]+$/||$i>255||($i!="0"&&$i~/^0/))exit 1}
        END{if(NR!=1)exit 1}'
}
rp_mac() {
    printf '%s\n' "$1" | grep -Eq '^[0-9a-f][02468ace](:[0-9a-f][0-9a-f]){5}$' &&
        [ "$1" != 00:00:00:00:00:00 ]
}
# Exactly one default route with a single explicit nexthop; no policy guess.
rp_default() {
    awk '
        NF {n++; if($1!="default")bad=1;
          for(i=2;i<=NF;i++){
            if($i=="via"){v=$(i+1);nv++}
            if($i=="dev"){d=$(i+1);nd++}
            if($i=="nexthop"||$i=="linkdown")bad=1
          }}
        END{if(n!=1||nv!=1||nd!=1||bad||v==""||d=="")exit 1;print v,d}'
}
rp_addr() {
    awk '$1=="inet" {
      for(i=2;i<NF;i++) if($i=="scope"&&$(i+1)=="global"){n++;a=$2}
    } END{if(n!=1||a=="")exit 1;print a}'
}
# Compute CIDR, broadcast, and a usable probe IP, excluding local and gateway.
rp_network() {
    local addr="$1" gateway="$2" ip prefix
    ip=${addr%/*}; prefix=${addr##*/}
    [ "$ip" != "$addr" ] && rp_ipv4 "$ip" && rp_ipv4 "$gateway" || return 1
    case "$prefix" in 16|17|18|19|20|21|22|23|24|25|26|27|28|29) ;; *) return 1;; esac
    awk -v ip="$ip" -v gw="$gateway" -v p="$prefix" '
      function num(s,a){split(s,a,".");return ((a[1]*256+a[2])*256+a[3])*256+a[4]}
      function str(n){return sprintf("%d.%d.%d.%d",int(n/16777216),int(n/65536)%256,int(n/256)%256,n%256)}
      BEGIN {
        i=num(ip);g=num(gw);size=1;for(k=p;k<32;k++)size*=2;n=int(i/size)*size;b=n+size-1;
        if(g<=n||g>=b||i<=n||i>=b||i==g)exit 1;
        for(q=n+1;q<b;q++)if(q!=i&&q!=g){print str(n) "/" p,str(b),str(q);exit}
        exit 1
      }'
}
rp_neighbor() {
    awk -v g="$1" -v d="$2" '
       $1==g {n++; good=0; dev=""; mac="";
        for(i=2;i<=NF;i++){
          if($i=="dev")dev=$(i+1);
          if($i=="lladdr")mac=$(i+1);
          if($i~/^(REACHABLE|STALE|DELAY|PROBE|PERMANENT)$/)good=1;
          if($i~/^(FAILED|INCOMPLETE)$/)bad=1
        }
        if(dev==d&&good&&mac!="")m=mac;else bad=1}
       END{if(n!=1||bad||m=="")exit 1;print tolower(m)}'
}
rp_direct() {
    awk -v d="$1" -v s="$2" '
      NR==1 {for(i=1;i<NF;i++){
        if($i=="via")via=1;
        if($i=="dev"&&$(i+1)==d)dev=1;
        if($i=="src"&&$(i+1)==s)src=1
      }}
      END{exit !(dev&&src&&!via)}'
}
rp_discover() {
    local line info raw
    for cmd in ip nft awk grep cmp jsonfilter ubus; do
        command -v "$cmd" >/dev/null 2>&1 || { rp_fail "缺少依赖：$cmd"; return 1; }
    done
    [ -r /etc/openwrt_release ] || { rp_fail '仅支持 OpenWrt/ImmortalWrt 候选环境'; return 1; }
    raw=$(ip -4 route show table main default 2>/dev/null) || return 1
    line=$(printf '%s\n' "$raw" | rp_default) || { rp_fail '默认路由不唯一或不支持'; return 1; }
    RP_GATEWAY=${line%% *}; RP_DEV=${line#* }
    rp_ipv4 "$RP_GATEWAY" || return 1
    case "$RP_DEV" in ''|*[!A-Za-z0-9_.-]*) rp_fail '接口名称不支持'; return 1;; esac
    info=$(ubus call network.interface.lan status 2>/dev/null |
        jsonfilter -e '@.l3_device' 2>/dev/null) || return 1
    [ "$info" = "$RP_DEV" ] || { rp_fail '默认路由接口与 LAN 不一致；停止自动识别'; return 1; }
    raw=$(ip -4 addr show dev "$RP_DEV" 2>/dev/null) || return 1
    RP_ADDR=$(printf '%s\n' "$raw" | rp_addr) || { rp_fail 'LAN 全局 IPv4 地址不唯一'; return 1; }
    RP_LOCAL=${RP_ADDR%/*}
    line=$(rp_network "$RP_ADDR" "$RP_GATEWAY") || { rp_fail '地址或网段不受支持（仅 /16 至 /29）'; return 1; }
    RP_NET=${line%% *}; line=${line#* }; RP_BROADCAST=${line%% *}; RP_PROBE=${line#* }
    RP_NETADDR=${RP_NET%/*}
    ip -4 route get "$RP_GATEWAY" 2>/dev/null | rp_direct "$RP_DEV" "$RP_LOCAL" ||
        { rp_fail '主路由不在 LAN 直接可达路径'; return 1; }
    raw=$(ip -4 neigh show 2>/dev/null) || return 1
    RP_MAC=$(printf '%s\n' "$raw" | rp_neighbor "$RP_GATEWAY" "$RP_DEV") &&
        rp_mac "$RP_MAC" || { rp_fail '无法从邻居表唯一确认主路由 MAC；不自动猜测'; return 1; }
    # Existing MomoPilot supports Momo core-only. Do not infer other redirect modes.
    profile >/dev/null 2>&1 && core_pid >/dev/null 2>&1 ||
        { rp_fail '未确认 Momo 仅核心模式及唯一运行核心'; return 1; }
    [ "$(jsonfilter -i "$RUN" -e '@.inbounds[@.type="tun"].auto_route' 2>/dev/null)" = true ] &&
    [ "$(jsonfilter -i "$RUN" -e '@.inbounds[@.type="tun"].auto_redirect' 2>/dev/null)" = true ] ||
        { rp_fail '未确认 sing-box TUN auto_route 与 auto_redirect'; return 1; }
    nft list table inet sing-box >/dev/null 2>&1 ||
        { rp_fail '未找到 sing-box nftables 表'; return 1; }
}
rp_summary() {
    printf 'LAN：%s %s\n主路由：%s (%s)\n旁路由：%s\n专用路由表：%s\n优先级：%s\n标记：%s\n' \
        "$RP_DEV" "$RP_NET" "$RP_GATEWAY" "$RP_MAC" "$RP_LOCAL" "$RP_TABLE" "$RP_PREF" "$RP_MARK"
    say '范围：IPv4 TCP/443；UDP、QUIC、IPv6、其他端口不自动扩展。'
    say '主路由 MAC 来自当前邻居表，安装前仍须确认真实拓扑。'
}
rp_rules() {
    local exclusions
    exclusions=$(rp_exclusions) || return 1
    cat <<NFT
table inet $RP_NFT {
    chain record_redirected_syn {
        type filter hook input priority mangle; policy accept;
        iifname "$RP_DEV" ether saddr $RP_MAC ip saddr $RP_NET ip saddr != { $exclusions } ip daddr $RP_LOCAL meta l4proto tcp ct direction original ct state new ct status dnat ct original ip daddr != $RP_NET ct original proto-dst 443 tcp flags & (syn | ack) == syn counter ct mark set ct mark | $RP_MARK
    }
    chain return_through_ikuai {
        type route hook output priority mangle + 3; policy accept;
        ip daddr $RP_NET ip daddr != { $exclusions } meta l4proto tcp ct direction reply ct status dnat ct mark & $RP_MARK == $RP_MARK counter meta mark set meta mark | $RP_MARK
    }
}
NFT
}
rp_routes() { ip -4 route show table "$RP_TABLE" 2>/dev/null | awk '{$1=$1;print}'; }
rp_policy() { ip -4 rule show | awk -v p="$RP_PREF:" -v t="$RP_TABLE" '$1==p || $0 ~ ("lookup " t "([[:space:]]|$)") {$1=$1;print}'; }
rp_expected_route() { printf '%s via %s dev %s onlink\n' "$RP_NET" "$RP_GATEWAY" "$RP_DEV"; }
rp_expected_rule() { printf '%s: from all to %s fwmark %s/%s lookup %s\n' "$RP_PREF" "$RP_NET" "$RP_MARK" "$RP_MARK" "$RP_TABLE"; }
# Distinguish no installation from a partial installation; no mutation in either case.
rp_present() {
    [ -e "$RP_MANIFEST" ] || [ -L "$RP_MANIFEST" ] ||
    [ -e "$RP_INIT" ] || [ -L "$RP_INIT" ] ||
    [ -e "$RP_CONFIG" ] || [ -L "$RP_CONFIG" ] ||
    [ -e "$RP_HOTPLUG" ] || [ -L "$RP_HOTPLUG" ] ||
    nft list table inet "$RP_NFT" >/dev/null 2>&1 ||
    [ -n "$(rp_routes)" ] || [ -n "$(rp_policy)" ]
}
rp_status() {
    rp_discover || return 1
    if ! rp_present; then say '[回程] 未部署（可选模块，不是故障）'; return 2; fi
    [ -x "$RP_INIT" ] && [ ! -L "$RP_INIT" ] &&
    [ -s "$RP_CONFIG" ] && [ ! -L "$RP_CONFIG" ] &&
    [ -f "$RP_HOTPLUG" ] && [ ! -L "$RP_HOTPLUG" ] ||
        { rp_fail '发现回程组件，但文件不完整或是符号链接'; return 1; }
    "$RP_INIT" enabled >/dev/null 2>&1 || { rp_fail '未确认开机启动'; return 1; }
    [ "$(rp_routes)" = "$(rp_expected_route)" ] &&
    [ "$(rp_policy)" = "$(rp_expected_rule)" ] ||
        { rp_fail '策略路由或路由表与当前 LAN 不匹配'; return 1; }
    nft -s list table inet "$RP_NFT" 2>/dev/null | cmp -s - "$RP_CONFIG" ||
        { rp_fail '运行规则与持久配置不一致'; return 1; }
    # Verify all expected rule predicates, ignoring only whitespace and counter values.
    # nft stateless output canonicalizes set order and omits redundant TCP protocol match.
    local live
    live=$(nft -s list table inet "$RP_NFT" 2>/dev/null) || return 1
    printf '%s\n' "$live" | grep -Fq "ether saddr $RP_MAC ip saddr $RP_NET" &&
    printf '%s\n' "$live" | grep -Fq "ip daddr $RP_LOCAL" &&
    printf '%s\n' "$live" | grep -Fq "ct original ip daddr != $RP_NET ct original proto-dst 443" &&
    printf '%s\n' "$live" | grep -Fq "ct direction reply ct status dnat ct mark & $RP_MARK == $RP_MARK" ||
        { rp_fail '未确认现有规则与当前拓扑及 TCP/443 机制一致'; return 1; }
    ip -4 route get "$RP_PROBE" from "$RP_LOCAL" mark "$RP_MARK" 2>/dev/null |
        grep -Fq "via $RP_GATEWAY dev $RP_DEV" ||
        { rp_fail '带标记的回程路由未指向主路由'; return 1; }
    ip -4 route get "$RP_PROBE" 2>/dev/null | rp_direct "$RP_DEV" "$RP_LOCAL" ||
        { rp_fail '无标记 LAN 流量路径异常'; return 1; }
    say '[回程] 持久化 V3 兼容回程组件抽查通过。'
    if [ -e "$RP_MANIFEST" ] || [ -L "$RP_MANIFEST" ]; then
        if [ "${1:-}" != --replacing ]; then rp_owned || return 1; fi
        say "管理状态：$(rp_mode)"
    else say "管理状态：未登记"; fi
    say '仍须以实际客户端流量、重启及代理模式验收为准。'
}
rp_doctor() {
    rp_discover || return 1
    rp_summary
    if rp_present; then
        rp_status
    else
        local rules
        rules=$(nft -s list ruleset 2>/dev/null) ||
            { rp_fail '无法读取规则集'; return 1; }
        if printf '%s\n' "$rules" | grep -qi "$RP_MARK"; then
            rp_fail '现有规则出现候选标记，需人工检查'; return 1
        fi
        say '[回程] 未发现目标表或优先级占用；仅初步兼容性检查，不保证标记无冲突。'
        say '使用 sb return plan 查看候选规则。备用设备安装候选尚待实机验证；现有 V3 禁止覆盖。'
    fi
}
# Render a self-contained rc.common service, with values only from validated discovery.
rp_service() {
    printf '%s\n' '#!/bin/sh /etc/rc.common' 'START=98' 'STOP=11'
    printf "network='%s'\ngateway='%s'\ndevice='%s'\nlocal_ip='%s'\nprobe='%s'\ntable='%s'\npriority='%s'\nmark='%s'\nnft_table='%s'\nconfig='%s'\n" \
        "$RP_NET" "$RP_GATEWAY" "$RP_DEV" "$RP_LOCAL" "$RP_PROBE" "$RP_TABLE" "$RP_PREF" "$RP_MARK" "$RP_NFT" "$RP_CONFIG"
    cat <<'SERVICE'
# Generated by MomoPilot; single-LAN IPv4 TCP/443 only.
routes() { ip -4 route show table "$table" 2>/dev/null | awk '{$1=$1;print}'; }
policy() { ip -4 rule show | awk -v p="$priority:" -v t="$table" '$1==p || $0 ~ ("lookup " t "([[:space:]]|$)") {$1=$1;print}'; }
expected_route() { printf '%s via %s dev %s onlink\n' "$network" "$gateway" "$device"; }
expected_rule() { printf '%s: from all to %s fwmark %s/%s lookup %s\n' "$priority" "$network" "$mark" "$mark" "$table"; }
state_ok() {
    local r p
    r=$(routes); p=$(policy)
    [ -z "$r" ] || [ "$r" = "$(expected_route)" ] || return 1
    [ -z "$p" ] || [ "$p" = "$(expected_rule)" ] || return 1
}
add_route() { ip -4 route add table "$table" "$network" via "$gateway" dev "$device" onlink; }
del_route() { ip -4 route del table "$table" "$network" via "$gateway" dev "$device" onlink; }
add_rule() { ip -4 rule add pref "$priority" to "$network" fwmark "$mark/$mark" lookup "$table"; }
del_rule() { ip -4 rule del pref "$priority" to "$network" fwmark "$mark/$mark" lookup "$table"; }
table_exists() { nft list table inet "$nft_table" >/dev/null 2>&1; }
table_ours() { nft -s list table inet "$nft_table" | cmp -s - "$config"; }
direct_path() {
    ip -4 route get "$1" | awk -v d="$device" -v s="$local_ip" '
        NR==1 {for(i=1;i<NF;i++){
            if($i=="via")via=1;
            if($i=="dev"&&$(i+1)==d)dev=1;
            if($i=="src"&&$(i+1)==s)src=1
        }} END{exit !(dev&&src&&!via)}'
}
check_lan() {
    local addr
    addr=$(ip -4 addr show dev "$device" | awk '$1=="inet" {for(i=2;i<NF;i++)if($i=="scope"&&$(i+1)=="global"){n++;a=$2}} END{if(n!=1)exit 1;print a}') || return 1
    [ "$addr" = "$local_ip/${network##*/}" ] &&
        direct_path "$gateway" && direct_path "$probe"
}
verify() {
    [ "$(routes)" = "$(expected_route)" ] &&
    [ "$(policy)" = "$(expected_rule)" ] &&
    table_ours &&
    ip -4 route get "$probe" from "$local_ip" mark "$mark" |
        grep -Fq "via $gateway dev $device" &&
    direct_path "$probe"
}
start() (
    set -eu
    exec 9>/var/lock/hoya-ikuai-return.lock
    flock -x 9
    [ -s "$config" ] && [ ! -L "$config" ]
    check_lan || exit 1
    state_ok || exit 1
    if table_exists; then table_ours || exit 1; else nft -c -f "$config" || exit 1; fi
    A=0; B=0; C=0; W=''
    cleanup() {
        local rc=$?
        trap - EXIT
        set +e
        if [ "$rc" != 0 ]; then
            [ "$C" = 0 ] || nft delete table inet "$nft_table"
            [ "$B" = 0 ] || del_rule
            [ "$A" = 0 ] || del_route
        fi
        [ -z "$W" ] || rm -f "$W"
        exit "$rc"
    }
    trap cleanup EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    if [ -z "$(routes)" ]; then add_route || exit 1; A=1; fi
    if [ -z "$(policy)" ]; then add_rule || exit 1; B=1; fi
    if ! table_exists; then
        nft -f "$config" || exit 1; C=1
        # Canonical output is necessary for non-destructive repeat starts.
        # The generated file is owned by this service; never canonicalize an existing live table.
        W=$(mktemp "${config%/*}/.hoya-ikuai-return.XXXXXX") || exit 1
        nft -s list table inet "$nft_table" > "$W" || exit 1
        test -s "$W" || exit 1
        if ! cmp -s "$W" "$config"; then
            chmod 600 "$W" || exit 1
            mv -f "$W" "$config" || exit 1
            W=''
        fi
    fi
    verify || exit 1
)
stop() (
    set -eu
    exec 9>/var/lock/hoya-ikuai-return.lock
    flock -x 9
    state_ok || exit 1
    if table_exists; then table_ours || exit 1; nft delete table inet "$nft_table" || exit 1; fi
    if [ "$(policy)" = "$(expected_rule)" ]; then del_rule || exit 1; fi
    if [ "$(routes)" = "$(expected_route)" ]; then del_route || exit 1; fi
)
SERVICE
}
rp_hotplug() {
    cat <<'HOTPLUG'
#!/bin/sh
[ "$ACTION" = ifup ] && [ "$INTERFACE" = lan ] || exit 0
service=/etc/init.d/hoya-ikuai-return
[ -x "$service" ] && "$service" enabled || exit 0
"$service" start >/dev/null || logger -t hoya-ikuai-return 'could not restore IPv4 HTTPS return policy on LAN ifup'
HOTPLUG
}
# Bundle only writes private output; no change to system files or live rules.
rp_bundle() (
    set -eu
    umask 077
    rp_discover
    W=$(mktemp -d /tmp/momopilot-return.XXXXXX)
    trap 'rc=$?; if [ "$rc" != 0 ]; then rm -rf "$W"; fi' EXIT
    rp_rules > "$W/return.nft"
    rp_service > "$W/service"
    rp_hotplug > "$W/hotplug"
    sh -n "$W/service"
    sh -n "$W/hotplug"
    rp_summary
    say "候选包：$W"
    say '只生成文件，不安装、不启用；已有回程组件不得直接覆盖。'
)
# Fresh install only; existing V3 is explicitly left untouched.
# Candidate gate is intentional: no silent or unattended installation.
rp_install() (
    set -eu
    umask 077
    [ "${1:-}" = --test-device ] || { rp_fail '仅开放备用测试设备：sb return install --test-device'; exit 1; }
    [ "$(id -u)" = 0 ] || { rp_fail '需要 root'; exit 1; }
    rp_lock
    [ ! -e "$RP_MANIFEST" ] && [ ! -L "$RP_MANIFEST" ] || { rp_fail '发现残留管理记录'; exit 1; }
    rp_discover
    if rp_present; then rp_fail '已有回程组件或资源占用；禁止覆盖或接管'; exit 1; fi
    for f in /etc/rc.d/S98hoya-ikuai-return /etc/rc.d/K11hoya-ikuai-return; do
        [ ! -e "$f" ] && [ ! -L "$f" ] || { rp_fail '发现残留启动链接'; exit 1; }
    done
    raw=$(nft -s list ruleset) || exit 1
    rules=$(ip -4 rule show) || exit 1
    if printf '%s\n%s\n' "$raw" "$rules" | grep -qi "$RP_MARK"; then rp_fail '标记已出现；停止'; exit 1; fi
    # Exact literal scan is a minimum gate, not a proof of absence of arbitrary mask overlaps.
    rp_summary
    say '仅限备用设备：会添加独立 nftables 表、策略路由、开机服务及 LAN 恢复脚本。'
    say '不改 Momo/DNS/主路由。未经独立实机验收，禁止生产部署。'
    confirm '确认拓扑及备用设备，并确认不存在其他标记所有者？' || exit 1
    W=$(mktemp -d /tmp/momopilot-return-install.XXXXXX)
    I=0; N=0; H=0; started=0; enable_attempt=0
    cleanup() {
        rc=$?
        trap - EXIT
        set +e
        if [ "$rc" != 0 ]; then
            ok=1
            if [ "$enable_attempt" = 1 ]; then "$RP_INIT" disable || ok=0; fi
            if [ "$started" = 1 ]; then "$RP_INIT" stop || ok=0; fi
            # If the service cannot establish ownership or remove the live state, keep files for recovery.
            if [ "$ok" = 1 ]; then
                [ "$H" = 0 ] || rm -f "$RP_HOTPLUG"
                [ "$N" = 0 ] || rm -f "$RP_CONFIG"
                [ "$I" = 0 ] || rm -f "$RP_INIT"
            else
                say '[回程] 自动清理未完全成功；保留服务文件，禁止继续安装，需人工检查。' >&2
            fi
        fi
        rm -rf "$W"
        exit "$rc"
    }
    trap cleanup EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    rp_rules > "$W/return.nft"
    rp_service > "$W/service"
    rp_hotplug > "$W/hotplug"
    sh -n "$W/service"; sh -n "$W/hotplug"
    nft -c -f "$W/return.nft"
    if rp_present; then rp_fail '预检后状态变化，停止'; exit 1; fi
    # Refuse clobbering any preexisting files, including symlinks.
    (set -C; cat "$W/return.nft" > "$RP_CONFIG")
    N=1
    (set -C; cat "$W/service" > "$RP_INIT")
    I=1
    chmod 755 "$RP_INIT"
    (set -C; cat "$W/hotplug" > "$RP_HOTPLUG")
    H=1
    chmod 644 "$RP_HOTPLUG"
    started=1
    "$RP_INIT" start
    "$RP_INIT" start
    enable_attempt=1
    "$RP_INIT" enable
    rp_status
    rp_exact
    rp_save_manifest installed
    say '[回程] 备用设备安装及本机检查通过；仍需真实流量、重启及卸载验收。'
)

# Persistent ownership is explicit: adopting a V3 service never rewrites its files.
RP_STATE=$BASE/return
RP_MANIFEST=$RP_STATE/owner
RP_HISTORY=$RP_STATE/backups
RP_UPGRADE=/etc/sysupgrade.conf
rp_digest() { sha256sum "$1" | awk '{print $1}'; }
rp_lock() {
    [ "$(id -u)" = 0 ] || { rp_fail '需要 root'; return 1; }
    private_dir || return 1
    [ ! -L "$LOCK" ] && [ ! -L "$RP_STATE" ] && [ ! -L "$RP_HISTORY" ] &&
    [ ! -L "$RP_MANIFEST" ] || { rp_fail '拒绝符号链接'; return 1; }
    exec 8>>"$LOCK" || return 1
    flock -n 8 || { rp_fail '其他 sb 写操作正在运行'; return 1; }
}
rp_state_dir() {
    [ ! -L "$RP_STATE" ] && [ ! -L "$RP_HISTORY" ] || return 1
    mkdir -p "$RP_HISTORY" && chmod 700 "$RP_STATE" "$RP_HISTORY"
}
rp_files() {
    for f in "$RP_INIT" "$RP_CONFIG" "$RP_HOTPLUG"; do
        [ -f "$f" ] && [ ! -L "$f" ] && [ -s "$f" ] || return 1
    done
}
rp_manifest_text() {
    local mode="$1" f h
    case "$mode" in adopted|installed) ;; *) return 1;; esac
    rp_files || return 1
    printf 'format=1\nmode=%s\n' "$mode"
    for f in "$RP_INIT" "$RP_CONFIG" "$RP_HOTPLUG"; do
        h=$(rp_digest "$f") || return 1
        [ "${#h}" = 64 ] || return 1
        printf '%s  %s\n' "$h" "$f"
    done
}
rp_mode() {
    [ -f "$RP_MANIFEST" ] && [ ! -L "$RP_MANIFEST" ] || return 1
    local mode
    mode=$(sed -n '2s/^mode=//p' "$RP_MANIFEST")
    case "$mode" in adopted|installed) printf '%s\n' "$mode";; *) return 1;; esac
}
rp_owned() {
    local mode current saved
    mode=$(rp_mode) || return 1
    current=$(rp_manifest_text "$mode") || return 1
    saved=$(cat "$RP_MANIFEST") || return 1
    [ "$current" = "$saved" ] || { rp_fail '组件文件与所有权记录不一致；停止写操作'; return 1; }
}
rp_save_manifest() {
    local mode="$1" tmp
    rp_state_dir || return 1
    tmp=$(mktemp "$RP_STATE/.owner.XXXXXX") || return 1
    if rp_manifest_text "$mode" > "$tmp" && chmod 600 "$tmp" &&
        mv -f "$tmp" "$RP_MANIFEST"; then return 0; fi
    rm -f "$tmp"
    return 1
}
# An exact shape comparison, allowing only nft's redundant TCP predicate
# and whitespace normalization. Do not treat a substring match as ownership.
rp_shape() {
    # Normalize only whitespace between tokens and two equivalent nft print forms.
    # Avoid BusyBox tr character-class build dependencies; keep token boundaries.
    LC_ALL=C awk '
        {gsub(/[ \t\r]+/," "); sub(/^ /,""); sub(/ $/,"");
         gsub(/meta l4proto tcp ct direction original/,"ct direction original");
         gsub(/tcp flags syn \/ syn,ack counter/,"tcp flags \\& (syn | ack) == syn counter");
         if(length($0)) print}
    '
}
rp_exclusions() {
    printf '%s\n' "$RP_NETADDR" "$RP_GATEWAY" "$RP_LOCAL" "$RP_BROADCAST" |
        awk -F. '{a[NR]=$0;n[NR]=(($1*256+$2)*256+$3)*256+$4}
        END{for(i=1;i<=NR;i++){for(j=i+1;j<=NR;j++)if(n[j]<n[i]){
            t=n[j];n[j]=n[i];n[i]=t;t=a[j];a[j]=a[i];a[i]=t}
            printf "%s%s",(i>1?", ":""),a[i]}printf "\n"}'
}
rp_exact() {
    local live expected lnorm enorm
    live=$(nft -s list table inet "$RP_NFT") || return 1
    expected=$(rp_rules) || return 1
    lnorm=$(printf '%s\n' "$live" | rp_shape) || return 1
    enorm=$(printf '%s\n' "$expected" | rp_shape) || return 1
    [ -n "$lnorm" ] && [ "$lnorm" = "$enorm" ] ||
        { rp_fail '规则形状并非精确 V3；仅允许只读诊断（sb return compare）'; return 1; }
}
rp_compare() {
    rp_discover || return 1
    local live expected lnorm enorm
    live=$(nft -s list table inet "$RP_NFT") || return 1
    expected=$(rp_rules) || return 1
    lnorm=$(printf '%s\n' "$live" | rp_shape) || return 1
    enorm=$(printf '%s\n' "$expected" | rp_shape) || return 1
    if [ -n "$lnorm" ] && [ "$lnorm" = "$enorm" ]; then
        say '[回程] V3 完整规则精确匹配'
        return 0
    fi
    say '===== 当前规则（规范化） ====='
    printf '%s\n' "$lnorm"
    say '===== 预期规则（规范化） ====='
    printf '%s\n' "$enorm"
    rp_fail '规则不一致；未修改任何网络配置'
}
rp_snapshot() (
    set -eu
    rp_state_dir
    rp_files
    local mode="$1" dest
    dest=$(mktemp -d "$RP_HISTORY/return-$(date +%Y%m%d-%H%M%S).XXXXXX")
    trap 'rc=$?; [ "$rc" = 0 ] || rm -rf "$dest"; exit "$rc"' EXIT
    cp -p "$RP_INIT" "$dest/service"
    cp -p "$RP_CONFIG" "$dest/return.nft"
    cp -p "$RP_HOTPLUG" "$dest/hotplug"
    printf '%s\n' "$mode" > "$dest/mode"
    (cd "$dest" && sha256sum service return.nft hotplug mode > SHA256SUMS)
    printf '%s\n' "$dest"
)
rp_snapshot_check() {
    local dest="$1" f
    [ -d "$dest" ] && [ ! -L "$dest" ] || return 1
    for f in service return.nft hotplug mode SHA256SUMS; do
        [ -f "$dest/$f" ] && [ ! -L "$dest/$f" ] || return 1
    done
    # Do not trust checksum paths supplied by a manifest.
    [ "$(awk '{print $2}' "$dest/SHA256SUMS" | tr '\n' ' ')" = 'service return.nft hotplug mode ' ] || return 1
    (cd "$dest" && sha256sum -c SHA256SUMS >/dev/null 2>&1) || return 1
    sh -n "$dest/service" && sh -n "$dest/hotplug"
}
rp_backup() (
    set -eu
    rp_lock
    rp_owned
    rp_status
    rp_exact
    dest=$(rp_snapshot "$(rp_mode)")
    say "备份：$dest"
)
rp_backups() {
    [ -d "$RP_HISTORY" ] && [ ! -L "$RP_HISTORY" ] || { say '尚无回程备份'; return 0; }
    for dest in "$RP_HISTORY"/return-*; do
        [ -d "$dest" ] && [ ! -L "$dest" ] || continue
        printf '%s\n' "${dest##*/}"
    done
}
rp_adopt() (
    set -eu
    rp_lock
    [ ! -e "$RP_MANIFEST" ] && [ ! -L "$RP_MANIFEST" ] ||
        { rp_fail '已有管理记录；使用 status'; exit 1; }
    rp_status
    rp_exact
    say '无损登记既有 V3：仅新增私有备份及管理记录，不重启、不覆盖脚本、不触碰运行规则。'
    confirm '确认登记现有服务？' || exit 1
    rp_status
    rp_exact
    dest=$(rp_snapshot adopted)
    rp_save_manifest adopted
    say "已登记（adopted），原服务保持不变。备份：$dest"
)
# Backup/rollback only changes the persistent scripts if the live config is byte-identical.
# No stop/restart or reload; an existing V3 remains operational during the operation.
rp_replace_scripts() (
    set -eu
    local service="$1" hotplug="$2" snapshot="$3" mode="$4"
    sh -n "$service"; sh -n "$hotplug"
    local si hi
    si=$(mktemp /etc/init.d/.hoya-return.XXXXXX)
    hi=''
    local changed=0
    cleanup() {
        local rc=$?
        trap - EXIT
        set +e
        if [ "$rc" != 0 ] && [ "$changed" = 1 ]; then
            # Restore only our own file changes; never manipulate live routing.
            if cp -p "$snapshot/service" "$RP_INIT" &&
               cp -p "$snapshot/hotplug" "$RP_HOTPLUG"; then
                rp_save_manifest "$mode" || say '恢复所有权记录失败；请保留备份' >&2
            else
                say "脚本恢复失败；备份：$snapshot" >&2
            fi
        fi
        rm -f "$si"
        [ -z "$hi" ] || rm -f "$hi"
        exit "$rc"
    }
    trap cleanup EXIT
    trap 'exit 130' INT; trap 'exit 143' TERM; trap 'exit 129' HUP
    hi=$(mktemp /etc/hotplug.d/iface/.hoya-return.XXXXXX)
    cp "$service" "$si"; chmod 755 "$si"
    cp "$hotplug" "$hi"; chmod 644 "$hi"
    rp_owned
    changed=1
    mv -f "$si" "$RP_INIT"
    mv -f "$hi" "$RP_HOTPLUG"
    rp_status --replacing
    rp_exact
    rp_save_manifest "$mode"
)
rp_update() (
    set -eu
    rp_lock
    rp_owned
    rp_status
    rp_exact
    [ "$(rp_mode)" = installed ] ||
        { rp_fail '已有 V3 采用无损登记：不替换原生脚本；可备份、查看状态或解除登记'; exit 1; }
    [ "${1:-}" = --test-device ] || { rp_fail '更新仅开放已管理测试设备：--test-device'; exit 1; }
    W=$(mktemp -d /tmp/momopilot-return-update.XXXXXX)
    trap 'rm -rf "$W"' EXIT
    rp_service > "$W/service"
    rp_hotplug > "$W/hotplug"
    if cmp -s "$W/service" "$RP_INIT" && cmp -s "$W/hotplug" "$RP_HOTPLUG"; then
        say '持久脚本已是当前生成版本；无需更新'; exit 0
    fi
    confirm '确认备份并更新持久脚本（不重启、不修改 live 规则）？' || exit 1
    dest=$(rp_snapshot installed)
    rp_replace_scripts "$W/service" "$W/hotplug" "$dest" installed
    say "脚本已更新；上一版备份：$dest"
)
rp_rollback() (
    set -eu
    rp_lock
    rp_owned
    rp_status
    rp_exact
    [ "$(rp_mode)" = installed ] || { rp_fail '既有 V3 未被替换，禁止对登记服务执行回滚'; exit 1; }
    name="${1:-}"
    case "$name" in return-*) ;; *) rp_fail '用法：sb return rollback BACKUP_NAME（先查看 backups）'; exit 1;; esac
    case "$name" in *[!A-Za-z0-9_.-]*|*..*) exit 1;; esac
    dest="$RP_HISTORY/$name"
    rp_snapshot_check "$dest"
    [ "$(cat "$dest/mode")" = installed ]
    cmp -s "$dest/return.nft" "$RP_CONFIG" ||
        { rp_fail '历史规则与当前规则不同；禁止自动改变 live 规则'; exit 1; }
    confirm "确认恢复 $name 的持久脚本（不修改 live 规则）？" || exit 1
    current=$(rp_snapshot installed)
    rp_replace_scripts "$dest/service" "$dest/hotplug" "$current" installed
    say "脚本回滚成功；回滚前备份：$current"
)
# Preserve exact files without deleting existing user entries; append missing lines only.
rp_preserve() (
    set -eu
    rp_lock
    rp_owned
    rp_status
    rp_exact
    [ ! -L "$RP_UPGRADE" ] || exit 1
    if [ -e "$RP_UPGRADE" ]; then [ -f "$RP_UPGRADE" ] || exit 1; fi
    confirm '确认将回程组件和 MomoPilot 管理记录加入固件升级保留名单？' || exit 1
    U=$(mktemp /etc/.sysupgrade.momopilot.XXXXXX)
    trap 'rm -f "$U"' EXIT
    prior=absent
    if [ -f "$RP_UPGRADE" ]; then
        cp -p "$RP_UPGRADE" "$U"
        prior=$(rp_digest "$U")
    fi
    added=0
    for path in "$RP_INIT" "$RP_CONFIG" "$RP_HOTPLUG" "$RP_STATE/" "$SELF_PATH"; do
        if ! grep -Fxq "$path" "$U"; then
            if [ "$added" = 0 ]; then printf '\n' >> "$U"; fi
            printf '%s\n' "$path" >> "$U"
            added=1
        fi
    done
    if [ "$added" = 0 ]; then say '保留名单已完整，无需写入'; exit 0; fi
    [ ! -L "$RP_UPGRADE" ]
    if [ "$prior" = absent ]; then
        [ ! -e "$RP_UPGRADE" ] || { rp_fail '保留名单在操作中发生变化'; exit 1; }
    else
        [ -f "$RP_UPGRADE" ] && [ "$(rp_digest "$RP_UPGRADE")" = "$prior" ] ||
            { rp_fail '保留名单在操作中发生变化'; exit 1; }
    fi
    mv -f "$U" "$RP_UPGRADE"
    say '已补充保留名单。固件升级后仍需核对依赖、开机链接并运行 doctor。'
)
rp_uninstall() (
    set -eu
    rp_lock
    rp_owned
    rp_status
    rp_exact
    mode=$(rp_mode)
    if [ "$mode" = adopted ]; then
        confirm '仅解除 MomoPilot 登记？原 V3、规则、启动项与备份均保留。' || exit 1
        rm -f "$RP_MANIFEST"
        say '已解除登记；原 V3 继续工作'
        exit 0
    fi
    [ "${1:-}" = --test-device ] || { rp_fail '仅允许测试设备卸载：--test-device'; exit 1; }
    confirm '确认停止并卸载测试设备的受管回程组件？可能中断相关 HTTPS 连接。' || exit 1
    dest=$(rp_snapshot installed)
    if ! "$RP_INIT" disable || ! "$RP_INIT" stop; then
        "$RP_INIT" enable || :
        "$RP_INIT" start || :
        rp_fail "卸载未完成，已尝试恢复；备份：$dest"; exit 1
    fi
    if nft list table inet "$RP_NFT" >/dev/null 2>&1 ||
       [ -n "$(rp_policy)" ] || [ -n "$(rp_routes)" ]; then
        "$RP_INIT" enable || :
        "$RP_INIT" start || :
        rp_fail "残留运行状态，未删除文件；备份：$dest"; exit 1
    fi
    # Preserve original user sysupgrade entries (nonexistent paths are harmless).
    rm -f "$RP_HOTPLUG" "$RP_CONFIG" "$RP_INIT" "$RP_MANIFEST"
    say "已卸载受管测试组件；历史备份保留：$dest"
)

rp_dispatch() {
    case "${1:-status}" in
        doctor) rp_doctor;;
        status) rp_status;;
        compare) rp_compare;;
        stats) nft list table inet "$RP_NFT" || return 1;;
        plan)
            rp_discover || return 1
            rp_summary
            if rp_present; then say '检测到现有回程组件；以下仅为预览，禁止直接覆盖。'; fi
            rp_rules
            printf '\n候选策略路由（未执行）：\n'
            printf 'ip -4 rule add pref %s to %s fwmark %s/%s lookup %s\n' "$RP_PREF" "$RP_NET" "$RP_MARK" "$RP_MARK" "$RP_TABLE"
            printf 'ip -4 route add table %s %s via %s dev %s onlink\n' "$RP_TABLE" "$RP_NET" "$RP_GATEWAY" "$RP_DEV"
            ;;
        bundle) rp_bundle;;
        install) rp_install "${2:-}";;
        adopt) rp_adopt;;
        backup) rp_backup;;
        backups) rp_backups;;
        update) rp_update "${2:-}";;
        rollback) rp_rollback "${2:-}";;
        preserve) rp_preserve;;
        uninstall) rp_uninstall "${2:-}";;
        *) say '用法：sb return [doctor|status|stats|plan|bundle|adopt|backup|backups|update|rollback|preserve|uninstall]'; return 2;;
    esac
}
# END RETURN MODULE

# BEGIN SCHEDULE MODULE
# Only the exact, tagged root crontab line is owned by MomoPilot.
SCHEDULE_MARK='# momopilot-scheduled-subscription'
SCHEDULE_CMD='/usr/bin/sb schedule run'
SCHEDULE_LOG=$BASE/schedule.log

schedule_time() {
    printf '%s\n' "$1" | awk -F: 'NF==2 && $1~/^[0-9][0-9]$/ && $2~/^[0-9][0-9]$/ && $1+0<24 && $2+0<60 {print $1+0, $2+0; ok=1} END{if(!ok)exit 1}'
}
schedule_read() {
    crontab -l > "$1" 2>/dev/null || { fail '无法完整读取 root crontab，拒绝修改或自动更新'; return 1; }
}
# Output canonical minute hour profile only; duplicate or malformed ownership fails closed.
schedule_entry() {
    awk -v mark="$SCHEDULE_MARK" -v cmd="$SCHEDULE_CMD" '
        index($0,mark) {
            n++
            if(NF!=13 || $1!~/^[0-9]+$/ || $2!~/^[0-9]+$/ || $1+0>59 || $2+0>23 ||
                $3!="*" || $4!="*" || $5!="*" || ($6 " " $7 " " $8)!=cmd ||
                $9!~/^[A-Za-z0-9_]+$/ || $10!=">/dev/null" || $11!="2>&1" ||
                ($12 " " $13)!=mark) bad=1
            line=$1+0 " " $2+0 " " $9
        }
        END{if(bad||n>1)exit 1; if(n==1)print line}' "$1"
}
schedule_local() {
    [ "$(uci -q get "momo.$ID.prefer")" = local ] ||
        { fail '安全定时更新要求当前订阅 prefer=local（本地优先）；不会自动修改 UCI'; return 1; }
}
schedule_baseline() {
    local p
    p=$(baseline_path) && baseline_validate "$p" ||
        { fail '未建立有效持久订阅基准；请先核实 sb baseline-show'; return 1; }
}
# Evaluate native restart expressions, not arbitrary user jobs. Only simple daily schedules
# are supported; unrecognized Momo restart jobs fail closed. Require 30-minute separation.
schedule_window() {
    local h="$1" m="$2" cron="$3" native
    native=$(uci -q get momo.config.scheduled_restart) || native=0
    case "$native" in 0|1) ;; *) fail '无法识别原生重启设置'; return 1;; esac
    if [ "$native" = 1 ]; then
        native=$(uci -q get momo.config.scheduled_restart_cron) || return 1
        grep -Fxq "$native /etc/init.d/momo restart #momo scheduled restart" "$cron" ||
            { fail '原生重启 UCI 与 crontab 不一致，停止'; return 1; }
    fi
    awk -v target="$((h*60+m))" '
        /^[ \t]*#/ {next}
        /\/etc\/init.d\/momo[ \t]+restart/ || /#momo scheduled restart/ {
            if ($1!~/^[0-9]+$/ || $1+0>59 || $2!~/^[0-9]+(,[0-9]+)*$/ ||
                $3!="*" || $4!="*" || $5!="*" || $6!="/etc/init.d/momo" || $7!="restart") {bad=1;next}
            n=split($2,hours,",")
            for(i=1;i<=n;i++){
                if(hours[i]+0>23){bad=1;continue}
                delta=target-(hours[i]*60+$1);if(delta<0)delta=-delta
                if(delta>720)delta=1440-delta
                if(delta<30)bad=1
            }
        }
        END{exit bad?1:0}' "$cron" ||
        { fail '距离原生 Momo 重启不足 30 分钟，或其 Cron 形式未受支持'; return 1; }
}
schedule_pending() {
    local d
    for d in "$BACKUPS"/*/scheduled.pending; do
        [ ! -e "$d" ] && [ ! -L "$d" ] || { fail '存在未完成的自动更新恢复标记；请人工核对备份和服务状态'; return 1; }
    done
}
# Called under the existing transaction lock, and again immediately before replacing.
schedule_ready() {
    local requested="$1" cron="$2" entry now
    schedule_local && schedule_baseline && schedule_pending || return 1
    schedule_read "$cron" || return 1
    entry=$(schedule_entry "$cron") || { fail '定时任务标记异常'; return 1; }
    [ -n "$entry" ] || { fail '安全定时订阅更新尚未启用'; return 1; }
    set -- $entry
    [ "$3" = "$ID" ] && { [ -z "$requested" ] || [ "$requested" = "$ID" ]; } ||
        { fail '当前订阅已变化，需重新确认计划'; return 1; }
    schedule_window "$2" "$1" "$cron" || return 1
    now=$(schedule_time "$(date +%H:%M)") || return 1
    set -- $now
    schedule_window "$1" "$2" "$cron"
}
# Automatic mode is stricter than manual update: no bypass and per-provider loss protection.
schedule_inventory_guard() (
    local d p
    d=$(mktemp -d /tmp/sb.auto-inventory.XXXXXX) || exit 1
    trap 'rm -rf "$d"' EXIT
    p=$(baseline_path) && baseline_validate "$p" || exit 1
    subscription_inventory "$1" "$d/old" && subscription_inventory "$2" "$d/new" &&
        baseline_validate "$d/old" && baseline_validate "$d/new" || exit 1
    subscription_guard "$1" "$2" || exit $?
    for ref in "$d/old" "$p"; do
        awk -v ref="$ref" 'FILENAME==ref{a[$0]++;next}{b[$0]++}
            END{for(k in a)if((a[k]-b[k])*100>=a[k]*20)bad=1;exit bad?3:0}' "$ref" "$d/new" ||
            { say '[拦截] 单机场相对当前或持久基准减少至少 20%'; exit 3; }
    done
)
schedule_event() (
    # Keep only fixed reason codes, timestamp and exit code; no node names, URLs or secrets.
    [ ! -L "$BASE" ] && [ -d "$BASE" ] || exit 1
    [ ! -L "$SCHEDULE_LOG" ] && [ ! -L "$BASE/schedule.log.lock" ] || exit 1
    exec 7>>"$BASE/schedule.log.lock" || exit 1
    flock -n 7 || exit 1
    local t
    t=$(mktemp "$BASE/.schedule-log.XXXXXX") || exit 1
    trap 'rm -f "$t"' EXIT
    if [ -e "$SCHEDULE_LOG" ]; then
        [ -f "$SCHEDULE_LOG" ] && tail -n 199 "$SCHEDULE_LOG" > "$t" || exit 1
    fi
    printf '%s %s rc=%s\n' "$(date '+%Y-%m-%d %H:%M:%S')" "$1" "$2" >> "$t" &&
        chmod 600 "$t" && mv -f "$t" "$SCHEDULE_LOG"
)
schedule_log_result() {
    schedule_event "$1" "$2" || { logger -t MomoPilot "scheduled-subscription $1 rc=$2" 2>/dev/null || :; }
}
schedule_status() (
    local d entry
    d=$(mktemp -d /tmp/sb.schedule-status.XXXXXX) || exit 1
    trap 'rm -rf "$d"' EXIT
    schedule_read "$d/cron" || exit 1
    entry=$(schedule_entry "$d/cron") || { fail '定时任务标记异常'; exit 1; }
    if [ -z "$entry" ]; then say '安全定时订阅更新：未启用'; exit 0; fi
    set -- $entry
    printf '安全定时订阅更新：每日 %02d:%02d（路由器本地时间），订阅 ID：%s\n' "$2" "$1" "$3"
    profile && [ "$ID" = "$3" ] && schedule_local && schedule_baseline && schedule_pending && schedule_window "$2" "$1" "$d/cron" ||
        { fail '计划已存在但前置条件未满足，运行时拒绝写入'; exit 1; }
    [ ! -L "$SCHEDULE_LOG" ] && { [ ! -f "$SCHEDULE_LOG" ] || tail -n 1 "$SCHEDULE_LOG"; }
)
schedule_edit() (
    private_dir || exit 1
    [ ! -L "$LOCK" ] || exit 1
    exec 9>>"$LOCK" || exit 1
    flock -n 9 || { fail '其他 sb 写操作正在执行'; exit 1; }
    local action="$1" time d entry desired h m original
    d=$(mktemp -d /tmp/sb.schedule-edit.XXXXXX) || exit 1
    trap 'rm -rf "$d"' EXIT
    schedule_read "$d/old" || exit 1
    entry=$(schedule_entry "$d/old") || { fail '发现重复或异常标记，拒绝覆盖'; exit 1; }
    desired=''
    if [ "$action" = enable ]; then
        time=$(schedule_time "$2") || { fail '时间格式应为 HH:MM（24 小时制）'; exit 2; }
        set -- $time; h=$1; m=$2
        preflight && schedule_local && schedule_baseline && schedule_pending &&
            schedule_window "$h" "$m" "$d/old" || exit 1
        [ -x "$SELF_PATH" ] && [ ! -L "$SELF_PATH" ] && [ "$(self_version "$SELF_PATH")" = "$VERSION" ] && [ "$(get_hash "$SELF_PATH")" = "$(get_hash "$0")" ] ||
            { fail '先安装当前版本到 /usr/bin/sb，禁止从临时脚本启用 Cron'; exit 1; }
        original=$ID
        desired="$m $h * * * $SCHEDULE_CMD $ID >/dev/null 2>&1 $SCHEDULE_MARK"
    fi
    awk -v mark="$SCHEDULE_MARK" 'index($0,mark)==0' "$d/old" > "$d/new" || exit 1
    [ -z "$desired" ] || printf '%s\n' "$desired" >> "$d/new" || exit 1
    if cmp -s "$d/old" "$d/new"; then say '定时任务无变化'; exit 0; fi
    say '仅修改 MomoPilot 专属 Cron；不修改原生重启、订阅 UCI 或其他任务。'
    [ -z "$desired" ] || say "$desired"
    confirm '确认修改安全定时订阅更新计划？' || exit 0
    schedule_read "$d/recheck" && cmp -s "$d/old" "$d/recheck" ||
        { fail 'Cron 已被其他操作修改，取消'; exit 1; }
    if [ "$action" = enable ]; then
        preflight && [ "$ID" = "$original" ] && schedule_local && schedule_baseline && schedule_pending &&
            schedule_window "$h" "$m" "$d/recheck" || exit 1
    fi
    crontab "$d/new" && schedule_read "$d/check" && cmp -s "$d/new" "$d/check" ||
        { fail 'Cron 写入或复查失败，请检查 sb schedule status；不盲目覆盖并发修改'; exit 1; }
    record "安全定时更新计划：$action"
    say '[成功] 计划已保存，不重启 Momo。'
)
schedule_dispatch() {
    case "${1:-status}" in
        status) [ "$#" -le 1 ] && schedule_status;;
        enable) [ "$#" = 2 ] && schedule_edit enable "$2";;
        disable) [ "$#" = 1 ] && schedule_edit disable '';;
        run) [ "$#" -le 2 ] && transaction auto-update "${2:-}";;
        logs) [ "$#" = 1 ] && [ ! -L "$SCHEDULE_LOG" ] && { if [ -f "$SCHEDULE_LOG" ]; then tail -n 80 "$SCHEDULE_LOG"; else say '暂无定时更新日志'; fi; };;
        *) fail '用法：sb schedule status|enable HH:MM|disable|run|logs'; return 2;;
    esac
}
# END SCHEDULE MODULE

case "${1:-menu}" in
    github-token) shift; github_token_dispatch "$@";;
    schedule) shift; schedule_dispatch "$@";;
    return) rp_dispatch "${2:-status}" "${3:-}";;
    menu) menu;; health) health_report "${2:-}";; health-detail) health_report detail;; status) status;; check) checks;; update) transaction update;; restart) service_restart;;
    start|stop|reload|recover) service_action "$1";;
    conflicts) conflicts;; conflict-fix) conflict_fix;;
    kernel-info) kernel_info;; kernel-update) kernel_check prepare;; kernel-check) kernel_check;; kernel-prepare) kernel_prepare "${2:-}";; kernel-rollback) kernel_rollback "${2:-}" "${3:-}";;
    log) tail -n 80 "$CORELOG";; follow) tail -n 30 -f "$CORELOG";; errors) errors "${2:-1h}";; nodes) node_status;; subscription-check) subscription_preview;;
    baseline-show) baseline_show;; baseline-set) baseline_set "${2:-}";;
    self-check) self_check;; self-update) self_update;; self-rollback) self_rollback "${2:-}";;
    diagnose) status; checks; errors; node_status; conflicts;; backup) backup_only;; backups) list_backups;;
    rollback) [ "$#" = 2 ] && transaction rollback "$2" || { say '回滚未完成；使用 sb backups 查看备份。' >&2; exit 1; };;
    kernel-emergency) emergency_rollback "${2:-}" "${3:-}";; config-diff) latest_config_diff;; storage) storage_info;; storage-clean) storage_maintain;; history) operation_history;;
    version) say "sb $VERSION"; sing-box version 2>/dev/null | head -n 1;; help|-h|--help) help_text;;
    *) help_text; exit 2;;
esac
