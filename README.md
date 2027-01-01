# MomoPilot

Momo / sing-box 智能运维管理工具。面向 ImmortalWrt 上的 Momo **仅核心模式**，使用 BusyBox ash 运行，终端命令仍为 `sb`。

## 功能

- 一键体检、代理组状态、分时间窗口日志和超时入口统计。
- 安全订阅预检与更新：校验配置、比较节点、持久机场基准、异常缩减拦截、备份及失败恢复。
- Momo 启停、重载、分步恢复和独立 sing-box 服务冲突检测。
- sing-box 官方 x86_64 APK 升级、离线回滚、紧急回滚和存储去重。
- MomoPilot 自身版本检查、手动确认更新和本地备份回滚。

## 兼容范围

已在 ImmortalWrt 25.12.1 x86_64、Momo 2026.10.14-r1 仅核心模式、sing-box 1.14.7 上实机验证 v1.6.0 的主要功能。v1.6.1 迁移项目名称和自更新源；v1.7.0 已完成正式发布及既有 V3 的无损登记、保留名单配置和工具升级验收。写入操作依赖已核验的 Momo init 脚本 SHA256、UCI 设置和服务归属；其他版本未验证，不应绕过保护。

依赖系统已有的 sing-box、uci、ubus、jsonfilter、curl、flock、awk、sha256sum 等工具；APK 操作只支持已验证的 x86_64 环境。工具不接管 Momo 原生定时任务；v1.8.0 可单独启用受保护的订阅更新计划，不修改 DNS 或订阅地址。可选回程模块默认只读；已有 V3 的登记不改变防火墙；明确确认的测试设备全新安装例外。

## 共享测速定制核心

[MomoPilot Sync](https://github.com/chinahhy/MomoPilot/actions/workflows/core.yml) 每天北京时间 10:19 和 22:19 检查 SagerNet/sing-box 最新正式版，也可以在 main 上手动运行。没有新版本时跳过构建。已发布的同一版本不会被覆盖。

自动构建锁定上游标签对应的提交，应用共享 URLTest 重选和旧测速结果保护补丁，执行 Go 竞态测试，再用静态 Linux amd64 musl 二进制运行回环选路和定时测速测试。补丁冲突、缺少官方 OpenWrt x86_64 APK、编译或测试失败都会阻止发布。维护者应检查失败记录，重新确认上游是否仍需补丁，再适配和重跑。

[定制核心](https://github.com/chinahhy/MomoPilot/releases/tag/sync-v1.14.13-1) 使用独立预发布标签 `sync-vX.Y.Z-1`，包含压缩二进制、对应源码、清单与 SHA256。工具自更新只读取 Latest 正式版。资产摘要依赖 GitHub 发布仓库，未提供独立签名。

- 官方版仍走官方 APK。仅检测到已登记的 `X.Y.Z-sync.N`、本地快照摘要及匹配的 APK 基线后才走 Sync 路径。仅安装工具不会把官方核心改成定制版。
- `sb kernel-check` 对比基线。`sb kernel-prepare 1.14.13` 可在同版本设备上核对下载、运行中的核心和配置，不会重装。新版本预检还会校验新旧官方 APK 并模拟安装，临时包在退出时清理。
- 菜单 13 或 `sb kernel-update` 在预检后需要输入 `YES`。确认后备份当前配置、原定制二进制与工具，离线切换 APK 和核心。运行、配置、API 或代理验收失败会尝试恢复。断电或外部改动可能阻止回退。
- 菜单 14 或 `sb kernel-rollback` 先模拟恢复上一份定制快照，确认后才切换，保留当前管理工具。菜单 24 紧急回滚使用官方包，可能丢失定制逻辑。
- 保留 `/etc/sb/sync-*` 及旧快照引用的 APK。升级需预留 350000 KiB 临时空间及同等 overlay 空间，快照会占用持久空间。缺包、架构或构建标签变化、摘要异常会阻止升级。自动构建不会自动安装。

## 安装 / 从旧版迁移

当前正式版本：[v1.9.0](https://github.com/chinahhy/MomoPilot/releases/tag/v1.9.0)。仅安装工具本身不会启动、停止或重启 Momo，也不会自动安装回程规则。

### 首次安装（新旁路由）

先在 OpenWrt / ImmortalWrt 的 SSH 中以 root 登录，确认已有 curl、sha256sum、flock、mktemp、BusyBox ash 等依赖。以下命令只用于尚未安装 sb 的设备；使用固定 Release 地址、核验 SHA256 与 Shell 语法，并通过临时文件安装。

```sh
(
  set -eu
  umask 077
  test "$(id -u)" = 0
  test ! -e /usr/bin/sb
  test ! -L /usr/bin/sb

  W=$(mktemp -d /tmp/momopilot.XXXXXX)
  N=''
  trap 'rm -rf "$W"; [ -z "$N" ] || rm -f "$N"' EXIT
  cd "$W"
  URL=https://github.com/chinahhy/MomoPilot/releases/download/v1.9.0
  curl -fsSL --connect-timeout 15 --max-time 90 \
    "$URL/MomoPilot-v1.9.0.sh" -o MomoPilot-v1.9.0.sh
  echo "30f5844267b3944563848f66d0f359fac7e0de2b9522448b49aed242ac5b0f90  MomoPilot-v1.9.0.sh" | sha256sum -c -
  sh -n MomoPilot-v1.9.0.sh

  test ! -L /etc/sb
  mkdir -p /etc/sb
  chmod 700 /etc/sb
  test ! -L /etc/sb/lock
  exec 9>>/etc/sb/lock
  flock -n 9
  test ! -e /usr/bin/sb
  test ! -L /usr/bin/sb

  N=$(mktemp /usr/bin/.sb.install.XXXXXX)
  cp MomoPilot-v1.9.0.sh "$N"
  chmod 755 "$N"
  mv "$N" /usr/bin/sb
  /usr/bin/sb version
)
```

如果路由器不能直接访问 GitHub，可在电脑下载同一 Release 资产、校验后通过 SCP 上传；不要使用未经核实的镜像或 curl | sh。其他版本须使用对应 Release 的 SHA256，不能沿用此处 v1.9.0 的校验值。

### 已安装旧版

v1.6.1 及使用本仓库更新源的后续版本：

```sh
sb self-check
sb self-update
sb version
```

按交互提示明确确认。v1.6.0 的更新源仍指向旧仓库，需先通过 SSH 手工迁移：下载并核验新 Release，保留 /usr/bin/sb 的独立备份，在 /etc/sb/lock 的互斥锁保护下以临时文件原子替换旧脚本，再执行 sb version。保留整个 /etc/sb 数据目录；不要用首次安装命令覆盖旧脚本。

## 使用

```sh
sb                         # 中文交互菜单
sb health                  # 只读体检
sb health detail           # 详细检查
sb errors all              # 5m / 1h / 24h 现存日志
sb subscription-check      # 下载候选并预检，不应用
sb schedule status         # 查看安全定时订阅更新
sb schedule enable 04:30   # 确认后每天安全更新
sb schedule disable        # 确认后关闭计划
sb schedule run            # 已启用时立即执行同一安全流程
sb schedule logs           # 脱敏定时更新日志
sb baseline-show           # 显示持久基准
sb baseline-set current    # 明确确认后建立基准
sb update                  # 安全应用候选订阅
sb kernel-check            # 查看上游正式版及适用的定制包
sb kernel-prepare          # 预检，不安装
sb kernel-update           # 按当前核心类型升级
sb kernel-rollback         # 预演并确认回退
sb kernel-emergency        # 紧急离线回滚
sb self-check              # 查询正式版本
sb self-update             # 确认后更新工具
sb self-rollback           # 恢复本地自更新备份
sb help
```

已知缺失节点时应从完整的历史备份建立持久基准（`sb baseline-set 备份名称`），不要用已缩减的配置降低基准。基准仅依据节点命名前缀识别机场；异常缩减不会自动放行。日志统计只覆盖保留的日志，单次探测成功不代表所有节点可用。

## GitHub API 认证（v1.8.1 及以上）

使用 `sb github-token set`（菜单 42）在 SSH 交互终端隐藏输入 GitHub 个人访问令牌。粘贴后按回车验证；空回车才取消。需要 `stty`（精简固件缺失时安装 `coreutils-stty`）。v1.8.2 支持没有 `stat` 命令的固件，使用数值化文件属性检查，保持 600 权限、所有者及单硬链接限制。先验证认证额度，再明确确认保存至 `/etc/sb/github_token`（600，仅本机）。`sb github-token test`（43）查询额度；`sb github-token clear`（44）确认后删除；`sb github-token status` 只检查本地配置，不发起网络请求；v1.8.3 将本地检查、在线认证、剩余额度、恢复时间分别显示，在线失败不会显示认证通过。不要将令牌放入命令行、仓库、环境变量或公开日志。建议创建有到期时间、最低只读权限的 fine-grained PAT，仅访问公开仓库所需资源。公开 Release 的元数据使用 `api.github.com` HTTPS，认证请求不跟随重定向；公开 APK/脚本仍匿名下载且核验官方摘要。未配置时维持匿名访问；认证失败或限流不静默退回匿名。路由器备份可能包含令牌文件，分享前应排除；本地删除不等于 GitHub 撤销。无需重启 Momo。认证额度通常为每小时 5000 次，但仍可能限流或到期。

## 安全边界

- 工具以 root 运行，正式 Release 资产的 SHA256 来自同一 GitHub 仓库，并非独立签名；请信任发布者。
- 不上传真实订阅、配置、API 密钥或日志到此仓库。不要将含秘密的原始日志粘贴到公开 Issue。
- LuCI 与原生 Momo 定时任务不共享 sb 的互斥锁，维护时不要并行操作。
- 先在备用设备验收，之后部署生产设备。断电、软件包数据库损坏、外部并发修改及所有节点失效等场景不保证自动恢复。

## 发布流程

通过 Actions 中的 Release workflow 手动选择 main 分支和目标版本；源码版本必须与发布版本一致。工作流进行 Shell 语法检查，生成版本化脚本与 SHA256 文件；已有 Release 不覆盖。首发通过显式 release 提交触发。订阅自动更新需显式启用；工具自身和内核不进行无人值守升级。

详见 [CHANGELOG.md](CHANGELOG.md)。

## v1.7.0 对称回程模块

适用于主路由将 IPv4 流量分流至同网段单臂旁路由、Momo TUN 透明代理发生 HTTPS 回程不对称的场景。不等同于通用代理安装器，不会配置爱快、DNS 或 Momo 订阅。

| 环境 | 支持状态 |
|---|---|
| ImmortalWrt + Momo 仅核心模式、订阅配置 | 已实机验证既有 V3 的诊断、登记、备份及工具升级 |
| OpenWrt + 同样的 Momo/TUN 拓扑 | 候选支持，尚未独立实机验证 |
| 单 LAN、IPv4 /16 至 /29、单一明确默认网关 | 自动识别 LAN 接口、IPv4、网段、网关及邻居 MAC；不是所有拓扑均适用 |
| OpenClash / Mihomo、Debian 裸核、多网关或复杂多 LAN | 不支持此回程模块 |
| UDP、QUIC、IPv6、非 TCP/443 | 不在回程修复范围 |

**前置条件：** Momo 已运行，启用 TUN 的 auto_route 和 auto_redirect，并具备 sing-box nftables 表；默认路由与 LAN 一致，网关邻居 MAC 可唯一确认。新设备使用唯一 LAN IP，不运行冲突的 DHCP 服务，主路由尚未导入生产流量。自动识别及标记扫描不保证无冲突或真实转发正确。

### 场景 A：既有 V3.0 回程服务

先执行只读检查：

```sh
sb health
sb return doctor
sb return compare
```

完整匹配后才执行：

```sh
sb return adopt
sb return status
sb return backups
```

输入 YES 后仅建立私有备份和所有权记录（adopted）；原脚本、启动项和运行规则不变。若已经登记，无需重复 adopt。任何比对失败均应停止写操作并排查。

### 场景 B：全新旁路由（实验功能，仅备用测试设备）

```sh
sb return doctor
sb return plan
```

确认真实拓扑、专用路由表 19914、优先级 8996、标记 0x40000000 不与其他用途冲突；必要时使用 sb return bundle 生成仅供检查的候选文件。只有确认设备处于隔离测试状态后，才执行：

```sh
sb return install --test-device
```

输入 YES 后生成专用 nftables 表、策略路由、持久化服务和 LAN hotplug 恢复脚本。已有回程组件时拒绝覆盖。失败时尽量撤销本次操作；不能确认恢复状态时保留文件供排查。全新安装通过隔离 Linux 内核测试，但尚未在独立路由器完成端到端验收；不得在唯一生产旁路由上尝试全新安装。

### 安装 / 登记后的检查

```sh
sb return status
sb return compare
sb return stats
sb return backup
sb return backups
sb return preserve
sb health
```

preserve 须明确确认，向 /etc/sysupgrade.conf 补充保留路径，但不保证固件升级后的依赖和开机链接自动恢复。备份默认留在路由器 /etc/sb/return/backups，仍需复制到独立介质。新装设备必须验证真实 TCP/443 转发及回程、无标记 LAN 直连、普通 DNS/代理、冲突保护、LAN 恢复、重启与卸载后再投入生产。

### 回程维护命令

| 命令 | 功能 |
|---|---|
| `sb return doctor` | 只读拓扑诊断 |
| `sb return plan` | 规则与策略路由预览 |
| `sb return compare` | 完整规则精确比对 |
| `sb return status` | 运行状态及所有权记录 |
| `sb return stats` | 命中计数 |
| `sb return bundle` | 生成私有候选包，不安装 |
| `sb return adopt` | 无损登记已有 V3 |
| `sb return backup` | 创建受管组件快照 |
| `sb return backups` | 查看快照名称 |
| `sb return preserve` | 追加固件升级保留路径 |
| `sb return update --test-device` | 仅更新全新安装的受管测试设备持久脚本 |
| `sb return rollback NAME` | 仅回滚已安装受管组件的持久脚本，规则须完全一致 |
| `sb return uninstall` | 已登记 V3 仅解除管理，不停原服务 |
| `sb return uninstall --test-device` | 停止并卸载全新安装的受管测试组件（实验功能） |

详细机制、限制及测试范围见 [对称回程模块文档](docs/return-module.md)。正常日常运维仍使用 sb、sb health 和 sb self-update。

## v1.8.0 安全定时订阅更新

默认关闭；仅本地优先且有有效持久基准的活动订阅可以启用。详见 [安全定时订阅更新](docs/scheduled-subscription.md)。已通过 CI 模拟及回程回归；正常应用及异常缩减拦截已在 wrt1/wrt2 实机验收，失败回滚实机待验证，不自动启用生产任务。
