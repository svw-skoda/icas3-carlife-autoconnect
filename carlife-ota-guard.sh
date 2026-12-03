#!/bin/sh
# CarLife 自动连接 —— OTA 自愈守卫
#
# 背景：OTA 会把 /lge/app_rw/wlan/wlan_startup.sh 覆盖回原厂版本，
#       里头那行 "autoconnect-boot.sh" 自启调用随之消失，开机就不会再自动拉起服务。
# 本脚本做三件事：
#   1) wlan_startup.sh 里没有自启调用 → 插回去（覆盖前留时间戳备份，原样保住原厂文件）
#   2) /lge/app_rw/wlan/autoconnect-boot.sh 丢失 → 从 /data/lge/backup 还原
#   3) 服务没在跑 → 重新拉起（CARLIFE_NO_START=1 时跳过，避免和开机入口互相递归）
#
# 调用点：开机入口 autoconnect-boot.sh 开头（每次开机都过一遍），
#         以及主脚本每 5 分钟一次（运行期发现被覆盖就顺手修好，不用等下次开机）。

WS=${CARLIFE_WS:-/lge/app_rw/wlan/wlan_startup.sh}
BOOT=${CARLIFE_BOOT:-/lge/app_rw/wlan/autoconnect-boot.sh}
BAK=${CARLIFE_BAK:-/data/lge/backup}
LOG=${CARLIFE_LOG:-/data/lge/carlife-autoconnect.log}
MARK="autoconnect-boot.sh"
UNIT=carlife-autoconnect.service
LINE="/lge/app_rw/wlan/autoconnect-boot.sh >/dev/null 2>&1 &"

say() { echo "$(date '+%Y-%m-%d %H:%M:%S') [守卫] $*" >>"$LOG"; }

mkdir -p "$BAK" 2>/dev/null

# ---------- 1) 入口脚本 ----------
if [ ! -x "$BOOT" ]; then
    if [ -f "$BAK/autoconnect-boot.sh" ]; then
        cp -f "$BAK/autoconnect-boot.sh" "$BOOT" && chmod +x "$BOOT" && say "开机入口丢失，已从备份还原"
    else
        say "开机入口丢失且无备份，无法自愈（需重新部署）"
    fi
fi

# ---------- 2) 自启调用 ----------
if [ -f "$WS" ]; then
    if ! grep -q "$MARK" "$WS" 2>/dev/null; then
        ts=$(date +%Y%m%d-%H%M%S)
        cp -f "$WS" "$BAK/wlan_startup.sh.ota-$ts" 2>/dev/null
        awk -v ins="$LINE" '{ print } NR == 2 && !done { print ins; done = 1 }' \
            "$BAK/wlan_startup.sh.ota-$ts" >"$WS.new" 2>/dev/null && \
            cat "$WS.new" >"$WS"
        rm -f "$WS.new" 2>/dev/null
        if grep -q "$MARK" "$WS" 2>/dev/null; then
            say "检测到 OTA 覆盖了 wlan_startup.sh，已插回自启调用（原文件备份 $BAK/wlan_startup.sh.ota-$ts）"
        else
            say "插入自启调用失败，wlan_startup.sh 可能不可写，需手动处理"
        fi
    fi
else
    say "找不到 $WS（这次开机没有 wlan 启动脚本），跳过自启检查"
fi

# ---------- 3) 服务 ----------
if [ "${CARLIFE_NO_START:-0}" != "1" ]; then
    if ! /bin/systemctl is-active --quiet "$UNIT"; then
        say "服务未运行，重新拉起"
        [ -x "$BOOT" ] && /bin/sh "$BOOT" >/dev/null 2>&1
    fi
fi

exit 0
