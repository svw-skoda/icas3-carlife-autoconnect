# ICAS3 CarLife 自动连接

**中文 | [English](README.en.md)**

让大众 ID. 系列（ICAS3 车机，AGL / `euto-v9`）在手机发起**无线 CarLife** 时自动完成连接，不用再伸手点屏幕。

原理：手机端 CarLife 发起时向热点广播 `UDP 7999`（每 2 秒一次，连上即停）。车机这边用 `tcpdump` 侦测到广播后，向 `spi-service`（`::49531`）发 `POST /phoneconnectionmanager/connections`，body 形如：

```json
{"device":"/phoneconnectionmanager/devices/<设备UUID>","type":"connect","serviceType":"baiduCarlife"}
```

等于替人点了那个"连接"。原厂 `sdcm` 里用两处 `b.ne` 把无线 CarLife 的自动路径拦掉了，手动路径不受影响——所以本方案走的是"模拟手动点击"，不碰固件。

## 实测效果

| 指标 | 数值 |
|---|---|
| 手机首发起到车机发出连接请求 | 约 **1.2～1.6 秒** |
| 到车机与手机建立起 CarLife TCP 会话 | 约 **3 秒**（其余时间是 DCM 建会话 + CarLife 应用启动） |
| 常驻开销 | 平时只在抓包文件 mtime 上忙等，几乎为 0 |

冷启动（真断电重启）实测：开机 30 秒内服务自启，手机一发起即自动连接，`NRestarts=0`。

## 前置条件

- 车机可 root（本方案在 `ICAS3 / AGL euto-v9` 上验证，**车机软件版本 2995**）
- 固件自带：`/usr/sbin/tcpdump`、`/lge/app_ro/bin/rsi-send`、`/lge/app_ro/bin/rsi-subscribe`、`/bin/busybox.suid`、`/usr/bin/systemd-run`、`/bin/systemctl`
- 网卡：`wlap` / `wlap2` / `wlap5`（2.4G / 5G AP）
- `/lge/app_rw` 可写、`/data/lge` 可写
- 手机已与车机蓝牙配对，且手机端开启了 CarLife 的"蓝牙自动启动 / 无线连接"

## 部署

三个文件即可：

```
carlife-autoconnect.sh   →  /data/lge/carlife-autoconnect.sh        主脚本
autoconnect-boot.sh      →  /lge/app_rw/wlan/autoconnect-boot.sh    开机入口
carlife-ota-guard.sh     →  /data/lge/carlife-ota-guard.sh          OTA 自愈守卫
```

```sh
# 1) 从电脑上传（车机已开 sshd 时）
scp carlife-autoconnect.sh root@<车机IP>:/data/lge/carlife-autoconnect.sh
scp autoconnect-boot.sh    root@<车机IP>:/lge/app_rw/wlan/autoconnect-boot.sh
scp carlife-ota-guard.sh   root@<车机IP>:/data/lge/carlife-ota-guard.sh

# 2) 赋权
ssh root@<车机IP> 'chmod +x /data/lge/carlife-autoconnect.sh /lge/app_rw/wlan/autoconnect-boot.sh /data/lge/carlife-ota-guard.sh'

# 3) 备份并挂开机钩子（插在 wlan_startup.sh 第 3 行）
ssh root@<车机IP> '
  mkdir -p /data/lge/backup
  cp -n /lge/app_rw/wlan/wlan_startup.sh /data/lge/backup/wlan_startup.sh.orig-$(date +%Y%m%d-%H%M%S)
  grep -q autoconnect-boot /lge/app_rw/wlan/wlan_startup.sh || \
    sed -i "2a /lge/app_rw/wlan/autoconnect-boot.sh >/dev/null 2>&1 &" /lge/app_rw/wlan/wlan_startup.sh
'

# 4) 立即起一次（不用等重启）
ssh root@<车机IP> 'su -s /bin/sh -c /lge/app_rw/wlan/autoconnect-boot.sh sint_sec_wlanmgr'
```

## 使用

之后什么都不用做：手机打开蓝牙 → CarLife 自动发起 → 车机自动连接 → 屏幕进入 CarLife。

## 状态与日志

```sh
systemctl status carlife-autoconnect.service        # 服务状态
tail -f /data/lge/carlife-autoconnect.log           # 运行日志
tail -f /tmp/carlife-7999.log                       # 7999 抓包
```

正常一次连接的日志长这样：

```
14:31:26  ← 手机首发广播（抓包时间）
14:31:28  检测到手机发起，自动连接: /phoneconnectionmanager/devices/<uuid>
14:31:28  status:201  Location:/phoneconnectionmanager/connections/<id>
14:31:31  已连上（t+2s，CarLife TCP 会话 6 条，services=connected）
```

## 可调参数

脚本头部环境变量（也可写进 systemd 单元）：

| 变量 | 默认 | 说明 |
|---|---|---|
| `PCAP_IF` | `any` | 抓包网卡。**默认 any**：手机可能连 2.4G 也可能连 5G，写死 `wlap` 会一个包都收不到 |
| `INTERVAL` | `0.5` | 轮询间隔（秒），越小越灵敏 |
| `SNAP_SECS` | `0.7` | 单次 RSI 快照窗口；取空会自动用 2.5 秒重试一次 |
| `OFFER_WINDOW` | `10` | 判定"手机正在发起"的抓包新鲜度窗口（秒） |
| `COOLDOWN` | `15` | 同一设备两次连接请求的最小间隔，连续失败按 2 倍退避 |
| `SERVICE_TYPE` | `baiduCarlife` | 连接类型 |

## 三个容易踩的坑（都已在代码里处理）

1. **抓错网卡**：手机常连 5G AP（`wlap5`），只抓 `wlap` 会一片空白。用 `PCAP_IF=any`，或先用 `iw dev` 确认手机在哪张卡上。
2. **选错设备记录**：DCM 里同一台手机可能残留多条（名字相同、MAC 不同），按"第一条"取会拿到过期那条，POST 返回 201 但被静默丢弃。脚本改为：抓包源 IP → ARP 反查 MAC → 按 `wlanMacAddress` 匹配设备记录。
3. **设备 UUID 跨重启会变**：必须每次用最新 `devices` 快照，缓存 uri 只在快照失败时兜底。

另外两个隐蔽的判定坑：

- `services` 里的 `connected` **可能是上一轮的残留**（`connections` 为空但 `services` 仍报 connected）。只看它会导致"永远静默、再也不自动连"。脚本现以"车机与手机之间是否有 ESTABLISHED 的 CarLife TCP 会话"作为真实判据。
- RSI JSON 里的 uri 是转义的 `\/phoneconnectionmanager\/devices\/…`，直接字符串比较永远匹配不上，需先去掉反斜杠。

## OTA 自愈

原厂 OTA 会覆盖 `/lge/app_rw/wlan/wlan_startup.sh`，那行自启调用会消失。三层防护：

1. `carlife-ota-guard.sh`：检查并插回自启调用（覆盖前备份原文件）、还原丢失的入口脚本、服务没跑就拉起
2. 两条独立挂钩：`wlan_startup.sh` + `btapp_boot.sh`（wlan 包被整体替换时，蓝牙那份仍然有效）
3. 运行期每 5 分钟自检一次，发现被覆盖当场修好

若 OTA 把 `/lge/app_rw` 整个分区刷掉，执行一条命令恢复：

```sh
ssh root@<车机IP> '/data/lge/carlife-ota-guard.sh'
```

## 回退

```sh
ssh root@<车机IP> '
  cp /data/lge/backup/wlan_startup.sh.orig-* /lge/app_rw/wlan/wlan_startup.sh
  systemctl stop carlife-autoconnect.service
  rm -f /data/lge/carlife-autoconnect.sh /lge/app_rw/wlan/autoconnect-boot.sh /data/lge/carlife-ota-guard.sh
'
```

## 已知限制

- 只处理"手机发起 → 车机连上"这一个方向；断开由手机或系统自己处理
- 依赖 `spi-service` 的 `phoneconnectionmanager` RSI（路径随固件版本可能变化）
- 不同车机/固件上 `wlan_startup.sh` 的行数与内容可能不同，插入点请按实际文件确认
- 未在非 ICAS3 平台上验证

## 免责

仅用于自己车辆的功能补齐。改动系统分区有风险，操作前务必备份，后果自负。
