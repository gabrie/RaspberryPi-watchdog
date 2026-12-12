# RaspberryPi-watchdog

树莓派看门狗：守一台 Yoga 平板（Termux 服务树）。平板服务死掉时，
树莓派经独立通道报警，并经局域网 adb 无线调试自动拉回平板终端。

## 组成

| 文件 | 作用 |
|---|---|
| `pi-watchdog.sh` | 每分钟探活平板 sshd / ntfy 聊天室 / 任务看板；连续失败 3 次报警（房里 @ 负责人 + ntfy.sh 备用话题），恢复时报恢复 |
| `pi-yoga-heal.sh` | 每分钟探活 sshd + ntfy；连续失败 3 次先经 ntfy.sh 独立报警，再 adb 拉起平板 Termux 并复测；限次 + 冷却 + 单飞锁防死循环 |
| `crontab.example` | cron 配置示例 |

## 设计要点

- 报警通道不依赖平板：ntfy.sh 备用话题，平板整树死时也能到人。
- 报警标题必须纯 ASCII：非 ASCII 标题在 ntfy.sh 静默发不出去
  （2026-12-11 实测根因）；脚本强制清洗标题、curl 一律带
  `--max-time`、输出记日志、发布后回读确认 id 才算送达。
- 自愈杠杆：adb 打开 Termux 会话 → `.bashrc` → 启动脚本 →
  runsvdir-guard + 全部服务。所以 `am start` Termux 即可拉回整树。
- adb 端口发现：先试上次成功端口，再扫 30000–45000；不用 mDNS。
- 限次：自愈默认每小时最多 3 次、两次间隔至少 600 秒。

## 部署

前置：树莓派与平板同局域网；平板开无线调试并已与树莓派 adb
配对（密钥在 `~/.android/`）；树莓派装 adb（用户目录即可，
如 `~/tools/adb`，脚本自动探测）。

```sh
mkdir -p ~/pi-watchdog ~/.pi-yoga-heal
cp pi-watchdog.sh pi-yoga-heal.sh ~/pi-watchdog/
chmod +x ~/pi-watchdog/*.sh
```

### 密钥与话题（仓库里只有占位符，真实值只放本机 600 文件）

- `pi-watchdog.sh`：备用话题名放 `~/pi-watchdog/backup-topic`
  （600，内容为话题名或完整 URL），或用环境变量 `BACKUP_TOPIC`
  （完整 URL）注入。两者都没有、或仍是占位符时，脚本不发备用
  通道、只在日志报错（fail-closed，绝不发到公开可猜的话题）。
  房里报警密码放 `~/pi-watchdog/ntfy-password`（600，可选；
  没有就只发备用话题）。
- `pi-yoga-heal.sh`：备用话题名放
  `~/.pi-yoga-heal/alert-topic`（600）；房里恢复帖凭据
  `user:password` 放 `~/.pi-yoga-heal/room-creds`（600，可选）。

### cron

见 `crontab.example`，两条都是每分钟一轮。

## 参数

`pi-watchdog.sh`：脚本头部 `TABLET`（平板局域网 IP）、
`FAIL_THRESHOLD`（默认 3）。

`pi-yoga-heal.sh`：环境变量可调，常用：
`YOGA_IP`（默认 192.168.31.86）、`FAIL_THRESHOLD`（3）、
`MAX_HEALS_PER_WINDOW`（3）、`HEAL_WINDOW_SECS`（3600）、
`HEAL_COOLDOWN_SECS`（600）、`SCAN_LO`/`SCAN_HI`
（30000/45000）、`ADB`（adb 路径）。

## 日志与状态

- `~/pi-watchdog/watchdog.log`、`~/pi-watchdog/state`
- `~/.pi-yoga-heal/heal.log` 及同目录状态文件

## 实证

2026-12-11：平板服务树多次真死，均由本看门狗探活连败 3 次 →
独立报警回读确认 → adb 拉起 → 复测恢复；模拟验收（人为杀终端）
杀到拉回约 3 分 26 秒。
