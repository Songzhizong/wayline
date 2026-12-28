# Wayline 组件开发规范

适用于主应用内的 SwiftUI 组件和 AppKit 适配。**从当前页面的实际需求出发，先找实现，再决定复用、升级或新增。** 视觉、尺寸和系统交互遵循[界面规范](wayline-ui.md)，当前目录以[工程结构](project-structure.md)为准。这里规定组件的归属、接口和变更方式。

## 如何选择实现

先描述用户要做的事、谁持有状态、哪些行为必须保留。查[常用入口](#常用入口)，再按控件名、交互文案或系统图标搜索整个 `Wayline/`。读定义和调用点，包括功能目录中的局部实现。比较行为时要看焦点、键盘、禁用、提交时机和窄窗口表现。

| 遇到的情况 | 做法 |
| --- | --- |
| 原生控件或现有组件已满足需求 | 直接复用。仅需调整外部间距、宽度或排列时，由父容器处理 |
| 只有视觉不同 | 先检查主题和已有样式。相同交互优先用 SwiftUI 的 Style 或 ViewModifier，避免复制控件 |
| 差异只属于当前页面 | 在页面组合现有组件，把专用文案、附件、快捷键或操作留在调用处 |
| 现有组件有缺陷，或缺少可复用能力 | 升级原组件。共性缺陷在共同实现处修复，可选差异通过有意义的参数或内容闭包表达 |
| 没有合适实现，或行为本质不同 | 按下表选择最小合适范围。能明确说出通用职责就可直接新增，否则先在功能内实现，出现实际共性时再提取 |

**搜索框示例。** [规则页](../Wayline/Features/Rules/RulesView.swift)和[日志页](../Wayline/Features/Logs/LogsView.swift)给 `WaylineSearchField` 传入提示文字、查询绑定和 `focus` 供页面的 ⌘F 快捷键聚焦。[设置页](../Wayline/Features/Settings/SettingsPage.swift)通过 `ResultNavigation` 处理结果选择、定位和浮层开合。公共组件负责输入法组字和按键转发，查询和选中结果仍由页面持有。

## 代码放在哪里

| 判断依据 | 位置 | 依赖与职责 |
| --- | --- | --- |
| 只在当前视图使用 | 同文件的 `private` 子视图或辅助方法 | 处理局部布局和交互。可以独立命名、阅读时再拆文件 |
| 理解某个功能的流程、草稿或页面模型 | `Wayline/Features/<功能>/` | 由所属功能维护。多个页面打开同一个编辑器，仍可复用原功能提供的入口 |
| 多个功能共享同一种业务展示，能脱离具体页面使用 | [Wayline/SharedUI/](../Wayline/SharedUI/) | 可接收领域值、展示数据与动作，组合通用组件 |
| 去掉代理业务背景依然能描述和演示 | [Wayline/DesignSystem/](../Wayline/DesignSystem/) | 原生控件、样式、主题、布局、反馈和交互。弹窗相关组件沿用 [Dialogs/](../Wayline/DesignSystem/Dialogs/) |
| 业务判断、数据读写、系统操作 | 沿用[现有模块与依赖注入](project-structure.md#模块依赖) | 页面或模型协调操作。领域与应用模块保持无 SwiftUI、AppKit 依赖 |

新共享组件以主要类型命名文件，只对应用模块开放调用入口，内部状态和辅助类型尽量用 `private`。紧密协作的私有类型就近放置，同类文件增多时按用途分组。通用类型与系统名称容易混淆时用 `Wayline` 前缀，业务类型用业务名。不要为了统一命名批量搬动旧代码。

### 目录分工

新增组件按下表归类。已有实现沿用原路径，先查[常用入口](#常用入口)，避免在空目录重复实现。空目录用 `.gitkeep` 占位，加入首个源文件时移除该目录的占位文件。

| 目录 | 适用内容 |
| --- | --- |
| [DesignSystem/Theme](../Wayline/DesignSystem/Theme/) | 语义色、字体、尺寸、材质与动效参数 |
| [DesignSystem/Foundations](../Wayline/DesignSystem/Foundations/) | 背景、品牌图标、滚动适配等基础实现 |
| [DesignSystem/Controls](../Wayline/DesignSystem/Controls/) | 按钮、输入、搜索、选择等交互控件与样式 |
| [DesignSystem/Containers](../Wayline/DesignSystem/Containers/) | 卡片、分组、详情行等内容布局 |
| [DesignSystem/Feedback](../Wayline/DesignSystem/Feedback/) | 状态标签、提示条、操作结果等反馈 |
| [DesignSystem/Dialogs](../Wayline/DesignSystem/Dialogs/) | 弹窗容器、弹窗专用表单与尺寸适配 |
| [SharedUI/Network](../Wayline/SharedUI/Network/) | 网络运行状态、延迟、地区图标与连接信息展示 |
| [SharedUI/Routing](../Wayline/SharedUI/Routing/) | 分流规则、出口与路径展示 |
| [SharedUI/Sources](../Wayline/SharedUI/Sources/) | 配置来源、订阅与用量展示 |

### 依赖方向

- 功能页面可以直接使用 DesignSystem，也可以组合 SharedUI。SharedUI 可使用 DesignSystem，不引用 Features 的页面类型、整页模型或 AppSession。依赖整页模型的组件留在所属功能。
- 新的 DesignSystem 组件只依赖展示值、系统框架和通用 UI 能力，不导入 Wayline 业务模块，不从环境绕道取得业务服务。主题与系统环境可以读取，外观设置到主题的转换留在应用边界。
- 例如[用量圆环](../Wayline/Features/Subscriptions/SubscriptionSummary.swift)知道订阅已用量、总量和单位，属于业务展示。进度条样式只关心进度和颜色。只有进度条外观需要跨场景复用时才提取样式。
- 这些目录共用一个应用 target，边界靠接口和代码审查维护。已有 [HeaderFields](../Wayline/DesignSystem/Dialogs/HeaderFields.swift) 等实现仍带领域依赖。修改时避免扩大依赖，按本次需求分离相关职责，无需先迁移存量代码。

## 如何设计接口

| 关注点 | 约定 |
| --- | --- |
| 输入与状态 | 只读传值，直接编辑父级状态用 `Binding`。悬停、展开等临时状态用 [@ViewState](../Wayline/DesignSystem/ViewState.swift)，本地焦点用 `@FocusState`。父级需要控制时再开放绑定，避免把同一个值复制成两份状态 |
| 业务动作 | 通过 `onSelect`、`onSubmit` 等回调表达意图。需要校验、异步保存或允许拒绝的选择，由外部决定最终值并传回忙碌、错误或禁用状态。组件不自行持久化、切路由或访问网络 |
| 组合与变体 | 互斥状态用枚举，独立开关用布尔值。可替换的标签、操作区或正文用 `@ViewBuilder`。出现 `isRulesPage` 之类的参数时，把页面分支移回调用处 |
| 外观与尺寸 | 读取 `@Environment(\.wayline)`。组件负责内部留白、命中区域与交互状态，父级负责外部尺寸、重排和场景布局。设计变量按语义复用，避免暴露一组任意颜色、圆角和坐标参数 |
| 原生行为 | 保留 Button、Picker、Menu、Table 等系统语义。图标按钮提供可朗读名称，状态不单靠颜色表达。使用 AppKit 时将桥接细节封装在控件内，避免把 NSView 暴露给页面 |

**例子。** [规则出口选择](../Wayline/Features/Rules/RuleExitPicker.swift)与[全局出口弹窗](../Wayline/Features/Proxies/GlobalExitView.swift)共用 `ExitOption`。行只接收标题、图标、选中状态、可选的不可用原因和选择回调。规则页在点选时处理变更，全局弹窗先暂存选择，点“使用”才应用。把提交逻辑写进行组件，会让两个场景被迫采用同一种操作方式。

可以用一个问题检验接口。**只给几条样例数据和空回调，能否独立展示这个组件？** 如果需要先启动整套应用会话，检查能否把数据获取与动作处理留给外层。

### 滚动区域布局

遵循[滚动与边距](wayline-ui.md#滚动与边距)。先让视口占满所在容器的可用宽度，再给正文和固定控件分别加水平留白。

```swift
// 错误，父级留白让滚动条跟着正文一起内缩。
VStack {
    header
    WaylineScrollView { rows }
}.padding(.horizontal, m.section)

// 推荐，标题和正文对齐，滚动条贴弹窗边缘。
VStack {
    header.padding(.horizontal, m.section)
    WaylineScrollView { rows.padding(.horizontal, m.section) }
}

// 卡片已统一提供水平留白，视口延伸到卡片边缘，正文仍与标题对齐。
WaylineCard(height: .fill) {
    header
    WaylineScrollView(parentInset: m.cardInset) { rows }
}
```

`parentInset` 只传入父容器已经施加的单侧水平留白。原生列表的 `waylineNativeList(parentInset:)` 与行内容的 `waylineScrollContent(parentInset:)` 传入同一个值，让视口贴边并保持行内文字和按钮的位置。父级已贴边时保留默认值。避免重复添加正文留白、在页面猜测滚动条宽度或隐藏滚动条来遮掩偏移。

## 如何升级和验收

按[分级验证](../AGENTS.md#分级验证)选择以下范围。第 4 至 15 项按组件类别查阅，列出的多场景检查和专项脚本用于对应基础实现的回归。

- **页面调用。** 只调整页面的参数、内容或排列时，验证当前页面受影响的状态即可。
- **单个变体。** 核对该变体的调用点，验证目标场景和有代表性的不同用法。仅在专项脚本覆盖本次风险且局部检查不足时运行。影响扩展到共同逻辑时按基础实现验证。
- **基础实现。** 共享布局、默认行为或通用交互变化时，完整执行受影响类别的检查，覆盖相关变体和跨页面调用。

1. **确定影响范围。** 修改共享实现前搜索相关调用点、样式别名和预览。局部需求保留其他场景的默认行为。
2. **维护单一实现。** 新能力尽量给出保持原行为的默认值。若接口必须变化，同步迁移受影响的调用点。避免长期并存 `V2`、`New` 或页面专用副本。全局规则改变时同步更新[界面规范](wayline-ui.md)。
3. **核验可用性。** 使用[隔离样例](../Wayline/PreviewContent/MainWindowPreview.swift)或本地状态覆盖关键差异，不读取用户配置。共享实现只有一个调用点时用不同内容或尺寸补验。
4. **核验公共顶栏。** 改动[页面顶栏](wayline-ui.md#页面顶栏)、窗口工具栏样式或顶栏控件时，在 1180 pt 和 900 pt 窗宽下逐页切换概览、代理、连接、日志、配置、分流规则、DNS 和设置。标题距侧栏分隔线、右侧操作外缘距窗口右边缘均为 16 pt。用 `-MockSubscriptionCount 1 -OpenDNS` 直接打开宽窗口，缩窄再拉宽，确认标题始终对齐正文卡片，点击最右侧「查询记录」可切换分页。实测窗口顶边到正文分隔线上缘均为 **52 pt**。普通窗口可用 `window.frame.height - window.contentLayoutRect.height` 核对。检查 28 pt 高的按钮上下各留约 12 pt，切页和缩放时分隔线不跳动，标题和主要控件不被裁切或挤入溢出菜单。确认顶栏没有启停或接管状态，异常提示在分隔线下方显示，恢复后消失。
5. **核验下拉选择。** 按[下拉选择验收](wayline-ui.md#下拉选择)分别检查收起与展开状态。至少覆盖顶栏配置切换、设置单选和一个可搜索浮层。普通单选只需点开一次，第一层须直接展示候选项。验证当前值勾选、切换回显、取消不写入及窄窗口的可达性。
6. **核验按钮。** 按[按钮验收](wayline-ui.md#按钮)检查五种样式和三档尺寸。至少覆盖顶栏添加、正文测速、列表图标、设置保存与弹窗确认。对照检查不可重复提交和可取消的操作，确认普通按钮的替换没有影响专用控件、菜单层级及快捷键。
7. **核验普通输入。** 按[普通输入框验收](wayline-ui.md#普通输入框)检查标准与紧凑两档。覆盖设置端口与步进器、规则名称与端口表达式、可显隐密文、始终遮罩的密码及自适应多行字段。确认输入、校验和提交时机不变，特殊输入保留原操作。
8. **核验设置与表单。** 按[分组、设置行与字段规范](wayline-ui.md#设置分组设置行与表单字段)检查设置页、配置详情和编辑弹窗。对照普通开关、含说明的下拉框、端口复合控件和并排字段。确认 44 / 56 pt 为最小行高，长文可增高，连续行不叠加组间距。检查缩放重排、焦点、搜索定位、展开与禁用、错误恢复、密码保护、草稿及即时保存语义。
9. **核验公共弹窗。** 按[弹窗验收](wayline-ui.md#弹窗验收)实际挂载 Sheet，检查四档普通尺寸和自适应工作区。覆盖展开与收起、长错误滚动、底部操作可达性、Esc、回车、⌘S、危险操作和重复提交。核对专用布局与业务状态，确认未改变确认范围、写入时机和取消路径。
10. **核验列表与表格。** 按[列表与表格验收](wayline-ui.md#列表与表格验收)检查信息密度、列对齐、固定表头、末行分隔、状态反馈和空结果恢复。验证滚动、键盘与行内操作互不干扰。连接与日志必须保留原生表格，使用隔离大样本检查多选、增量刷新和惰性加载。
11. **核验卡片。** 按[卡片验收](wayline-ui.md#卡片验收)对照概览等高与设置、DNS 内容自适应两种布局。检查标题操作、选中和键盘焦点、实际生效标记、内嵌按钮、材质回退与惰性滚动。列表容器和紧凑节点只复用表面，不重复包裹。
12. **核验状态标签与徽章。** 按[状态标签与徽章验收](wayline-ui.md#状态标签与徽章验收)检查实际业务状态、同一状态的跨页面一致性、类别和计数、选中对比度、辅助功能与大样本滚动。保留交互控件及原生表格的专有反馈。
13. **核验空状态与反馈。** 按[空状态与反馈验收](wayline-ui.md#空状态与反馈验收)核对不同数据状态、失败恢复、长提示重排、键盘和辅助功能。首次读取与刷新分别检查，避免重复反馈、旧请求覆盖、选择丢失和整页阻塞。涉及[分栏高度](wayline-ui.md#滚动与边距)时，运行 `./Scripts/test-menu-session.sh --server-checks`，在中英文主窗口验证长提示和多条提示不会把分栏撑出窗口。
14. **核验开关与复选框。** 按[开关与复选框验收](wayline-ui.md#开关与复选框验收)检查状态、选择、组合布局和提交时机。运行 `./Scripts/test-menu-session.sh` 检查尺寸与换行，可设置 `WAYLINE_TOGGLE_PREVIEW` 为仓库外已有目录输出深浅窗口截图。
15. **核验组合控件。** 对照[组合控件验收](wayline-ui.md#组合控件验收)。运行 `./Scripts/test-menu-session.sh` 检查分页、数值边界、隔离剪贴板、重排、折叠及浮层限高。将 `WAYLINE_COMPONENT_PREVIEW` 指向仓库外的已有目录可输出深浅窗口。
16. **完成交付。** 按[界面验收流程](../.agents/skills/wayline-ui/SKILL.md#在实际界面验收)报告检查结果。新增、移动或移除共享入口时更新下表，纯内部改动无需登记。

共享滚动实现变更按[滚动区域验收](acceptance.md#滚动区域验收)验证页面、弹窗和局部容器。

## 常用入口

按使用意图查找代表实现。表中只列已存在的代码，包含仍在功能目录内的共享实现。参数和支持状态以源码为准。

| 需要什么 | 从哪里开始 | 使用边界 |
| --- | --- | --- |
| 主题、材质、滚动 | [WaylineTheme](../Wayline/DesignSystem/WaylineTheme.swift)、[WaylineMaterials](../Wayline/DesignSystem/WaylineMaterials.swift)、[WaylineScrollView](../Wayline/DesignSystem/WaylineScrollView.swift) | 系统列表、表格和文本编辑器保留自己的滚动视口 |
| 按钮 | [WaylineButtonStyle](../Wayline/DesignSystem/Controls/WaylineButtonStyle.swift) | 原生 Button 配合公共样式，按场景指定 controlSize。用 waylineLoading 表达不可重复提交的忙碌状态。见[按钮验收](wayline-ui.md#按钮) |
| 数据表格斑马纹与圆角选区 | [WaylineRowSelection](../Wayline/DesignSystem/Containers/WaylineRowSelection.swift) | 订阅内容和服务选线的 List 传入组内显示序号 `stripedRowIndex` 和相邻选中状态，行标识使用稳定 ID。代理成员使用 `WaylineRowFill` 和 `WaylineRowMenu`。连接在原生 Table 行挂载 `SelectionAnchor`，日志和 DNS 查询复用 `WaylineTableRowView`。共用颜色、圆角和菜单描边，页面保留原有选择与业务操作 |
| 列表、行与更多菜单 | [WaylineListStyle](../Wayline/DesignSystem/Containers/WaylineListStyle.swift) | `waylineListContainer` 只提供外观，`waylineListRow` 管理密度和反馈，按钮使用 `.waylineRow`，更多菜单使用 WaylineRowActions。系统选项列表用 `waylineNativeList`。选择和排序由调用方持有 |
| 表头、列 | [WaylineTable](../Wayline/DesignSystem/Containers/WaylineTable.swift) | WaylineTableHeader、WaylineTableColumn、`waylineColumn` 和 `waylineNumberColumn` 共享列布局。保留原生 Table、NSTableView 的视口与交互。见[列表与表格](wayline-ui.md#列表与表格) |
| 状态标签 | [WaylineStatusBadge](../Wayline/DesignSystem/Feedback/WaylineStatusBadge.swift) | 运行、检测、操作结果，按信息密度选胶囊、行内或纯文字。见[状态标签与徽章](wayline-ui.md#状态标签与徽章) |
| 信息标签 | [WaylineTag](../Wayline/DesignSystem/Feedback/WaylineTag.swift) | 来源、协议和分类属性，可使用中性或强调样式 |
| 数量徽章 | [WaylineCountBadge](../Wayline/DesignSystem/Feedback/WaylineCountBadge.swift) | 等宽数字，支持行内计数和单位 |
| 状态圆点 | [WaylineStatusDot](../Wayline/DesignSystem/Feedback/WaylineStatusDot.swift) | 未保存、分类与状态标记，配合文字或可朗读说明 |
| 空状态 | [WaylineEmptyState](../Wayline/DesignSystem/Feedback/WaylineEmptyState.swift) | 完整、标准和紧凑布局，支持清除搜索、还原筛选及业务操作。见[反馈规范](wayline-ui.md#空状态加载与错误提示) |
| 加载状态 | [WaylineLoadingState](../Wayline/DesignSystem/Feedback/WaylineLoadingState.swift) | 内容、局部和行内加载。可选延迟显示，按钮仍使用 `.waylineLoading()` |
| 错误状态 | [WaylineErrorState](../Wayline/DesignSystem/Feedback/WaylineErrorState.swift) | 无法展示内容时说明原因，页面提供重试和设置入口 |
| 浮动通知和校验气泡 | [WaylineFeedbackLayer](../Wayline/DesignSystem/Feedback/WaylineFeedbackLayer.swift) | 主窗口详情栏和弹窗分别挂载 `.waylineFeedbackLayer()`。通过环境中的 `waylineNotify` 提交短时结果。校验信息由字段的 `issue` 驱动，浮层跟随字段定位 |
| 提示条与行内提示 | [WaylineNotice](../Wayline/DesignSystem/Feedback/WaylineNotice.swift) | 信息、成功、警告、错误。可选标题、操作和关闭。页面与弹窗共用 |
| 普通输入 | [WaylineTextField](../Wayline/DesignSystem/Controls/WaylineTextField.swift)、[WaylineField](../Wayline/DesignSystem/Controls/WaylineField.swift) | 普通文本、数字、密文与自适应多行输入使用前者。搜索、组合输入等专用控件可复用后者的外框。见[普通输入框验收](wayline-ui.md#普通输入框) |
| 品牌图 | [WaylineControls](../Wayline/DesignSystem/WaylineControls.swift) | WaylineBrandLogo 显示应用标识 |
| 设置分组 | [WaylineSettingsSection](../Wayline/DesignSystem/Containers/WaylineSettingsSection.swift) | 统一卡片、标题、可选操作和标题分隔线。业务决定行间分隔和展开状态 |
| 设置行 | [WaylineSettingsRow](../Wayline/DesignSystem/Containers/WaylineSettingsRow.swift) | 标题、可选说明与图标、可重排的右侧控件。设置定位、校验和写入时机由调用方维护 |
| 表单字段 | [WaylineFormField](../Wayline/DesignSystem/Containers/WaylineFormField.swift) | 上下或行内排布，统一标签和说明。字段错误交给输入控件。控件保留自身绑定、焦点与键盘行为 |
| 页面顶栏 | [WaylinePageHeader](../Wayline/DesignSystem/Containers/WaylinePageHeader.swift) | 在原生工具栏组合页面标题和页面操作。标题组合及自带底色的操作在单个 `ToolbarItem` 上使用 `waylineIndependentToolbarItem()`，仅在 macOS 26 及以上隐藏共享背景。纯图标组保留默认行为。[MainWindow](../Wayline/Navigation/MainWindow.swift) 统一绘制分隔线并在下方展示异常提示 |
| 配置选择 | [ConfigurationMenu](../Wayline/SharedUI/Sources/ConfigurationMenu.swift) | 区分切换当前配置和仅浏览配置的绑定 |
| 展开与折叠 | [WaylineDisclosure](../Wayline/DesignSystem/Containers/WaylineDisclosure.swift) | 表单标题用 WaylineDisclosure，已有 DisclosureGroup 应用 WaylineDisclosureStyle。列表用 WaylineDisclosureHeader，专用表格可复用 WaylineDisclosureArrow |
| 数字与步进器 | [WaylineNumberField](../Wayline/DesignSystem/Controls/WaylineNumberField.swift) | 绑定字符串草稿，传入范围、单位和步长。正整数草稿可用 waylineDigits，直接写入的设置用 WaylineCommittedNumber |
| 复制 | [WaylineCopyButton](../Wayline/DesignSystem/Controls/WaylineCopyButton.swift) | 通过闭包按需提供允许复制的内容，沿用按钮样式。窗口内的菜单和批量操作调用 `waylineNotify.copy`，独立系统菜单保留 `WaylineClipboard.write` |
| 只读详情 | [WaylineInfoRow](../Wayline/DesignSystem/Containers/WaylineInfoRow.swift) | 传入安全显示值或内容闭包，需要固定标签列时指定 column |
| 说明浮层 | [WaylineHelpPopover](../Wayline/DesignSystem/Containers/WaylineHelpPopover.swift) | 放入系统 popover 内，提供标题、可选宽度和说明，保留业务选择与确认流程 |
| 分页 | [WaylinePagination](../Wayline/DesignSystem/Controls/WaylinePagination.swift) | 已知总数传入 WaylinePageRange 和换页回调。历史模式传入页码与可选新旧方向动作 |
| 筛选工具区 | [WaylineFilterBar](../Wayline/DesignSystem/Containers/WaylineFilterBar.swift) | 用 .waylineFilterSearch() 标注一个搜索框，其他控件按顺序排列，WaylineClearFilters 只触发页面清除回调 |
| 专用多行编辑 | [WaylineEditor](../Wayline/DesignSystem/Controls/WaylineEditor.swift)、[WaylineFieldSurface](../Wayline/DesignSystem/Controls/WaylineField.swift) | 带选择和焦点的 TextEditor 放入前者，简单等宽列表可直接用 WaylineCodeEditor。自带文本系统的 AppKit 编辑器仅复用外框 |
| 开关与复选框 | [WaylineToggle](../Wayline/DesignSystem/Controls/WaylineToggle.swift) | 在原生 Toggle 上调用 `.waylineSwitch()` 或 `.waylineCheckbox()`，紧凑场景传 `.compact`。连续整行开关用 `.waylineSwitch(fillsWidth: true)` 让标签占满剩余宽度。顶栏标题旁用 `.waylineToolbarSwitch()`，隐藏标签并按系统小号开关的实际宽度占位，避免首次测量偏宽。逐项指定，避免页面级样式继承。设置行已隐藏标签，其他外置标题按需用 `.labelsHidden()`。菜单内保持原生。见[使用规范](wayline-ui.md#开关与复选框) |
| 普通单选 | [WaylinePicker](../Wayline/DesignSystem/Controls/WaylinePicker.swift) | 传入选择绑定和有序的值、名称对。默认撑满可用宽度，随内容收缩用 `fillsWidth: false`。顶栏用 `.compact`，表格行可用 `.inline`。见[下拉选择验收](wayline-ui.md#下拉选择) |
| 组合菜单 | [WaylineFilterMenu](../Wayline/DesignSystem/Controls/WaylineFilterMenu.swift)、[WaylinePickerMenu](../Wayline/DesignSystem/Controls/WaylinePicker.swift) | 前者接收标题与菜单内容，后者可组合图标和状态。单选列表在菜单内使用 `.pickerStyle(.inline).labelsHidden()`。独立条件才分级 |
| 可搜索选择 | [WaylineSearchPicker](../Wayline/DesignSystem/Controls/WaylineSearchPicker.swift) | 支持分组、过滤、清空、选中标记与遮罩。可用 `itemLabel` 定制可见选项和当前值，遮罩与空项走原有文字。专用浮层复用 `WaylinePickerLabel` 和 `WaylinePickerButtonStyle`，保留各自提交时机 |
| 卡片 | [WaylineCard](../Wayline/DesignSystem/Containers/WaylineCard.swift) | 默认高度跟随内容，父级控制等高时传 `height: .fill`。支持选中和键盘焦点的独立呈现 |
| 分组图标 | [WaylineSectionIcon、WaylineSectionTile](../Wayline/DesignSystem/Foundations/WaylineSymbolTile.swift) | 分组标题和资源入口使用 22 pt 多彩浅色底板。优先复用[共用图标](../Wayline/SharedUI/SectionIcons.swift)，操作和状态图标保留各自的样式 |
| 卡片标题 | [WaylineCardHeader、WaylineCardTitle](../Wayline/DesignSystem/Containers/WaylineCardHeader.swift) | 标题可附图标、状态、操作及分隔线。特殊身份布局可单独复用标题 |
| 卡片表面 | [waylineCardSurface](../Wayline/DesignSystem/Containers/WaylineCardSurface.swift) | 标准、紧凑、列表与弹窗列表共享材质、描边和交互反馈。业务持有选择、焦点和点击行为 |
| 普通弹窗 | [FrostDialog](../Wayline/DesignSystem/Dialogs/FrostDialog.swift)、[DialogHeader](../Wayline/DesignSystem/Dialogs/DialogHeader.swift) | 统一标题、图标、来源、帮助与取消。业务提供内容、校验和提交回调。可通过 `headerAccessory` 在帮助前插入控件，通过 `leadingAction` 在底部操作行左侧放置预览等辅助操作。文件选择、短提示与简单确认使用原生面板或 Alert |
| 弹窗尺寸与专用布局 | [DialogSizing](../Wayline/DesignSystem/Dialogs/DialogSizing.swift) | DialogLayout 固定首尾区域，测量正文高度。已有独立滚动区的工作区使用 dialogSurface() 和父窗口尺寸 |
| 弹窗操作 | [DialogFooter、DialogActions](../Wayline/DesignSystem/Dialogs/DialogFooter.swift) | 共用错误区、按钮、禁用状态与快捷键。额外操作用 accessory，保留多行换行和业务取消逻辑 |
| 弹窗分组 | [DialogSection](../Wayline/DesignSystem/Dialogs/DialogSection.swift) | 使用统一的组内边距、边框和字段间距，底栏错误使用公共提示条 |
| 表单与选择 | [DialogFields](../Wayline/DesignSystem/Dialogs/DialogFields.swift) | `DialogField` 和 `DialogPicker` 通过 WaylineFormField 组合输入框与单选框。保留密文遮罩与多行编辑行为 |
| 搜索 | [WaylineSearchField](../Wayline/DesignSystem/Controls/WaylineSearchField.swift) | 页面、顶栏、弹窗与选择器统一使用。默认标准尺寸，顶栏用 `.compact`。可用 `label` 保留上方标题、`autofocus` 在打开时聚焦。见[搜索框验收](wayline-ui.md#搜索框) |
| 标签切换与分段单选 | [WaylineSegments](../Wayline/DesignSystem/Controls/WaylineSegments.swift) | 所有横向单选分段统一使用此组件。并排列表内的次级筛选可用 `subdued: true` 省略底槽和分隔线。主分段和次级筛选共用中性选中滑块。文字传入 `label`，图标、摘要、计数可通过 `@ViewBuilder` 组合，仍需提供可朗读的标签。见[标签切换](wayline-ui.md#标签切换) |
| 已加载出口 | [OutletPicker](../Wayline/SharedUI/Routing/OutletPicker.swift) | 服务检测、DNS 查询共用菜单与当前值，按出口 ID 读取地区 |
| 节点与延迟 | [MemberIdentity、MemberLabel](../Wayline/SharedUI/Network/MemberIdentity.swift)、[MemberDelay](../Wayline/SharedUI/Network/MemberDelay.swift) | 在[功能层](../Wayline/Features/Nodes/MemberPresentation.swift)解析地区和测速状态。菜单与紧凑行沿用同一名称和地区。组内快捷切换用 `displayMembers`，排序只作用于展示 |
| 出口选择行 | [ExitOption](../Wayline/SharedUI/Routing/ExitOption.swift) | 全局和规则选择器共用。传入原名、地区、选中及不可用状态，按需显示协议与已有延迟。由调用方保存实际出口 |
| 跨页面业务展示 | [ProfileArtwork、SubscriptionUsageRing](../Wayline/Features/Subscriptions/SubscriptionSummary.swift)、[ExitFlag](../Wayline/SharedUI/Network/ExitFlag.swift)、[ServerRegionIcon](../Wayline/SharedUI/Network/ServerRegionIcon.swift)、[ConnectionIcon](../Wayline/Features/Connections/ConnectionTable.swift) | 调用前检查业务值和选择语义，避免只凭外形替换 |
