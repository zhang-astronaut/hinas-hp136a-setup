# HiNAS（armv7l）部署 HP Laser MFP 136a 打印 + 扫描 + Windows 自动发现

> 在 32 位 ARM（armhf/armv7l）的 HiNAS（基于 hi3798mv100、Ubuntu 20.04 用户空间、内核 4.4、systemd）上用 Docker 部署 CUPS 打印、SANE 网页扫描和 AirSane eSCL 扫描，让 Windows 11 能像局域网网络打印机/扫描仪一样自动发现并添加。
>
> 上游项目：[ysk666666/CUPS_HP](https://github.com/ysk666666/CUPS_HP)（面向 HP M1136 + HPLIP，本指南在其基础上适配实际机型 HP Laser MFP 136a 并补充扫描/发现/自恢复）。
> 实测时间：2026-12-26，全部验证通过。

## 1. 最终架构

```
Windows 11 (局域网)
 ├─ mDNS _ipp._tcp   ──▶ HiNAS 宿主机 avahi（静态 /etc/avahi/services/hp-laser-mfp-136a.service）
 │      IPP 打印     ──▶ http://<HINAS_IP>:631/printers/HP_Laser_MFP_136a
 │                         └─ 容器 cups_hp:136a (Debian 12 bookworm, CUPS 2.4.2, PPD=laser13x, 过滤器 rastertoqpdl/splix)
 │                               └─ USB 03f0:f22a ─▶ HP Laser MFP 136a
 ├─ 浏览器网页扫描   ──▶ http://<HINAS_IP>:8080/   （容器 scanservjs_m1136:136a，文件落盘 /opt/cups_hp/scans）
 └─ mDNS _uscan._tcp ──▶ HiNAS 宿主机 avahi（由 AirSane 经 /run/dbus 动态注册）
        eSCL 扫描     ──▶ http://<HINAS_IP>:8090/eSCL   （容器 airsane_136a:latest，SANE xerox_mfp）

HiNAS 宿主机 systemd：
 ├─ docker.service（enabled）
 └─ hp-printer-monitor.service（/usr/local/monitor_hp_printer.sh，每 10s 检查 USB，自动启动/重启上面 3 个容器）
```

- `<HINAS_IP>`：本指南示例为 `192.168.31.46`，实际按你的环境替换。
- 打印机与扫描仪**共用同一个 USB 设备**，不要同一时刻同时执行扫描/打印。

## 2. 硬件兼容性结论（最重要）

| 项目 | 结论 |
|---|---|
| 实际机型 | **HP Laser MFP 136a**，USB ID `03f0:f22a`，仅 USB（无网口/无线），打印语言 SPL（三星平台） |
| 上游仓库预设机型 | HP LaserJet Professional M1136 MFP（`03f0:042a`），支持 HPLIP。**两者不是一回事** |
| HPLIP（3.22.10 / 3.25.x / 3.26.x） | **完全不支持 136a**（`hp-probe -b usb` 找不到设备；上游维护者明确否认） |
| HP 官方 ULD（`uld-hp_V1.00.39.12/17/...tar.gz`） | 只有 `i386 / x86_64 / aarch64 / mips64`，**没有 armhf 32 位 ARM**，不能用于本机 |
| SULDR 社区仓库 armhf 包 | 当前索引已无 armhf，旧包 404 |
| **打印实际方案** | OpenPrinting **splix 2.0.2**（2026-07 发布，新增 HP Laser MFP 13x 支持），armhf 原生编译，PPD `laser13x.ppd` |
| **扫描实际方案** | SANE 自带 **`xerox_mfp`** 后端识别为 `Samsung HP Laser MFP 136a`（在 `/etc/sane.d/xerox_mfp.conf` 加入 `usb 0x03f0 0xf22a`） |
| Windows 发现（打印） | CUPS 在容器里连不到宿主 avahi（`Unable to communicate with avahi-daemon: Daemon not running`），需**宿主机 avahi 静态发布** `_ipp._tcp` |
| Windows 发现（扫描） | AirSane 提供 eSCL，经容器挂载 `/run/dbus` 调用宿主 avahi 发布 `_uscan._tcp`；Windows 11 原生 eSCL 客户端即可发现 |
| 实时状态 | 容器内看不到热插拔新增的 `/dev/bus/usb/BBB/DDD`（`--device /dev/bus/usb` 只在启动时枚举），拔插后必须重启容器 → 由 `hp-printer-monitor.service` 自动完成 |

## 3. 已验证版本（2026-12）

| 组件 | 版本 | 备注 |
|---|---|---|
| 主机 | hi3798mv100，armv7l/armhf，内核 4.4.35_ecoo，Ubuntu 20.04.6 用户空间，systemd 245，928MB RAM，根分区 6.7G | HiNAS（非 x86） |
| Docker / 基础镜像 | Docker 26.1.3；`cups_hp:136a` 基于 Debian 12 bookworm；扫描容器基于 Debian 13 trixie | |
| CUPS | 2.4.2-3+deb12u11 | 版本号旧但 Debian LTS 已回移 2026-11/12 的 CVE 补丁；**不要**追 CUPS 3（未正式发布且不兼容 splix PPD/过滤器） |
| cups-filters | 1.28.17-3+deb12u2 | 传统 PPD/raster 过滤链，splix 依赖它 |
| HPLIP | 3.22.10（两个镜像里都装着） | **136a 完全不用它**；保留不影响，仅为仓库原镜像自带 |
| splix | 2.0.2（master 源码编译） | 当前最新 |
| SANE | cups 容器 1.2.1 / 扫描容器 1.3.1 | 上游最新 1.4.0；现状够用 |
| scanservjs | 3.3.0（`sbs20/scanservjs:latest`，2026-08-19，arm/v7） | 上游最新 release |
| AirSane | 0.4.x master 源码编译（2026-12-26 拉取） | |
| 宿主机 avahi | 0.8（Ubuntu 20.04 包，systemd enabled+active） | 发布打印与扫描两个 mDNS 服务 |

## 4. 从零复现

以下命令在 HiNAS 上以 root 执行。`<HINAS_IP>` 替换为本机 LAN IP。若 GitHub 直连不通，用 `codeload.github.com`（直接 `git clone` 常被断连）。

### 4.1 拉取上游仓库

```bash
mkdir -p /opt/CUPS_HP && curl -sSL https://codeload.github.com/ysk666666/CUPS_HP/tar.gz/refs/heads/main \
  | tar -xz -C /opt/CUPS_HP --strip-components=1
```

**坑 1（静默失败）**：`install_hp_plugin.sh` 里 `set timeout 300` 会让 expect 在下载 11.5MB 插件（openprinting 仅 25–60KB/s）时杀掉 wget；脚本只检查文件存在，**构建仍返回 0 但插件缺失**。
修复并重建：

```bash
sed -i 's/^set timeout 300/set timeout 1800/' /opt/CUPS_HP/install_hp_plugin.sh
cd /opt/CUPS_HP && docker build --progress=plain -t cups_hp:v2 .
# 验证插件真的装上：
docker run --rm cups_hp:v2 sh -c 'ls -l /usr/share/hplip/prnt/plugins/; cat /usr/share/hplip/plugin.spec | head -2'
# 期望：lj-arm32.so / hbpl1-arm32.so 存在，plugin.spec 存在，日志有 "Plugin installed successfully!"
```

> 本机 136a 不用 HPLIP，但 `cups_hp:v2` 仍作为后续镜像的基础层；若重建代价大，也可跳过插件验证。

### 4.2 打印：编译 splix 得到 `cups_hp:136a`

```bash
mkdir -p /opt/ULD/splix-build && cd /opt/ULD/splix-build
curl -sSL https://codeload.github.com/OpenPrinting/splix/tar.gz/refs/heads/master | tar -xz
# 把仓库里的 files/docker/Dockerfile.splix 复制到当前目录，然后：
docker build --progress=plain -f Dockerfile.splix -t cups_hp:136a .
```

`Dockerfile.splix` 已内建三个修复（否则编译/安装失败）：
1. Debian bookworm 的 `libcups2-dev` **没有 `cups.pc`**，只有 `cups-config` → 用 sed 把 `module.mk` 的 `pkg-config ... cups` 全改为 `cups-config` 等价参数（cflags/libs/serverbin/datadir）。
2. bookworm 无 `libjbig85` → 黑白机不需要 JBIG，用 `DISABLE_JBIG=1` 编译。
3. 上游 `make install` **不会自动生成 PPD**，必须显式 `make ppd` 后再 `make install`。

启动打印容器并建队列：

```bash
docker rm -f cups_hp 2>/dev/null
docker run -d --name cups_hp --privileged --device /dev/bus/usb -p 631:631 \
  --restart unless-stopped cups_hp:136a /usr/sbin/cupsd -f
sleep 8
# 取实际 USB URI（serial 每台不同）：
docker exec cups_hp lpinfo -v | grep 'usb://'
# 例：direct usb://HP/Laser%20MFP%20131%20133%20135-138?serial=XXXXXXXX&interface=1
docker exec cups_hp lpadmin -p HP_Laser_MFP_136a -E \
  -v "usb://HP/Laser%20MFP%20131%20133%20135-138?serial=<PRINTER_SERIAL>&interface=1" \
  -P /usr/share/cups/model/hp/laser13x.ppd -D "HP Laser MFP 136a" -L "HiNAS USB" \
  -o printer-is-shared=true
docker exec cups_hp cupsenable HP_Laser_MFP_136a
docker exec cups_hp cupsaccept HP_Laser_MFP_136a
docker exec cups_hp lpadmin -d HP_Laser_MFP_136a
# 验证：队列 idle 且默认
docker exec cups_hp lpstat -p -d -v
# 测试页（会真的出纸）：
docker exec cups_hp lp -d HP_Laser_MFP_136a /usr/share/cups/data/testprint
docker exec cups_hp lpstat -W completed -o
```

> CUPS Web 管理页 `http://<HINAS_IP>:631` 的管理员账号密码来自原仓库镜像：`root` / `root`（镜像构建时 `passwd root` 设置）。**暴露到局域网以外前务必改掉**。

### 4.3 网页扫描：`scanservjs_m1136:136a`

```bash
# 拉基础镜像（本机 DNS 对 registry-1.docker.io 污染，使用可用镜像源再打 tag）
docker pull docker.1ms.run/sbs20/scanservjs:latest
docker tag docker.1ms.run/sbs20/scanservjs:latest sbs20/scanservjs:latest
# 构建（files/docker/Dockerfile.scan136a：追加 usb 0x03f0 0xf22a 到 xerox_mfp.conf）
mkdir -p /opt/ULD/scan-build && cp files/docker/Dockerfile.scan136a /opt/ULD/scan-build/
cd /opt/ULD/scan-build && docker build -f Dockerfile.scan136a -t scanservjs_m1136:136a .
mkdir -p /opt/cups_hp/scans && chmod 777 /opt/cups_hp/scans
docker rm -f scanservjs_m1136 2>/dev/null
docker run -d --name scanservjs_m1136 --privileged --device /dev/bus/usb -p 8080:8080 \
  -v /var/run/dbus:/var/run/dbus -v /opt/cups_hp/scans:/var/lib/scanservjs/output \
  --restart unless-stopped scanservjs_m1136:136a
# 验证
docker exec scanservjs_m1136 scanimage -L
# 期望：device `xerox_mfp:libusb:002:003' is a Samsung HP Laser MFP 136a multi-function peripheral
```

### 4.4 eSCL 扫描（Windows 原生发现）：`airsane_136a:latest`

```bash
mkdir -p /opt/ULD/airsane && cd /opt/ULD/airsane
curl -sSL https://codeload.github.com/SimulPiscator/AirSane/tar.gz/refs/heads/master | tar -xz
cp files/docker/Dockerfile.airsane .
docker build --progress=plain -f Dockerfile.airsane -t airsane_136a:latest .
```

启动（**注意基础镜像自带 scanservjs 的 ENTRYPOINT，必须显式 `--entrypoint /usr/local/bin/airsaned`**）：

```bash
docker rm -f airsane_136a 2>/dev/null
docker run -d --name airsane_136a -h hi3798mv100 \
  --privileged --device /dev/bus/usb -p 8090:8090 \
  -v /run/dbus:/run/dbus \
  --restart unless-stopped \
  --entrypoint /usr/local/bin/airsaned airsane_136a:latest \
  --listen-port=8090 --web-interface=true --mdns-announce=true --hotplug=true \
  --local-scanners-only=true --debug=true
```

- `-h hi3798mv100` 让 AirSane 的 `adminurl/note` 用固定主机名而不是容器随机 ID。
- 挂载宿主 `/run/dbus` 后，AirSane 的 libavahi-client 通过宿主 avahi-daemon 以 mDNS 发布 `_uscan._tcp`（名字显示为 `Samsung HP Laser MFP 136a`，因后端如此命名）；端口 8090 由 Docker 暴露，avahi 发布的是宿主地址 + 8090。
- 验证：
  ```bash
  curl -sS http://127.0.0.1:8090/eSCL/ScannerCapabilities | head -c 400
  curl -sS http://127.0.0.1:8090/eSCL/ScannerStatus
  avahi-browse -rt _uscan._tcp | head -20
  ```

### 4.5 让 Windows 自动发现打印机（宿主机 Avahi 静态广播）

写 `/etc/avahi/services/hp-laser-mfp-136a.service`（完整示例见 `files/avahi/hp-laser-mfp-136a.service`，需替换 `<HINAS_IP>` 与 `<CUPS_QUEUE_UUID>`）：

```bash
# 取真实队列 UUID：docker exec cups_hp grep -i '^UUID' /etc/cups/printers.conf
# 例 urn:uuid:xxxxxxxx-... → TXT 里写 UUID=xxxxxxxx-...
systemctl reload avahi-daemon
avahi-browse -rt _ipp._tcp | grep -A8 'eth0 IPv4'
```

要点：
- 仓库 README 的 OpenWrt 示例字段可参考，但**别带 `TLS=1.2`**：Win11 24H2 对自签证书 + `ipps` 宣告会拒绝；`adminurl` 用 `http://`，TXT 里补齐 `pdl=`（含 `application/pdf`、`image/pwg-raster`、`image/urf`）、`UUID=`、`printer-state=3`、`printer-type=`、`mopria-certified=1.3`。
- 宿主机 `avahi-daemon` 必须 enabled+active，且 `/etc/avahi/services/` 不能为空（原仓库得到的 HiNAS 这里就是空的）。
- 验证过的队列 IPP 能力（`docker exec cups_hp ipptool -tv ipp://localhost:631/printers/HP_Laser_MFP_136a /usr/share/cups/ipptool/get-printer-attributes.test`）：`document-format-supported` 含 `application/pdf`、`image/pwg-raster`、`image/urf` 等，`pwg-raster-document-resolution-supported=600dpi`，`mopria-certified=1.3` —— 满足 Windows 保护打印模式下的 Microsoft IPP Class Driver。
- Windows 侧：设置 → 蓝牙和其他设备 → 打印机和扫描仪 → 添加设备，等出现 `HP Laser MFP 136a @ <hostname>` 添加即可；Windows 网络配置文件若是“公用”不影响 mDNS 解析（实测 `hi3798mv100.local` 可解析），若防火墙弹窗可允许专用网络。
- 手动兜底：`我需要的打印机不在列表中` → `使用 IP 地址或主机名添加打印机` → 设备类型 `IPP 打印机`，主机 `192.168.31.46:631` 队列 `HP_Laser_MFP_136a`，或 `按名称选择共享打印机` 填 `http://<HINAS_IP>:631/printers/HP_Laser_MFP_136a`。
- 扫描仪：Windows 添加设备列表会出现 `Samsung HP Laser MFP 136a`；136a 是平板机，扫描源选 **平板（Platen）**，不要选 ADF。

### 4.6 USB 拔插自动恢复：`hp-printer-monitor.service`

```bash
cp files/monitor_hp_printer.sh /usr/local/monitor_hp_printer.sh && chmod 755 /usr/local/monitor_hp_printer.sh
cp /usr/local/monitor_hp_printer.sh /opt/CUPS_HP/monitor_hp_printer.sh   # 同步回原仓库目录
cp files/hp-printer-monitor.service /etc/systemd/system/hp-printer-monitor.service
systemctl daemon-reload && systemctl enable --now hp-printer-monitor.service
tail -f /var/log/hp-printer-monitor.log
```

行为（见脚本 `CONTAINERS="cups_hp scanservjs_m1136 airsane_136a"`）：
- 打印机**断开**：**不停容器**（631/8080/8090 继续可用），只写一条日志；
- **重新接入 / USB 设备号（busnum:devnum）变化 / 开机首次检测 / 容器未运行**：`docker start` 或 `docker restart -t 20` 三个容器，刷新各自容器内 `/dev/bus/usb/BBB/DDD` 节点；
- 容器在跑但看不到当前节点：重启对应容器兜底；
- 检测来源为 sysfs `/sys/bus/usb/devices/*` 的 `idVendor:idProduct`，不依赖 `lsusb`；可临时用 `PRINTER_USB_ID=dead:beef INTERVAL=2 sh /usr/local/monitor_hp_printer.sh` 模拟断开（此时不会停容器）。
- 若以后移除/停用某个容器，记得同步从 `CONTAINERS` 里去掉，否则脚本会把已停止的容器再启动。

## 5. 踩坑清单（省时间的部分）

1. **网络/DNS**（本机是 HiNAS，DNS 污染明显）：
   - `github.com` 直连/`git clone` 会断；`codeload.github.com` 的 tar.gz 可用（`curl -sSL https://codeload.github.com/<owner>/<repo>/tar.gz/refs/heads/<branch>`）。
   - `registry-1.docker.io` 被解析到错误 IPv6，`daemon.json` 里原配的镜像源域名也基本被污染；可用的有 `docker.1ms.run`、`docker.xuanyuan.me` 等，拉完 `docker tag` 回原名。`docker manifest inspect` 不可用（要直连 registry），只能直接 pull。
   - Debian 源：`mirrors.ustc.edu.cn` / `deb.debian.org` 视时段速度；bookworm 原镜像已用 USTC；trixie 基础镜像里 `deb.debian.org` 慢时可 sed 换 USTC（`/etc/apt/sources.list.d/debian.sources`）。apt 在没有中文网络加速时安装一套 g++/cmake 可能 5–15 分钟。
   - `ssh` 长时间构建时连接可能被 reset；用 `setsid ... > build.log 2>&1 < /dev/null &` 或 `systemd-run --unit=<name> --property=Type=oneshot` 托管构建，日志落盘再轮询 `build.rc`。`pkill -f "docker build..."` 会匹配到自身命令行，别在单行 ssh 里用。
2. **仓库原脚本**：`install_hp_plugin.sh` 的 expect 超时（已改 1800）；它没有 `set -e` 式校验插件结果，构建成功≠插件装上。
3. **armhf 兼容**：HPLIP 不支持 136a；HP ULD 无 armhf；SULDR armhf 包已下架（Wayback 也没存到）。splix 2.0.2 是唯一可行原生打印方案（`printer-driver-splix` 2.0.1 太老，无 HP 13x）。
4. **splix 编译**：`cups.pc` 缺失 → `cups-config`；`-ljbig85` 缺失 → `DISABLE_JBIG=1`；`make ppd` 才能生成全部 PPD；`make install` 安装路径来自 `cups-config --serverbin/--datadir`。
5. **AirSane**：基础镜像 ENTRYPOINT 会抢跑 scanservjs（必须 `--entrypoint`）；最终镜像只拷 `/usr/local/bin/airsaned`、`/etc/airsane`、`/etc/default/airsane`（`COPY /out/ /` 会撞 `/lib -> usr/lib` 符号链接报错）；需要宿主 `/run/dbus` 共享给容器才能让 libavahi-client 注册 mDNS；`-h` 固定主机名。
6. **容器 USB**：`--device /dev/bus/usb` 不会热插拔更新；主机重启/打印机上电后必须 `docker restart`（或由监控脚本处理）。`docker start` 对已停容器有效；`docker restart` 会刷新节点。
7. **mDNS/Windows**：Windows “添加设备”走 WSD + mDNS；CUPS 不做 WSD，故必须 Avahi 发布 `_ipp._tcp`（打印）与 `_uscan._tcp`（扫描）。CUPS 容器没有 avahi；宿主机 avahi 是现成的。给同一台 Linux 再起容器内 avahi 会和宿主重复宣告，别这样做。
8. **扫描仪**：SANE `xerox_mfp` 加 `usb 0x03f0 0xf22a` 后才能被 `scanimage -L` 识别；`hpaio`/`libsane-hpaio` 对 136a 无效。扫描结果文件：scanservjs 落盘 `/opt/cups_hp/scans`；AirSane 的 eSCL 由客户端保存。
9. **Windows 保护打印模式**：只接受 IPP/Mopria 设备（Microsoft IPP Class Driver）。CUPS 队列服务器端支持 `pwg-raster/pdf/urf` 且带 `mopria-certified=1.3` 即可；但别把打印机向导和 Cloudflare Access 登录混用（见下）。
10. **远程访问**（如需 Cloudflare Tunnel）：
    - 需要托管在 Cloudflare 的域名；HiNAS armv7 用官方 `cloudflared-linux-armhf` 二进制（systemd 托管），官方 Docker 镜像无 linux/arm/v7。
    - Cloudflare 免费版只代理 443/8443 等 HTTPS 端口，超时 100s、请求体上限 100MB；域名都映射到 443，由 cloudflared 转本机 631/8080/8090。
    - `scan.域名 → scanservjs:8080` 适合套 Cloudflare Access（浏览器登录）；`print.域名 → CUPS:631` 的 Windows IPP 客户端无法完成 Access 登录/Service Token 头，若暴露需给 `/printers/<queue>` 保留访问并加 CUPS 强密码（`printer-op-policy=authenticated`）+ WAF 限速；**不要把带 `root/root` 的 `/admin` 管理页裸暴露公网**。
    - Windows 原生扫描仪发现依赖 mDNS，公网域名不能被自动发现；远程扫描用 scanservjs 网页即可（或 NAPS2 eSCL Manual IP 实测）。更稳的远程访问是 Tailscale/WireGuard VPN。
11. **Avahi 静态 TXT**：`TLS=1.2` 会让 Win11 24H2 通过 DNS-SD 添加 IPPS 失败；去掉 TLS 并 `adminurl=http://...` 后可通过“添加设备”直接添加。`pdl=` 不要漏 `image/pwg-raster`。
12. **磁盘**：根分区约 6.7G，镜像层共享后剩余约 2.4G；构建前检查 `df -h`，可 `docker image prune -f` 清理 dangling 层。

## 6. HiNAS 上的实际文件位置

| 路径 | 内容 |
|---|---|
| `/opt/CUPS_HP` | 原仓库（含改过 timeout 的 `install_hp_plugin.sh` 和同步的 `monitor_hp_printer.sh`） |
| `/opt/ULD/splix-build` | splix 源码、`Dockerfile.splix`、`splix_build.log` |
| `/opt/ULD/scan-build`（或源码目录）/ `Dockerfile.scan136a` | 扫描容器构建文件 |
| `/opt/ULD/airsane` | AirSane 源码、`Dockerfile.airsane`、`airsane_build.log` |
| `/usr/local/monitor_hp_printer.sh` | USB 监控脚本 |
| `/etc/systemd/system/hp-printer-monitor.service` | 监控服务 unit |
| `/etc/avahi/services/hp-laser-mfp-136a.service` | 打印队列 mDNS 广播 |
| `/opt/cups_hp/scans` | scanservjs 扫描输出（宿主目录，容器内 `/var/lib/scanservjs/output`） |
| `/var/log/hp-printer-monitor.log` | 监控日志 |

镜像：`cups_hp:v2`（基线，含 HPLIP）、`cups_hp:136a`（打印 + splix）、`scanservjs_m1136:136a`（网页扫描）、`airsane_136a:latest`（eSCL）。容器：`cups_hp`(631)、`scanservjs_m1136`(8080)、`airsane_136a`(8090)，均 `--restart unless-stopped`。另有原有 `Portainer`(9000) 与本方案无关。

## 7. 日常检查 / 排查

```bash
docker ps --format '{{.Names}} | {{.Status}} | {{.Ports}}'
docker exec cups_hp lpstat -p -d -v
docker exec cups_hp lpstat -W completed -o          # 最近完成任务
docker exec cups_hp tail -30 /var/log/cups/error_log
docker exec cups_hp lpinfo -v | grep usb://         # 当前 USB URI/序列号
docker exec scanservjs_m1136 scanimage -L
docker exec airsane_136a sh -c 'ls /eSCL 2>/dev/null' >/dev/null 2>&1 || true
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:631/      # 631
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8080/     # scanservjs
curl -sS -o /dev/null -w '%{http_code}\n' http://127.0.0.1:8090/eSCL/ScannerCapabilities  # AirSane
systemctl status hp-printer-monitor; tail -n 20 /var/log/hp-printer-monitor.log
avahi-browse -rt _ipp._tcp | head -20
avahi-browse -rt _uscan._tcp | head -20
```

常见现象：
- 打印任务一直 `processing`/`Rendering completed` 后卡住：先确认打印机未休眠/断电，`lsusb` 是否有 `03f0:f22a`；再重启 `cups_hp` 刷新节点；仍不行看 `/var/log/cups/error_log`。
- Windows 里打印机消失：检查宿主机 `avahi-daemon` 与 `/etc/avahi/services/hp-laser-mfp-136a.service`；`avahi-browse` 应看到 eth0 IPv4 条目。Windows 网络若是公用，确保可解析 `hi3798mv100.local`。
- 扫描报设备占用：scanservjs 与 AirSane 共用扫描头，先停另一个再扫。
- 修改队列名/换机型时：同步更新 Avahi 服务文件的 `rp=`、`UUID=`、`adminurl=` 以及 monitor 脚本里的容器名。

## 8. 安全注意

- 仓库默认给镜像内 root 设了 `root/root` 并开启 CUPS Web 管理（`WebInterface Yes`）；本部署只面向家庭内网，切勿直接端口映射到公网。
- 如需远程：优先 VPN（Tailscale/WireGuard）；必须用公网时先改 CUPS 凭据、隔离管理路径、加认证/限速，并考虑 Cloudflare Access 保护浏览器入口。
- 本仓库文件**不包含任何 SSH/CUPS/Cloudflare 凭据**；请勿把密码、token 写进仓库。

## 9. vendor/ 离线备份

`vendor/` 目录保存了重建本方案所需的轻量文件（约 12MB），防止上游链接或镜像源以后失效：

- `CUPS_HP-main.tar.gz`、`splix-master.tar.gz`、`AirSane-master.tar.gz`：三个源码仓库的原始快照（`codeload` 下载于 2026-12-27）。
- `hplip-3.22.10-plugin.run` + `.asc`：openprinting 的 HP 插件（`cups_hp:v2` 构建用）。
- `artifacts/`：已编译/生成的 armhf 产物——`airsaned-armhf`、`rastertoqpdl-armhf`、`pstoqpdl-armhf`、`laser13x.ppd`、`airsane-options.conf`。
- `SHA256SUMS`：全部文件的校验和（`cd vendor && sed 's#^\./##' SHA256SUMS | sha256sum -c -`）。
- 来源、离线替换用法、以及未纳入的大文件（`sbs20/scanservjs:latest`、`debian:bookworm-slim`、apt 包）说明见 [`vendor/README.md`](vendor/README.md)。
