#!/bin/sh
# 开机自启入口：由 /lge/app_rw/wlan/wlan_startup.sh 以非 root 调用
# 作用：以 root 拉起 /data/lge/carlife-autoconnect.sh，并获得 systemd 的 Restart 监护
#
# 第一件事：跑一次 OTA 自愈守卫，确认 wlan_startup.sh 里那行自启调用还在
# （OTA 会把它覆盖掉；这里是每个开机周期唯一能自我检查的地方）。
# CARLIFE_NO_START=1 防止守卫反手再调本脚本造成递归。
if [ -x /data/lge/carlife-ota-guard.sh ]; then
    CARLIFE_NO_START=1 /data/lge/carlife-ota-guard.sh >/dev/null 2>&1
fi

# 为什么不用 /etc/systemd/system/*.service：
#   本机 / 是 ext4 ro，/etc 只读，单元文件放不进去。
#   故沿用本机已有做法（见 /data/lge/wlan/hook.sh）：用 systemd-run 建瞬时单元，
#   同样能拿到 Restart=always，且重启后由本脚本重新创建。
#
# 注意：瞬时单元一旦变成 failed 状态（例如被 systemctl stop 过），同名单元仍然存在，
#   systemd-run 会直接报 "Unit ... already exists" 并静默失败。
#   所以先 reset-failed 清掉残留，再创建；失败时再重试一次。
echo | /bin/busybox.suid su root -c '
  U=carlife-autoconnect.service
  [ -x /data/lge/carlife-autoconnect.sh ] || exit 0
  /bin/systemctl is-active --quiet "$U" && exit 0
  /bin/systemctl reset-failed "$U" >/dev/null 2>&1
  /usr/bin/systemd-run --no-block --unit="$U" \
    --property=Type=simple \
    --property=Restart=always \
    --property=RestartSec=10s \
    --property=Nice=10 \
    /data/lge/carlife-autoconnect.sh >/dev/null 2>&1
  /bin/systemctl is-active --quiet "$U" && exit 0
  /bin/systemctl reset-failed "$U" >/dev/null 2>&1
  /usr/bin/systemd-run --no-block --unit="$U" \
    --property=Type=simple \
    --property=Restart=always \
    --property=RestartSec=10s \
    --property=Nice=10 \
    /data/lge/carlife-autoconnect.sh >/dev/null 2>&1
  exit 0
'
