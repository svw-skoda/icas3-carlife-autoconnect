#!/bin/sh
# carlife-autoconnect.sh — 手机发起 CarLife 时，车机自动点"连接"
#
# 触发信号：手机端 CarLife 进入搜索/发起状态时，会持续向车机热点广播
#           UDP 7999（实测每 2 秒一个包）；一旦连上就停止广播。
#           所以"最近 N 秒内还看到 7999 广播" == "手机此刻在发起"。
#           这比盯 Wi-Fi 连接状态准：Wi-Fi/蓝牙可以一直在线，
#           真正在变的是手机端有没有发起 CarLife。
#
# 行为：检测到手机在发起 + DCM 里已有该设备 + 当前未连接 -> 发一次 connect。
#       连上后广播自动停止，脚本随之静默，不会反复打扰。
#
# 【实机验证过的事实（2026-11-25, root@euto-v9）】
#   1. 一次性 GET 读不到 elements：GET /devices /services /connections 永远是空壳，
#      必须用 rsi-subscribe 订阅快照。
#   2. 不要用 `-i N`：devices 每设备一帧、services 整表一帧，帧数不可预测；
#      `-i 1` 只拿 ack，`-i` 配 `--interval` 会挂住。统一"后台 + 定时 kill -9"，
#      且**绝不 wait**（busybox wait 会卡死）。
#   3. 解析不能按行首 { } 配对：services 元素在数组里有缩进。
#   4. 设备 uri 只认含 devices 的那行，并去掉 / \ " , 与空白
#      （每个 service 也有自己的 uri，容易误取）。
#   5. connections 每个元素带 deviceToReplace，用它计数；残留元素会占住唯一连接位。
#   6. POST 返回 201 不代表成功（无效设备也 201 后被静默丢弃），唯一判据是
#      connectionState 变成 connected。
#   7. 手动断开后车机**不会**自动重连（那两处闸门的效果）；手机端 CarLife
#      关闭时补发 connect 会 connecting→disconnected。所以必须等手机真的在发起再发。
#   8. 前置条件：已蓝牙连上车机，否则 DCM 里没有该设备（devices 无元素）。
#
# 用法：
#   ./carlife-autoconnect.sh --once --dry-run   # 只看不动
#   ./carlife-autoconnect.sh --once             # 单轮
#   ./carlife-autoconnect.sh                    # 常驻（默认 5s 一轮）
#
# 依赖：/lge/app_ro/bin/rsi-send、rsi-subscribe、tcpdump（固件自带）

set -u

# 必须固定 PATH：自启时由 su 继承来的环境里没有 /usr/sbin，
# 而 tcpdump 在 /usr/sbin/tcpdump —— 少了这句，脚本在 SSH 里能跑、开机自启就瞎。
PATH=/usr/sbin:/usr/bin:/sbin:/bin
export PATH

RSI_SEND=${RSI_SEND:-/lge/app_ro/bin/rsi-send}
RSI_SUB=${RSI_SUB:-/lge/app_ro/bin/rsi-subscribe}
SVC=phoneconnectionmanager
SERVICE_TYPE=baiduCarlife
WANT_SERVICE=baiduCarlifeWireless
PCAP_IF=${PCAP_IF:-any}             # 车机全部网卡（手机可能连 5G 的 wlap5）
PCAP_LOG=${PCAP_LOG:-/tmp/carlife-7999.log}
PCAP_PID=${PCAP_PID:-/tmp/carlife-tcpdump.pid}
OFFER_WINDOW=${OFFER_WINDOW:-10}    # 最近多少秒内有 7999 广播就算"手机在发起"
INTERVAL=${INTERVAL:-0.5}             # 轮询间隔（忙等只在抓包文件 mtime 上，很便宜）
COOLDOWN=${COOLDOWN:-15}            # 两次发起尝试的最小间隔
CONNECT_WAIT=${CONNECT_WAIT:-20}    # 等 connected 的上限（秒，近似）
SNAP_SECS=${SNAP_SECS:-0.7}         # 订阅快照采集时长；首帧 burst 在百毫秒内到齐
LOG=${LOG:-/data/lge/carlife-autoconnect.log}
STATE=${STATE:-/data/lge/carlife-autoconnect.state}
TMPDIR_=${TMPDIR_:-/tmp/carlife-autoconnect}

DRY_RUN=0
ONCE=0
VERBOSE=0
DEVICE_URI_OVERRIDE=""
SAVED_URI=""
FAILN=0          # 连续失败次数，用于递增冷却，避免长期空转
CAPTURE_OWNER=0  # 抓包进程是否由本实例启动；只有自己起的才有权停止

log() {
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    echo "$ts $*"
    [ -w "$(dirname "$LOG")" ] && echo "$ts $*" >>"$LOG" 2>/dev/null
    command -v logger >/dev/null 2>&1 && logger -t carlife-autoconnect "$*" 2>/dev/null
    return 0
}
die() { log "FATAL: $*"; exit 1; }
usage() { sed -n '2,32p' "$0" | sed 's/^# \{0,1\}//'; exit 0; }

while [ $# -gt 0 ]; do
    case "$1" in
        --once) ONCE=1 ;;
        --dry-run) DRY_RUN=1 ;;
        -v|--verbose) VERBOSE=1 ;;
        --device-uri) shift; DEVICE_URI_OVERRIDE=${1:-} ;;
        --reset) rm -f "$STATE" 2>/dev/null; echo "state reset"; exit 0 ;;
        -h|--help) usage ;;
        *) die "未知参数：$1（--help 看用法）" ;;
    esac
    shift
done

[ -f "$STATE" ] && SAVED_URI=$(sed -n 's/^uri=//p' "$STATE" | head -1)

save_uri() {
    [ $DRY_RUN -eq 1 ] && return 0
    [ -z "$SAVED_URI" ] && return 0
    echo "uri=$SAVED_URI" >"$STATE" 2>/dev/null
    return 0
}

# ---------- 订阅快照 ----------
snapshot() {
    res=$1; out=$2
    (
        : >"$out"
        "$RSI_SUB" --interval 500 --autoSubscribe --pretty "/$SVC/$res" >"$out" 2>&1 &
        spid=$!
        sleep "$SNAP_SECS"
        kill -9 "$spid" 2>/dev/null
        sleep 0.2
    ) 2>/dev/null
    [ -s "$out" ]
}

# 开机早期系统负载很高（实测 load 50+），0.7s 的快照经常是空的。
# 空就再给一次更长的窗口，避免把"没读到"误判成"没连上"而反复重发请求。
snapshot_retry() {
    snapshot "$1" "$2" && return 0
    OLD=$SNAP_SECS; SNAP_SECS=2.5
    snapshot "$1" "$2"
    rc=$?
    SNAP_SECS=$OLD
    return $rc
}

# ---------- 解析 ----------
# $2 给设备 uri 时，只认该设备那条 baiduCarlifeWireless；
# 不给则"任一已连/在连即算"——同一台手机在 DCM 里可能残留多条服务记录，
# 旧记录永远 disconnected，只看第一条会把已连接的会话误判成没连上。
carlife_state() {
    D2=$(printf "%s" "$2" | tr -d "\\\\")
    awk -v D="$D2" '
        /"connectionState"[[:space:]]*:/ {
            s = $0
            sub(/.*"connectionState"[[:space:]]*:[[:space:]]*"/, "", s)
            sub(/".*/, "", s)
            du = ""
            if (s == "connected") anyconn = 1
            if (s == "connecting") anyconnecting = 1
            last = s
        }
        /"uri"[[:space:]]*:/ && /phoneconnectionmanager.*devices/ {
            du = $0
            gsub(/\\/, "", du)          # JSON 里是 \/phoneconnectionmanager\/devices\/…，去掉反斜杠才能和 uri 比
        }
        /"type"[[:space:]]*:[[:space:]]*"baiduCarlifeWireless"/ {
            if (D != "" && du != "" && index(du, D) > 0 && !done) { print s; done = 1; exit }
        }
        END {
            if (done) exit
            if (D != "") { print "unknown"; exit }
            if (anyconn) print "connected"
            else if (anyconnecting) print "connecting"
            else print (last == "" ? "unknown" : last)
        }
    ' "$1"
}

# 广播源 IP：从抓包日志最后几条里取
phone_ip() {
    [ -s "$PCAP_LOG" ] || { echo ""; return; }
    # tcpdump 不带 -tttt 时形如 "... IP 192.168.1.23.39954 > 192.168.1.255.7999: UDP"，
    # 源端口是用点连在 IP 后面的，必须从尾部去掉
    tail -n 6 "$PCAP_LOG" 2>/dev/null | awk '{print $3}' | awk '{sub(/\.[0-9]+$/, "", $0); if ($0 != "") print}' | tail -1
}

# 真实会话判据：车机与手机之间有几条 ESTABLISHED 的 CarLife TCP（端口 7240/8240/9240…）。
# 这是唯一不会被 DCM 残留状态骗到的信号——实测 connections total=0、services 仍报 connected 时，
# 这里是真的 0 条；真正连上时会一下出现 6 条。
link_count() {
    ip=$(phone_ip)
    [ -z "$ip" ] && { echo 0; return; }
    netstat -tn 2>/dev/null | awk -v I="$ip" '/ESTABLISHED/ && index($0, I ":") > 0' | wc -l
}

# 真实会话数：services 里的 connected 可能是上一轮留下的残影
# （实测 connections total=0，但 services 仍报 connected），只有 connections 才是"现在真的有会话"。
conn_count() {
    [ -s "$1" ] || { echo 0; return; }
    awk '
        /"total"[[:space:]]*:/ {
            v = $0
            sub(/.*"total"[[:space:]]*:[[:space:]]*/, "", v)
            sub(/[^0-9].*/, "", v)
            if (v != "") last = v
        }
        END { print (last == "" ? 0 : last) }
    ' "$1" 2>/dev/null
}

# 优先按"谁在广播 7999"选设备：用广播源 IP 反查 ARP MAC，
# 再匹配 devices 里 wlanMacAddress 相同的那条记录。
# 同一台手机在 DCM 里可能残留多条（MAC 不同、名字相同），选错那条 POST 会被静默丢弃。
pick_carlife_device() {
    f=$1; mac=$2
    if [ -n "$mac" ]; then
        u=$(awk -v M="$mac" '
            /"uri"[[:space:]]*:/ && /phoneconnectionmanager.*devices/ {
                line = $0
                sub(/.*devices/, "", line)
                gsub(/[\\\/",]/, "", line)
                gsub(/[[:space:]]/, "", line)
                last = line
            }
            /"wlanMacAddress"/ && index(toupper($0), toupper(M)) > 0 && last != "" {
                print "/phoneconnectionmanager/devices/" last; exit
            }
        ' "$f" | head -1)
        if [ -n "$u" ]; then echo "$u"; return 0; fi
    fi
    awk '
        /baiduCarlifeWireless/ { flag = 1 }
        flag && /"uri"[[:space:]]*:/ && /devices/ {
            line = $0
            sub(/.*devices/, "", line)
            gsub(/[\\\/",]/, "", line)
            gsub(/[[:space:]]/, "", line)
            if (line != "") { print "/phoneconnectionmanager/devices/" line; exit }
        }
    ' "$f" | head -1
}

# 从抓包日志里取最近一次 7999 广播的源 IP，再反查 MAC
offer_source_mac() {
    ip=$(tail -n 5 "$PCAP_LOG" 2>/dev/null | sed -n 's/.*IP \([0-9][0-9.]*\)\..*/\1/p' | tail -1)
    [ -n "$ip" ] || return 0
    ip neigh show 2>/dev/null | awk -v IP="$ip" '$1==IP {print $5; exit}'
}

count_connections() {
    n=$(grep -c '"deviceToReplace"' "$1" 2>/dev/null)
    [ -z "$n" ] && n=0
    echo "$n"
}

# ---------- 手机"在发起"检测 ----------
# 用 pidfile 管理抓包进程，不用 pkill 按名字匹配——否则会误杀用户自己开的 tcpdump，
# 也会把别人的抓包误判成"我们已经在跑"。
capture_alive() {
    [ -s "$PCAP_PID" ] || return 1
    cp=$(cat "$PCAP_PID" 2>/dev/null)
    [ -n "$cp" ] || return 1
    kill -0 "$cp" 2>/dev/null || return 1
    # 排除僵尸：本脚本不 wait（wait 在 busybox 上会卡死），子进程死掉会变 Z 态，
    # 而 kill -0 对僵尸照样成功——不判状态就会"以为还在抓包"，从此永远收不到广播。
    st=$(awk '/^State:/{print $2}' "/proc/$cp/status" 2>/dev/null)
    [ -n "$st" ] || return 1
    [ "$st" != "Z" ] || return 1
    return 0
}

ensure_capture() {
    # 日志轮转只在“抓包是本实例起的”时做，否则会把常驻实例正在写的日志清空
    if [ "$CAPTURE_OWNER" = "1" ]; then
        sz=$(stat -c %s "$PCAP_LOG" 2>/dev/null || echo 0)
        if [ "$sz" -gt 204800 ]; then      # 200KB 上限，防 tmpfs 撑爆
            stop_capture
        fi
    fi
    capture_alive && return 0
    : >"$PCAP_LOG" 2>/dev/null
    # -p：绝不进混杂模式。实测不带 -p 会把桥 wlap 置成 PROMISC(0x100)，
    #     而 AP 本来就收得到这个广播，没必要抓全帧。
    # 外层再包一层子 shell：tcpdump 被 reparent 到 init，本脚本不会留下僵尸。
    ( tcpdump -i "$PCAP_IF" -n -l -p "udp port 7999" >>"$PCAP_LOG" 2>/dev/null &
      echo $! >"$PCAP_PID" ) 2>/dev/null
    CAPTURE_OWNER=1
    sleep 0.3
    return 0
}

# 最近 OFFER_WINDOW 秒内有 7999 广播 => 手机此刻在发起
phone_offering() {
    [ -s "$PCAP_LOG" ] || return 1
    mt=$(stat -c %Y "$PCAP_LOG" 2>/dev/null) || return 1
    now=$(date +%s)
    [ $((now - mt)) -le "$OFFER_WINDOW" ]
}

stop_capture() {
    # 只有“本实例启动的”抓包才有权停止。
    # 否则一次 --dry-run（它压根不启动抓包）或任何短命调用，都会按共享 PID 文件
    # 把常驻实例的 tcpdump 一起杀掉，让常驻实例再也收不到广播。
    [ "$CAPTURE_OWNER" = "1" ] || return 0
    if [ -s "$PCAP_PID" ]; then
        cp=$(cat "$PCAP_PID" 2>/dev/null)
        if [ -n "$cp" ]; then
            # 校验 cmdline，防止 PID 被复用时误杀无关进程
            cmd=$(tr '\0' ' ' <"/proc/$cp/cmdline" 2>/dev/null)
            case "$cmd" in
                *tcpdump*7999*) kill -9 "$cp" 2>/dev/null ;;
                *) : ;;
            esac
        fi
        rm -f "$PCAP_PID" 2>/dev/null
    fi
    CAPTURE_OWNER=0
    return 0
}
trap 'stop_capture' EXIT INT TERM

# ---------- 动作 ----------
post_connect() {
    uri=$1
    body='{"device":"'"$uri"'","type":"connect","serviceType":"'"$SERVICE_TYPE"'"}'
    if [ $DRY_RUN -eq 1 ]; then
        log "[dry-run] 将执行: $RSI_SEND post /$SVC/connections '$body'"
        return 0
    fi
    log "检测到手机发起，自动连接: $uri"
    out=$TMPDIR_/post.json
    "$RSI_SEND" post "/$SVC/connections" "$body" --pretty >"$out" 2>&1
    cat "$out" >>"$LOG" 2>/dev/null
    # POST 返回 201 就代表 DCM 已接受；后面只做几次轻量确认，不再死等 20 秒
    st=""; i=0
    while [ "$i" -lt 4 ]; do
        ccn=$(link_count)
        snapshot_retry services "$TMPDIR_/svc.json" >/dev/null 2>&1
        st=$(carlife_state "$TMPDIR_/svc.json" "$uri")
        [ "$st" = "unknown" ] && st=$(carlife_state "$TMPDIR_/svc.json")
        [ $VERBOSE -eq 1 ] && log "  t+${i}s state=$st tcp=$ccn"
        if [ "${ccn:-0}" -ge 1 ]; then
            log "已连上（t+${i}s，CarLife TCP 会话 ${ccn} 条，services=$st）"
            return 0
        fi
        i=$((i + 2))
        sleep 1
    done
    [ $VERBOSE -eq 1 ] && log "已下发 connect（201），系统侧建立中，最后状态 ${st:-unknown}"
    return 0
}
# ---------- 一轮 ----------
# 快路径：先用抓包文件 mtime 判断"手机是否在发起"（几乎零成本），
# 只有确实在发起时才去做订阅快照，把延时压到 ≈ 抓包间隔 + 一次快照 + 连接耗时。
tick() {
    [ $DRY_RUN -eq 0 ] && ensure_capture

    # 第一道闸：手机没在发起就立刻返回，不做任何快照
    if [ $DRY_RUN -eq 0 ]; then
        if ! phone_offering; then
            [ $VERBOSE -eq 1 ] && log "手机未在发起（无 7999 广播），待命"
            return 0
        fi
    else
        offer=0
        if [ -s "$PCAP_LOG" ]; then
            mt=$(stat -c %Y "$PCAP_LOG" 2>/dev/null || echo 0)
            [ $(( $(date +%s) - mt )) -le "$OFFER_WINDOW" ] && offer=1
        fi
        if [ "$offer" != "1" ]; then
            log "[dry-run] 手机当前没有在发起（无 7999 广播），真实运行也不会动作"
            return 0
        fi
    fi

    # 第二道闸：已经连上 / 正在连就不管
    # services / devices / connections 三份快照并行取，省掉两次串行等待（约 1 秒）
    # 谁先取完就早退：正常负载约 1 秒，只在开机高负载时才放宽到 3.6 秒
    _done="$TMPDIR_/.snapdone"; : >"$_done"
    ( snapshot_retry services "$TMPDIR_/svc0.json"; echo s >>"$_done" ) >/dev/null 2>&1 & _sp1=$!
    ( snapshot_retry devices "$TMPDIR_/dev.json"; echo d >>"$_done" ) >/dev/null 2>&1 & _sp2=$!
    ( snapshot_retry connections "$TMPDIR_/conn.json"; echo c >>"$_done" ) >/dev/null 2>&1 & _sp3=$!
    _w=0
    while [ $_w -lt 18 ]; do
        [ "$(wc -l <"$_done" 2>/dev/null || echo 0)" -ge 3 ] && break
        sleep 0.2
        _w=$((_w + 1))
    done
    kill -9 "$_sp1" "$_sp2" "$_sp3" 2>/dev/null
    if [ ! -s "$TMPDIR_/svc0.json" ]; then
        log "services 快照失败，跳过"; return 0
    fi
    st0=$(carlife_state "$TMPDIR_/svc0.json")
    cc0=$(link_count)
    # 读不到状态（快照为空/半帧）时绝不下发 connect：宁可晚一轮，也别去打断已建立的会话
    if [ "$st0" = "unknown" ] && [ "${cc0:-0}" -lt 1 ]; then
        [ $VERBOSE -eq 1 ] && log "状态未知（快照为空），本轮跳过"
        return 0
    fi
    # 必须"services 说已连"且"车机与手机之间真有 CarLife TCP 会话"才算已连：
    # 上一轮结束残留的 connected 会被 link_count=0 否掉，否则会一直静默、再也不自动连。
    if [ "${cc0:-0}" -ge 1 ] && { [ "$st0" = "connected" ] || [ "$st0" = "connecting" ]; }; then
        [ $VERBOSE -eq 1 ] && log "已是 $st0（真实 TCP 会话 ${cc0} 条），静默"
        return 0
    fi

    # 设备 uri：**每次都用最新快照**。
    # 实测教训：设备 UUID 跨重启会变（<旧设备 UUID>… -> <新设备 UUID>…），
    # 用缓存/持久化的 uri 发请求，DCM 会静默忽略（表现为始终未进入 connecting）。
    # 缓存只在快照失败时作兜底。
    uri=""
    [ -n "$DEVICE_URI_OVERRIDE" ] && uri=$DEVICE_URI_OVERRIDE
    if [ -z "$uri" ]; then
        if [ -s "$TMPDIR_/dev.json" ]; then
            uri=$(pick_carlife_device "$TMPDIR_/dev.json" "$(offer_source_mac)")
            if [ -n "$uri" ] && [ "$uri" != "$SAVED_URI" ]; then
                log "设备 uri 已更新: ${SAVED_URI:-<空>} -> $uri"
                SAVED_URI=$uri
                save_uri
            fi
        fi
        if [ -z "$uri" ] && [ -n "$SAVED_URI" ]; then
            log "devices 快照失败，退回缓存 uri=$SAVED_URI（可能已失效）"
            uri=$SAVED_URI
        fi
        if [ -z "$uri" ]; then
            log "手机在发起，但 DCM 里查不到设备（蓝牙没连？），本轮跳过"
            return 0
        fi
    fi

    now=$(date +%s)
    key=$(printf '%s' "$uri" | cksum | cut -d' ' -f1)
    stamp=$TMPDIR_/ts.$key
    # 连续失败时指数放大冷却（15 -> 30 -> 60 -> ... 上限 300s），避免长期空转
    eff_cooldown=$COOLDOWN
    if [ "$FAILN" -gt 0 ]; then
        n=$FAILN
        while [ "$n" -gt 0 ] && [ "$eff_cooldown" -lt 300 ]; do
            eff_cooldown=$((eff_cooldown * 2)); n=$((n - 1))
        done
        [ "$eff_cooldown" -gt 300 ] && eff_cooldown=300
    fi
    if [ -f "$stamp" ]; then
        last=$(cat "$stamp" 2>/dev/null || echo 0)
        if [ $((now - last)) -lt "$eff_cooldown" ]; then
            [ $VERBOSE -eq 1 ] && log "冷却中（$((now - last))s < ${eff_cooldown}s）"
            return 0
        fi
    fi

    if [ -s "$TMPDIR_/conn.json" ]; then
        n=$(count_connections "$TMPDIR_/conn.json")
        if [ "$n" -gt 0 ]; then
            [ $VERBOSE -eq 1 ] && log "有 $n 个 connection 元素，本轮跳过"
            return 0
        fi
    fi

    post_connect "$uri"
    rc=$?
    if [ $DRY_RUN -eq 0 ]; then
        echo "$now" >"$stamp"
        if [ $rc -eq 0 ]; then
            FAILN=0
        else
            FAILN=$((FAILN + 1))
            [ $VERBOSE -eq 1 ] && log "连续失败 $FAILN 次，冷却将递增"
        fi
    fi
    return 0
}

# 开机早期 spi-service 可能还没监听：先等端口，避免首轮失败把退避放大到几分钟
wait_for_service() {
    w=0
    while [ "$w" -lt 180 ]; do
        if netstat -ltn 2>/dev/null | grep -q "49531" || ss -ltn 2>/dev/null | grep -q "49531"; then
            return 0
        fi
        sleep 3; w=$((w + 3))
    done
    return 1
}

# ---------- 入口 ----------
[ -x "$RSI_SEND" ] || die "找不到可执行的 $RSI_SEND"
[ -x "$RSI_SUB" ] || die "找不到可执行的 $RSI_SUB"
mkdir -p "$TMPDIR_" 2>/dev/null || die "无法创建 $TMPDIR_"

if [ $DRY_RUN -eq 0 ]; then
    wait_for_service || log "警告：等了 180s 仍未看到 49531 监听，仍继续（脚本会自行重试）"
fi

[ $DRY_RUN -eq 1 ] && log "启动：dry-run（不抓包、不发 POST）"
log "启动：interval=${INTERVAL}s offer_window=${OFFER_WINDOW}s cooldown=${COOLDOWN}s dry_run=$DRY_RUN"

if [ $ONCE -eq 1 ]; then
    tick
    exit 0
fi

_guard_i=0
while :; do
    tick
    # 每 600 轮（0.5s 间隔约 5 分钟）做一次 OTA 自愈：确认 wlan_startup.sh 里的自启调用没被覆盖
    _guard_i=$((_guard_i + 1))
    if [ "$_guard_i" -ge 600 ]; then
        _guard_i=0
        [ -x /data/lge/carlife-ota-guard.sh ] && CARLIFE_NO_START=1 /data/lge/carlife-ota-guard.sh >/dev/null 2>&1
        ensure_capture
    fi
    sleep "$INTERVAL"
done
