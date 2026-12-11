# beelinkOS-wifi-fix

NAS（ZimaOS / CasaOS 等 Linux 系统）走 WiFi 时的看门狗容器。

## 解决什么问题

NAS 通过 WiFi 联网，路由器（例如每天定时重启的公共路由器）重启或换信道后，NAS 会重新连上 WiFi，但链路卡在"连着却几乎不通"的状态：

- 从局域网 ping NAS 延迟好几秒、大量丢包，访问 NAS 极慢
- 同一网络里的其他设备、外网都正常
- `iw dev wlan0 link` 显示已连接，但 `rx bitrate` 掉到最低档（如 6.5 MBit/s MCS 0）
- 重启 NAS 后恢复，过几天又出现
- 插网线时不会出现

常见诱因是网卡的 WiFi 省电模式（power save）与路由器配合出错，或者重连后速率协商卡在最低档。

## 它做什么

1. **关闭 WiFi 省电**：启动时执行 `iw dev wlan0 set power_save off`，之后每轮检查，被改回去就再关掉。
2. **检测并自动重连**：每 30 秒 ping 一次 `1.1.1.1` 和 `8.8.8.8`。丢包 ≥60% 或平均延迟 ≥800ms 记为一次异常；连续 3 次异常就通过 NetworkManager 断开并重连 WiFi，两次重连之间至少间隔 5 分钟。
3. **每日主动重连（可选）**：每天在指定时间（默认 01:05）主动重连一次，用来应对路由器定时重启。
4. **记录日志**：写到 `/DATA/AppData/wifi-watchdog/watchdog.log`，超过 2MB 自动截短。

不修改宿主机系统文件，删除容器即可完全撤销。

## 安装

镜像由 GitHub Actions 自动构建，支持 amd64 和 arm64：`ghcr.io/bidabrain/beelinkos-wifi-fix:latest`

### 方法 1：docker run

SSH 登录 NAS 后运行：

```sh
sudo mkdir -p /DATA/AppData/wifi-watchdog/.docker
sudo env DOCKER_CONFIG=/DATA/AppData/wifi-watchdog/.docker docker run -d \
  --name wifi-watchdog --restart always --network host \
  --cap-add NET_ADMIN --cap-add NET_RAW \
  -e TZ=Asia/Seoul -e DAILY_AT=0105 \
  -v /DATA/AppData/wifi-watchdog:/data \
  -v /run/dbus:/run/dbus \
  ghcr.io/bidabrain/beelinkos-wifi-fix:latest
```

> ZimaOS 的 `/root` 是只读的，docker 会报 `mkdir /root/.docker: read-only file system`，所以上面用 `DOCKER_CONFIG` 把配置目录指到 `/DATA` 下。其他系统可以去掉 `env DOCKER_CONFIG=...`。

### 方法 2：docker compose / ZimaOS 自定义安装

使用仓库里的 [`docker-compose.yml`](docker-compose.yml)。在 ZimaOS 网页界面选择"App 商店 → 自定义安装 → 导入"，粘贴文件内容即可。

## 配置

都通过环境变量设置：

| 变量 | 默认值 | 说明 |
|---|---|---|
| `WIFI_IF` | `wlan0` | 无线网卡名 |
| `PING_TARGETS` | `1.1.1.1 8.8.8.8` | 探测目标，空格分隔。公共路由器常常不回 ping，所以默认不 ping 网关 |
| `CHECK_INTERVAL` | `30` | 每次检查的间隔（秒） |
| `LOSS_LIMIT` | `60` | 丢包率达到多少（%）算异常 |
| `RTT_LIMIT` | `800` | 平均延迟达到多少（ms）算异常 |
| `BAD_LIMIT` | `3` | 连续几次异常后重连 |
| `COOLDOWN` | `300` | 两次重连之间的最小间隔（秒） |
| `DAILY_AT` | `0105` | 每日主动重连时间，格式 `HHMM`（24 小时制）；设为空字符串则关闭 |
| `POWER_SAVE_OFF` | `1` | 设为 `0` 则不修改省电设置 |
| `TZ` | 镜像默认 UTC | 时区，影响 `DAILY_AT` 和日志时间，例如 `Asia/Shanghai`、`Asia/Seoul` |

### 修改每日重连时间

环境变量只在创建容器时生效，所以要删掉旧容器，再用新值重新创建：

```sh
sudo docker rm -f wifi-watchdog
# 然后按"方法 1"重新运行，把 -e DAILY_AT=0105 改成新时间，例如 -e DAILY_AT=0210
```

如果用 compose 安装，改 `docker-compose.yml` 里的 `DAILY_AT`，然后运行 `docker compose up -d`。在 ZimaOS 界面里，进入该 App 的设置修改环境变量并保存即可。

## 查看日志

```sh
tail -f /DATA/AppData/wifi-watchdog/watchdog.log
# 或
sudo docker logs -f wifi-watchdog
```

日志里各类记录的含义：

- `BAD n/3 ...`：检测到一次异常
- `RECONNECT (...) before: ...`：执行了重连，后面附带重连前的频率、信号和速率
- `after reconnect: ...`：重连 20 秒后的延迟和速率，用来判断重连是否有效
- `heartbeat ...`：每小时一次的状态记录
- `power_save was on -> set off`：省电模式被打开过，已经重新关掉

## 更新

```sh
sudo env DOCKER_CONFIG=/DATA/AppData/wifi-watchdog/.docker docker pull ghcr.io/bidabrain/beelinkos-wifi-fix:latest
sudo docker rm -f wifi-watchdog
# 再按"方法 1"重新运行
```

## 卸载

```sh
sudo docker rm -f wifi-watchdog
sudo rm -rf /DATA/AppData/wifi-watchdog   # 连同日志一起删除（可选）
```

省电设置会在下次重启 NAS 或重连 WiFi 后恢复为系统默认值。

## 权限说明

- `--network host` 和 `NET_ADMIN`：用来读取、修改宿主机的 wlan0（省电设置、断开或启用网卡）。
- `/run/dbus`：用来调用宿主机的 NetworkManager（`nmcli`）进行重连。不可用时会退回到 `ip link down/up`。
