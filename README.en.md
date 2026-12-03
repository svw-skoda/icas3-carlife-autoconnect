# ICAS3 CarLife Auto-Connect

Automatic wireless CarLife connection for Volkswagen ID. series head units (ICAS3, AGL hostname `euto-v9`). When the phone starts CarLife over Wi-Fi, the head unit taps "Connect" for you — no screen interaction needed.

## How it works

While the phone is initiating a wireless CarLife session, it broadcasts `UDP 7999` to the hotspot every 2 seconds and stops once connected. The head unit watches that broadcast with `tcpdump`; on detection it sends a `POST` to `spi-service` (`::49531`):

```json
{"device":"/phoneconnectionmanager/devices/<deviceUUID>","type":"connect","serviceType":"baiduCarlife"}
```

which is exactly what tapping "Connect" does. The factory `sdcm` blocks the wireless auto-connect path with two `b.ne` checks (the manual path is unaffected), so this approach impersonates a manual tap instead of patching firmware.

## Measured results

| Metric | Value |
|---|---|
| First broadcast → connect request sent | **1.2–1.6 s** |
| Until CarLife TCP sessions are up | **~3 s** (rest is DCM session setup + CarLife app launch) |
| Idle cost | effectively zero (only stats the capture file's mtime) |

Cold boot (real power cycle): the service is up within 30 s of boot, connects on the first phone attempt, `NRestarts=0`.

## Requirements

- Root access on the head unit (verified on ICAS3 / AGL `euto-v9`, **vehicle software version 2995**)
- Firmware provides: `/usr/sbin/tcpdump`, `/lge/app_ro/bin/rsi-send`, `/lge/app_ro/bin/rsi-subscribe`, `/bin/busybox.suid`, `/usr/bin/systemd-run`, `/bin/systemctl`
- Interfaces `wlap` / `wlap2` / `wlap5` (2.4 GHz / 5 GHz APs)
- `/lge/app_rw` and `/data/lge` writable
- Phone already paired over Bluetooth, with CarLife "auto start over Bluetooth / wireless" enabled

## Installation

```
carlife-autoconnect.sh   →  /data/lge/carlife-autoconnect.sh        main loop
autoconnect-boot.sh      →  /lge/app_rw/wlan/autoconnect-boot.sh    boot entry
carlife-ota-guard.sh     →  /data/lge/carlife-ota-guard.sh          OTA self-heal guard
```

```sh
scp carlife-autoconnect.sh root@<HU-IP>:/data/lge/carlife-autoconnect.sh
scp autoconnect-boot.sh    root@<HU-IP>:/lge/app_rw/wlan/autoconnect-boot.sh
scp carlife-ota-guard.sh   root@<HU-IP>:/data/lge/carlife-ota-guard.sh

ssh root@<HU-IP> 'chmod +x /data/lge/carlife-autoconnect.sh /lge/app_rw/wlan/autoconnect-boot.sh /data/lge/carlife-ota-guard.sh'

# hook it into the boot script (line 3) after backing it up
ssh root@<HU-IP> '
  mkdir -p /data/lge/backup
  cp -n /lge/app_rw/wlan/wlan_startup.sh /data/lge/backup/wlan_startup.sh.orig-$(date +%Y%m%d-%H%M%S)
  grep -q autoconnect-boot /lge/app_rw/wlan/wlan_startup.sh || \
    sed -i "2a /lge/app_rw/wlan/autoconnect-boot.sh >/dev/null 2>&1 &" /lge/app_rw/wlan/wlan_startup.sh
'

# start it once without rebooting
ssh root@<HU-IP> 'su -s /bin/sh -c /lge/app_rw/wlan/autoconnect-boot.sh sint_sec_wlanmgr'
```

## Usage

Nothing else. Turn on Bluetooth on the phone → CarLife starts itself → the head unit connects → CarLife takes over the screen.

## Logs

```sh
systemctl status carlife-autoconnect.service
tail -f /data/lge/carlife-autoconnect.log
tail -f /tmp/carlife-7999.log
```

A healthy connection looks like:

```
14:31:26  (pcap) first broadcast from phone
14:31:28  检测到手机发起，自动连接: /phoneconnectionmanager/devices/<uuid>
14:31:28  status:201  Location:/phoneconnectionmanager/connections/<id>
14:31:31  已连上（t+2s，CarLife TCP 会话 6 条，services=connected）
```

Log messages are in Chinese; see `VERIFY.md` for a full transcript.

## Tuning

| Variable | Default | Meaning |
|---|---|---|
| `PCAP_IF` | `any` | Capture interface. `any` on purpose: the phone may join the 2.4 GHz or the 5 GHz AP |
| `INTERVAL` | `0.5` | Poll interval in seconds |
| `SNAP_SECS` | `0.7` | RSI snapshot window; an empty snapshot triggers one 2.5 s retry |
| `OFFER_WINDOW` | `10` | How fresh the capture must be to consider the phone "initiating" |
| `COOLDOWN` | `15` | Minimum gap between connect requests per device; doubles on repeated failure |
| `SERVICE_TYPE` | `baiduCarlife` | Connection type |

## Pitfalls handled in code

1. **Wrong interface** — the phone usually joins the 5 GHz AP (`wlap5`); capturing only `wlap` yields nothing.
2. **Wrong device record** — DCM may keep several entries for the same phone (same name, different MAC). Picking the first returns a stale record: `POST` answers `201` and is silently dropped. The script resolves the capture source IP → ARP MAC → matching `wlanMacAddress`.
3. **Device UUID changes across reboots** — always use the latest `devices` snapshot; the cached URI is only a fallback.
4. **Stale `connected` state** — `services` may still report `connected` after a session ended (`connections` empty). Trusting it silences the script forever. The real criterion is now "is there an ESTABLISHED CarLife TCP session between head unit and phone".
5. **Escaped URIs** — RSI JSON emits `\/phoneconnectionmanager\/devices\/…`; plain string comparison never matches, backslashes must be stripped first.

## OTA self-healing

Factory OTA overwrites `/lge/app_rw/wlan/wlan_startup.sh`, dropping the hook. Three layers:

1. `carlife-ota-guard.sh` — re-inserts the hook (backing up the overwritten file), restores a missing boot entry, starts the service if it is down
2. Two independent hooks — `wlan_startup.sh` and `btapp_boot.sh`, so replacing the whole wlan package still leaves one working path
3. A self-check every 5 minutes while running, repairing the hook immediately

If an OTA wipes the whole `/lge/app_rw` partition, one command restores everything:

```sh
ssh root@<HU-IP> '/data/lge/carlife-ota-guard.sh'
```

## Uninstall

```sh
ssh root@<HU-IP> '
  cp /data/lge/backup/wlan_startup.sh.orig-* /lge/app_rw/wlan/wlan_startup.sh
  systemctl stop carlife-autoconnect.service
  rm -f /data/lge/carlife-autoconnect.sh /lge/app_rw/wlan/autoconnect-boot.sh /data/lge/carlife-ota-guard.sh
'
```

## Limitations

- Only covers "phone initiates → head unit connects"; disconnects are left to the phone/system
- Depends on the `phoneconnectionmanager` RSI of `spi-service` (path may differ across firmware versions)
- `wlan_startup.sh` differs between firmware builds — verify the insertion point on your own unit
- Not verified on non-ICAS3 platforms

## Disclaimer

For personal use on your own vehicle. Modifying system partitions is risky — back up first, use at your own risk. MIT licensed, see `LICENSE`.
