# Wayline 文档

首次开发先读[项目上下文](project-context.md)和[工程结构](project-structure.md)。开发约定见 [AGENTS.md](../AGENTS.md)，安装和使用简介见[中文](../README.zh-CN.md)及[英文](../README.md)说明。

## 按任务查阅

| 需要了解 | 主要文档 | 相关入口 |
| --- | --- | --- |
| 产品边界、分流顺序和权限 | [整体架构](architecture.md) | [两层分流](architecture.md#两层分流) |
| 查看需求和版本进度 | [需求总目录](requirements/README.md) | [版本规划](requirements/README.md#版本规划) · [需求池](requirements/README.md#需求池) · [历史归档](requirements/README.md#历史归档) |
| 独立指定出口、转发服务或并行运行多套分流 | [独立代理端口](requirements/independent-proxy-ports.md) | [通用端口转发](requirements/port-forwarding.md) · [多 Profile 并行运行](requirements/multi-profile.md) |
| 订阅、本地配置、个人代理和规则 | [配置与代理](configuration-and-proxies.md) | [资源编辑](configuration-and-proxies.md#资源编辑与更新) · [连接诊断](configuration-and-proxies.md#连接诊断) |
| 从来源追踪流量、网站、服务与出口 | [网络分析中心](requirements/network-analysis.md) | [记录与清理](settings-center.md#网络分析记录) · [统计口径](requirements/network-analysis.md#统计口径) · [0.4.0 验收范围](requirements/archive/0.4.0/README.md) |
| 核对原应用新连接命中的规则和实际出口 | [分流验证](configuration-and-proxies.md#分流验证) | [判断依据](requirements/routing-verification.md#三类证据) · [版本集成验收](requirements/routing-verification.md#版本集成验收) |
| 0.3.0 分流规则存储与升级 | [分流规则配置文件设计](requirements/routing-rules.md)（v3 存储与迁移已实现） | [目标地址与服务](requirements/routing-rules.md#目标地址与服务) · [备份与恢复](requirements/routing-rules.md#备份与恢复) |
| 按服务分流、浏览地址和独立更新服务数据 | [服务库需求与设计](requirements/service-library.md) · [首包发布与验收](research/service-library-validation.md) | [服务库弹窗](design/rules-service-library.jpg) · [多服务规则编辑器](design/rules-service-editor.jpg) |
| 比较同一服务在不同订阅中的出口，选择分流范围 | [服务选线需求与验收](requirements/archive/0.3.0/service-selection.md) | [临时出口回环原型](research/service-selection-prototype.md) · [分流验证](requirements/routing-verification.md) |
| 内核启停、端口、配置应用和测速 | [本地代理](local-runtime.md) | [内核集成与适配依据](mihomo-native-integration.md) · [第二轮集成精简计划与三个批次](requirements/archive/0.4.0/mihomo-integration-simplification-plan.md#三个执行批次) · [第一轮集成计划](requirements/mihomo-integration-plan.md) |
| 系统代理、授权、卸载与恢复 | [系统代理与 Helper](system-proxy.md) | [独立应急恢复](system-proxy.md#独立应急恢复) |
| TUN 开发阶段与验收条件 | [TUN 模式开发计划](tun-plan.md) | [网络实验](research/macos-network.md) |
| 解析策略、分域和查询记录 | [DNS 管理](dns.md) | [DNS 保护与 TUN 统一方案](dns.md#dns-保护与-tun-统一方案) · [诊断详情](dns.md#诊断详情) |
| 偏好、认证、启动策略与日志 | [设置中心](settings-center.md) | [异常恢复](settings-center.md#异常恢复与退出保护) |
| 构建、签名、本地化与数据目录 | [开发指南](development.md) | [应用验收清单](acceptance.md) · [运行测试](../Tests/Runtime/README.md) |
| 打包、安装与在线更新 | [分发说明](distribution.md) | [Helper 升级核对](distribution.md#helper-升级核对) |
| 原生界面与组件复用 | [界面规范](wayline-ui.md) | [组件约定](wayline-components.md) · [品牌资源](../Design/Brand/README.md) |
| 实验条件、历史故障与实机结果 | [研究记录](research/README.md) | [独立实验](../Experiments/README.md) · [样例约定](../Fixtures/README.md) |

## 维护分工

同一事实只在一处详细维护，导航和摘要用相对链接指向正文。按读者需要选择位置。

| 读者要解决的问题 | 维护位置 |
| --- | --- |
| 如何安装、使用，有什么限制 | 中英文项目 README。避免依赖仓库内部讨论和本机环境 |
| 项目当前能做什么，还有哪些关键限制 | [项目上下文](project-context.md)保留项目级结论，具体行为在上表对应专题维护 |
| 下一步做什么、新需求有哪些取舍 | [需求总目录](requirements/README.md)按[需求管理约定](../AGENTS.md#需求管理)维护。具体设计与验收条件按专题记录，当前行为查对应使用说明 |
| 到哪里改，为什么这样设计 | [工程结构](project-structure.md)记录模块归属，[架构](architecture.md)解释职责边界和关键取舍 |
| 如何复现和验证 | [开发指南](development.md)记录环境与命令，[验收清单](acceptance.md)记录可重复场景。一次性结果放[研究记录](research/README.md)，注明版本、环境和未覆盖范围 |
| AI 如何协作 | [全局约定](../AGENTS.md)规定工作边界和默认做法，[项目 Skill](../AGENTS.md#项目-skill-匹配)提供专项判断和操作。检查方式见[规则校验](development.md#规则校验) |

局部修正沿用原文结构，只修正失效事实和受影响的引用。行为、架构、决策或限制发生长期变化时，先核对现有说明，只补缺口。项目级结论变化才更新项目上下文。任务交接、聊天过程和本轮测试明细无需写入长期说明。

迁移或合并前确认仍有价值的内容已由目标文档承接，更新引用。历史结果只说明当时条件，当前状态以代码和有效专题为准。

## 设计稿索引

[设计稿目录](design/)按[设计稿管理约定](../AGENTS.md#设计稿管理)维护。采纳设计稿不代表功能已上线。

- [首次使用引导](design/first-run.jpg)展示添加配置和选择接入方式两个步骤。
- [系统服务授权弹框](design/service-access.jpg)展示安装前的权限说明和授权后的操作。
- [README 首图](design/readme-hero.png)采用 MacBook 内左侧概览与右侧展开的快捷菜单，正文截图沿用同一套壁纸。
- 公共控件以[基础组件规范](design/basic-components.jpg)为准，所有协议的服务器表单沿用[添加代理服务器](design/proxy-server-editor.jpg)的层级和布局。
- [字段校验气泡](design/field-validation.jpg)仅用于输入错误的定位和浮层形式。实际错误外环与气泡用色按[反馈规范](wayline-ui.md#布局与交互)收敛。
- [全局搜索框](design/global-search.jpg)保留玻璃胶囊外观。[早期结果稿](design/global-search-results.jpg)仅供图标和内容参考，焦点外环和侧栏内列表见[搜索框](wayline-ui.md#搜索框)。
- [主侧边栏图标](design/sidebar-icons.jpg)仅采用 C 方案的彩色圆角底板，选中时保留图标原色。
- [侧栏更新按钮](design/sidebar-update.jpg)在设置行右侧依次显示下载、进度和重启安装。
- [设置分类导航](design/settings-navigation.jpg)采用中间栏的彩色图标方案，实际底板为 18 pt。
- [设置分组标题](design/settings-sections.jpg)采用 B 方案。右侧图标使用 22 pt 多彩浅色底板，同类功能跨页面使用相同配色。
- [概览流量分流卡片](design/overview-routing.png)仅采用流量分流卡片的规则、菜单展开和全局状态，保留原有卡片尺寸比例和网络接入图标。
- 概览与菜单栏包括[概览（运行中、多配置）](design/overview.jpg)、[网络接入图标](design/overview-network.jpg)（原 B 方案，现用下方网络与安全图标）、[概览单配置](design/overview-single.jpg)、[运行状态（接入方式与电源光晕）](design/overview-status.jpg)、[服务可用性与选线](design/overview-services.jpg)、[检测服务图标选择](design/overview-service-icons.jpg)、[出口 IP](design/overview-ip-detail.jpg)、[菜单栏](design/menubar.jpg)和[菜单栏 DNS 开关](design/menubar-dns.jpg)。另见[开发版 Dock 与菜单栏图标](design/development-icon.jpg)和[安全帽造型](design/menubar-development.jpg)（仅采用 B 方案）。
- [网络分析中心](requirements/network-analysis.md)的[隔离回归记录](acceptance.md#031-整体回归记录)与[发布验收记录](requirements/archive/0.4.0/README.md)分开维护。查看[关闭状态介绍页](design/network-analysis-welcome.jpg)。按顶部标签顺序查看[总览](design/network-analysis-overview.jpg)、[来源档案](design/network-analysis-source.jpg)（[原应用档案](design/network-analysis-apps.jpg)）、[网站分析](design/network-analysis-websites.jpg)、[服务分析](design/network-analysis-services.jpg)和[出口分析](design/network-analysis-exits.jpg)。总览采用卡片布局，应用、网站、服务和出口采用通栏列表与详情分栏布局。五页的流量趋势统一以[双向曲线与柱状图](design/network-analysis-trend.jpg)为准。
- 分流规则、规则组、代理出口、当前分流路径、服务选线、验证分流图标依次采用 B、A、A、C、B、A。场景见[深色](design/routing-proxy-icons-dark.png)和[浅色](design/routing-proxy-icons-light.png)，放大图见[深色细节](design/routing-proxy-icons-detail-dark.png)和[浅色细节](design/routing-proxy-icons-detail-light.png)。
- 系统代理、本地代理、DNS 服务器、端口、安全盾牌、认证钥匙图标依次采用 A、C、A、A、B、A。场景见[深色](design/network-security-icons-dark.png)和[浅色](design/network-security-icons-light.png)，放大图见[深色细节](design/network-security-icons-detail-dark.png)和[浅色细节](design/network-security-icons-detail-light.png)。
- 流量、活跃来源、连接、网络分析、历史记录、诊断、日志图标依次采用 A、B、A、B、A、A、B。场景见[深色](design/statistics-diagnostics-icons-dark.png)和[浅色](design/statistics-diagnostics-icons-light.png)，放大图见[深色细节](design/statistics-diagnostics-icons-detail-dark.png)和[浅色细节](design/statistics-diagnostics-icons-detail-light.png)。
- 在线订阅、本地配置、配置来源、代理集合、规则集合、YAML 图标依次采用 A、A、B、A、B、A。场景见[深色](design/configuration-icons-dark.png)和[浅色](design/configuration-icons-light.png)，放大图见[深色细节](design/configuration-icons-detail-dark.png)和[浅色细节](design/configuration-icons-detail-light.png)。
- 通用服务、地球、网络、云、办公楼图标依次采用 A、A、A、B、B。场景见[深色](design/service-icons-dark.png)和[浅色](design/service-icons-light.png)，放大图见[深色细节](design/service-icons-detail-dark.png)和[浅色细节](design/service-icons-detail-light.png)。
- 策略组、直连、拒绝、跟随其他流量图标依次采用 B、A、A、C。场景见[深色](design/routing-icons-dark.png)和[浅色](design/routing-icons-light.png)，放大图见[深色细节](design/routing-icons-detail-dark.png)和[浅色细节](design/routing-icons-detail-light.png)。
- [进程来源图标](design/connection-sources.png)采用 CBAC，依次为未知进程、终端进程、内核和通用应用。
- [连接来源](design/connections-source.jpg)采用来源列、局域网 IP 分组与来源 IP 搜索。[局域网来源图标](design/lan-source.jpg)仅采用 B 方案（显示器与手机），连接、概览和网络分析共用。
- [拨号异常](design/connections-dial-issues.jpg)采用连接页第三个页签、结果筛选、异常列表和右侧详情。
- [连接列表详细模式](design/connections.jpg)展示应用名旁的连接数、无常驻底色的分组行和缩进的双行明细。另见[规则操作入口](design/connections-rule-menu.jpg)、[从连接创建规则](design/connections-create-rule.jpg)、[加入已有规则](design/connections-add-to-rule.jpg)和[拦截目标](design/connections-block-target.jpg)。
- 旧版配置来源包括[顶栏操作](design/subscriptions-toolbar.jpg)、[单配置通栏](design/subscriptions-single.jpg)、[多配置网格与当前配置高亮](design/subscriptions.jpg)、[配置资源页](design/subscription-resources.jpg)、[空状态](design/subscriptions-empty.jpg)和[订阅编辑](design/subscription-editor.jpg)。
- 新版[订阅管理](requirements/subscriptions.md)已实现主页面、五类原始资源的只读详情与引用跳转、旧数据管理、更新差异、个人影响分析、本地导入预览、删除影响预览、替换预览、版本恢复、节点健康度、完整检测快照和用量与到期提醒。下列设计稿同时包含仍待实现的场景。
  - 布局与状态包括[多订阅概览、切换与地区摘要](design/subscriptions-overview.jpg)、[订阅列表圆环与悬停状态](design/subscriptions-list.jpg)（实现省略行内刷新）、[单份本地订阅](design/subscriptions-local-overview.jpg)、[空状态](design/subscriptions-welcome.jpg)、[窄窗口](design/subscriptions-compact.jpg)、[切换与更多菜单](design/subscriptions-menu.jpg)、[更新失败](design/subscriptions-update-failure.jpg)和[历史检测与部分结果](design/subscriptions-health-snapshot.jpg)。
  - 日常管理包括[添加在线订阅](design/subscriptions-add.jpg)、[导入文件](design/subscriptions-import.jpg)、[重命名](design/subscriptions-rename.jpg)、[自动更新与提醒](design/subscriptions-settings.jpg)和[流量明细与更新菜单](design/subscriptions-usage.jpg)。
  - 来源变更包括[旧版换址表单](design/subscriptions-replace.jpg)（已由订阅设置取代）、[在线替换预览](design/subscriptions-replace-online-preview.jpg)、[本地替换预览](design/subscriptions-replace-preview.jpg)和[删除确认](design/subscriptions-delete.jpg)。已有数据另见[旧版本地配置](design/subscriptions-legacy-local.jpg)、[覆写管理](design/subscriptions-legacy.jpg)和[重名冲突](design/subscriptions-legacy-conflict.jpg)。
  - 订阅内容包括[节点列表](design/subscriptions-nodes.jpg)、[地区分组与批量检测](design/subscriptions-node-testing.jpg)、[节点详情](design/subscriptions-node-detail.jpg)、[策略组列表](design/subscriptions-groups.jpg)、[成员](design/subscriptions-group-detail.jpg)和[策略组引用](design/subscriptions-group-references.jpg)。
  - 集合与规则包括[代理集合列表](design/subscriptions-proxy-providers.jpg)、[集合详情](design/subscriptions-proxy-provider-detail.jpg)、[集合引用](design/subscriptions-proxy-provider-references.jpg)、[规则列表](design/subscriptions-rules.jpg)、[规则详情](design/subscriptions-rule-detail.jpg)、[规则集列表](design/subscriptions-rule-providers.jpg)、[规则集详情](design/subscriptions-rule-provider-detail.jpg)和[规则集引用](design/subscriptions-rule-provider-references.jpg)。另见[资源 YAML](design/subscriptions-resource-yaml.jpg)和[原始 YAML](design/subscriptions-yaml.jpg)。
  - 更新记录包括[列表](design/subscriptions-history.jpg)、[原位展开](design/subscriptions-history-expanded.jpg)、[资源变更](design/subscriptions-changes.jpg)、[字段对比](design/subscriptions-change-detail.jpg)和[脱敏配置差异](design/subscriptions-change-yaml.jpg)。
  - 影响与恢复包括[个人影响列表](design/subscriptions-impacts.jpg)、[引用路径与修复](design/subscriptions-impact-detail.jpg)、[恢复上一版本](design/subscriptions-restore.jpg)和[恢复受阻](design/subscriptions-restore-blocked.jpg)。
- [服务选线](requirements/archive/0.3.0/service-selection.md)已采纳十个场景，运行边界见[服务选线](local-runtime.md#服务选线)。
  - 核心流程包括[候选出口选择](design/service-selection.jpg)、[检测结果对比](design/service-selection-results.jpg)和[组成员独立启用](design/service-selection-apply.jpg)。最快响应只在符合预期的候选中比较。
  - 检测状态包括[检测进行中](design/service-selection-running.jpg)、[检测详情](design/service-selection-detail.jpg)和[全部检测异常](design/service-selection-failed.jpg)。
  - 选择与适配包括[检测目标设置](design/service-selection-target.jpg)（可搜索、单选）、[批量加入与筛选](design/service-selection-batch.jpg)、[切换策略组确认](design/service-selection-switch.jpg)和[窄窗口](design/service-selection-compact.jpg)。
- 代理顶栏的[默认代理模式菜单](design/proxies-mode.png)展示收起与展开状态，分栏和节点内容仍沿用原设计。
- 代理分栏以[当前配置](design/proxies-current.jpg)和[我的代理](design/proxies-personal.jpg)为准。[按服务测速](design/proxies-service.jpg)已实现，验收见[需求 56](requirements/proxy-service-test.md)。其他局部参照包括[个人策略组编辑器](design/proxy-group-editor.jpg)、[代理页测速结果](design/proxies.jpg)、[节点](design/nodes.jpg)、[最近使用](design/node-history.jpg)（采用历史入口与浮层，移除组星标与组搜索）、[网格参考](design/proxy-grid-reference.jpg)、[成员管理](design/member-management.jpg)、[响应式布局](design/member-management-responsive.jpg)和[服务器](design/proxy-servers.jpg)。
  - [服务器地区图标](design/proxy-server-regions.jpg)仅采用 B 方案的局域网服务器和未知地区地球，减弱阴影。
  - 代理链包括[列表](design/proxy-chains.jpg)、第三版编辑器（[指定节点](design/proxy-chain-node.jpg)、[指定策略组](design/proxy-chain-group.jpg)、[故障转移](design/proxy-chain-fallback.jpg)、[自动选择](design/proxy-chain-automatic.jpg)，两处「测速已选」均用无边框蓝色按钮）、[中转图标叠放](design/proxy-chain-relays.jpg)、[本机图标](design/proxy-chain-local.jpg)（仅采用 C2 白猫）和[测速目标图标](design/proxy-chain-target.jpg)（仅采用 A 品牌图标和 C 彩色速度表）。
- 分流规则管理采用 Frost V3 设计。下列稿件展示目标交互，当前功能见[分流规则与默认分流](configuration-and-proxies.md#分流规则与默认分流)。局部稿仅约束对应控件，主侧边栏沿用现有导航。
  - **主页面**　[规则列表与成员详情](design/rules-list.jpg)、[规则组详情](design/rules-group-detail.jpg)、[搜索与筛选](design/rules-search.jpg)、[无订阅首次使用](design/rules-first-use.jpg)、[窄窗口列表](design/rules-compact.jpg)。
  - **规则编辑**　[新建规则](design/personal-rule-editor.jpg)、[运行中的应用多选](design/rules-app-picker.jpg)、[应用与进程条件](design/rules-app-conditions.jpg)、[域名匹配范围](design/rules-address-scope.jpg)、[地址列表与行内编辑](design/rules-address-list.jpg)、[批量输入](design/rules-address-batch.jpg)、[展开编辑](design/rules-address-expanded.jpg)、[多服务排除与端口协议](design/rules-service-editor.jpg)、[匹配预览](design/rules-match-preview.jpg)、[移除应用限制](design/rules-scope-expansion.jpg)。
  - **连接操作**　[匹配范围菜单](design/connections-rule-scope.jpg)、[从连接创建服务规则](design/connections-create-rule.jpg)、[追加目标地址](design/connections-add-to-rule.jpg)、[首次限制应用](design/connections-rule-restrict-app.jpg)。
  - **出口选择**　[详情双栏选择器](design/rules-outlet-detail.jpg)、[编辑器内选择页](design/rules-outlet-editor.jpg)、[整组出口变更影响](design/rules-group-exit.jpg)。历史稿：[成员移出后更换出口](design/rules-member-exit.jpg)、[快捷出口菜单](design/rules-exit.jpg)、[多来源出口选择](design/rules-exit-picker.jpg)、[仅有个人代理](design/rules-exit-personal.jpg)。
  - **组与成员**　[服务库批量添加目标](design/rules-service-destination.jpg)、[新建组与追加预置服务](design/rules-group-create.jpg)、[移入停用组](design/rules-group-join.jpg)、[移出停用组](design/rules-group-leave.jpg)、[整组停用](design/rules-group-disabled.jpg)。
  - **优先级**　[完全覆盖与部分重叠](design/rules-coverage.jpg)、[前序规则对照](design/rules-compare.jpg)、[整组排序](design/rules-group-reorder.jpg)。
  - **保存与应用**　[已应用但暂未命中](design/rules-applied.jpg)、[已保存但应用失败](design/rules-apply-failure.jpg)。
  - **验证结果**　[实际命中前序规则](design/rules-verify-mismatch.jpg)、[已命中但出口无法确认](design/rules-verify-unknown-exit.jpg)。
  - [其他流量与选项说明](design/rules-other-traffic.jpg)、[拦截名单](design/rules-blocklist.jpg)和[空名单](design/rules-blocklist-empty.jpg)沿用已有设计。
  - [服务库](design/rules-service-library.jpg)采用双栏弹窗。左侧用品牌图标区分服务，勾选与浏览分开。[右栏详情](design/rules-service-detail.jpg)用「目标地址 / 引用规则」分段切换，默认按匹配类型分组展示地址。
  - [服务规则编辑](requirements/service-library.md#编辑关联服务的规则)中，应用和服务标签优先横排，排除条件仅作用于关联服务。已有成员时「从预置组添加」只追加缺少的服务，保留草稿设置。
  - [规则命中统计](requirements/routing-hits.md)已采纳[方案 B](design/rules-hits.jpg)，次数显示在开关下方，最近命中显示在详情状态行。
  - [分流验证](requirements/routing-verification.md)设计已采纳。实际命中前序规则或出口证据不足时，以上方验证结果稿为准。
    - 从[规则详情入口](design/rules-verify-entry.jpg)打开[准备验证](design/rules-verify-ready.jpg)，可[缩小范围](design/rules-verify-scope.jpg)。开始前区分[前序重叠](design/rules-verify-overlap.jpg)、[规则未应用](design/rules-verify-unapplied.jpg)和[出口失效](design/rules-verify-outlet.jpg)。
    - [观察新连接](design/rules-verify-observing.jpg)后，查看[符合预期与展开明细](design/rules-verify-success.jpg)、[部分符合](design/rules-verify-partial.jpg)或[命中前序规则](design/rules-verify-mismatch.jpg)。可在弹窗内[查看前序规则并返回结果](design/rules-verify-earlier.jpg)。[规则组验证](design/rules-verify-group.jpg)按成员汇总。
    - 分别展示[未观察到连接](design/rules-verify-empty.jpg)、[无法确认命中规则](design/rules-verify-unknown.jpg)和[运行配置变化导致验证中断](design/rules-verify-interrupted.jpg)。
- DNS 页面和编辑器
  - 从侧边栏「管理」进入 [DNS 概览](design/dns-overview.jpg)，查看保护范围、查询趋势与最近异常。可切换至[服务器](design/dns-servers.jpg)（[首次测速与异常状态](design/dns-servers-status.jpg)）、[分域规则](design/dns-rules.jpg)（[首次添加](design/dns-rules-empty.jpg)）、[Hosts](design/dns-hosts.jpg)（[仅系统 Hosts](design/dns-hosts-system.jpg)）和[查询记录](design/dns-queries.jpg)，从顶栏打开 [DNS 诊断弹窗](design/dns-diagnostics.jpg)，按来源对比解析结果和耗时，按唯一 IP 查看可选的 HTTPS 验证结果。
  - 编辑器分别用于[解析策略](design/dns-policy-editor.jpg)、[服务器](design/dns-server-editor.jpg)、[分域规则](design/dns-rule-editor.jpg)、[Hosts 映射](design/dns-hosts-editor.jpg)和[查询出口（来源与类型组合筛选）](design/dns-outlet-picker.jpg)。查询出口第二版已采纳，见[需求 38](requirements/archive/0.4.0/README.md)。
  - 高级设置包含[保护与解析](design/dns-advanced-protection.jpg)、[VPN 与局域网](design/dns-advanced-vpn.jpg)、[缓存与记录](design/dns-advanced-cache.jpg)和 [TUN 与 Fake-IP](design/dns-advanced-tun.jpg)。
