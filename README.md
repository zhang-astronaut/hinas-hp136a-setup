# HP Laser MFP 136a 打印 + 扫描 Docker 部署指南（armhf / arm64 / x86_64 通用）

> 在任意带 USB 口的 Linux 主机（NAS、迷你主机、树莓派、旧笔记本等）上用 Docker 部署：
> - **CUPS 打印**：**ipp-usb（IPP-over-USB）+ 驱动无关 PCLm 队列**（当前推荐，见 §1.1；旧的 splix 路线见 §4.2，实测 136a 打出来是乱码，已弃用）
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
 │                         └─ 容器 $C_PRINT（CUPS 2.4 + 驱动无关 PCLm PPD）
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

## 1.1 当前方案：ipp-usb + 驱动无关 PCLm 打印 + eSCL 扫描（2026-12-27，实测）

### 原理与实测依据

| 发现 | 说明 |
|---|---|
| 136a 暴露 3 个 **IPP-USB 接口**（class 7 subclass 1 protocol 4），并宣告 `URF`/`PCLm`/`QPDL` | 可用 linux 标准 `ipp-usb`（Debian `ipp-usb 0.9.23-2+b7`，约 1.9MB，armhf 包有）直接驱动 |
| IPP 属性 `document-format-supported = application/octet-stream, application/x-QPDL, image/urf, application/PCLm` | 没有 pwg-raster；cups-filters 1.28 只有 `rastertopclm`（把 CUPS raster 转成 `application/PCLm`），**没有 URF 生成器** → 队列选 **PCLm** |
| ipp-usb 默认只读 loopback 且会 reset 外来 Host 的请求 | `/etc/ipp-usb/ipp-usb.conf` 里 `interface = all`、`dns-sd = disable`（mDNS 改由宿主 avahi 静态发布） |
| ipp-usb 会把 USB 3 个接口全部 claim（占满） | SANE `xerox_mfp` 会报 `Invalid argument` → 扫描改走 ipp-usb 自己的 eSCL（`http://$HOST_IP:60000/eSCL`），AirSane 退役 |
| 驱动无关 PPD 只写 `image/urf image/urf 100 -` 且缺 PCLm 属性 | `setup_queue.sh` 追加一行 `cupsFilter2 raster→application/PCLm 0 rastertopclm` 与 `cupsPclm*` 属性（见 `files/docker/pclm_attrs.txt`） |
| ipp-usb 的 eSCL 在容器外需可达 | 发布 `-p 60000:60000`；`interface = all` 下 `http://$HOST_IP:60000/eSCL/...` 返回 200（`localhost` 访问会 302 到 `localhost`，LAN 不受影响） |

### 部署步骤（在已有 `cups_hp:136a` 镜像与 scanservjs 容器基础上）

```bash
# 1) 准备 ipp-usb（Debian 包，armhf 示例；其它架构取对应 arch）
mkdir -p "$WORKDIR/ippusb" && cd "$WORKDIR/ippusb"
curl -sSLO https://mirrors.ustc.edu.cn/debian/pool/main/i/ipp-usb/ipp-usb_0.9.23-2+b7_armhf.deb
mkdir -p root && dpkg-deb -x ipp-usb_0.9.23-2+b7_armhf.deb root
sed -i 's/^  interface = loopback/  interface = all/; s/^  dns-sd = enable/  dns-sd = disable/' \
    root/etc/ipp-usb/ipp-usb.conf
# 复制仓库 files/docker/Dockerfile.ipp、start-cups.sh（以及后面用的 setup_queue.sh、pclm_attrs.txt）到本目录

# 2) 构建把 ipp-usb 打进 CUPS 的镜像（入口脚本：后台启动 ipp-usb，再前台跑 cupsd）
docker build -q -f Dockerfile.ipp -t cups_hp:136a-ipp .

# 3) 重建打印容器（多映射 60000 给 eSCL；entrypoint 换成 start-cups.sh）
docker rm -f "$C_PRINT" 2>/dev/null
docker run -d --name "$C_PRINT" --privileged --device /dev/bus/usb \
  -p 631:631 -p 60000:60000 --restart unless-stopped \
  --entrypoint /usr/local/bin/start-cups.sh cups_hp:136a-ipp
sleep 15
# 反代/公网域名访问必须加 ServerAlias *（镜像里默认没有，务必加完重启）
docker exec "$C_PRINT" sh -c 'grep -q "^ServerAlias" /etc/cups/cupsd.conf || printf "\nServerAlias *\n" >> /etc/cups/cupsd.conf'
docker restart "$C_PRINT" && sleep 15

# 4) 建驱动无关 PCLm 队列（脚本内部：driverless 取能力 → 插入 PCLm 过滤行 → 追加 cupsPclm 属性 → lpadmin）
docker cp setup_queue.sh "$C_PRINT":/tmp/setup_queue.sh
docker cp pclm_attrs.txt "$C_PRINT":/tmp/pclm_attrs.txt
docker exec "$C_PRINT" sh /tmp/setup_queue.sh
# 验证 PPD 里有两条 cupsFilter2 与 cupsPclm 属性；离线验证 PDF→PCLm（不碰打印机）：
docker exec "$C_PRINT" sh -c 'grep -nE "^\*cupsFilter|cupsPclm" /etc/cups/ppd/HP_Laser_MFP_136a.ppd'
docker exec "$C_PRINT" sh -c 'cupsfilter -p /etc/cups/ppd/HP_Laser_MFP_136a.ppd -m application/PCLm \
  /usr/share/cups/data/default-testpage.pdf > /tmp/t.pclm 2>/tmp/t.err; ls -l /tmp/t.pclm; tail -3 /tmp/t.err'
# 期望约 135KB PCLm，日志 rastertopclm exited with no errors
# 真实测试（装纸后）：docker exec "$C_PRINT" lp -d "$QUEUE" /usr/share/cups/data/default-testpage.pdf

# 5) 扫描：停用 AirSane（如还在），改为 ipp-usb 的 eSCL + 宿主 avahi 静态广播
docker rm -f "$C_ESCAN" 2>/dev/null || true
cp files/avahi/hp-laser-mfp-136a-scan.service /etc/avahi/services/hp-laser-mfp-136a-scan.service
systemctl reload avahi-daemon
# 验证 LAN eSCL（POST ScanJobs 201 → NextDocument image/jpeg）与 mDNS：
curl -sS -o /dev/null -w '%{http_code}\n' http://$HOST_IP:60000/eSCL/ScannerCapabilities
avahi-browse -rt _uscan._tcp | head -12

# 6) scanservjs 改用 airscan 设备：清旧缓存（之前缓存的是 xerox_mfp 选项）并重启，让它重新发现
docker exec "$C_SCAN" rm -f /var/lib/scanservjs/devices.json
docker restart "$C_SCAN" && sleep 12
curl -sS http://127.0.0.1:8080/api/v1/context | head -c 300
# 期望 devices 只有 airscan:e0:HP Laser MFP 136a (USB) @ <hostname>；实测 API 扫描成功（png 落盘 $SCAN_DIR）

# 7) 监控：容器列表去掉 AirSane；/etc/default/hp-printer-monitor 的 CONTAINERS 同步改为两个容器
sed -i 's/^CONTAINERS=.*/CONTAINERS="cups_hp scanservjs_m1136"/' /etc/default/hp-printer-monitor
systemctl restart hp-printer-monitor
```

### 验证结果与注意事项（2026-12-27 实测）

- ipp-usb 识别 `HP Laser MFP 136a`（serial CNB3N19VFD）；IPP 属性 `printer-make-and-model=HP Laser MFP 136a`、`document-format-supported=…,image/urf,application/PCLm`；**注意它同时报告了 `printer-state-reasons=media-empty`（缺纸时 `printer-is-accepting-jobs=false`），需装纸才能出纸，这一点与驱动无关**。
- eSCL：`POST /eSCL/ScanJobs → 201`、`NextDocument → image/jpeg`（79KB），`ScannerCapabilities` 3801 字节（MakeAndModel=HP Laser MFP 136a，300dpi 光学，平板）。
- scanservjs：`/api/v1/context` 设备为 `airscan:e0:HP Laser MFP 136a (USB) @ hi3798mv100`；API `POST /api/v1/scan` pipeline=`PNG`、100dpi Color 成功，输出约 366KB PNG 到 `/opt/cups_hp/scans`（约 50s，airscan 首次较慢）。**不要在参数里传 `--source Platen`（airscan 设备该选项叫 Flatbed；不传即可）**。
- 队列：`lpstat -p -d -v` 显示 `device for HP_Laser_MFP_136a: ipp://localhost:60000/ipp/print`，PPD `NickName=HP Laser MFP 136a, driverless, cups-filters 1.28.17`，`cupsFilter2` 两条（urf 直通 + raster→PCLm），`cupsPclm*` 7 个属性；`cupsfilter` 离线测试 135811 字节 PCLm 无错。
- 公网域名访问：加 `ServerAlias *` 后带 `Host: print.77994466.xyz` 的 `GET /` 返回 200；管理页 `/admin` 仍暴露（用户自定义域名时请按 §8 加固）。
- Windows 原生扫描仪：用新的 `_uscan._tcp`（名称 `HP Laser MFP 136a (USB) @ hi3798mv100`，端口 60000）；如系统的 eSCL 客户端因 ipp-usb 返回的 `Location` 省略端口（实测 `http://192.168.31.46/eSCL/ScanJobs/…` 无 `:60000`）而失败，可改用 scanservjs 网页扫描，或部署一个在 60000 端口反向补全端口的代理。
- 已知小坑：`driverless` 生成的 PPD 需要 `Resolution` 相关 `cupsPclm*` 属性，否则 `rastertopclm` 报 `PPD file does not contain printer resolution information for PCLm`；`rastertopclm` 是包装脚本，内部调 `rastertopdf`（需要 QPDF/lcms 依赖，`cups-filters-core-drivers` 已含）。
- ipp-usb 的 `Location` / `Host` 行为：以 `127.0.0.1` 访问会 302 到 `localhost`；`interface=all` 后以 LAN IP 的 Host 访问直接 200。容器内（`cups_hp`）CUPS 用 `ipp://localhost:60000/ipp/print` 访问即可，scanservjs 走宿主 IP `http://$HOST_IP:60000/eSCL`。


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
