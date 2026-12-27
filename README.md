# ddns-cf

一组轻量的 Linux Bash 运维脚本，包含基于 Xray-core 的 **SOCKS5 代理管理脚本**、**Shadowsocks 代理管理脚本** 和基于 Cloudflare API 的 **DDNS 自动更新脚本**。

## 仓库结构

| 文件 | 说明 | 快捷命令 |
| --- | --- | --- |
| `socks.sh` | SOCKS5 代理一键管理脚本（v2.0.2，Xray-core） | `socks`（`/usr/local/bin/socks`） |
| `socks.sh.sha256` | `socks.sh` 的 SHA256 校验文件（供自安装与自更新校验） | — |
| `ss.sh` | Shadowsocks 代理一键管理脚本（v1.0.0，Xray-core，支持多加密方式） | `ssproxy`（`/usr/local/bin/ssproxy`） |
| `ss.sh.sha256` | `ss.sh` 的 SHA256 校验文件（供自安装与自更新校验） | — |
| `ddns_cf.sh` | Cloudflare DDNS 管理脚本（v2.0.0，含 Telegram 通知与 cron 定时） | `ddns`（`/usr/local/bin/ddns` 或 `~/.local/bin/ddns`） |
| `ddns_cf.sh.sha256` | `ddns_cf.sh` 的 SHA256 校验文件（供远程自安装与修复校验） | — |

---

## 1. SOCKS5 代理管理（`socks.sh`）

### 功能特性

- 后端使用官方 `Xray-core`，下载时自动校验 SHA256；支持单独更新 Xray 内核，新版本校验失败时自动回滚。
- 专用非 `root` 系统用户 `xray-socks` 运行，配合 systemd 沙箱加固（`NoNewPrivileges`、`ProtectSystem=strict`、`UMask=0027` 等），并保留 `CAP_NET_BIND_SERVICE` 支持绑定 1024 以下端口。
- 自动检测系统 IPv6 可用性并启用双栈监听（`::` / `0.0.0.0`），UDP 配置自动写入公网 IPv4。
- 端口校验拒绝前导零、已占用端口及内部统计 API 保留端口（`10085`）；密码输入不回显，配置修改和重装支持备份与回滚。
- 内置实时流量统计（基于 Xray StatsService）、`logrotate` 日志轮转、以及基于 `socks.sh.sha256` 的自更新校验。

### 运行环境

- 使用 `systemd` 的 Linux 发行版（Debian / Ubuntu / CentOS / RHEL / Rocky / Alma / Fedora）
- 需要 `root` 权限运行
- 安装时会自动补装基础依赖：`curl`、`unzip`、`jq`、`iproute2`/`iproute`、`logrotate`

### 安装与启动

以 `root` 用户运行：

```bash
bash <(curl -fsSL "https://raw.githubusercontent.com/moyuem/ddns-cf/main/socks.sh?t=$(date +%s)")
```

如果当前不是 `root` 用户，建议先下载再通过 `sudo` 运行（避免 `sudo` 关闭 `/dev/fd/*` 描述符）：

```bash
curl -fsSL "https://raw.githubusercontent.com/moyuem/ddns-cf/main/socks.sh?t=$(date +%s)" -o /tmp/socks.sh
sudo bash /tmp/socks.sh
rm -f /tmp/socks.sh
```

首次运行后会自动安装快捷命令 `socks`（`/usr/local/bin/socks`），后续直接输入 `socks` 即可打开管理面板。

### 菜单功能

| 选项 | 功能 |
| --- | --- |
| `1` | 安装 SOCKS5 代理（端口/用户名/密码留空则随机生成） |
| `2` / `3` / `4` | 启动 / 停止 / 重启服务 |
| `5` / `6` / `7` | 查看服务状态 / 连接信息 / 当前运行期间流量统计 |
| `8` | 修改配置（端口 / 用户名 / 密码，含回滚） |
| `9` | 更新脚本（校验 `socks.sh.sha256`） |
| `10` | 完整卸载（删除服务、配置、日志、轮转配置、专用用户和快捷命令；无其它服务共用时删除 Xray 程序，保留系统依赖包） |
| `11` | 更新 Xray 内核（含兼容性校验与失败回滚） |
| `0` | 退出 |

### 命令行子命令

适合自动化或非交互场景（不弹出回车等待提示）：

```bash
socks start        # 启动服务
socks stop         # 停止服务
socks restart      # 重启服务
socks status       # 查看服务状态
socks info         # 查看连接信息
socks update       # 校验并更新脚本（同哈希跳过，不进入菜单）
socks update-xray  # 检查并更新 Xray 内核（已是最新版时不重启）
socks --version    # 显示脚本版本号（-v）
```

### 关键路径与权限

| 路径 | 权限 / 属主 | 用途 |
| --- | --- | --- |
| `/usr/local/bin/socks` | `0755` | 快捷管理命令 |
| `/usr/local/bin/xray` | `0755` | Xray-core 二进制 |
| `/usr/local/etc/xray/` | `0750 root:xray-socks` | 配置目录 |
| `/usr/local/etc/xray/config.json` | `0640 root:xray-socks` | Xray 配置文件 |
| `/usr/local/etc/xray/.user_data` | `0600 root:root` | 端口与认证记录 |
| `/var/log/xray-socks/` | `0750 xray-socks:xray-socks` | 访问与错误日志 |
| `/etc/systemd/system/xray-socks.service` | `0644 root:root` | systemd 服务文件 |
| `/etc/logrotate.d/xray-socks` | `0644 root:root` | 日志轮转（每周轮转，保留 4 份） |

### 安全与升级提示

- SOCKS5 用户名和密码以**明文**在网络中传输，且默认监听全部网卡；建议在云安全组或系统防火墙中限制允许访问的来源 IP。
- 旧版本已安装的机器升级脚本后，执行一次「修改配置」或重新安装即可迁移至非 `root` 用户与加固后的 systemd unit。
- 若防火墙已由 `ufw` 或 `firewalld` 接管，脚本不会额外写入重复的 `iptables` 规则；否则会使用 `iptables`/`ip6tables` 兜底并尝试持久化。

---

## 2. Shadowsocks 代理管理（`ss.sh`）

### 功能特性

- 后端使用官方 `Xray-core`，下载时自动校验 SHA256；支持单独更新 Xray 内核，新版本校验失败时自动回滚。
- 支持安装与修改配置时交互选择多种加密方式（涵盖 **Shadowsocks 2022** 与 **传统 AEAD**）：
  - Shadowsocks 2022（推荐，BLAKE3 密钥派生 + 防重放）：`2022-blake3-aes-128-gcm`（默认，16 字节 Base64 密钥）、`2022-blake3-aes-256-gcm`（32 字节 Base64 密钥）、`2022-blake3-chacha20-poly1305`（32 字节 Base64 密钥）
  - 传统 AEAD（兼容旧版客户端）：`aes-256-gcm`、`aes-128-gcm`、`chacha20-ietf-poly1305`、`xchacha20-ietf-poly1305`
- 自动按所选加密方式生成并校验合规密钥（SS-2022 精确校验 16/32 字节 Base64 PSK；切换加密方式时若旧密钥不兼容会自动提示并支持重新生成），同时输出 **SIP022** 与 **Base64 (SIP002)** 两种 `ss://` 导入链接。
- 专用非 `root` 系统用户 `xray-ss` 运行，配合 systemd 沙箱加固，并与 `socks.sh` 在配置目录、日志目录、systemd 服务名及 Stats API 端口（`10086`）上完全隔离，可同机共存；卸载时若检测到其它服务共用 `/usr/local/bin/xray` 会自动保留二进制。
- 自动检测系统 IPv6 可用性并启用双栈监听（`::` / `0.0.0.0`），同时开启 TCP 与 UDP 转发并自动配置防火墙。
- 内置实时流量统计（基于 Xray StatsService）、`logrotate` 日志轮转、以及基于 `ss.sh.sha256` 的自更新校验。

### 运行环境

- 使用 `systemd` 的 Linux 发行版（Debian / Ubuntu / CentOS / RHEL / Rocky / Alma / Fedora）
- 需要 `root` 权限运行
- 安装时会自动补装基础依赖：`curl`、`unzip`、`jq`、`iproute2`/`iproute`、`logrotate`

### 安装与启动

以 `root` 用户运行：

```bash
bash <(curl -fsSL "https://raw.githubusercontent.com/moyuem/ddns-cf/main/ss.sh?t=$(date +%s)")
```

如果当前不是 `root` 用户，建议先下载再通过 `sudo` 运行（避免 `sudo` 关闭 `/dev/fd/*` 描述符）：

```bash
curl -fsSL "https://raw.githubusercontent.com/moyuem/ddns-cf/main/ss.sh?t=$(date +%s)" -o /tmp/ss.sh
sudo bash /tmp/ss.sh
rm -f /tmp/ss.sh
```

首次运行后会自动安装快捷命令 `ssproxy`（`/usr/local/bin/ssproxy`，避免与系统 `iproute2` 的 `ss` 命令冲突），后续直接输入 `ssproxy` 即可打开管理面板。

### 菜单功能

| 选项 | 功能 |
| --- | --- |
| `1` | 安装 Shadowsocks 代理（支持选择加密方式；端口/密码留空则自动生成） |
| `2` / `3` / `4` | 启动 / 停止 / 重启服务 |
| `5` / `6` / `7` | 查看服务状态 / 连接信息与 `ss://` 链接 / 当前运行期间流量统计 |
| `8` | 修改配置（端口 / 加密方式 / 密码，含不兼容密钥提示与失败回滚） |
| `9` | 更新脚本（校验 `ss.sh.sha256`） |
| `10` | 完整卸载（删除服务、配置、日志、轮转配置、专用用户和快捷命令；无其它服务共用时删除 Xray 程序，保留系统依赖包） |
| `11` | 更新 Xray 内核（含兼容性校验与失败回滚） |
| `0` | 退出 |

### 命令行子命令

适合自动化或非交互场景（不弹出回车等待提示）：

```bash
ssproxy start        # 启动服务
ssproxy stop         # 停止服务
ssproxy restart      # 重启服务
ssproxy status       # 查看服务状态
ssproxy info         # 查看连接信息与 ss:// 链接
ssproxy stats        # 查看当前运行期间流量统计
ssproxy update       # 校验并更新脚本（同哈希跳过，不进入菜单）
ssproxy update-xray  # 检查并更新 Xray 内核（已是最新版时不重启）
ssproxy --version    # 显示脚本版本号（-v）
```

### 关键路径与权限

| 路径 | 权限 / 属主 | 用途 |
| --- | --- | --- |
| `/usr/local/bin/ssproxy` | `0755` | 快捷管理命令 |
| `/usr/local/bin/xray` | `0755` | Xray-core 二进制（可与 `socks.sh` 共用） |
| `/usr/local/etc/xray-ss/` | `0750 root:xray-ss` | 配置目录 |
| `/usr/local/etc/xray-ss/config.json` | `0640 root:xray-ss` | Xray 配置文件 |
| `/usr/local/etc/xray-ss/.user_data` | `0600 root:root` | 端口、加密方式与密码记录 |
| `/var/log/xray-ss/` | `0750 xray-ss:xray-ss` | 访问与错误日志 |
| `/etc/systemd/system/xray-ss.service` | `0644 root:root` | systemd 服务文件 |
| `/etc/logrotate.d/xray-ss` | `0644 root:root` | 日志轮转（每周轮转，保留 4 份） |

### 安全与使用提示

- 使用 **Shadowsocks 2022** 算法时，客户端与服务端系统时间误差不得超过 30 秒，否则连接会被防重放机制拒绝；建议确保系统已启用 NTP 同步。
- 若部分旧版 iOS / 移动端客户端无法识别 SIP022 明文链接，可直接使用面板同时提供的 Base64 链接，或在「修改配置」中切换为 `aes-256-gcm` / `chacha20-ietf-poly1305`。

---

## 3. Cloudflare DDNS 管理（`ddns_cf.sh`）

### 功能特性

- 推荐最小权限 **Cloudflare API Token**（`Zone:Read` + `DNS:Edit`），同时向下兼容旧版 **Global API Key + 邮箱**配置。
- 交互式向导配置域名、记录类型（`A` / `AAAA`）、TTL（`1`=Auto 或 `60–86400`），无需手动编辑配置文件。
- 使用 `jq`（或 `python3` 回退）安全解析与构造 JSON；使用 `PATCH` 保留 `proxied` 等现有属性；失败时展示完整 HTTP 状态码与 Cloudflare 错误详情。
- 公网 IP 查询支持多源自动回退（`icanhazip.com`、`api.ipify.org`、`ifconfig.me`、`ip.sb`）；Zone/Record ID 缓存按记录类型与认证身份隔离，遇缓存失效（如记录被删除重建）自动刷新并重试一次。
- `--run` 模式内置 `flock` 并发锁与简易日志裁剪（超过 1 MiB 保留最近 500 行）；远程下载自动校验 `ddns_cf.sh.sha256`。
- 可选 Telegram Bot 通知（支持配置测试、IP 变更推送、手动发送当前状态）；自动安装 `ddns` 快捷命令与 `crontab` 定时任务（1–59 分钟）。

### 前置条件

- 已安装 `bash`、`curl`，以及 `jq`（或 `python3`，推荐 `jq`）。
- 如需自动定时任务，需安装 `cron` / `cronie`（提供 `crontab` 命令）；并发锁需 `flock`（通常由 `util-linux` 提供）。
- 目标 DNS 记录（`A` 或 `AAAA`）需**提前在 Cloudflare 控制台创建**。
- 推荐使用仅授权目标域名的 Cloudflare API Token（权限：`Zone → Zone → Read` 与 `Zone → DNS → Edit`）。

### 首次安装

首次运行需要交互式终端，请使用进程替换运行（**不要**使用 `curl ... | bash`，管道会占用 `stdin` 导致脚本判定非交互环境并退出）：

```bash
bash <(curl -fsSL "https://raw.githubusercontent.com/moyuem/ddns-cf/main/ddns_cf.sh?t=$(date +%s)")
```

如果希望通过 `sudo` 为 `root` 安装，先下载到临时文件再执行：

```bash
curl -fsSL "https://raw.githubusercontent.com/moyuem/ddns-cf/main/ddns_cf.sh?t=$(date +%s)" -o /tmp/ddns_cf.sh
sudo bash /tmp/ddns_cf.sh
rm -f /tmp/ddns_cf.sh
```

安装完成后，`root` 用户快捷命令位于 `/usr/local/bin/ddns`，普通用户位于 `~/.local/bin/ddns`。

### 命令行参数与环境变量

| 参数 | 说明 |
| --- | --- |
| `--setup` | 进入交互式配置，并安装或更新定时任务 |
| `--run` | 仅执行一次 DDNS 更新，不进入交互配置（供 cron 调用） |
| `--menu` | 打开管理菜单（无参数运行 `ddns` 时默认打开菜单） |
| `--repair` | 修复 `ddns` 命令与定时任务，保留现有配置 |
| `--force` | 即使公网 IP 未变化也强制更新 DNS |
| `--uninstall` | 卸载 `ddns` 命令、定时任务、配置、日志、锁与缓存文件 |
| `-v`, `--version` | 显示脚本版本号 |
| `-h`, `--help` | 显示帮助信息 |

支持通过环境变量自定义配置、日志与锁文件路径：

```bash
DDNS_CF_CONFIG="$HOME/.ddns_cf.conf"
DDNS_CF_LOG="$HOME/ddns_cf.log"
DDNS_CF_LOCK="$HOME/.ddns_cf.lock"
```

### 菜单功能

| 选项 | 功能 |
| --- | --- |
| `1` / `2` | 立即运行 DDNS 更新 / 强制更新 DNS |
| `3` | 交互式配置 / 修改认证方式 / 修改 Telegram / 修改定时间隔 |
| `4` / `5` / `6` | 查看当前配置 / 查看定时任务 / 移除定时任务 |
| `7` | 查看最近 50 行日志 |
| `8` | 发送当前 DDNS 信息到 Telegram |
| `9` | 安装或修复 `ddns` 快捷命令 |
| `10` | 卸载 `ddns` 与配置 |
| `0` | 退出 |

### 修复旧版本安装

早期通过 `bash <(curl ...)` 运行的旧版本可能将 `ddns` 或 `crontab` 指向临时的 `/dev/fd/*` 路径，导致进程退出后命令与定时任务失效。请使用**与首次安装相同的用户**执行：

```bash
# 普通用户
curl -fsSL "https://raw.githubusercontent.com/moyuem/ddns-cf/main/ddns_cf.sh?t=$(date +%s)" | bash -s -- --repair

# 原来使用 root 安装
curl -fsSL "https://raw.githubusercontent.com/moyuem/ddns-cf/main/ddns_cf.sh?t=$(date +%s)" | sudo bash -s -- --repair
```

> 若目标 `ddns` 文件为无法识别的自定义脚本，非交互管道模式下无法确认覆盖；请先下载 `/tmp/ddns_cf.sh` 后再交互执行 `--repair`。

验证修复结果：

```bash
command -v ddns
ddns
crontab -l | grep 'ddns_cf.sh auto schedule'
```

若普通用户当前终端的 `PATH` 未包含 `~/.local/bin`，可重新登录或执行：

```bash
export PATH="$HOME/.local/bin:$PATH"
```

### 文件与缓存路径

| 路径 | 说明 |
| --- | --- |
| `~/.ddns_cf.conf` | 配置文件（原子写入、`0600`，含 API 凭据与 Bot Token） |
| `~/ddns_cf.log` | 定时任务日志（超过 1 MiB 自动裁剪保留最近 500 行） |
| `~/.ddns_cf.lock` | `--run` 模式并发锁文件 |
| `~/.cf-wan_ip_<TYPE>_<RECORD>.txt` | 上次成功更新的公网 IP 缓存 |
| `~/.cf-id_<TYPE>_<RECORD>.txt` | Cloudflare Zone ID / Record ID 缓存（含认证作用域哈希） |

### 安全与升级提示

- 若旧版本使用 Global API Key，升级后可直接继续运行；建议在菜单选项 `3` 中切换为最小权限的 API Token。
- 配置文件若属主异常或允许其他用户写入，`ddns_cf.sh` 会拒绝加载以防配置篡改。

---

## 维护说明

修改 `socks.sh`、`ss.sh` 或 `ddns_cf.sh` 后，请同步更新对应的 `.sha256` 文件并一并提交，否则客户端远程安装/自更新会因哈希不匹配而被拒绝：

```bash
sha256sum socks.sh > socks.sh.sha256
sha256sum ss.sh > ss.sh.sha256
sha256sum ddns_cf.sh > ddns_cf.sh.sha256
```
