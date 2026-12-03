# 部署验证记录

软件版本：**2995**；测试车机：大众 ID.3（ICAS3 台架，AGL 主机名 `euto-v9`，Android 侧 "Full Android on SADKHR80"，实车已换 ID.6 12" 屏）
抓包网卡：`wlap5`（手机连的是 5G AP，脚本用 `PCAP_IF=any` 兼容）
测试时间：2026-12-03

## 1. 自动连接（多轮实测）

| 轮次 | 手机首发广播 | 车机发出连接请求 | 到 TCP 会话建立 | 观测到的会话数 |
|---|---|---|---|---|
| 第 1 轮（旧版，1s 轮询） | 14:13:54.96 | 14:13:57 | — | 6 条 |
| 第 2 轮（0.5s 轮询，未换判定） | 14:18:50.85 | 14:18:52 | — | 6 条 |
| 第 3 轮（当前版） | 14:31:26.35 | 14:31:28 | 14:31:31 | 6 条 |
| 第 4 轮（停机后经开机入口拉起） | 14:37:39 | 14:37:42 | 6 条 | 6 条 |

车机侧日志原文（当前版）：

```
2026-12-03 14:31:28 检测到手机发起，自动连接: /phoneconnectionmanager/devices/cc8c1987-3482-5934-94aa-b70153f9466f
2026-12-03 14:31:28 status:201  Location:/phoneconnectionmanager/connections/d9bbc360-a24b-5aba-9d67-80ddd84571c1
2026-12-03 14:31:31 已连上（t+2s，CarLife TCP 会话 6 条，services=connected）
```

会话证据（`netstat -tn | grep ESTABLISHED`，端口为 CarLife 惯用端口）：

```
192.168.1.1:62138  192.168.1.23:9240  ESTABLISHED
192.168.1.1:62038  192.168.1.23:9242  ESTABLISHED
192.168.1.1:62616  192.168.1.23:9340  ESTABLISHED
192.168.1.1:50160  192.168.1.23:8240  ESTABLISHED
192.168.1.1:52272  192.168.1.23:9241  ESTABLISHED
192.168.1.1:59064  192.168.1.23:7240  ESTABLISHED
```

> 手机 IP 为车机热点下的客户端地址，示例中已按 `192.168.1.x` 归一。

## 2. 冷启动（真断电重启）

用户手动断电重启后：

```
uptime:  14:05:02 up 4 min, load average: 51.35, 30.60, 12.94
systemctl show carlife-autoconnect.service -p ActiveState -p NRestarts
→ ActiveState=active   NRestarts=0
初始日志: 2026-12-03 14:00:38 启动：interval=1s ...
       2026-12-03 14:00:54 设备 uri 已更新: ...bfa86b72... -> ...cc8c1987...
       2026-12-03 14:00:54 检测到手机发起，自动连接
```

结论：开机脚本自动拉起服务（`NRestarts=0` 说明不是靠崩溃重启续命），开机 16 秒即完成第一次自动连接；设备 UUID 跨重启确实会变，印证"每次取最新快照"的必要性。

## 3. OTA 自愈守卫

| 测试 | 做法 | 结果 |
|---|---|---|
| 模拟 OTA 覆盖 | 把原厂备份覆盖到 `wlan_startup.sh` 后运行守卫 | 自动插回自启调用，日志留痕，原文件备份为 `wlan_startup.sh.ota-20261203-143346` |
| 空操作验证 | 对未改动的真实文件运行守卫 | 无改动、无日志，确认不会误报 |
| 开机链路 | `systemctl stop` 后以开机身份执行入口脚本 | 服务重新 `active`，守卫无噪音 |

## 4. 为什么没有截图

ICAS3 的整屏截图接口（`displaymanagement` 的 `screenshots` POST）返回
`400 There aren't any mounted storage`——需要外挂 U 盘才能落盘；HMI 皮肤侧的布局写接口一律 `403`。
所以本仓库用抓包时间戳 + `services` 状态 + TCP 会话清单作为可复核的证据，而不是屏幕照片。

## 5. 复现建议

```sh
# 车机侧
tail -f /data/lge/carlife-autoconnect.log          # 看是否"检测到手机发起"→"已连上"
tail -f /tmp/carlife-7999.log                      # 看手机广播的首包时间
netstat -tn | grep ESTABLISHED | grep <手机IP>     # 看真实会话条数
```

三个时间点对上，就等于复现成功：广播首包 → 发出连接请求（应 ≤2 秒）→ TCP 会话出现（应 ≤5 秒）。
