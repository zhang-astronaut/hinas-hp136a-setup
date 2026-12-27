# HP Laser MFP 136a 打印 + 扫描 Docker 部署指南（armhf / arm64 / x86_64 通用）

> 在任意带 USB 口的 Linux 主机（NAS、迷你主机、树莓派、旧笔记本等）上用 Docker 部署：
> - **CUPS 打印**：**ipp-usb（IPP-over-USB）+ 自编 `rastertourf` 过滤器（image/urf）**（当前推荐，见 §1.1；旧的 splix 路线见 §4.2，实测 136a 打出来是乱码，已弃用；PCLm 也被固件拒绝）
> - **扫描**：同一台上的 ipp-usb 同时提供 **eSCL 扫描**（端口 60000）；网页扫描 scanservjs 经 SANE airscan 使用它；Windows 原生扫描由宿主机 Avahi 静态广播 `_uscan._tcp` 发现（旧 AirSane 方案已弃用，见 §4.4）
> - **Windows 自动发现打印机**（宿主机 Avahi 发布 mDNS `_ipp._tcp` → CUPS 631）
> - **USB 拔插/重连自动恢复**（systemd 监控服务，跟随 `cups_hp` + `scanservjs_m1136` 两个容器）
>
> 本机实测环境为 HiNAS（armv7l/armhf），但所有步骤已参数化，**同一套 Dockerfile / 脚本可直接用于 x86_64、arm64、armhf 的 Debian/Ubuntu 类 Linux 主机**（详见「跨机器与架构」）。
> 上游参考：[ysk666666/CUPS_HP](https://github.com/ysk666666/CUPS_HP)（原仓库面向 HP M1136 + HPLIP；本指南适配实际机型 HP Laser MFP 136a 并补充扫描/发现/自恢复）。
> 实测时间：2026-12-26（初版 splix + AirSane）；**2026-12-27 更新为 ipp-usb + PCLm 与 eSCL 方案（当前推荐，见 §1.1）**。

## 0. 变量约定（先按你的环境设置）

下文命令统一使用这些变量；默认值对应实测的 HP Laser MFP 136a 场景，换机器/换机型只改这里：

```bash
export WORKDIR=/opt/printer        # 工作目录（源码、构建环境、日志；按需改，如 /opt/printer 或 /volume1/docker/printer）
export HOST_IP=192.168.31.46       # 本机局域网 IP（Avahi 广播 adminurl 用）
export USB_ID=03f0:f22a            # 打印机 USB VID:PID（lsusb 里 03f0:f22a = HP Laser MFP 136a）
export QUEUE=HP_Laser_MFP_136a     # CUPS 队列名（可改，需与 monitor / avahi / 文档保持同步）
export HOST_NAME=hi3798mv100       # 主机名（Avahi %h 自动取；AirSane -h 用）
# 容器名（可改，三处同步：docker run --name、monitor CONTAINERS、README 对应命令）
export C_PRINT=cups_hp
export C_SCAN=scanservjs_m1136
export C_ESCAN=airsane_136a       # 仅旧方案使用（已退役，见 §1.1）
export CONTAINERS="$C_PRINT $C_SCAN"   # 当前方案只需这两个容器（ipp-usb 在 cups_hp 容器内）
export SCAN_DIR=$WORKDIR/scans     # 网页扫描输出目录（宿主机持久化）
export HINAS=                      # 本指南实测机器；其他机器留空，用上面的通用变量即可
```

> 为便于对照，文中示例值沿用实测机器的路径/名称（如 `$WORKDIR` 在原 HiNAS 上实际是 `/opt/CUPS_HP`、`/opt/ULD`，`$SCAN_DIR` 是 `/opt/cups_hp/scans`）。**换新机器时统一用 $WORKDIR 即可，不必照搬原路径。**

## 1. 最终架构（2026-12-27 当前在用）

```
Windows 11 / macOS / 手机（同一局域网）
 ├─ mDNS _ipp._tcp   ──▶ $HOST_IP（宿主机 avahi，静态 /etc/avahi/services/hp-laser-mfp-136a.service）
 │      IPP 打印     ──▶ http://$HOST_IP:631/printers/$QUEUE
 │                         └─ 容器 $C_PRINT（CUPS 2.4 + 驱动无关 PPD + 自编 rastertourf：cups-raster → image/urf）
 │                               └─ ipp-usb（同容器，IPP-over-USB）──USB $USB_ID──▶ HP Laser MFP 136a
 ├─ 浏览器网页扫描   ──▶ http://$HOST_IP:8080/   （容器 $C_SCAN = scanservjs，SANE airscan → eSCL）
 │                               └─ HTTP eSCL http://$HOST_IP:60000/eSCL ──▶ ipp-usb（在 $C_PRINT 容器内）
 └─ mDNS _uscan._tcp ──▶ 宿主机 avahi（静态 /etc/avahi/services/hp-laser-mfp-136a-scan.service）
        eSCL 扫描     ──▶ http://$HOST_IP:60000/eSCL

Linux 主机 systemd：
 ├─ docker.service（enabled）
 └─ hp-printer-monitor.service（/usr/local/monitor_hp_printer.sh，每 10s 检查 USB，自动启动/重启 $C_PRINT、$C_SCAN）
```

- **ipp-usb 是唯一的 USB 访问者**：它同时提供 IPP 打印（`/ipp/print`）和 eSCL 扫描（`/eSCL`），CUPS 与 scanservjs 都通过本地 HTTP 访问它 → 打印与扫描不再抢 USB 接口，也不依赖 `xerox_mfp`/splix。
- 旧的 splix（`rastertoqpdl`）+ AirSane（SANE `xerox_mfp`）方案保留在 §4.2 / §4.4 仅作历史/故障回退参考：**实测 splix 对 136a 输出 QPDL 会被固件当文本打印（乱码 + 连续出纸）；AirSane 的 xerox_mfp 与 ipp-usb 互斥**。
- 适用于 **Linux 主机**；Windows/macOS 上的 Docker Desktop 不做 USB 透传（客户端可以是 Windows/macOS/手机）。

## 1.1 当前方案：ipp-usb + 自编 rastertourf（image/urf）打印 + eSCL 扫描（2026-12-27 实测通过）

### 原理与格式实测（非常关键）

| 发现 | 说明 |
|---|---|
| 136a 有 3 个 IPP-USB 接口（class 7/1/4，alt1），1284 ID 含 `SPL,URF,PWGRaster` | 可用 `ipp-usb`（Debian `ipp-usb 0.9.23-2+b7` armhf deb，解包即可）同时提供 IPP 打印（`/ipp/print`）与 eSCL 扫描（`/eSCL`），一个 USB 网关搞定打印+扫描 |
| IPP `document-format-supported` = `application/octet-stream, application/x-QPDL, image/urf, application/PCLm` | 三个候选逐个人肉实测（见下表），**只有 `image/urf` 真正能打印** |
| ipp-usb 默认只 loopback，且对非 localhost Host 会 reset | `/etc/ipp-usb/ipp-usb.conf` 设 `interface = all`、`dns-sd = disable`；容器发布 631 和 60000；LAN IP 访问 eSCL 直接 200（localhost 访问会 302 到 localhost） |
| ipp-usb 会 claim 全部 3 个 USB 接口 | SANE `xerox_mfp` 报 `Invalid argument` → 扫描改走 ipp-usb eSCL，AirSane 退役；scanservjs 用 SANE `airscan`（清 `/var/lib/scanservjs/devices.json` 重新发现为 `airscan:e0:HP Laser MFP 136a (USB) @ <host>`） |

**打印格式实测结果（2026-12-27）**：

| 发送格式 / 生成方式 | 固件行为 | 结论 |
|---|---|---|
| `application/PCLm`（cups-filters 1.28 `rastertopclm` + `cupsPclm*` PPD 属性；曾作为过渡方案） | 任务先 processing/job-printing，随后 **`job-state=aborted`, `job-state-reasons=document-format-error`**，`job-impressions-completed=0`，完全不出纸。CUPS 侧会打印 `JOBSTATE: cups-retry-as-raster`、`Unable to cancel print job.` 且把 CUPS job 标成 completed（具欺骗性）——真相要看设备 `/ipp/print` 的 job 状态 | ❌ 固件拒绝 |
| `application/x-QPDL` 或 `application/octet-stream`（splix `rastertoqpdl` 去掉 `@PJL ENTER LANGUAGE` 头的原始 QPDL） | 任务被接受并 `job-printing`，但固件按文本解释，**连吐几十页乱码**（`job-media-sheets-completed` 从 27 涨到 33）；原样带 PJL 的 splix QPDL 经 usblp 同样乱码 | ❌ 危险，禁用 |
| **`image/urf`（Apple URF / UNIRAST，W8 8-bit 灰度 300dpi）** | **成功**：直接 Print-Job `image/urf` → `job-state` interpreting→printing→完成；经 CUPS + `rastertourf` 过滤后 `job-impressions-completed=1`，正常出 1 页 | ✅ 唯一可用 |

URF 格式（从 Apple `rastertourf` 产物核对）：文件头 12B `UNIRAST\0` + u32be 页数；每页 32B 头：`bpp(8) colorspace(0=W) duplex quality 2xu32保留 width height dpi 8B保留`；每行先 1 字节行重复次数（额外份数），随后 run-length：`c<128` 下一像素重复 `c+1` 次，`c>128` 后跟 `257-c` 个 literal 像素，`c==128` 提前结束行。

### 关键文件（仓库内）

| 文件 | 作用 |
|---|---|
| `files/docker/Dockerfile.ipp` + `start-cups.sh` | 在 `cups_hp:136a` 上加入 ipp-usb（配置 `interface=all,dns-sd=disable`），入口后台跑 `ipp-usb debug` 并前台 `cupsd -f` |
| `files/docker/rastertourf.c` + `Dockerfile.urf` | 自编 CUPS 过滤器：读 CUPS raster（8-bit `CUPS_CSPACE_SW`），输出 URF W8 300dpi；`Dockerfile.urf` 用 `cups_hp:136a` + gcc/libcups2-dev（USTC 源）编译出 armhf 二进制 |
| `files/docker/Dockerfile.final` | 最终镜像 `cups_hp:136a-urf` = ipp-usb + rastertourf + 已写入 `ServerAlias *`（`printf '\nServerAlias *\n' >> /etc/cups/cupsd.conf`，注意换行） |
| `files/docker/setup_queue_urf.sh` | 容器内运行：`driverless ipp://localhost:60000/ipp/print` 生成 PPD，追加 `*cupsFilter2: "application/vnd.cups-raster image/urf 0 rastertourf"`，`lpadmin` 建队列并 enable/accept/default |
| `files/docker/setup_queue_pclm.legacy.sh`、`pclm_attrs.legacy.txt` | 已废弃的 PCLm 过渡方案，仅留档 |
| `files/avahi/hp-laser-mfp-136a-scan.service` | 宿主 Avahi 静态 `_uscan._tcp`（port 60000，name `HP Laser MFP 136a (USB) @ %h`，UUID=16a65700-007c-1000-bb49-18f09fe518f0） |

### 部署步骤（当前推荐，在已有 `cups_hp:136a` 基础上）

```bash
# 1) 取 ipp-usb deb 解包到 /opt/ippusb/root，改 interface=all / dns-sd=disable；准备 Dockerfile.ipp/start-cups.sh 构建 cups_hp:136a-ipp
docker build -q -f Dockerfile.ipp -t cups_hp:136a-ipp .
# 2) 编译 rastertourf（Dockerfile.urf 产出 /rastertourf 二进制），把它们放进 /opt/ippusb/ 后用 Dockerfile.final 合并成最终镜像：
docker build -q -f Dockerfile.final -t cups_hp:136a-urf .
# 3) 运行（发布 631 + 60000；入口 start-cups.sh 同时拉起 ipp-usb 与 cupsd）
docker rm -f "$C_PRINT" 2>/dev/null
docker run -d --name "$C_PRINT" --privileged --device /dev/bus/usb \
  -p 631:631 -p 60000:60000 --restart unless-stopped \
  --entrypoint /usr/local/bin/start-cups.sh cups_hp:136a-urf
sleep 15
# 4) 建 URF 队列（队列配置保存在容器可写层；若重建容器需重跑）
docker cp setup_queue_urf.sh "$C_PRINT":/tmp/setup_queue_urf.sh
docker exec "$C_PRINT" sh /tmp/setup_queue_urf.sh
docker exec "$C_PRINT" sh -c 'grep -nE "^\*cupsFilter" /etc/cups/ppd/HP_Laser_MFP_136a.ppd'
# 期望：
# 22:*cupsFilter2: "image/urf image/urf 0 -"
# 23:*cupsFilter2: "application/vnd.cups-raster image/urf 0 rastertourf"
# 5) 真实测试（装 A4 纸后）：
docker exec "$C_PRINT" lp -d "$QUEUE" /usr/share/cups/data/default-testpage.pdf
docker exec "$C_PRINT" lpstat -W completed -o | head -3
# CUPS 侧 job-impressions-completed 应为 1；设备侧 Get-Jobs 应经历 processing→printing→消失
# 6) 扫描部分同前行：停 AirSane，装 _uscan avahi 服务，清 scanservjs 的 devices.json 重新发现（见下）
```

### 验证结果（2026-12-27 实测）

- 直连 ipp-usb 发 `image/urf`（自写 URF 测试页 `/tmp/test.urf`，A4 300dpi 95KB→1169B RLE）：Print-Job 200，job 1411 从 processing→printing→完成，打印机 idle（printer-state-message = Printer is ready to print.），无 abort、无连续出纸。
- CUPS 队列 `HP_Laser_MFP_136a-4`（`default-testpage.pdf`，经 `pdftopdf→gstoraster→rastertourf`）：CUPS `job-state=completed`，**`job-impressions-completed=1`**；设备 job 1412 interpreting→printing→完成；CUPS error_log 无 job 错误（仅 avahi 未运行提示）。
- 扫描：scanimage -L 仅剩 `airscan:e0:HP Laser MFP 136a (USB) @ hi3798mv100`（`escl:http://[fe80::...]` 那条会 Invalid argument 被忽略）；scanservjs API `/api/v1/context` 仅此设备；API 扫描测试出 374KB PNG（~50s）；LAN eSCL 201 + JPEG 79KB。
- 监控：`hp-printer-monitor` 的 `CONTAINERS` 与 `/etc/default/hp-printer-monitor` 均为 `cups_hp scanservjs_m1136`；重启容器后队列/PPD 保留（在容器层），重启后 `lpstat` 正常。**ipp-usb 的 `Location` 头省略端口（`http://IP/eSCL/ScanJobs/N`）**，Windows 原生扫描若因此失败用 scanservjs 即可。
- 调试/防刷页经验：对未知格式先直连 `/ipp/print` 发小样并轮询 `job-media-sheets-completed`，>1 立即 `systemctl stop hp-printer-monitor && docker stop -t 1 cups_hp`；有纸时 `printer-is-accepting-jobs=true`，缺纸时 false（`media-empty`），此时提交任务会被拒/等待，勿急着重试。
- 旧的 PCLm 表属方案（`setup_queue.sh` / `pclm_attrs.txt`）已归档为 `*.legacy.*`，**不要用于 136a**；`splix` 路线同样不要用（§4.2）。


### Avahi 主机名/多网卡坑（2026-12-27 晚实测，手机搜不到打印机的原因）

- 现象：安卓“默认打印服务”搜不到打印机；`avahi-browse -rt _ipp._tcp` 显示服务名变成 `HP Laser MFP 136a @ hi3798mv100-3`，`hostname = hi3798mv100-3.local`，解析到 **192.168.31.64（HiNAS 的 wlan0）** 或 **172.17.0.1（docker0）**，而不是 192.168.31.46（eth0）。
- 原因：HiNAS 上 avahi 发生 host name conflict（journal 有 `Host name conflict, retrying with hi3798mv100-2/-3`），自动改名；且默认多网卡（eth0/wlan0/docker0）会把所有地址都写进 A/AAAA，客户端可能拿到不可达地址（wlan0 的 31.64 在路由器侧不一定可达/安卓解析异常）。
- 修复（`/etc/avahi/avahi-daemon.conf`，改完 `systemctl restart avahi-daemon`）：
  ```ini
  [server]
  host-name=hinas-cups
  allow-interfaces=eth0,wlan0
  use-ipv4=yes
  use-ipv6=no
  ```
  - **必须把 wlan0 也算上**（若 HiNAS 同时连了有线 + Wi-Fi）：只留 `eth0` 时 Windows/手机（在 Wi-Fi 上）收不到 mDNS（实测路由器不转发 eth0→Wi-Fi 组播），现象是 Wi-Fi 客户端解析 `hinas-cups.local` 失败。`host-name=hinas-cups` 用唯一名字避免再次冲突即可；不要用 `deny-interfaces`/`allow-interfaces=eth0` 把 Wi-Fi 排掉。
  - 不要加 `publish-aaaa-on-ipv4=no`：实测会让 Windows DNS Client 解析不到该名字（尽管应答里只有 IPv4 也会出问题），保留默认 AAAA 发布即可。
  - 服务文件里的 `%h` 会自动变成新主机名（服务名显示 `... @ hinas-cups`）；`avahi-resolve -n hinas-cups.local` 应只返回 `192.168.31.46`；`avahi-browse -rt _ipp._tcp` 的 `address` 应为 `192.168.31.46`。
  - **只 allow eth0 后，scanservjs 容器不再经 docker0 的 mDNS 发现设备**；需清 `/var/lib/scanservjs/devices.json` 并重启容器，让它重新发现（实测重新发现为 `escl:http://192.168.31.46:60000`，`scanimage -d "escl:http://192.168.31.46:60000"` 可扫；如果不行就在容器 `/etc/sane.d/airscan.conf` 的 `[devices]` 下手写 `"HP Laser MFP 136a" = http://192.168.31.46:60000/eSCL`）。
  - 手机端改完需关闭/重开“默认打印服务”或重启手机以清 mDNS 缓存；Windows 侧 `Clear-DnsClientCache` 后 `Resolve-DnsName hinas-cups.local` 应返回 192.168.31.46（另有 eth0 的 IPv6 AAAA，不影响）。
- 备份：原配置在 `/etc/avahi/avahi-daemon.conf.bak`。

### Windows 扫描仪失败：ipp-usb eSCL 的 Location 缺少 :60000（2026-12-27 晚修复）

- 现象：Windows 设置里出现 `HP Laser MFP 136a (USB) @ hinas-cups` 但状态“失败”；`ScannerCapabilities/ScannerStatus` 直接访问 60000 正常。
- 原因：Windows 客户端 `POST http://host:60000/eSCL/ScanJobs` 返回 `201`，但 **`Location: http://host/eSCL/ScanJobs/NNN` 没有端口**（固件/ipp-usb 只回落到默认 80 端口），Windows 跟随该 URL 请求 80 端口的 nginx → 404。
- 修复：在宿主 nginx 的 80 端口加一个虚拟主机把 `/eSCL/` 反代到 ipp-usb（`/etc/nginx/conf.d/hp-escl.conf`）：
  ```nginx
  server {
      listen 80;
      listen [::]:80;
      server_name hinas-cups.local hinas-cups 192.168.31.46;
      location /eSCL/ {
          proxy_pass http://192.168.31.46:60000;
          proxy_http_version 1.1;
          proxy_set_header Host $host:60000;
          proxy_set_header Connection "";
          proxy_buffering off;
          proxy_request_buffering off;
          proxy_read_timeout 300s;
          proxy_send_timeout 300s;
          client_max_body_size 0;
      }
      location / { return 404; }
  }
  ```
  注意 `proxy_pass` 要用 `192.168.31.46:60000` 而不是 `127.0.0.1:60000`（回环会被 ipp-usb 302 到 localhost）。
- 验证：Windows 脚本 POST ScanJobs 201 → Location `http://hinas-cups.local/eSCL/ScanJobs/1416` → GET `/eSCL/ScanJobs/1416/NextDocument` 走 80 反代返回 `200 image/jpeg 28040B`（头 `ffd8ffe0`）。若 Windows 仍显示“失败”，删掉旧扫描仪条目重新添加；若连 `hinas-cups.local` 都解析失败，重启 Windows Wi-Fi/网卡或重启系统（Dnscache 缓存问题，服务端 mDNS 应答实测正常）。

## 2. 硬件兼容性结论（HP Laser MFP 136a，实测）

| 项目 | 结论 |
|---|---|
| 实际机型 | **HP Laser MFP 136a**，USB ID `03f0:f22a`，仅 USB（无网口/无线），打印语言 SPL（三星平台） |
| 上游仓库预设机型 | HP LaserJet Professional M1136 MFP（`03f0:042a`），支持 HPLIP。**两者不是一回事** |
| HPLIP（3.22.10 / 3.25.x / 3.26.x） | **完全不支持 136a**（`hp-probe -b usb` 找不到设备；上游维护者明确否认）。若你的打印机是 M1136 等 HPLIP 机型，可以改用 HPLIP（见 §5 机型替换） |
| HP 官方 ULD（`uld-hp_V1.00.39.12/17/...tar.gz`） | 只有 `i386 / x86_64 / aarch64 / mips64`，**没有 armhf**（在 x86_64/arm64 主机上理论可用，本指南未实测） |
| SULDR 社区仓库 armhf 包 | 当前索引已无 armhf，旧包 404 |
| **打印实际方案** | OpenPrinting **splix 2.0.2**（2026-07 发布，新增 HP Laser MFP 13x 支持），任意架构原生编译，PPD `laser13x.ppd` |
| **扫描实际方案** | SANE 自带 **`xerox_mfp`** 后端识别为 `Samsung HP Laser MFP 136a`（在 `/etc/sane.d/xerox_mfp.conf` 加入 `usb 0x03f0 0xf22a`） |
| Windows 发现（打印） | CUPS 在容器里连不到宿主 avahi（`Unable to communicate with avahi-daemon: Daemon not running`），需**宿主机 avahi 静态发布** `_ipp._tcp` |
| Windows 发现（扫描） | AirSane 提供 eSCL，经容器挂载 `/run/dbus` 调用宿主 avahi 发布 `_uscan._tcp`；Windows 11 原生 eSCL 客户端即可发现 |
| USB 热插拔 | 容器内看不到热插拔新增的 `/dev/bus/usb/BBB/DDD`（`--device /dev/bus/usb` 只在启动时枚举），拔插后必须重启容器 → 由 `hp-printer-monitor.service` 自动完成 |

## 3. 跨机器与架构

| 主机 | 支持 | 说明 |
|---|---|---|
| x86_64 (amd64) | ✅ | 同样 Dockerfile；`sbs20/scanservjs:latest` 有 amd64 镜像；splix/AirSane 直接编译 |
| arm64 (aarch64) | ✅ | 同上（scanservjs 有 arm64 镜像） |
| armhf (armv7l) | ✅（本文实测） | `sbs20/scanservjs:latest` 有 arm/v7；原 HiNAS 即此架构 |
| Windows / macOS Docker Desktop | ❌ | USB 不能透传，CUPS/splix 也拿不到打印机；必须找一台 Linux 主机部署 |
| 纯 USB 打印机 | — | 只需把 USB 接在部署主机上；Windows 端通过 LAN 访问 |

主机依赖（任意发行版均可）：
- Linux 内核开启 USB printer 支持；`Docker`（20.10+，包含 compose 亦可）；`--privileged` / `--device /dev/bus/usb` 可用；
- **systemd**（用于监控服务；无 systemd 时可换 `rc.local`/`nohup` 运行同一脚本，见 §4.6）；
- **avahi-daemon** 运行中（`apt install avahi-daemon`；用于 mDNS 发现，打印与扫描都靠它）；
- 空闲 RAM 约 60–100MB（实测三容器：scanservjs ~32MB、AirSane ~12MB、CUPS ~4MB）；磁盘约 1.5–2GB 给镜像与构建缓存；
- 运行时需要挂载 `/run/dbus`（AirSane 注册 mDNS）与 `/dev/bus/usb`（USB 设备）。

机型替换（非 136a）：
1. 改 `USB_ID`（`lsusb` 查 `03f0:xxxx`）、`QUEUE`、`CONTAINERS` 等变量；
2. 打印：若为 HP Laser 13x 系列，`laser13x.ppd` 与 `-v usb://...` 由 `lpinfo -v` / `lpinfo -m` 确定；若为 HPLIP 支持的 HP 机型（如 M1136），可改用 HPLIP（`hp-setup` 或 `lpadmin` + hpcups PPD，注意本指南的 splix 层可省略）；若为其它 SPL 机型，splix 支持列表见其 README；
3. 扫描：确认 `scanimage -L` 能识别（设备表在 `/etc/sane.d/xerox_mfp.conf` 或对应后端），AirSane 自动跟随 SANE 设备列表，无需改代码；
4. 若型号变化影响 USB 检测/容器清单：改 `/etc/default/hp-printer-monitor` 或脚本变量即可。

## 4. 从零复现（通用步骤）

以下命令在部署主机上以 root（或具备 docker 权限的用户）执行。`$WORKDIR` 可换成任意目录；`<...>` 为需替换的值。

### 4.1 拉取上游仓库并构建基础打印镜像 `cups_hp:v2`

```bash
mkdir -p "$WORKDIR/CUPS_HP"
curl -sSL https://codeload.github.com/ysk666666/CUPS_HP/tar.gz/refs/heads/main \
  | tar -xz -C "$WORKDIR/CUPS_HP" --strip-components=1
```

**坑 1（静默失败）**：`install_hp_plugin.sh` 里 `set timeout 300` 会让 expect 在下载 11.5MB 插件（openprinting 仅 25–60KB/s）时杀掉 wget；脚本只检查文件存在，**构建仍返回 0 但插件缺失**。
修复并重建：

```bash
sed -i 's/^set timeout 300/set timeout 1800/' "$WORKDIR/CUPS_HP/install_hp_plugin.sh"
cd "$WORKDIR/CUPS_HP" && docker build --progress=plain -t cups_hp:v2 .
# 验证插件真的装上（若只用 splix 且 CPU 慢/离线，也可接受只做基础层）：
docker run --rm cups_hp:v2 sh -c 'ls -l /usr/share/hplip/prnt/plugins/; head -2 /usr/share/hplip/plugin.spec'
```

> 离线/上游失效时：`vendor/CUPS_HP-main.tar.gz` 是同一份原始源码；`vendor/hplip-3.22.10-plugin.run(.asc)` 可在 `openprinting.org` 失效时 `COPY` 进镜像并改用本地路径（见 `vendor/README.md`）。
> 本机 136a 不用 HPLIP，但 `cups_hp:v2` 仍作为后续镜像的基础层（提供 CUPS 及依赖）。

### 4.2（旧方案，已弃用，仅留档）打印：编译 splix 得到 `cups_hp:136a`

> **2026-12-27 实测：splix 2.0.2 的 `laser13x.ppd` 对 136a 输出 QPDL（`@PJL ENTER LANGUAGE = QPDL`）不被固件接受，打印机把二进制当文本打出乱码并连续出纸；OpenPrinting 也标 13x 为 Untested。当前请用 §1.1 的 ipp-usb + PCLm。本段保留编译要点供其它 splix 兼容机型参考。**

```bash
mkdir -p "$WORKDIR/splix-build" && cd "$WORKDIR/splix-build"
curl -sSL https://codeload.github.com/OpenPrinting/splix/tar.gz/refs/heads/master | tar -xz
# 复制仓库里的 files/docker/Dockerfile.splix 到当前目录后：
docker build --progress=plain -f Dockerfile.splix -t cups_hp:136a .
```

`Dockerfile.splix` 已内建三个修复（否则编译/安装失败）：
1. Debian bookworm 的 `libcups2-dev` **没有 `cups.pc`**，只有 `cups-config` → 把 `module.mk` 的 `pkg-config ... cups` 全改为 `cups-config` 等价参数（cflags/libs/serverbin/datadir）；Dockerfile 已用 sed 自动处理。
2. bookworm 无 `libjbig85` → 黑白机不需要 JBIG，用 `DISABLE_JBIG=1` 编译。
3. 上游 `make install` **不会自动生成 PPD**，必须显式 `make ppd` 后再 `make install`。

启动打印容器并建队列：

```bash
docker rm -f "$C_PRINT" 2>/dev/null
docker run -d --name "$C_PRINT" --privileged --device /dev/bus/usb -p 631:631 \
  --restart unless-stopped cups_hp:136a /usr/sbin/cupsd -f
sleep 8
# 经反向代理/Cloudflare Tunnel 用公网域名访问时（否则 CUPS 会对外来 Host 返回 400）：
docker exec "$C_PRINT" sh -c 'grep -q "^ServerAlias" /etc/cups/cupsd.conf || printf "\nServerAlias *\n" >> /etc/cups/cupsd.conf'
docker restart "$C_PRINT" && sleep 8
# 取实际 USB URI（serial 每台不同；下面自动解析）
USB_URI=$(docker exec "$C_PRINT" lpinfo -v | awk '/usb:\/\//{print $2; exit}')
echo "$USB_URI"
# 例：usb://HP/Laser%20MFP%20131%20133%20135-138?serial=XXXXXXXX&interface=1
docker exec "$C_PRINT" lpadmin -p "$QUEUE" -E \
  -v "$USB_URI" -P /usr/share/cups/model/hp/laser13x.ppd \
  -D "HP Laser MFP 136a" -L "$HOST_NAME USB" -o printer-is-shared=true
docker exec "$C_PRINT" cupsenable "$QUEUE"
docker exec "$C_PRINT" cupsaccept "$QUEUE"
docker exec "$C_PRINT" lpadmin -d "$QUEUE"
# 验证：队列 idle 且默认
docker exec "$C_PRINT" lpstat -p -d -v
# 测试页（会真的出纸）：
docker exec "$C_PRINT" lp -d "$QUEUE" /usr/share/cups/data/testprint
docker exec "$C_PRINT" lpstat -W completed -o
```

> CUPS Web 管理页 `http://$HOST_IP:631` 的管理员账号密码来自原仓库镜像：`root` / `root`（构建时 `passwd root` 设置）。**暴露到局域网以外前务必改掉**。

### 4.3 网页扫描：`scanservjs`（容器名 `$C_SCAN`）

> **注意（当前方案）**：使用 §1.1 的 ipp-usb 后，容器里的 `xerox_mfp` 无法访问 USB，`scanimage -L` 会看到 `airscan:e0:HP Laser MFP 136a (USB) @ <host>`；需删除 `/var/lib/scanservjs/devices.json` 让 scanservjs 重新发现（见 §1.1 步骤 6）。`Dockerfile.scan136a` 的 xerox_mfp 配置仅在旧方案或不用 ipp-usb 时需要。

```bash
# 拉基础镜像（若 Docker Hub 直连慢/被污染，可用可用镜像源再打 tag；原实测用 docker.1ms.run）
docker pull sbs20/scanservjs:latest        # 如失败：docker pull docker.1ms.run/sbs20/scanservjs:latest && docker tag ... sbs20/scanservjs:latest
mkdir -p "$WORKDIR/scan-build" && cp files/docker/Dockerfile.scan136a "$WORKDIR/scan-build/"
cd "$WORKDIR/scan-build" && docker build -f Dockerfile.scan136a -t scanservjs_m1136:136a .
mkdir -p "$SCAN_DIR" && chmod 777 "$SCAN_DIR"
docker rm -f "$C_SCAN" 2>/dev/null
docker run -d --name "$C_SCAN" --privileged --device /dev/bus/usb -p 8080:8080 \
  -v /var/run/dbus:/var/run/dbus -v "$SCAN_DIR:/var/lib/scanservjs/output" \
  --restart unless-stopped scanservjs_m1136:136a
# 验证
docker exec "$C_SCAN" scanimage -L
# 期望：device `xerox_mfp:libusb:002:003' is a Samsung HP Laser MFP 136a multi-function peripheral
```

> 镜像名 `scanservjs_m1136:136a` 沿用上游脚本命名（原仓库面向 M1136）；其实只是标签，可换名但要同步 `C_SCAN`。`Dockerfile.scan136a` 只做一件事：把 `usb 0x03f0 0xf22a` 追加到 `/etc/sane.d/xerox_mfp.conf`（其他机型把 ID 换成你的 `USB_ID`，如 M1136 的 `usb 0x03f0 0x042a`）。

### 4.4（旧方案，已废弃）eSCL 扫描：`airsane`（容器名 `$C_ESCAN`）

> **2026-12-27 起 AirSane 已退役**：其扫描依赖 SANE `xerox_mfp`，与 ipp-usb 抢占 USB 接口；Windows 扫描仪发现改由 ipp-usb 的 eSCL + 宿主 avahi 静态 `_uscan._tcp` 提供（§1.1）。本段仅留作回退。

```bash
mkdir -p "$WORKDIR/airsane" && cd "$WORKDIR/airsane"
curl -sSL https://codeload.github.com/SimulPiscator/AirSane/tar.gz/refs/heads/master | tar -xz
cp files/docker/Dockerfile.airsane .
docker build --progress=plain -f Dockerfile.airsane -t airsane_136a:latest .
```

启动（**基础镜像自带 scanservjs 的 ENTRYPOINT，必须显式 `--entrypoint /usr/local/bin/airsaned`**）：

```bash
docker rm -f "$C_ESCAN" 2>/dev/null
docker run -d --name "$C_ESCAN" -h "$HOST_NAME" \
  --privileged --device /dev/bus/usb -p 8090:8090 \
  -v /run/dbus:/run/dbus \
  --restart unless-stopped \
  --entrypoint /usr/local/bin/airsaned airsane_136a:latest \
  --listen-port=8090 --web-interface=true --mdns-announce=true --hotplug=true \
  --local-scanners-only=true --debug=true
```

- `-h "$HOST_NAME"` 让 AirSane 的 `adminurl/note` 使用固定主机名（否则是容器随机 ID）。
- 挂载宿主 `/run/dbus` 后，AirSane 的 libavahi-client 通过宿主 avahi-daemon 以 mDNS 发布 `_uscan._tcp`（名称显示为 `Samsung HP Laser MFP 136a`，由 SANE 后端决定）；端口 8090 由 Docker 暴露。
- 验证：
  ```bash
  curl -sS http://127.0.0.1:8090/eSCL/ScannerCapabilities | head -c 400
  curl -sS http://127.0.0.1:8090/eSCL/ScannerStatus
  avahi-browse -rt _uscan._tcp | head -20
  ```

### 4.5 让 Windows 自动发现打印机（宿主机 Avahi 静态广播）

```bash
mkdir -p /etc/avahi/services
UUID=$(docker exec "$C_PRINT" grep -i '^UUID' /etc/cups/printers.conf | sed 's/.*urn:uuid://' | tr -d ' \r')
# 模板里的占位符替换；模板在仓库 files/avahi/hp-laser-mfp-136a.service
sed -e "s#<HINAS_IP>#$HOST_IP#g" -e "s#<CUPS_QUEUE_UUID>#$UUID#g" \
    files/avahi/hp-laser-mfp-136a.service > /etc/avahi/services/hp-laser-mfp-136a.service
# 若改了 QUEUE/机型，同步模板中的 rp=、adminurl=、ty= 等字段
systemctl reload avahi-daemon
avahi-browse -rt _ipp._tcp | grep -A8 'eth0 IPv4\|IPv4'
```

要点：
- **必须删掉 `TLS=1.2`**：Win11 24H2 对自签证书 + `ipps` 宣告会拒绝；`adminurl` 用 `http://`，TXT 补齐 `pdl=`（含 `application/pdf`、`image/pwg-raster`、`image/urf`）、`UUID=`、`printer-state=3`、`printer-type=`、`mopria-certified=1.3`。
- 宿主机 `avahi-daemon` 必须 enabled+active；很多 NAS 默认装了但 `/etc/avahi/services/` 为空。
- 队列 IPP 能力自检（应出现 pdf / pwg-raster / urf、`mopria-certified=1.3`）：
  ```bash
  docker exec "$C_PRINT" ipptool -tv ipp://localhost:631/printers/"$QUEUE" \
    /usr/share/cups/ipptool/get-printer-attributes.test | grep -iE 'document-format-supported|mopria|pwg-raster'
  ```
- Windows 侧：设置 → 蓝牙和其他设备 → 打印机和扫描仪 → 添加设备，等出现 `HP Laser MFP 136a @ <hostname>` 添加即可（Windows 保护打印模式下使用 Microsoft IPP Class Driver）。若防火墙弹窗允许专用网络；Windows 网络设为“公用”也能解析 mDNS（实测）。
- 手动兜底：`我需要的打印机不在列表中` → `使用 IP 地址或主机名添加打印机` → 设备类型 `IPP 打印机` → 主机 `$HOST_IP:631`、队列 `$QUEUE`；或按名称填 `http://$HOST_IP:631/printers/$QUEUE`。
- 扫描仪（旧 AirSane 时代）：Windows“添加设备”出现 `Samsung HP Laser MFP 136a`；**当前方案**改为 `HP Laser MFP 136a (USB) @ <hostname>`（见 §1.1），136a 是平板机，扫描源选 **平板（Platen）**，不要选 ADF。

### 4.6 USB 拔插自动恢复：`hp-printer-monitor.service`

```bash
cp files/monitor_hp_printer.sh /usr/local/monitor_hp_printer.sh && chmod 755 /usr/local/monitor_hp_printer.sh
cp files/default-hp-printer-monitor.example /etc/default/hp-printer-monitor
# 按实际修改 /etc/default/hp-printer-monitor：PRINTER_USB_ID / CONTAINERS / INTERVAL
cp files/hp-printer-monitor.service /etc/systemd/system/hp-printer-monitor.service
systemctl daemon-reload && systemctl enable --now hp-printer-monitor.service
tail -f /var/log/hp-printer-monitor.log
```

行为（脚本默认 `CONTAINERS="cups_hp scanservjs_m1136"`，可被 `/etc/default/hp-printer-monitor` 覆盖；旧方案曾含 `airsane_136a`，现已退役）：
- 打印机**断开**：**不停容器**（631/8080/8090 继续可用），只写一条日志；
- **重新接入 / USB 设备号（busnum:devnum）变化 / 开机首次检测 / 容器未运行**：`docker start` 或 `docker restart -t 20` 三个容器，刷新各自容器内 `/dev/bus/usb/BBB/DDD` 节点；
- 容器在跑但看不到当前节点：重启对应容器兜底；
- 检测来源为 sysfs `/sys/bus/usb/devices/*` 的 `idVendor:idProduct`，不依赖 `lsusb`；
- 模拟测试：`PRINTER_USB_ID=dead:beef INTERVAL=2 sh /usr/local/monitor_hp_printer.sh`（此时不会停容器，只记 disconnected 日志）。
- 若以后移除/停用某个容器，记得同步从 `CONTAINERS`（或 `/etc/default/hp-printer-monitor`）去掉，否则脚本会把已停止的容器再启动。
- 无 systemd 的系统：可 `nohup /bin/sh /usr/local/monitor_hp_printer.sh >/var/log/hp-printer-monitor.log 2>&1 &`，并写入开机脚本（如 `/etc/rc.local`）。

## 5. 踩坑清单（省时间的部分）

1. **网络/DNS（原 HiNAS 环境）**：
   - `github.com` 直连/`git clone` 可能被重置；`codeload.github.com` 的 tar.gz 可用（`curl -sSL https://codeload.github.com/<owner>/<repo>/tar.gz/refs/heads/<branch>`）。离线包已放 `vendor/`。
   - `registry-1.docker.io` 在 HiNAS 上被污染，`daemon.json` 原配镜像源也基本失效；`docker.1ms.run` / `docker.xuanyuan.me` 可用；拉完 `docker tag` 回原名；`docker manifest inspect` 不可用（要直连 registry）。
   - Debian 源：`deb.debian.org` 可能很慢，`mirrors.ustc.edu.cn` 较快（bookworm 镜像原仓库已用 USTC；trixie 基础镜像可 sed 替换 `/etc/apt/sources.list.d/debian.sources`）。apt 安装 g++/cmake 在慢网下可能 5–15 分钟。
   - 长构建经 SSH 时可能被 reset；用 `setsid ... > build.log 2>&1 < /dev/null &` 或 `systemd-run --unit=... --property=Type=oneshot` 托管，轮询 `rc` 文件。`pkill -f "docker build..."` 会匹配到自身命令行，别在单行 ssh 里用。
2. **原仓库脚本**：`install_hp_plugin.sh` 的 expect 超时（改 1800）；没有插件安装结果校验，构建成功≠插件装上。
3. **armhf 兼容**：HPLIP 不支持 136a；HP ULD 无 armhf；SULDR armhf 包已下架。splix 2.0.2 是唯一可行原生打印方案（`printer-driver-splix` 2.0.1 太老，无 HP 13x）。x86_64/arm64 主机虽可尝试 ULD，但本指南统一走 splix 更省事。
4. **splix 编译**：`cups.pc` 缺失 → `cups-config`；`-ljbig85` 缺失 → `DISABLE_JBIG=1`；`make ppd` 才能生成全部 PPD；`make install` 安装路径来自 `cups-config --serverbin/--datadir`。
5. **AirSane**：基础镜像 ENTRYPOINT 会抢跑 scanservjs（必须 `--entrypoint`）；最终镜像只拷 `/usr/local/bin/airsaned`、`/etc/airsane`、`/etc/default/airsane`（`COPY /out/ /` 会撞 `/lib -> usr/lib` 符号链接报错）；需要宿主 `/run/dbus` 共享给容器才能注册 mDNS；`-h` 固定主机名。
6. **容器 USB**：`--device /dev/bus/usb` 不会热插拔更新；打印机上电后必须 `docker restart`（或由监控脚本处理）。`docker start` 对已停容器有效；`docker restart` 会刷新节点。
7. **mDNS/Windows**：Windows“添加设备”走 WSD + mDNS；CUPS 不做 WSD，故必须 Avahi 发布 `_ipp._tcp`（打印）与 `_uscan._tcp`（扫描）。CUPS 容器没有 avahi；宿主机 avahi 是现成的。不要在同一台 Linux 上再起容器内 avahi（会重复宣告）。
8. **扫描仪**：SANE `xerox_mfp` 加 `usb 0x03f0 0xf22a` 后才能被 `scanimage -L` 识别；`hpaio`/`libsane-hpaio` 对 136a 无效。scanservjs 落盘 `$SCAN_DIR`；AirSane 的 eSCL 由客户端保存。
9. **Windows 保护打印模式**：只接受 IPP/Mopria 设备（Microsoft IPP Class Driver）。CUPS 队列支持 `pwg-raster/pdf/urf` 且带 `mopria-certified=1.3` 即可；但别把打印机向导和 Cloudflare Access 登录混用（见下）。
10. **远程访问**（Cloudflare Tunnel 等）：
    - 需要托管在 Cloudflare 的域名；HiNAS armv7 用官方 `cloudflared-linux-armhf` 二进制（systemd 托管），官方 Docker 镜像无 linux/arm/v7；其他架构可正常用。
    - Cloudflare 免费版只代理 443/8443 等 HTTPS 端口，超时 100s、请求体上限 100MB；域名映射到 443，由 cloudflared 转本机 631/8080/8090。
    - `scan.域名 → scanservjs:8080` 适合套 Cloudflare Access（浏览器登录）；`print.域名 → CUPS:631` 的 Windows IPP 客户端无法完成 Access 登录/Service Token 头，若暴露需给 `/printers/<queue>` 保留访问并加 CUPS 强密码（`printer-op-policy=authenticated`）+ WAF 限速；**不要把带 `root/root` 的 `/admin` 管理页裸暴露公网**。
    - Windows 原生扫描仪发现依赖 mDNS，公网域名不能被自动发现；远程扫描用 scanservjs 网页（或 NAPS2 eSCL Manual IP）。更稳的远程访问是 Tailscale/WireGuard VPN。
    - **CUPS 对外来 Host 默认返回 400**：通过公网域名/反代访问 631 前，在 `cupsd.conf` 中加 `ServerAlias *`（`Dockerfile.splix` 已内建；运行中的容器可用 `docker exec $C_PRINT sh -c 'printf "\nServerAlias *\n" >> /etc/cups/cupsd.conf'` 后 `docker restart $C_PRINT`）。否则域名能连通但 `GET /printers/...` 与 IPP 请求全是 400，Windows 添加会只留下一个“标准 TCP/IP 端口”而没有打印机。
    - Windows 经域名添加打印机：设置 → 添加设备 → 手动添加 → **按名称选择共享打印机** → 填 `https://<域名>/printers/<队列>`（不要把完整 URL 填进“使用 IP 地址或主机名添加打印机”，那会建成 TCP/IP 端口）。若之前失败留下孤立端口，`Remove-PrinterPort -Name 'https://<域名>/printers/<队列>'` 清掉再试。
11. **Avahi 静态 TXT**：`TLS=1.2` 会让 Win11 24H2 通过 DNS-SD 添加 IPPS 失败；去掉 TLS 并 `adminurl=http://...` 后可通过“添加设备”直接添加。`pdl=` 不要漏 `image/pwg-raster`。
12. **磁盘/内存**：根分区要留 ~2GB 给镜像（实测整机 6.7G 根、剩余约 2.4G）；可 `docker image prune -f` 清理 dangling 层。928MB 内存足够（三容器常驻约 50MB）。

## 6. 文件位置（按 $WORKDIR）

| 路径 | 内容 |
|---|---|
| `$WORKDIR/CUPS_HP` | 原仓库（含改过 timeout 的 `install_hp_plugin.sh`） |
| `$WORKDIR/splix-build` | splix 源码、`Dockerfile.splix`、日志 |
| `$WORKDIR/scan-build`（或源码目录）/ `Dockerfile.scan136a` | 扫描容器构建文件 |
| `$WORKDIR/airsane` | AirSane 源码、`Dockerfile.airsane`、日志 |
| `$WORKDIR/scans`（`$SCAN_DIR`） | scanservjs 扫描输出（宿主目录，容器内 `/var/lib/scanservjs/output`） |
| `/usr/local/monitor_hp_printer.sh` | USB 监控脚本 |
| `/etc/default/hp-printer-monitor` | 监控参数（VID:PID / 容器列表 / 间隔，可选） |
| `/etc/systemd/system/hp-printer-monitor.service` | 监控 unit |
| `/etc/avahi/services/hp-laser-mfp-136a.service` | 打印队列 mDNS 广播 |
| `/var/log/hp-printer-monitor.log` | 监控日志 |

> 原 HiNAS 实际路径：`$WORKDIR` 的一部分是 `/opt/CUPS_HP` 与 `/opt/ULD/{splix-build,scan-build,airsane}`，`$SCAN_DIR=/opt/cups_hp/scans`；其他机器的路径不影响功能。

镜像：`cups_hp:v2`（基线，含 HPLIP）、`cups_hp:136a`（打印 + splix）、`scanservjs_m1136:136a`（网页扫描）、`airsane_136a:latest`（eSCL）。容器：`$C_PRINT`(631)、`$C_SCAN`(8080)、`$C_ESCAN`(8090)，均 `--restart unless-stopped`。

## 7. 日常检查 / 排查

```bash
docker ps --format '{{.Names}} | {{.Status}} | {{.Ports}}'
docker exec "$C_PRINT" lpstat -p -d -v
docker exec "$C_PRINT" lpstat -W completed -o          # 最近完成任务
docker exec "$C_PRINT" tail -30 /var/log/cups/error_log
docker exec "$C_PRINT" lpinfo -v | grep usb://         # 当前 USB URI/序列号
docker exec "$C_SCAN" scanimage -L
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:631/
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8090/eSCL/ScannerCapabilities
systemctl status hp-printer-monitor; tail -n 20 /var/log/hp-printer-monitor.log
avahi-browse -rt _ipp._tcp | head -20
avahi-browse -rt _uscan._tcp | head -20
```

常见现象：
- 打印任务一直 `processing`/`Rendering completed` 后卡住：先确认打印机未休眠/断电、`lsusb` 有 `USB_ID`；重启 `$C_PRINT` 刷新节点；再看 `/var/log/cups/error_log`。
- Windows 里打印机消失：检查宿主机 `avahi-daemon` 与 `/etc/avahi/services/...`；`avahi-browse` 应看到对应网卡的 IPv4 条目；Windows 能解析 `<hostname>.local` 即可。
- 扫描报设备占用：scanservjs 与 AirSane 共用扫描头，先停另一个再扫。
- 修改队列名/换机型时：同步更新 Avahi 服务文件 `rp=`、`UUID=`、`adminurl=`、`ty=`、以及监控的 `CONTAINERS`/`PRINTER_USB_ID`。

## 8. 安全注意

- 原仓库镜像给容器内 root 设了 `root/root` 并开启 CUPS Web 管理（`WebInterface Yes`）；本方案面向家庭内网，切勿直接端口映射到公网。
- 如需远程：优先 VPN（Tailscale/WireGuard）；必须用公网时先改 CUPS 凭据、隔离管理路径、加认证/限速，并考虑 Cloudflare Access 保护浏览器入口。
- 本仓库文件**不包含任何 SSH/CUPS/Cloudflare 凭据**；请勿把密码、token、真实序列号等写进仓库（示例中的占位符自行替换）。

## 9. vendor/ 离线备份

`vendor/` 目录（约 12MB）同时备份了**编译前的原始源码**与**编译后产物**，防止上游链接或镜像源以后失效：

- **编译前原件**：`CUPS_HP-main.tar.gz`、`splix-master.tar.gz`、`AirSane-master.tar.gz`（三个仓库的原始快照，均取自 2026-12-27），以及 `hplip-3.22.10-plugin.run` + `.asc`（openprinting 的 HP 插件，`cups_hp:v2` 构建用）。
- **编译后产物（armhf）**：`artifacts/airsaned-armhf`、`artifacts/rastertoqpdl-armhf`、`artifacts/pstoqpdl-armhf`、`artifacts/laser13x.ppd`、`artifacts/airsane-options.conf`。
- `SHA256SUMS`：全部文件的校验和（`cd vendor && sed 's#^\./##' SHA256SUMS | sha256sum -c -`）。
- 来源、离线替换用法、以及未纳入的大文件（`sbs20/scanservjs:latest`、`debian:bookworm-slim`、apt 包）说明见 [`vendor/README.md`](vendor/README.md)。
