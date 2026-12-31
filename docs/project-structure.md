# 工程结构

Wayline 使用单仓库、单 Xcode 工程、一个本地 Swift Package 和一个独立 Go 工程。主窗口默认显示[系统概览](design/overview.jpg)。侧边栏按「常用」（概览、代理）、「管理」（订阅、分流规则、DNS）和「监测」（连接、网络分析、日志）分组，设置固定在底部。

## 当前目录

| 位置 | 职责 |
| --- | --- |
| Configuration/Services | [服务定义](../Configuration/Services/definitions.json)、按服务与上游分类保存的[审核记录](../Configuration/Services/review.json)。[生成脚本](../Scripts/service_library.py)与[独立工作流](../.github/workflows/service-library.yml)维护数据包，[审核脚本](../Scripts/service_review.py)生成摘要并同步异常 Issue 和建议 PR |
| [Wayline/Resources/Brands](../Wayline/Resources/Brands/) | 本地品牌图标和来源声明。[共享组件](../Wayline/SharedUI/Network/BrandIcon.swift)负责域名匹配、加载和展示，供网站分析、检测、测速、DNS 和分流复用 |
| Wayline/Resources/Routing | 离线服务目录、预置规则组、许可声明和服务更新信任公钥。客户端使用 [ServiceUpdates](../Packages/WaylineKit/Sources/WaylinePersistence/ServiceUpdates.swift) 验签并暂存候选 |
| Configuration/GeoIP | 内置 DB-IP 国家数据库、固定摘要与署名，由 Scripts/embed-core.sh 校验后打包 |
| Configuration/DiskImage | 拖拽安装镜像的双分辨率背景与 Finder 图标布局 |
| Wayline.xcodeproj | macOS 应用 target、Wayline 共享 Scheme、本地包引用。Wayline 文件夹由 Xcode 同步 |
| Wayline/App | 应用入口和依赖组装。AppInstallation 管理首次设置和卸载，ServiceInstaller 执行前台授权的系统服务安装与移除，AppPaths 区分开发和正式数据，Preview 使用内存 |
| Wayline/Platform | macOS 登录项服务、只读网络服务及网卡列表、GitHub 发布版本查询，由 AppEnvironment 注入 |
| Wayline/Navigation | 主窗口、侧边栏、[全局搜索](wayline-ui.md#搜索框)、窗口级选择状态 |
| Wayline/Features/MenuBar | 原生 NSStatusItem 和 NSMenu，使用矢量模板图标，与主窗口共享 AppSession |
| [Wayline/Features/ServiceSelection](../Wayline/Features/ServiceSelection/) | 概览、订阅与规则编辑器共用的选线工作区。代理页按服务测速复用检测会话。SelectionSession 管理内存批次、复测与失效，SelectionAdoption 复用规则草稿、手选和验证入口 |
| Wayline/Features/Overview | 七张概览卡片、Swift Charts 流量图与服务可用性列表。ServiceChecks 调度检测，通过 RuntimeService 使用已核验的内核会话。GlobalRoute 统一解析全局出口，OverviewModel 在应用内共享，通过 SettingsStore 保存选择，概览中排随窗口宽度重排，订阅与配置卡片按来源数量显示详情或列表 |
| Wayline/Features/Connections | 原生连接表格、筛选与分流详情。OverviewModel 共享 ConnectionStore，正式运行从 RuntimeSession 发布连接快照，预览注入 WaylineMock 的 MockConnections，模拟记录仅存于内存 |
| [网络分析](../Wayline/Features/Analysis/) | [总览](../Wayline/Features/Analysis/AnalysisOverview.swift)和应用、网站、服务、出口的[列表](../Wayline/Features/Analysis/AnalysisDirectory.swift)与[详情](../Wayline/Features/Analysis/ApplicationProfile.swift)共用[时间与组合查询](../Wayline/Features/Analysis/AnalysisQuery.swift)。连接行与应用分组可打开应用档案，规则操作复用连接页的草稿与确认流程 |
| [网络统计记录](requirements/network-analysis.md#采集与存储方案) | [TrafficMonitor](../Wayline/App/TrafficMonitor.swift) 从 LocalProxy 的后台采样接收增量，在 [TrafficHistory](../Packages/WaylineKit/Sources/WaylinePersistence/TrafficHistory.swift) 中合并、提交和查询。仅在用户开启后创建独立的 `NetworkHistory/traffic.sqlite`。开发版和正式版各用自己的 AppPaths 根目录，隔离预览仅用内存。统计库与记录偏好不进入配置备份 |
| Wayline/Features/Logs | 会话日志、筛选工具栏和底部详情。AppSession 接收本地事件，正式会话接入内核状态事件和经过凭据过滤的 Mihomo 日志，预览注入模拟连接，WaylineApplication 的 LogJournal 维护有界缓冲和筛选分组，ApplicationLog、LogChanges 和 LogRecord 定义事件、变更分类和历史游标。LogDisk 合并写入并串行调度，WaylinePersistence 的 ApplicationLogs 实现匿名化、轮换和分页回读 |
| Wayline/Features/DNS | [DNS 管理](dns.md)的五个分页、诊断与编辑弹窗。DNSModel 协调 DNSFiles、DNSProcess 和系统服务租约。独立保护使用 WaylineCore 的 `dns` 子命令，TUN 通过私有 Controller 读取和管理主内核内的会话 DNS。 |
| Wayline/Features/Settings | [设置中心](settings-center.md)的八个页面和设置项搜索定位。AppSession 持有本地代理、网络接管和内核编辑器。CaptureEditor 统一校验和保存共用绕过、系统代理与 TUN 参数。AppEnvironment 注入 SettingsFiles |
| Wayline/Features/Subscriptions | 订阅列表、概览、只读内容、更新记录、旧版配置管理和成员编辑器。SubscriptionImportDialog 使用 SubscriptionStore 的预览结果保存已校验的副本。SubscriptionDeletionDialog 使用 SubscriptionRemoval 中的直接引用清单和现有删除保护。SubscriptionOriginal 读取独立的原始快照。SubscriptionConflictDialog 通过 SubscriptionStore 和 SubscriptionFiles 预演改名，复用保存时的合并校验。LegacyAssociations 展示 WaylineApplication 中 LegacySubscription 按引用位置解析的旧版本地关联。WaylineApplication 中的 SubscriptionResources 按资源类型和原始行号索引直接引用，SubscriptionResourceList 负责筛选与分页，SubscriptionResourceDialog 负责详情、同窗跳转与返回。SubscriptionHealth 和 SubscriptionNodeList 复用 NodesViewModel 的实时检测，SubscriptionSnapshot 保存单次完整结果。SubscriptionReminderDialog 管理自动更新与提醒，SubscriptionStore 判断提醒条件，AppInstallation 发送系统通知。SubscriptionDiff 对比原始声明，SubscriptionImpactIndex 追溯有效引用，SubscriptionHistory 和 SubscriptionReviewDialog 展示记录、差异及修复入口。SubscriptionChangeDetail 展示字段与成员变化，SubscriptionFragment 从脱敏记录生成对照片段。SubscriptionReplacementDialog 处理换址、文件替换和恢复确认。SubscriptionDetail 仅用于已有配置和覆写的维护。SubscriptionStore 负责浏览、编辑、更新调度与汇总记录，ConfigurationLinks 保存关联，ConfigurationCatalog 按原始声明计数，按合并结果生成运行预览，WaylinePersistence 中的 SourceOverrides 负责附加、移除与合并，SourceReferences 和 ReferencePatch 负责引用检查与同步。AppEnvironment 注入真实仓库或隔离的预览实现 |
| Wayline/Features/Proxies | 代理页配置切换、策略组分栏及窄窗口选择 |
| Wayline/Features/Rules | 分流规则导航、规则组与成员管理、条件详情、Frost 编辑弹窗与出口选择。PersonalRuleModel 管理规则保存、出口检查与后台覆盖分析，PersonalModel 协调个人资源和规则的一致快照，WaylineDomain 的 PersonalRule 定义匹配条件，WaylineApplication 的 RulePlan 描述分流规则与默认分流 |
| Wayline/Features/Nodes | 当前组成员网格与列表、搜索与筛选、最近使用、详情、[节点延迟测速](local-runtime.md#节点延迟测速)和原节点收藏。正式运行通过 Mihomo 测速，隔离预览使用模拟数据 |
| Wayline/DesignSystem | [主题与界面规范](wayline-ui.md)、窗口磨砂与材质分层、品牌图、按钮、表单、卡片与公共顶栏。Controls 提供[按钮](wayline-ui.md#按钮)、[普通输入框](wayline-ui.md#普通输入框)、[搜索框](wayline-ui.md#搜索框)、分段单选和[下拉选择](wayline-ui.md#下拉选择)，包括组合筛选与可搜索选择。Containers 提供公共顶栏、[卡片容器、标题和表面](wayline-ui.md#卡片)、[列表与表格](wayline-ui.md#列表与表格)和[设置分组、设置行与表单字段](wayline-ui.md#设置分组设置行与表单字段)。Feedback 提供[空状态、加载与错误提示](wayline-ui.md#空状态加载与错误提示)及[状态标签、信息标签、数量徽章和状态圆点](wayline-ui.md#状态标签与徽章)。Dialogs 提供 [Frost 弹窗](wayline-ui.md#frost-弹窗)、自适应布局、标题、底栏与快捷键、提示、分组和表单控件 |
| Wayline/SharedUI | 跨功能业务展示组件。Network 提供节点标识和延迟徽章，Routing 提供出口选择行，Sources 提供配置选择菜单。见[目录分工](wayline-components.md#目录分工) |
| Wayline/Resources、PreviewContent | 原生资源目录和 Xcode 预览入口 |
| Packages/WaylineKit | [包清单](../Packages/WaylineKit/Package.swift)定义九个普通库产品、内部共享模块、系统 libcurl 的 C 适配、供命令行链接的聚合静态库、Helper 可执行目标和 Swift Testing 测试目标 |
| Packages/WaylineKit/Sources/WaylineSystemProxy | 应用侧系统代理客户端，负责设置转换、服务管理、升级核验和 DNS 探测 |
| Packages/WaylineKit/Sources/WaylineNetworkValues | 系统代理和领域层共用的绕过列表解析与 DNS 值类型 |
| Packages/WaylineKit/Sources/WaylineProxyService | 依赖 WaylineNetworkValues，包含原生网络配置、恢复事务、租约、XPC 和安装记录校验 |
| Packages/WaylineKit/Sources/WaylineHelper | SwiftPM 可执行目标，依赖 WaylineProxyService 和 CWaylineTUN，负责签名监听归属核对和独立恢复。[ManagedCore](../Packages/WaylineKit/Sources/WaylineHelper/ManagedCore.swift) 启动、监督并回收受保护目录下的签名 Core。TUNSupervisor 管理准入、租约和恢复。CWaylineTUN 保留历史实验和旧记录恢复。由 Scripts/embed-helper.sh 打包，授权后正式版复制到 /Library/Wayline，开发版独立安装到 /Library/WaylineDev |
| WaylineCore | 固定版本的 mihomo Go Module、离线校验、回环与服务托管运行入口、[原生 TUN Listener](../WaylineCore/tun_session_darwin.go)、开发回归脚本。命令行开发构建默认使用本机架构，可显式构建双架构；正式内核跟随发布包架构，签名后嵌入 Contents/Helpers |
| Configuration | Xcode 基础、调试、发布配置与命令行应用元数据 |
| Scripts、Fixtures | 本地开发命令及跨模块样例约定，含独立的[规则校验](development.md#规则校验) |
| AGENTS.md、.agents/skills | [AI 协作约定](../AGENTS.md)及按任务选用的项目 Skill |
| [Experiments/Network](../Experiments/Network/README.md) | 独立 Swift 包和 GoProbe 模块。只读网络观察、DNS 与出站回环对照 |
| [Experiments/Helper](../Experiments/Helper/README.md) | 独立签名和 XPC 原型。StageC 注册由操作者单独执行 |
| [docs/research](research/README.md) | 脱敏实验记录、失败原因、设计约束及未验证项 |

实验不加入 App、WaylineKit、WaylineCore、共享 Scheme 或默认测试。构建产物、签名材料、快照和现场目标仅留本机。

## 模块依赖

[Package.swift](../Packages/WaylineKit/Package.swift) 定义下列直接依赖。各行省略模块名前缀 `Wayline`，CWaylineHTTP 和 Yams 保留原名。

| 模块 | 直接依赖 |
| --- | --- |
| NetworkValues | 无包内依赖 |
| Domain、ProxyService | 各自仅依赖 NetworkValues |
| SystemProxy | Domain、ProxyService |
| Helper | ProxyService、CWaylineTUN |
| Application | Domain |
| Persistence | Domain、Application、Yams |
| RuntimeAPI | Domain、Application |
| CoreSPI | Domain、Application、RuntimeAPI |
| Runtime、Mock | 各自依赖 Domain、Application、RuntimeAPI、CoreSPI |
| BridgeMihomo | Domain、Application、RuntimeAPI、CoreSPI、CWaylineHTTP、Yams |

系统代理、DNS 和基础 TUN 共用签名 XPC 服务。日常 TUN 经 XPC 申请、续租和撤销，Bridge 通过私有 Controller 在当前托管 Core 内启停原生 Listener。设备由 Mihomo 与 sing-tun 管理。仅 Debug 提供的[单目标验证](../Experiments/TUN/README.md#1d-签名应用单目标验证)、[双目标验证](../Experiments/TUN/README.md#1d-双目标实机验证)和[现有方案验收](../Experiments/TUN/README.md#1d-开发版现有方案验收)由临时 Helper 通过独立的 Unix 套接字向 WaylineCore 交付描述符。签名与打包见[分发说明](distribution.md)。

## 应用装配与数据流

代理页通过 NodesViewModel 调用 NodeService。应用层声明 FavoriteRepository 与 ProxyEngine。JSONFavorites 负责版本化文件和原子写入，MemoryFavorites 只供预览和测试，MockEngine 提供固定延迟。收藏按节点 ID 保存，日常节点由配置静态预览与个人库提供，纯样例预览仍可使用模拟组。筛选随窗口和当前组变化，选择与历史由共享会话按配置和组 ID 保存，个人组跨配置共享。跨功能跳转由 Navigation 协调。

WaylineApplication 中的 ConfigurationComposer 复用 ConfigurationCatalog 的组预览、GlobalRoute 和 RulePlan。ConfigurationRules 按当前配置版本绑定规则位置、目标和规则集，EffectiveConfiguration 分开保存有效成员与依赖。OverviewModel 在后台刷新组合，丢弃过期结果，向主窗口和菜单栏发布诊断。

AppEnvironment 在装配时注入 MihomoBridge。LocalProxy 使用 WaylineRuntimeAPI 的 RuntimeService，设置和规则编辑器从 CoreDefinition 取得内核描述与规则预览。RuntimeSession 使用 WaylineCoreSPI 的 CoreBridge。WaylineMock 中的 MockBridge 用于隔离测试。模拟界面继续使用 MockEngine 和随应用提供的离线规则预览。

WaylineBridgeMihomo 中的 MihomoCompiler 只处理不可变输入。CoreChecker 通过标准输入将候选配置送往独立的 WaylineCore 校验进程。见[运行配置离线校验](development.md#运行配置离线校验)。

SubscriptionStore 依赖 SubscriptionRepository。WaylinePersistence 的 SubscriptionFiles 负责版本化记录、链接和明文缓存，SubscriptionHTTP 负责下载和 Yams 基础校验。AppSession 在应用运行期间调度更新。

## 窗口与缓存

- [主侧边栏](../Wayline/Navigation/MainSidebar.swift)常驻，可拖动系统分隔线调宽，不支持折叠。原生单选列表与底部设置入口共用当前页面，⌘, 也可打开设置。
- [主窗口](../Wayline/Navigation/MainWindow.swift)按需创建页面。仅在概览与代理之间直接切换时保留上一页，最多保留 30 秒。切往其他页面、切换到其他应用、关窗或收到内存压力通知时释放隐藏页。概览隐藏时暂停流量图和出口检测，主窗口完全被遮挡时暂停流量图时钟。
- Dock 与菜单栏复用仍挂载的原生窗口。重新激活时异步读取登录项，设置页在后台枚举网络接口和服务，规则页在后台复查应用路径。窗口集中解析主题，概览按序列绘制实时流量图。
- 静默启动按需创建设置编辑器和局域网地址模型。状态栏仅在运行且显示网速时定时采样，展开策略组时构建成员菜单，收起主菜单后释放菜单项。
- [配置目录](../Packages/WaylineKit/Sources/WaylinePersistence/SubscriptionFiles.swift)首次成功校验后按配置写入可重建的 `catalog.json`，供概览、状态栏与个人代理引用复用。绑定来源版本、配置及覆写摘要、来源类型与显示名，失效时重新解析。修改目录语义或校验规则时需升级索引格式。索引不进入备份。
- [主窗口关闭](../Wayline/Platform/MacPanel.swift)后卸载连接表格和概览中实时流量、流量分流、最近连接的内容。后台采样、历史归档和规则验证继续运行。连接页保留筛选、暂停状态和仍有效的选择，重开时恢复滚动位置。其余概览卡片保留 30 秒，超时或关窗期间收到内存压力通知时卸载。导航、设置草稿和菜单栏服务继续保留。
- 后台目录与个人代理引用读取不保留编辑用原始快照。关窗 30 秒后或系统内存压力升高时清理可重建的配置缓存。
- [RuntimeSession](../Packages/WaylineKit/Sources/WaylineRuntime/RuntimeSession.swift) 按连接 ID 更新累计流量和速率，沿用首次观察到的连接归属。已有连接保持开始时间降序，新增连接时重新排序，连接增减时更新位置索引。

## 工程维护

新增公开库时检查 SwiftPM 产品、Xcode 链接依赖与 WaylineStandalone 聚合产品。包测试、应用验收和独立内核验证入口见[开发指南](development.md)。
