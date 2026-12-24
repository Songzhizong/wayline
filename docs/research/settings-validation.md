# 设置中心历次验收

以下保留各次变更当时的测试规模、隔离环境与测量条件。旧版钥匙串、模拟运行和构建方式只用于解释历史结果。当前行为见[设置中心](../settings-center.md)，复测遵循[工程约定](../../AGENTS.md#工程约定)。

## 个人规则拆分、迁移和保存性能

0.1.5（Build 17）开发工作区，macOS 15.7.7、x86_64、Command Line Tools。556 项包测试通过，本机调试构建及签名校验通过。[分文件测试](../../Packages/WaylineKit/Tests/WaylineKitTests/PersonalStorageTests.swift)覆盖独立写入、旧摘要拒写、混入其他库、缺件、迁移和双文件替换中断、规则覆盖次序。[换机测试](../../Packages/WaylineKit/Tests/WaylineKitTests/DataBackupTests.swift)从不带规则版本的旧个人库开始，核对留存原件、旧版加密包、新版 ZIP 和密码包，向隔离空目录恢复，重读后比较个人库并编译 Mihomo 配置。覆盖直接引用订阅节点、引用个人组、停用的代理链规则、默认成员、合并冲突、覆盖及设置写入失败回滚。

Release 对照使用同机改动前后静态库，示例 SOCKS5 服务器和互异的精确单域名，每轮只交替修改首条规则的直连与拒绝出口。预热一次后取五次中位数，单位为毫秒。每轮先合计校验、代理文档重建或覆盖条件比较、保存、同步等待的覆盖检查，再取中位数。不含界面、日志和内核应用。另行测量完整覆盖重算和重读，未计入新版保存等待。

| 服务器数 | 规则数 | 原保存等待 | 新保存等待 | 原覆盖重算 | 新覆盖重算 | 原重读 | 新重读 |
| ---: | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| 10 | 50 | 6.95 | 1.86 | 0.38 | 0.22 | 0.78 | 1.00 |
| 100 | 50 | 44.10 | 2.36 | 0.39 | 0.23 | 1.11 | 1.38 |
| 10 | 500 | 43.43 | 13.60 | 25.78 | 2.60 | 6.72 | 6.95 |
| 100 | 1000 | 168.33 | 26.33 | 101.54 | 5.02 | 13.77 | 13.54 |

100 个服务器和 1000 条规则时，单独仓库保存从 13.70 增至 14.46 毫秒。主要收益来自跳过代理文档重建和同步覆盖检查。大量通配、网段或无地址条件仍可能逐对比较。独立签名测试应用使用真实内核和本地回环，单次规则保存至生效约 467 毫秒。1000 次选组叠加切换配置与编辑规则，仅最终一次通过安装验证，代理目录快照保持不变。未覆盖物理双机、断电、真实用户数据、Apple Silicon 或完整 Xcode Scheme。

## 数据备份与换机

0.1.5（Build 17）开发工作区，macOS 15.7.7、x86_64、Command Line Tools。551 项包测试通过。[换机用例](../../Packages/WaylineKit/Tests/WaylineKitTests/DataBackupTests.swift)在同一台 Mac 的隔离源目录和空目标目录之间传递 ZIP 及加密文件，重新打开本地文件核对来源、覆写、认证、DNS、运行选择和收藏。通过系统 unzip 测试 ZIP。恢复后编译 Mihomo 配置，检查个人规则目标组、组成员与默认选项、代理链中继和订阅节点的对应关系。

另测文件型规则集、跨来源成员范围、缺失引用、错误密码、损坏文件、同 ID 合并冲突、覆盖、空收藏、部分恢复及写入失败回滚。界面使用隔离 AppSession 和原生窗口检查简体中文浅色及英文深色的创建与恢复弹窗。未在两台实体设备间迁移，未连接真实订阅、启动真实线路、执行系统接管或验证 Xcode 共享 Scheme。

## 保存、重置与模拟环境

保存反馈收尾时，290 项包测试通过，双架构构建与签名校验通过。新增 [SettingsHealthTests](../../Packages/WaylineKit/Tests/WaylineKitTests/SettingsHealthTests.swift) 覆盖偏好无变化、成功、外部冲突，以及三页草稿分步提交和失败保留。命令行工具环境未验证完整 Xcode 共享 Scheme。

使用独立应用标识、数据目录和钥匙串服务检查七页，覆盖浅色标准窗口、深色窄窗口、搜索空状态、关于页更新记录、自动保存与冲突回退、日志事件数量、⌘S 连续提交、单页与合并保存反馈、非法端口定位、诊断失效、恢复上一版、⌘W 后台保留草稿和 ⌘Q 保存退出。未触发真实登录项注册、联网检查更新或系统网络接管。

恢复默认与重置优化后，288 项包测试通过，见 [SettingsDefaultsTests](../../Packages/WaylineKit/Tests/WaylineKitTests/SettingsDefaultsTests.swift) 和 [SettingsSearchTests](../../Packages/WaylineKit/Tests/WaylineKitTests/SettingsSearchTests.swift)。隔离应用在浅色标准窗口与深色窄窗口检查搜索定位、按钮禁用、草稿覆盖和放弃、分组隔离、放大绕过列表、布局即时保存、全局重置与退出保护。确认框验证了 Esc 取消和 Return 防误触。

模拟能力提示调整后，279 项包测试通过。隔离应用使用独立数据目录和钥匙串服务名，在浅色标准窗口与深色窄窗口检查设置搜索、地址说明、认证弹窗、模拟测速和引擎启停。临时占用测试端口后，启动受阻并显示「重新检测」，本机地址区同时保留冲突警告和模拟说明。

## 搜索与诊断性能

搜索与诊断复用改动后，最终工作区 277 项包测试通过，双架构构建、签名校验和工程应用重启完成。当前为 Command Line Tools 环境，未验证 Xcode 共享 Scheme。见 [SettingsPresentationTests](../../Packages/WaylineKit/Tests/WaylineKitTests/SettingsPresentationTests.swift) 和 [ProxyCredentialTests](../../Packages/WaylineKit/Tests/WaylineKitTests/ProxyCredentialTests.swift)。核对五种范围与即时重算的一致性、重复查询刷新、跨页冲突、服务及网卡变化、运行状态、端口及认证更新。隔离应用实测大列表连续搜索、↑ ↓、Return、Esc、⌘F、⌘S、错误修正、IPv6 冲突与组合保存、窄窗口未保存项浮层、端口占用和释放后的报告失效及主动复检，检查深浅外观。

**性能对照**（Apple M1 Pro、Swift 6.4.4、arm64、`-O`）。临时 Swift 测试程序在主线程对比改动前搜索页的分类收集与匹配路径和改动后的共享展示路径。下表为 5 轮中位数，单位毫秒。首次查询使用新会话，已预热静态目录；连续查询以「端口」预热后依次请求「连、连接、连接保、连接保活、连接保、连接、错误、未保存、代理、代理」。不含构造测试数据、窗口绘制、键盘事件和系统检测。

| 绕过条数 / 嗅探域名数 / TUN 网段数 | 首次查询，优化前 → 后 | 连续 10 次，优化前 → 后 |
| --- | --- | --- |
| 默认设置 | 0.51 → 0.67 | 3.53 → 2.88 |
| 200 / 200 / 50 | 9.43 → 2.24 | 92.73 → 2.32 |
| 1000 / 1000 / 300 | 47.74 → 9.65 | 467.04 → 2.34 |
| 同上，三页均有草稿 | 46.13 → 18.71 | 460.07 → 2.43 |

临时计数显示，连续 10 次查询的诊断输入构建和规则求值均从 50 次降到 0 次，绕过、网段和嗅探列表解析分别从 50、100、100 次降到 0 次。大配置无草稿时，连续读取 8 条网络接管行内规则从 72.55 降至 0.02 毫秒；修改保活空闲时间后查询「内核」从 45.71 降至 2.83 毫秒。默认设置首次查询有少量额外开销。计数与计时代码仅在隔离副本中运行。

## 外部变更、校验与凭据

设置文件外部变更提示改动后，268 项包测试通过。见 [SettingsHealthTests](../../Packages/WaylineKit/Tests/WaylineKitTests/SettingsHealthTests.swift) 和 [ProxyCredentialTests](../../Packages/WaylineKit/Tests/WaylineKitTests/ProxyCredentialTests.swift)。覆盖两个会话先后保存、相同目标恢复与状态回滚、损坏文件被外部修复、凭据文件写入期间外部改动、普通文件错误区分。隔离应用运行期间用独立进程改写设置，实测即时保存、恢复上一版、重置、⌘S、保存全部、⌘W 后 ⌘Q 保存失败、Finder 选中文件及重新启动读取外部修改。检查深浅外观、宽窄窗口和键盘操作，逐字节核对冲突前后的设置及上一版。双架构构建、签名校验和工程应用重启完成。当前为 Command Line Tools 环境，未验证完整 Xcode 共享 Scheme。

单页校验定位改动后，263 项包测试通过。见 [SettingsSearchTests](../../Packages/WaylineKit/Tests/WaylineKitTests/SettingsSearchTests.swift)、[DiagnosticsTests](../../Packages/WaylineKit/Tests/WaylineKitTests/DiagnosticsTests.swift) 和 [ProxyCredentialTests](../../Packages/WaylineKit/Tests/WaylineKitTests/ProxyCredentialTests.swift)。隔离应用实测 ⌘S 定位 GeoIP、展开独立端口和 TUN 高级组、单页保存保留其他草稿、SOCKS5 端口与系统协议组合保存、合并失败和 ⌘W 后 ⌘Q 保存失败重新打开窗口定位、文件写入失败保留原页面及重试。检查深浅外观和窄窗口双行操作栏。双架构构建、签名校验和工程应用重启完成。当前为 Command Line Tools 环境，未验证完整 Xcode 共享 Scheme。

内核条件隐藏参数修复后，261 项包测试通过，见 [SettingsHealthTests](../../Packages/WaylineKit/Tests/WaylineKitTests/SettingsHealthTests.swift)。使用隔离应用验证连接保活单项及双项超限、定时测速间隔清空、正常偏好折叠、恢复已保存值、历史异常回退默认值和部分修复保存。实测多位数字连续输入、Return、Tab、⌘S、⌘Q 保存失败保留草稿、搜索定位与多项错误、深浅外观及窄窗口。双架构构建和签名校验通过。当前为 Command Line Tools 环境，未验证完整 Xcode 共享 Scheme。

端口检测结果一致性优化后，258 项包测试通过，见 [PortTests](../../Packages/WaylineKit/Tests/WaylineKitTests/PortTests.swift)。覆盖请求乱序、取消和不完整结果、草稿隔离、诊断快照、启动独立复检及保留重试目标。隔离应用配合临时回环 TCP 监听，实测检测时间提示、诊断后占用和释放、诊断定位、不同草稿与已保存端口同时展示、⌘S 冲突确认与 Esc 取消、静默启动受阻后从菜单栏重试仅本地代理。检查深浅外观、窗口缩放及键盘搜索。双架构构建、签名校验和工程应用重启完成。当前为 Command Line Tools 环境，未验证 Xcode 共享 Scheme。

代理认证异常处理完成后，250 项包测试通过，双架构构建、签名校验和工程应用重启完成。见 [ProxyCredentialTests](../../Packages/WaylineKit/Tests/WaylineKitTests/ProxyCredentialTests.swift)。使用独立目录、应用标识和钥匙串服务实测静默启动受阻、菜单栏修复、搜索高亮、诊断定位、加密备份选项、重新设置与回读、运行中移除凭据后重新激活、关闭认证确认与退出保存。检查深浅外观、窄窗口、⌘S、⌘Q、Return 和 Esc。损坏内容、读写失败、清理重试和旧读取晚到通过注入存储验证，未锁定用户登录钥匙串。当前仅安装 Command Line Tools，未验证 Xcode 共享 Scheme。

配置可靠性改动后，237 项包测试通过，新增 [SettingsHealthTests](../../Packages/WaylineKit/Tests/WaylineKitTests/SettingsHealthTests.swift)，覆盖部分修复、再次打开、原件归档、备份保护、无效新值、按目标阻断、凭据标识保留及导出边界。隔离应用实测静默启动受阻、菜单栏定位、窄窗口恢复上一版、深色外观下手动启动 TUN 失败、⌘S 修复和主动重试，以及普通导出与加密备份的草稿提醒。完整 Universal 2 构建及签名校验通过，使用构建副本验证无效 TUN 参数不影响系统代理启动，切换受阻时原会话与已保存接管方式保持不变。导出及加密文件回读由包测试验证，未验证完整 Xcode 共享 Scheme。

## 窗口、启动与异常保护

Dock 控制改动后，225 项包测试通过，见 [DockTests](../../Packages/WaylineKit/Tests/WaylineKitTests/DockTests.swift)。使用独立应用标识和临时数据目录验证三种模式与静默启动的六种组合、菜单栏「设置…」、⌘,、程序坞搜索、切换后的焦点、深浅外观与窄窗口。实测 ⌘W 重复关闭与重开、最小化、⌘H、Dock 点击恢复、静默启动缺少端口时的确认、配置损坏时的恢复入口，以及隐藏 Dock 后从菜单栏退出时保留无效草稿并定位 MTU。完整工作区 Universal 2 构建及签名通过。未验证完整 Xcode 共享 Scheme、全屏与跨桌面切换、实际登录启动。

设置项搜索改动后，217 项包测试通过，见 [SettingsSearchTests](../../Packages/WaylineKit/Tests/WaylineKitTests/SettingsSearchTests.swift)。使用独立数据目录和应用标识运行隔离应用，检查深浅外观、宽窄窗口切换、空结果、点击与重复定位、折叠展开、依赖提示、状态筛选和诊断跳转。实测 ⌘F、上下选择、回车、Tab、Esc、⌘S，以及「保存全部更改」与 ⌘Q 保存失败后保留草稿并定位 MTU。未实测中文输入法候选窗或完整 Xcode 共享 Scheme。

跨页诊断改动后，212 项包测试通过，见 [DiagnosticsTests](../../Packages/WaylineKit/Tests/WaylineKitTests/DiagnosticsTests.swift)。隔离程序在原生窗口挂载设置页，通过窗口事件验证内核与 TUN 跳转、⌘S 仅保存内核、再点击保存全部更改提交剩余两页。检查浅色和深色、900 × 560 窄窗口、错误与未保存标识、草稿解决提示和报告过期。锁屏期间未做桌面级操作或系统保存面板验收，报告脱敏由包测试验证。

局域网地址改动后，202 项包测试通过，见 [LANTests](../../Packages/WaylineKit/Tests/WaylineKitTests/LANTests.swift)。实机只读检查主要网络识别和监听启停。隔离应用注入网络样例，实测多网卡键盘切换、断开回退、地址更新、空状态、读取失败、手动刷新、三项复制、认证待保存及放弃、单协议冲突、仅 SOCKS5、无效端口和 ⌘S。检查深浅外观及最小窗口。未切换真实物理网络或验证跨设备连接。

端口检测改动后，196 项包测试通过，双架构构建和签名校验通过。使用隔离应用和临时回环 TCP 监听验证多端口冲突、建议值、草稿与已保存地址分离、保存取消、退出确认、静默启动受阻与释放后重试仅本地服务。检查深浅外观、窄窗口及键盘操作。测试见 [PortTests](../../Packages/WaylineKit/Tests/WaylineKitTests/PortTests.swift)。

启动策略改动后，188 项包测试通过，arm64 与 x86_64 构建和签名校验通过。隔离应用实测四项选择菜单、深浅外观、标准及最小窗口、键盘选择与取消、仅本地冷启动、缺少端口提示、静默恢复本地及系统代理。强制结束测试副本后验证仅暂停一次，手动启动并正常退出后可再次恢复。⌘W 和取消草稿退出均未写入正常退出标记。另验证旧版自动运行缺少端口时仍等待确认。备份隔离、运行记录损坏、TUN 及策略组合通过包测试验证。

前一轮设置异常保护完成时，179 项包测试通过，arm64 与 x86_64 构建和签名校验通过，工程应用已重启。隔离应用实测损坏原件归档、上一版恢复、重置默认值、恢复后再次保存、三页未保存标记、退出确认与失败定位、后台退出、静默等待确认及取消、进入管理和确认启用。另用临时故障副本检查启动失败和重试入口。检查了深浅外观、标准和窄窗口、Tab、Esc、回车、⌘S、⌘W 和 ⌘Q。普通导入、加密恢复及失败回滚另有隔离包测试。使用独立 Command Line Tools，未验证完整 Xcode 共享 Scheme、注销重登或真实网络效果。
