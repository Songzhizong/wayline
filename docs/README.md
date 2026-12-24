# Wayline 文档

首次开发先读[项目上下文](project-context.md)和[工程结构](project-structure.md)。开发约定见 [AGENTS.md](../AGENTS.md)，安装和使用简介见[中文](../README.zh-CN.md)及[英文](../README.md)说明。

## 按任务查阅

| 需要了解 | 主要文档 | 相关入口 |
| --- | --- | --- |
| 产品边界、分流顺序和权限 | [整体架构](architecture.md) | [两层分流](architecture.md#两层分流) |
| 订阅、本地配置、个人代理和规则 | [配置与代理](configuration-and-proxies.md) | [资源编辑](configuration-and-proxies.md#资源编辑与更新) · [连接诊断](configuration-and-proxies.md#连接诊断) |
| 内核启停、端口、配置应用和测速 | [本地代理](local-runtime.md) | [内核集成与适配依据](mihomo-native-integration.md) |
| 系统代理、授权、卸载与恢复 | [系统代理与 Helper](system-proxy.md) | [独立应急恢复](system-proxy.md#独立应急恢复) |
| 解析策略、分域和查询记录 | [DNS 管理](dns.md) | [诊断详情](dns.md#诊断详情) |
| 偏好、认证、启动策略与日志 | [设置中心](settings-center.md) | [异常恢复](settings-center.md#异常恢复与退出保护) |
| 构建、签名、本地化与数据目录 | [开发指南](development.md) | [应用验收清单](acceptance.md) · [运行测试](../Tests/Runtime/README.md) |
| 打包、安装与在线更新 | [分发说明](distribution.md) | [Helper 升级核对](distribution.md#helper-升级核对) |
| 原生界面与组件复用 | [界面规范](wayline-ui.md) | [组件约定](wayline-components.md) · [品牌资源](../Design/Brand/README.md) |
| 实验条件、历史故障与实机结果 | [研究记录](research/README.md) | [独立实验](../Experiments/README.md) · [样例约定](../Fixtures/README.md) |

## 维护分工

项目上下文只记录现状、限制和关键决策。模块归属写入工程结构，设计理由写入架构，具体行为由对应专题维护。可重复执行的检查放在开发指南、验收清单或专题的验收入口。带版本、机器和环境限制的结果保留在研究记录中，复测时注明适用范围。

## 设计稿索引

[设计稿目录](design/)按[设计稿管理约定](../AGENTS.md#设计稿管理)维护。采纳设计稿不代表功能已上线。

- 概览与菜单栏包括[概览](design/overview.jpg)、[运行状态](design/overview-status.jpg)、[出口 IP](design/overview-ip-detail.jpg)和[菜单栏](design/menubar.jpg)。
- 配置包括[配置页](design/subscriptions.jpg)、[空状态](design/subscriptions-empty.jpg)和[订阅编辑](design/subscription-editor.jpg)。
- 代理包括[代理页](design/proxies.jpg)、[节点](design/nodes.jpg)、[网格参考](design/proxy-grid-reference.jpg)、[成员管理](design/member-management.jpg)、[响应式布局](design/member-management-responsive.jpg)、[服务器](design/proxy-servers.jpg)、[代理链列表](design/proxy-chains.jpg)和[代理链编辑](design/proxy-chain.jpg)。
- 个人规则包括[规则列表](design/rules-list.jpg)和[规则编辑](design/personal-rule-editor.jpg)。
- DNS 页面和编辑器
  - 从侧边栏「管理」进入 [DNS 概览](design/dns-overview.jpg)，可切换至[服务器](design/dns-servers.jpg)、[分域规则](design/dns-rules.jpg)、[Hosts](design/dns-hosts.jpg)和[查询记录](design/dns-queries.jpg)，顶栏提供[诊断弹窗](design/dns-diagnostics.jpg)。
  - 编辑器分别用于[解析策略](design/dns-policy-editor.jpg)、[服务器](design/dns-server-editor.jpg)、[分域规则](design/dns-rule-editor.jpg)、[Hosts 映射](design/dns-hosts-editor.jpg)和[查询出口](design/dns-outlet-picker.jpg)。
  - 高级设置包含[保护与解析](design/dns-advanced-protection.jpg)、[VPN 与局域网](design/dns-advanced-vpn.jpg)、[缓存与记录](design/dns-advanced-cache.jpg)和 [TUN 与 Fake-IP](design/dns-advanced-tun.jpg)。
