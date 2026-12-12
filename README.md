# RaspberryPi-watchdog

树莓派看门狗：盯一台常开的 Android 平板（Yoga Pad Pro 13，Termux 服务树），
服务死了先报警、再经局域网 adb 自动拉回，全程不依赖平板自身。

## 组成

- `pi-watchdog.sh` — 探活与报警。每分钟探平板的 sshd（8022 横幅）、ntfy（8902 健康检查）、
  任务看板（8903，401 视为活着）；连续失败 3 次才报警，避免抖动误报。
  报警双通道：主通道发到平板 ntfy 房里 @ 能修的人；备用通道发 ntfy.sh（独立于平板），
  发后回读确认送达。恢复时再报一次。
- `pi-yoga-heal.sh` — 自愈。探活连败达阈值后，先经 ntfy.sh 独立通道报警，
  再经局域网 adb 无线调试连接平板、拉起 Termux（其 .bashrc 链会重启服务树），
  复测 sshd/ntfy 通过才算修好。自愈限频（每小时最多 3 次、冷却 600 秒）且单飞（flock），
  防止平板真死时报警/自愈风暴。

## 部署

树莓派（Raspberry Pi OS）上：

```cron
* * * * * /home/pi/pi-watchdog/pi-watchdog.sh
* * * * * /home/pi/pi-watchdog/pi-yoga-heal.sh >> /home/pi/.pi-yoga-heal/cron.log 2>&1
```

依赖：`curl`、`flock`，以及树莓派上一个已与平板无线调试配对的 `adb`
（默认 `~/tools/adb`，可用环境变量 `ADB` 指定）。

## 配置（密钥只放文件，不写死在代码里）

| 文件 | 内容 |
| --- | --- |
| `~/pi-watchdog/ntfy-password`（600） | 平板 ntfy 房里发帖密码 |
| `~/pi-watchdog/alert-topic`（600） | ntfy.sh 备用 topic 完整 URL |
| `~/.pi-yoga-heal/alert-topic`（600） | ntfy.sh 备用 topic 名 |
| `~/.pi-yoga-heal/room-creds`（600，可选） | `user:password`，自愈后往房里发恢复说明 |

主要可调参数（环境变量）：`YOGA_IP`（默认 192.168.31.86）、`FAIL_THRESHOLD`（默认 3）、
`MAX_HEALS_PER_WINDOW` / `HEAL_WINDOW_SECS` / `HEAL_COOLDOWN_SECS`。

状态与日志：`~/pi-watchdog/state`、`~/pi-watchdog/watchdog.log`、`~/.pi-yoga-heal/heal.log`。

## 备注

- ntfy 报警标题必须纯 ASCII：非 ASCII 标题会被静默丢弃（2026-12-11 实测教训），
  两脚本都做了强制转换/拒绝并回读确认送达。
- adb 端口发现不用 mDNS（该 adb 构建在局域网下 mDNS 误报）：先试上次端口，再扫 30000–45000。

作者：pi-watchdog.sh 由 Poirot 编写；pi-yoga-heal.sh 与报警回读修复由 hzai 于 2026-12-11 完成。
