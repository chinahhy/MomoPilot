# v1.7.0 开发候选：对称回程模块

本阶段提供只读诊断、计划生成、既有 V3 组件识别、体检集成、私有候选包生成和受保护的备用设备全新安装候选。不发布正式版本。默认只读；新安装、更新及受管卸载要求 --test-device 并交互确认。登记及备份不改变网络规则。源码使用目标版本 1.7.0，正式 Release 尚未发布。

## 用法（开发分支）
- `sb return doctor`：读取单 LAN 默认路由、IPv4、邻居表、Momo core-only/TUN auto_redirect 状态，展示初步识别结果。
- `sb return plan`：输出规则和策略路由预览；不执行。
- `sb return compare`：精确比对完整规则（支持已验证的 nftables 1.0.x 与 1.1.6 显示差异）。
- `sb return status`：只读检查已有 V3 持久化文件、开机状态、规则一致性、路由及标记路径。
- `sb return stats`：显示现有规则计数。
- `sb return bundle`：在 /tmp 生成规则、rc.common 服务和 hotplug 脚本，不安装。
- `sb return install --test-device`：仅备用设备全新安装候选；拒绝覆盖现有 V3，需交互确认；失败尽量撤销本次变更。尚未实机测试，勿用于生产。
- `sb return adopt`：经确认后对精确匹配 V3 的既有服务进行无损登记；只备份并新增 SHA256 所有权记录，原脚本和 live 规则保持不变。
- `sb return backup` / `sb return backups`：受管组件快照及列表，备份留在 /etc/sb/return/backups。
- `sb return update --test-device`：仅全新安装且已受管的测试设备，备份后更新持久脚本，不重启、不更新 live 规则。
- `sb return rollback NAME`：仅全新安装的受管组件，且历史规则与当前配置完全一致时恢复持久脚本。
- `sb return preserve`：明确确认后向 /etc/sysupgrade.conf 补充保留路径，不删除已有条目。
- `sb return uninstall`：既有 V3 只解除登记，不停服务；全新安装受管测试设备需 --test-device 才能停止并卸载。
- `sb health`：发现可选回程组件后抽查，不存在则不视为故障。

## 限制
- 仅面向 OpenWrt/ImmortalWrt + Momo 仅核心模式 + sing-box TUN auto_route/auto_redirect 的单 IPv4 LAN（/16 至 /29）场景。
- 只允许候选 IPv4 TCP/443；不调整 UDP、QUIC、IPv6、DNS 或爱快。
- 不把邻居表或静态规则匹配当作真实拓扑证明；不凭空确认无标记冲突或支持其他代理模式。
- 已有 V3 只读识别或显式无损登记；禁止自动替换其原脚本。所有权记录变动后拒绝更新/卸载；单文件更新采用临时文件重命名，不承诺跨文件断电原子性。
- 现有生产环境 V3 已实机验收（规则、策略路由、重启恢复）；候选脚本已通过临时运行的规则精确比对、无损登记和备份验收。尚未替换正式 sb。
- 全新安装、受管脚本更新/回滚、停止卸载及 sysupgrade 保留仍待真实路由器验收；固件升级可能移除依赖和启动链接。没有备用设备时只验收现有 V3 的只读识别与无损登记，不宣称全新安装已实测。

## 后续验收
1. 先以只读命令检查现有 V3 及备用设备，验证网关、MAC、LAN 网段与真实转发路径。
2. 新安装与现有服务接管分别设计，具备锁、所有权校验、最小修改、失败恢复以及固件升级文件保留。
3. 在备用设备验证真实 SYN/SYN-ACK、无标记流量、直接连接、冲突场景、幂等启动、hotplug 和重启。
4. 所有写入操作要求确认；不自动迁移生产设备。

## 自动化验收

CI 包括 dash、BusyBox ash、解析/所有权/校验和夹具，以及隔离 Linux 网络命名空间中的真实 nftables 和策略路由启动、幂等、停止、冲突拒绝、故障注入与回滚测试。命名空间不是实际 Momo/iKuai 拓扑，不能代替真实转发、固件升级与断电测试。
