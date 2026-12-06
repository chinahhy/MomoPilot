# MomoPilot

Momo / sing-box 智能运维管理工具。面向 ImmortalWrt 上的 Momo **仅核心模式**，使用 BusyBox ash 运行，终端命令仍为 `sb`。

## 功能

- 一键体检、代理组状态、分时间窗口日志和超时入口统计。
- 安全订阅预检与更新：校验配置、比较节点、持久机场基准、异常缩减拦截、备份及失败恢复。
- Momo 启停、重载、分步恢复和独立 sing-box 服务冲突检测。
- sing-box 官方 x86_64 APK 升级、离线回滚、紧急回滚和存储去重。
- MomoPilot 自身版本检查、手动确认更新和本地备份回滚。

## 兼容范围

已在 ImmortalWrt 25.12.1 x86_64、Momo 2026.10.14-r1 仅核心模式、sing-box 1.14.7 上实机验证 v1.6.0 的主要功能。v1.6.1 仅迁移项目名称和自更新源，仍需验证新发布链路。写入操作依赖已核验的 Momo init 脚本 SHA256、UCI 设置和服务归属；其他版本未验证，不应绕过保护。

依赖系统已有的 sing-box、uci、ubus、jsonfilter、curl、flock、awk、sha256sum 等工具；APK 操作只支持已验证的 x86_64 环境。工具不接管 Momo 原生定时任务，不修改 DNS 或订阅地址。可选回程模块默认只读；已有 V3 的登记不改变防火墙；明确确认的测试设备全新安装例外。

## 安装 / 从旧版迁移

从 [Releases](https://github.com/chinahhy/MomoPilot/releases) 下载对应版本资产 `MomoPilot-vX.Y.Z.sh`，核对 SHA256 后上传到路由器临时目录。首次安装/迁移请通过可信的 SSH 会话执行，不使用 curl | sh。旧版 v1.6.1 迁移示例的 SHA256（不是 v1.7.0 校验值）：

```text
4e80f7b52c4dad734998981e3162504bc2652a21242fc1d7c5a71c0ee53686c3
```

示例（已将 v1.6.1 文件上传至路由器 /tmp）：

```sh
(
  set -eu
  umask 077
  f=/tmp/MomoPilot-v1.6.1.sh
  echo "4e80f7b52c4dad734998981e3162504bc2652a21242fc1d7c5a71c0ee53686c3  $f" | sha256sum -c -
  sh -n "$f"
  mkdir -p /etc/sb
  chmod 700 /etc/sb
  exec 9>/etc/sb/lock
  flock -n 9
  t=$(mktemp /usr/bin/.sb.install.XXXXXX)
  trap 'rm -f "$t"' EXIT
  cp "$f" "$t"
  if [ -e /usr/bin/sb ]; then
    b=$(mktemp /etc/sb/sb.legacy.XXXXXX)
    cp -p /usr/bin/sb "$b"
    chmod 700 "$b"
    echo "旧版备份：$b"
  fi
  chmod 755 "$t"
  mv -f "$t" /usr/bin/sb
  /usr/bin/sb version
)
```

数据目录 `/etc/sb` 保持不变，安装不会重启 Momo。旧 v1.6.0 使用的是原仓库地址，必须进行一次上述迁移。已使用 v1.6.1 的用户可通过 `sb self-check` 和 `sb self-update` 手动确认更新至正式版本。首次安装 v1.7.0 应使用对应 Release 的脚本与 SHA256 文件，不使用上方旧版校验值。

## 使用

```sh
sb                         # 中文交互菜单
sb health                  # 只读体检
sb health detail           # 详细检查
sb errors all              # 5m / 1h / 24h 现存日志
sb subscription-check      # 下载候选并预检，不应用
sb baseline-show           # 显示持久基准
sb baseline-set current    # 明确确认后建立基准
sb update                  # 安全应用候选订阅
sb kernel-update           # 官方内核升级
sb kernel-emergency        # 紧急离线回滚
sb self-check              # 查询正式版本
sb self-update             # 确认后更新工具
sb self-rollback           # 恢复本地自更新备份
sb help
```

已知缺失节点时应从完整的历史备份建立持久基准（`sb baseline-set 备份名称`），不要用已缩减的配置降低基准。基准仅依据节点命名前缀识别机场；异常缩减不会自动放行。日志统计只覆盖保留的日志，单次探测成功不代表所有节点可用。

## 安全边界

- 工具以 root 运行，正式 Release 资产的 SHA256 来自同一 GitHub 仓库，并非独立签名；请信任发布者。
- 不上传真实订阅、配置、API 密钥或日志到此仓库。不要将含秘密的原始日志粘贴到公开 Issue。
- LuCI 与原生 Momo 定时任务不共享 sb 的互斥锁，维护时不要并行操作。
- 先在备用设备验收，之后部署生产设备。断电、软件包数据库损坏、外部并发修改及所有节点失效等场景不保证自动恢复。

## 发布流程

通过 Actions 中的 Release workflow 手动选择 main 分支和目标版本；源码版本必须与发布版本一致。工作流进行 Shell 语法检查，生成版本化脚本与 SHA256 文件；已有 Release 不覆盖。首发通过显式 release 提交触发。未开启路由器无人值守自更新。

详见 [CHANGELOG.md](CHANGELOG.md)。

## v1.7.0 对称回程模块

参见 [对称回程模块文档](docs/return-module.md)。当前默认只读；可生成候选服务包，备用设备全新安装候选需明确确认且未实机验证。支持显式无损登记既有 V3、快照、管理测试设备持久脚本、保留配置与解除登记；禁止覆盖既有 V3，全新安装及受管脚本生命周期写操作仍为实验功能。既有 V3 的识别、登记、备份、保留名单配置及工具升级已在 ImmortalWrt 实机验证。
