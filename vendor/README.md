# vendor/ — 离线备份（防止上游链接/镜像失效）

本目录保存搭建这套 HP Laser MFP 136a 环境所需的**编译前原始源码**、**HP 插件**与**编译后产物**，全部在 2026-12-27 从已验证的部署环境中取出并做 SHA256 校验。源码/二进制体积共约 12MB，适合直接放 Git；大体积的基础 Docker 镜像不在其中（见文末说明）。

> 说明：`CUPS_HP-main.tar.gz`、`splix-master.tar.gz`、`AirSane-master.tar.gz` 是**编译前的原始源码快照**（未做任何修改；splix 的 `cups-config` 改写由 `Dockerfile.splix` 在构建时用 sed 完成，不污染源码包）；`hplip-3.22.10-plugin.run(.asc)` 是 `cups_hp:v2` 构建时下载的原始插件包；`artifacts/` 是从运行中容器取出的**编译后产物**（armhf）。在黑盒机器/断网环境可只用源码包重编，或直接复用 `artifacts/`。

本目录的 Dockerfile 与脚本已按 `WORKDIR=/opt/printer`（示例）参数化，可部署到任意 Linux 机器（多架构见根 README 第 3 节）；`files/docker/*` 来自根仓库的通用版本。

## 文件清单

| 文件 | 大小 | 来源 / 生成方式 |
|---|---:|---|
| `CUPS_HP-main.tar.gz` | 7.2KB | `https://codeload.github.com/ysk666666/CUPS_HP/tar.gz/refs/heads/main` 原始快照（含 `Dockerfile`、`Dockerfile.scanservjs`、`install_hp_plugin.sh`、`cupsd.conf`、`monitor_hp_printer.sh`、`README.md`）。注意快照里 `install_hp_plugin.sh` 仍是 `set timeout 300`，构建前需按根 README 改成 1800 |
| `splix-master.tar.gz` | 91.6KB | OpenPrinting/splix master 快照（2.0.2 之后、2026-12 状态；新增 HP Laser MFP 13x 支持）。编译进 `cups_hp:136a` 的 `rastertoqpdl` / `pstoqpdl` / `laser13x.ppd` |
| `AirSane-master.tar.gz` | 132KB | SimulPiscator/AirSane master 快照（eSCL 扫描服务）。编译进 `airsane_136a:latest` 的 `airsaned` |
| `hplip-3.22.10-plugin.run` + `.asc` | 11.49MB + 195B | HP 专有插件（`openprinting.org/download/printdriver/auxfiles/HP/plugins/hplip-3.22.10-plugin.run`），`cups_hp:v2` 构建时安装用。本机 136a 不走 HPLIP，但镜像链 `cups_hp:v2` 需要它；保留以备重建 |
| `artifacts/airsaned-armhf` | 346KB | 从运行中的 `airsane_136a` 容器复制：`/usr/local/bin/airsaned`；ELF 32-bit ARM EABI5（armhf），基于 Debian 13 trixie 动态链接（libsane1 / libavahi-client3 / libjpeg / libpng / libusb） |
| `artifacts/rastertoqpdl-armhf` | 279KB | 从 `cups_hp` 复制：`/usr/lib/cups/filter/rastertoqpdl`（splix，armhf，动态链接 libcups/libcupsimage） |
| `artifacts/pstoqpdl-armhf` | 59KB | 从 `cups_hp` 复制：`/usr/lib/cups/filter/pstoqpdl`（splix，armhf） |
| `artifacts/laser13x.ppd` | 12.5KB | 从 `cups_hp` 复制：`/usr/share/cups/model/hp/laser13x.ppd`（HP Laser MFP 13x Series 的 splix PPD） |
| `artifacts/airsane-options.conf` | 305B | AirSane 默认设备选项样例（原 `/etc/airsane/options.conf`） |
| `SHA256SUMS` | 929B | 上述全部文件的 SHA256 |

校验方法（在 `vendor/` 目录下）：

```bash
sed 's#^\./##' SHA256SUMS | sha256sum -c -
```

## 上游链接失效时的离线用法

**1) 直接复用预编译产物（最快）**

- 已有 `cups_hp:136a` / `airsane_136a` 镜像时无需此目录。若从零搭建且不想联网编译：
  - 打印：在 `cups_hp:v2` 基础上把 `artifacts/rastertoqpdl-armhf`、`artifacts/pstoqpdl-armhf` 拷到 `/usr/lib/cups/filter/`（chmod 755），`artifacts/laser13x.ppd` 拷到 `/usr/share/cups/model/hp/laser13x.ppd`，并确保镜像里有 `libcupsimage2`；然后 `lpadmin ... -P /usr/share/cups/model/hp/laser13x.ppd`。
  - 扫描 eSCL：在 `scanservjs_m1136:136a`（或同等的 trixie armhf + SANE + libavahi-client3 基础）里把 `artifacts/airsaned-armhf` 放到 `/usr/local/bin/airsaned`（chmod 755），把 `artifacts/airsane-options.conf` 放 `/etc/airsane/options.conf`，再按根 README 4.4 的 `--entrypoint /usr/local/bin/airsaned` 启动。
- 预编译产物与镜像内的 glibc/依赖版本绑定（打印产物=Debian 12 bookworm，airsaned=Debian 13 trixie）；跨版本使用请优先按下面源码重编。

**2) 用离线源码包重新编译**

- 把根 README 里 `curl -sSL https://codeload.github.com/... | tar -xz` 替换为对 `vendor/*.tar.gz` 解包：
  ```bash
  tar -xzf vendor/splix-master.tar.gz -C /opt/ULD/splix-build
  tar -xzf vendor/AirSane-master.tar.gz -C /opt/ULD/airsane
  tar -xzf vendor/CUPS_HP-main.tar.gz -C /opt/CUPS_HP --strip-components=1
  ```
- HP 插件：若 `openprinting.org` 失效，`cups_hp:v2` 构建时 `install_hp_plugin.sh` 里的 `wget` 会失败。可把 `vendor/hplip-3.22.10-plugin.run` 与 `.asc` 在 Dockerfile 里 `COPY` 到 `/root/`，并在脚本中跳过下载/改为使用本地文件（路径 `/root/hplip-3.22.10-plugin.run`）。`.asc` 是 HP 的 PGP 签名文件，校验逻辑内置在 `hp-plugin` 中。

## 未纳入 vendor 的大文件（及原因）

| 项目 | 体积 | 说明 |
|---|---|---|
| `sbs20/scanservjs:latest`（arm/v7） | ~550MB | Docker Hub 官方镜像；超出 GitHub 普通文件 100MB 上限。可重新 `docker pull docker.1ms.run/sbs20/scanservjs:latest`（已知可用镜像源）并 `docker tag` 回原名。本部署拉取时的 digest：`sha256:7a0c0dfd546f483c2fe8c5ccdcd8fc96301a41fb0d4309747fc8268108defb6a`（`docker inspect --format '{{index .RepoDigests 0}}'` 可核对） |
| `debian:bookworm-slim` | ~56MB 压缩层 | Docker Hub 官方基础镜像；`cups_hp:v2` 的 FROM。当时 digest：`sha256:8fc23199a66929a35c183c2592c022cd5a99f07fd512fc0e1b9cee4b7329fe2c` |
| Debian apt 包（hplip、cups、sane、cmake、g++ 等） | 数十 MB | 由 bookworm/trixie 官方仓库（或 mirrors.ustc.edu.cn）提供；版本见根 README 第 3 节 |
| 最终镜像层（`cups_hp:136a` 488MB、`scanservjs_m1136:136a` 759MB、`airsane_136a`） | 数百 MB | 可由本仓库文件 + vendor 源码完整重建；无需备份 |

如果确实要把上述 Docker 镜像也备份到 GitHub，可以使用 **GitHub Releases** 的附件（单文件上限 2GB，但上传/下载较慢且占 LFS/Release 流量），例如 `docker save` 后压缩上传；当前判断为非必要，需要时再补。

## 许可提示

- `splix`：GPL（OpenPrinting/splix）；`AirSane`：GPLv3；`CUPS_HP`：上游仓库未声明额外许可，按其原始内容备份。
- `hplip-3.22.10-plugin.run` 为 HP 专有许可内容，仅作本人家用环境的离线备份，再分发/商用前请阅读其内嵌许可。
- 本目录不含任何 SSH 密码、CUPS 密码、Cloudflare Token 等凭据。
