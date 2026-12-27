# HiNAS 重装后 HP Laser MFP 136a 打印/扫描全新部署执行计划

> 用途：HiNAS 重装系统后，从空白环境重新部署打印与扫描。
> 执行方式：由 AI 按阶段顺序执行；每个阶段必须通过验收 Gate 才能进入下一阶段。
> 原则：**不恢复旧容器、不套用旧镜像、不沿用旧 cupsd.conf/Avahi/nginx 配置**；重新生成一套最小、干净、可复现的部署。
> 版本：2026-12-27。

## 0. 新方案概览

默认只部署一个核心容器：

```text
HP Laser MFP 136a (USB 03f0:f22a)
        │
        ▼
容器 print136a
  ├─ ipp-usb：独占 USB，提供 IPP 打印 :60000/ipp/print 与 eSCL 扫描 :60000/eSCL
  ├─ CUPS：监听 :631，把 PDF 等文档经 cups-raster → rastertourf → image/urf 后交给 ipp-usb
  └─ rastertourf：自行编译的 CUPS raster → Apple URF 过滤器

宿主机
  ├─ Avahi：广播打印机 _ipp._tcp:631、扫描仪 _uscan._tcp:80
  ├─ nginx：只针对 hinas-print.local 的 /eSCL/ 反代到 :60000，承接无端口 Location
  └─ hp-printer-monitor.service：USB 重连后重启容器；断开时保持容器运行

可选第二容器 scanservjs：仅当用户还需要浏览器网页扫描时安装，不是核心依赖。
```

### 不再使用的旧内容

- 不安装 HPLIP、HP 专有插件、splix、AirSane。
- 不使用 PCLm、QPDL、SPL、raw/octet-stream 作为打印方案。
- 不继承原项目的 `/opt/CUPS_HP`、`/opt/ULD`、`/opt/ippusb` 等目录。
- 不开放公网 CUPS 管理页；Cloudflare Tunnel 放到所有局域网验收通过之后，作为可选项。

### 只保留的实测事实

1. 136a USB ID 为 `03f0:f22a`；USB 接口支持 IPP-over-USB。
2. 已验证可打印的格式是 **`image/urf`**；PCLm 会被固件拒绝，QPDL 会导致乱码和连续出纸。
3. 扫描走 ipp-usb 提供的 **eSCL**，不让 SANE `xerox_mfp` 与 ipp-usb 同时争用 USB。
4. Avahi 不得发布公网 IPv6 AAAA；否则 Windows/Android 可能解析到不可达地址。

## 1. 开始前需要用户提供/确认

- 新系统的 SSH 地址、用户名和登录方式（密码或密钥）；敏感信息只用于当次连接，不写入文档或 GitHub。
- 是否仍使用 `192.168.31.46`；若变化，以实际 IP 为准。
- 打印机已 USB 接入、已开机；进行真实打印测试前已装 A4 纸。
- 是否允许打印**一张** CUPS 测试页；未确认前只做离线转换，不发送真实打印。
- 是否还需要 scanservjs 网页扫描；默认先不装，核心打印/扫描成功后再决定。
- 是否需要公网远程打印；默认不做，优先 Tailscale/WireGuard，公网方案另行评估。

## 2. 阶段 A：新系统只读侦察

执行：记录以下信息，不先改系统配置。

```bash
hostname
uname -a
cat /etc/os-release
dpkg --print-architecture
id
ps -p 1 -o comm=
command -v docker && docker version
systemctl is-enabled docker 2>/dev/null
systemctl is-active docker 2>/dev/null
ip -o link show
ip -4 -o addr show
ip route
free -h
df -h /
lsusb
ls -lR /dev/bus/usb
ss -lntup
```

同时确认：

- 系统是 Linux，支持 Docker USB 透传；Windows/macOS Docker Desktop 不作为宿主。
- 根分区建议至少 **4GB 可用**用于构建；部署结束至少保留 2GB。
- 识别 LAN/WLAN 接口名、IP、默认路由；排除 `lo`、`docker0`、`veth*`。
- 80、631、60000、8080 是否被占用；记录 NAS 原有 nginx 站点，不能覆盖。
- USB 中出现 `03f0:f22a`，否则先解决物理连接，不进入构建。

**Gate A**：SSH 正常、Docker 可用、磁盘足够、USB 打印机可见、现有端口冲突已记录。任一失败则停止并报告。

## 3. 参数定型

本次使用新名字，避免旧系统 mDNS 缓存：

```bash
WORKDIR=/opt/print136a
MDNS_NAME=hinas-print                 # 生成 hinas-print.local
QUEUE=HP_Laser_MFP_136a
USB_ID=03f0:f22a
C_PRINT=print136a
C_SCAN=scanservjs                    # 可选，第二阶段才使用
HOST_IP=<实际 LAN IPv4>
AVAHI_IFACES=<实际 LAN/WLAN 接口，逗号分隔>
SCAN_DIR=/opt/print136a/scans        # 可选网页扫描输出
```

镜像名重新定义为：

- `print136a-runtime:1`：最终打印/扫描网关镜像。
- `print136a-build:1`：仅用于编译，可在完成后删除。

所有实际值记录到 `/opt/print136a/STATE.md`，**不记录密码**。

## 4. 阶段 B：准备最小构建环境

安装/确认宿主机依赖：

- Docker、curl、tar、python3。
- `avahi-daemon`、`avahi-utils`。
- nginx（若系统已有，保留原配置，只新增独立 server）。
- 可选：`git`；无法访问 GitHub 时使用 codeload tar 包。

下载源策略：

- Debian 包优先使用 USTC 镜像；失败再回退官方源。
- GitHub 文件优先 codeload/raw；Docker Hub 不通时再使用可用镜像代理。
- 下载后检查文件大小/格式，不能把错误页当 tar/deb 使用。

**Gate B**：依赖可用，宿主机 Avahi/nginx 当前状态正常，未修改 NAS 原有网站配置。

## 5. 阶段 C：从零构建打印镜像

工作目录建议：

```text
/opt/print136a/
  Dockerfile
  rastertourf.c
  entrypoint.sh
  cupsd.conf
  setup_queue.sh
  ipp-usb.conf
  root/...（ipp-usb deb 解包内容）
  STATE.md
```

### 5.1 镜像组成

使用多阶段构建：

1. **builder**：`debian:bookworm-slim`，安装 `gcc libc6-dev libcups2-dev`，编译 `rastertourf.c`。
2. **runtime**：`debian:bookworm-slim`，只安装运行所需包：
   - `cups`、`cups-daemon`、`cups-filters`、`cups-ipp-utils`（缺什么按构建日志补齐）；
   - `libcupsimage2`、`libusb-1.0-0`、`libavahi-client3`（ipp-usb 运行库）；
   - ipp-usb 二进制、quirks 和配置；
   - 编译出的 `/usr/lib/cups/filter/rastertourf`；
   - 新生成的 `entrypoint.sh`、`cupsd.conf`。

不安装 HPLIP、splix、HP 插件。

### 5.2 新 CUPS 配置要求

- `Port 631`，`ServerAlias *`。
- `Browsing No`：mDNS 由宿主 Avahi 负责，避免容器内报 Avahi 不存在。
- `DefaultShared Yes`。
- 默认关闭 Web 管理或要求强认证；**绝不复制旧 root/root 配置**。
- 局域网内允许访问打印队列；管理操作优先通过 SSH + `lpadmin` 完成。

### 5.3 启动入口

`entrypoint.sh`：

1. 后台启动 `ipp-usb debug`，日志写 `/var/log/ipp-usb.log`。
2. 等待 `/ipp/print` 可用；超时则输出日志并失败。
3. 前台运行 `cupsd -f`。

### 5.4 构建后镜像内验证

```bash
command -v cupsd
command -v driverless
command -v ipptool
test -x /usr/lib/cups/filter/rastertourf
cupsd -t
```

**Gate C**：镜像构建成功、命令齐全、CUPS 配置语法通过、过滤器架构与宿主一致。失败不启动容器。

## 6. 阶段 D：启动核心容器并创建 URF 队列

启动：

```bash
docker run -d --name print136a \
  --privileged --device /dev/bus/usb \
  -p 631:631 -p 60000:60000 \
  --restart unless-stopped \
  print136a-runtime:1
```

启动后验证：

- 容器内同时存在 `ipp-usb` 与 `cupsd` 进程。
- `http://127.0.0.1:631/` 返回 200。
- `http://127.0.0.1:60000/eSCL/ScannerCapabilities` 可访问（localhost 可发生 302，属已知行为）。
- 用 LAN IP/自定义 Host 访问 631 不返回 CUPS 400。

创建队列：

1. 等 `ipp://localhost:60000/ipp/print` 就绪。
2. `driverless` 生成 PPD。
3. 保留 `image/urf` 直通，并追加：
   `*cupsFilter2: "application/vnd.cups-raster image/urf 0 rastertourf"`。
4. `lpadmin` 创建 `$QUEUE`，启用、接收任务、设为默认、开启共享。

### 离线验收（不打印、不费纸）

```bash
cupsfilter -p /etc/cups/ppd/$QUEUE.ppd -m image/urf \
  /usr/share/cups/data/default-testpage.pdf > /tmp/offline.urf
head -c 8 /tmp/offline.urf
```

必须满足：

- 命令返回 0，输出文件非空。
- 文件头为 `UNIRAST\0`。
- `lpstat` 显示 `$QUEUE` 为 enabled、默认队列，URI 为 `ipp://localhost:60000/ipp/print`。

**Gate D**：以上全部通过后才允许真实打印。否则只修配置，不发送打印任务。

## 7. 阶段 E：真实打印一页（带止损）

前置条件：用户确认已装纸；设备侧 `printer-is-accepting-jobs=true`。

执行：

1. 启动监控，轮询设备侧 job state 与 `job-media-sheets-completed`。
2. 只提交一份 `default-testpage.pdf`。
3. 同时观察 CUPS job、设备 job 和 `error_log`。

立即止损条件：

- 已打印页数 `>1`；
- 连续出纸、出现乱码；
- 设备返回 `document-format-error` / aborted；
- 任务状态异常且仍持续走纸。

止损动作：

```bash
docker exec print136a cancel -a || true
docker exec print136a cupsdisable "$QUEUE" || true
docker stop -t 1 print136a
```

随后提示用户关闭打印机电源约 10 秒，清除设备缓存。**不得改试 QPDL、PCLm 或 raw。**

**Gate E**：CUPS 任务完成、`job-impressions-completed=1`、设备只出一页且用户确认内容正常。

## 8. 阶段 F：eSCL 扫描与 nginx 规范化入口

### 8.1 原生扫描验证

- `:60000/eSCL/ScannerCapabilities`、`:60000/eSCL/ScannerStatus` 正常。
- 用 LAN IP 发一次 Platen 扫描，`POST /eSCL/ScanJobs` 返回 201。
- `NextDocument` 返回 JPEG/PNG，文件非空且能打开。

### 8.2 nginx 入口

ipp-usb/固件的 `Location` 可能写成 `http://主机/eSCL/ScanJobs/N`，不带 `:60000`，所以提供 80 端口入口：

- 新增独立 nginx server，只匹配 `hinas-print.local`、`hinas-print`。
- **不把 NAS 的 LAN IP 写入 server_name，也不设 default_server**，避免抢占 NAS 原管理页。
- `location /eSCL/` 反代到 `http://<HOST_IP>:60000`，长超时、关闭缓冲。
- 其他路径不接管。

执行 `nginx -t`，通过后才 reload。

### 8.3 80 端口完整扫描验收

从 Windows 按客户端真实流程：

1. 访问 `http://hinas-print.local/eSCL/ScannerCapabilities`。
2. POST `http://hinas-print.local/eSCL/ScanJobs`。
3. 原样跟随返回的 Location。
4. `NextDocument` 必须成功取回图像。

**Gate F**：60000 原生扫描与 80 规范化入口均完成一次真实扫描。

## 9. 阶段 G：Avahi 与客户端接入

### 9.1 新 Avahi 配置

重新生成 `/etc/avahi/avahi-daemon.conf` 的相关项：

```ini
[server]
host-name=hinas-print
allow-interfaces=<实际 LAN/WLAN 接口>
use-ipv4=yes
use-ipv6=no

[publish]
publish-aaaa-on-ipv4=no
```

**禁止写 `publish-aaaa-on-ipv6`**：Avahi 0.7 不支持，会导致服务启动失败。每次修改后必须检查 `systemctl is-active avahi-daemon`，失败立即恢复备份。

### 9.2 打印机广播

新建 `_ipp._tcp` 服务：端口 631，`rp=printers/$QUEUE`，TXT 包含 `txtvers/qtotal/ty/rp/pdl/URF/UUID/mopria-certified`，URF 写实际值 `V1.4,CP1,W8,PQ4,RS300,FN3`。

### 9.3 扫描仪广播

新建 `_uscan._tcp` 服务：**端口广播为 80**，`rs=eSCL`，使 Windows 从发现到 ScanJobs 全程走同一个 nginx 入口，规避 Location 无端口问题。

### 9.4 服务端验收

- `avahi-resolve -n hinas-print.local` 只返回可用 IPv4。
- `avahi-browse -rt _ipp._tcp`、`_uscan._tcp` 可见服务。
- Windows 清 DNS 缓存后 `Resolve-DnsName hinas-print.local` 返回 IPv4。
- 不以 `Resolve-DnsName -Type PTR` 判断 mDNS 是否正常（Windows 对 .local PTR 的此行为不代表服务故障）。

### 9.5 Windows 打印机

优先自动发现；手动时用“按名称选择共享打印机”：

```text
http://hinas-print.local:631/printers/HP_Laser_MFP_136a
```

驱动选 `Microsoft IPP Class Driver`。不要把完整 URL 填进“使用 IP 地址或主机名添加打印机”，避免生成错误的标准 TCP/IP 9100 端口。若留下孤立端口，先清理再添加。

最后打印一张 Windows 测试页，仍遵守一页止损规则。

### 9.6 Windows 扫描仪

添加设备时应发现 eSCL 扫描仪。显示名可能是 `HP Laser MFP 13x Series, 2.0.0`（固件自报型号，属于正常）。打开 Windows“扫描”应用完成一次扫描。

### 9.7 Android

- 手机与 HiNAS 在同一 LAN/WLAN，非访客网络。
- 用浏览器先验证 `http://hinas-print.local:631/`。
- 打开默认打印服务或 Mopria，应发现 `HP Laser MFP 136a @ hinas-print`。
- 搜不到时先开关默认打印服务/飞行模式清缓存，再检查服务端是否仍发布 AAAA；不盲目改网卡。

**Gate G**：Windows 打印、Windows 扫描、Android 打印至少各完成一次；若某项暂不做，明确记录为未验收而不是宣称成功。

## 10. 阶段 H：可选 scanservjs 网页扫描

仅在用户需要时安装：

- 使用官方多架构 `sbs20/scanservjs` 镜像。
- 端口 8080，扫描文件持久化到 `$SCAN_DIR`。
- 扫描后端使用 airscan/eSCL，指向 `http://hinas-print.local/eSCL`（80）或 `http://$HOST_IP:60000/eSCL`。
- 不启用 `xerox_mfp`，不安装 AirSane。
- 清掉旧 `devices.json` 后重新发现，完成一次网页扫描并确认文件落盘。

**Gate H（可选）**：网页能发现唯一可用扫描设备，实测生成文件。

## 11. 阶段 I：USB 自动恢复与整机重启验收

安装 `hp-printer-monitor.service`：

- 监控 `03f0:f22a`。
- 默认容器为 `print136a`；安装 scanservjs 后再加入。
- USB 断开时只记录日志，**不停止容器**。
- 重连、设备号变化、容器停止或容器内 USB 节点缺失时启动/重启对应容器。
- `After/Requires=docker.service`，`Restart=always`，enabled。

验证：

1. 用假 USB ID 模拟断开，容器应保持运行。
2. 恢复真实 ID，容器自动重启并看到新 USB 节点。
3. 重启容器后队列、PPD 仍存在。
4. 条件允许时重启 HiNAS，确认 Docker、Avahi、nginx、monitor 与容器均自动恢复；再次检查 631、80/eSCL、60000，及可选 8080。

**Gate I**：重连与重启场景均能自动恢复，无需手工重建队列。

## 12. 阶段 J：安全、清理与交付

- 局域网验收全部完成前，不配置公网 Tunnel。
- 默认不开公网 CUPS 管理页；如必须远程，优先 VPN。
- 若用户坚持 Cloudflare：管理路径必须 Access/强认证，不能只依赖默认密码；打印路径另行评估 Windows IPP 兼容性。
- 执行 `docker builder prune -f`，删除仅用于编译的镜像与无用下载；保留运行镜像和回滚所需文件。
- `docker system df`、`df -h /` 确认空间。
- 写入 `/opt/print136a/STATE.md`：实际 IP、接口、容器/镜像、队列、端口、Avahi/nginx 文件、测试结果、未验收项；不写密码。
- 更新 GitHub 部署文档，只写可复现步骤和排错结论，不写 SSH/CUPS/Cloudflare 凭据。

最终向用户交付：打印地址、扫描地址、容器/镜像名、日志位置、测试结果、USB 拔插注意事项、可选远程方案。

## 13. 执行中的硬性规则（给后续执行者）

1. **按 A→J 顺序执行，每阶段先验收再继续**；不得把“服务能启动”当作“打印/扫描已成功”。
2. 真实打印每次只发一页；出现乱码/多页立即停止，不连续试错。
3. 不再尝试 splix/QPDL/PCLm/raw；136a 当前只走 URF。
4. 不让 AirSane/xerox_mfp 与 ipp-usb 同时访问 USB。
5. 不擅自开启公网访问，不沿用 `root/root`，不把密码写入仓库。
6. 不改 NAS 原有 nginx 默认站点； Avahi 每次变更后必须确认 active。
7. 不用 Windows 的 `.local` PTR 解析结果误判 Avahi；必须看 A 记录、原始 mDNS 应答或 avahi-browse。
8. 任何未实际验证的能力都标记“未验收”，不能对用户宣称完成。
9. 若新系统环境与旧实测不同（接口名、IP、CUPS 包名），先调整参数再构建，不硬编码旧值。
10. 每次排错只改一个变量并复测，避免多个改动叠加后无法定位根因。
