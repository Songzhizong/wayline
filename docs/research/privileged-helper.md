# Wayline Helper 技术决策

**2026-12-20 · 预研结束 · 个人自用 macOS 15+ · 正式工程尚未接入**

## 1. 决策与适用范围

**推荐采用包内 LaunchDaemon，由 SMAppService 管理注册和注销，launchd 按需启动，App 通过双向校验签名的 NSXPCConnection 请求少量特权操作。** 保留普通用户 WaylineCore 和无需 Helper 的本地代理路径。项目继续使用固定本地签名，不加入付费 Apple Developer Program，不使用 Network Extension，不以对外分发为目标。

在本次 Mac 上，未公证的自签名应用经过系统批准后，能够反复按需启动 UID/EUID 为 0 的服务、通信并注销。同包和仅改客户端的重注册均观察到沿用批准。**可行性已验证，跨系统版本和长期运行的可靠性仍未证实。** 更新 Helper 可能需要重新批准及重新注册。产品应允许特权能力单独不可用，保留普通用户功能。

| 需要判断的事 | 决策依据 |
|---|---|
| 是否能用特权能力 | 注册状态、实际启动、对端身份、协议和业务健康分别检查。单凭系统开关或 `enabled` 不放行 |
| 是否每次启动都要管理员认证 | 日常连接复用已有注册，不在每次打开 App 时重新安装。不能保证批准永久有效 |
| 是否需要完整 Xcode | 实验用 Command Line Tools 完成两架构构建、签名和运行。未覆盖完整 Xcode 的 Scheme |
| 是否让整个内核长期以 root 运行 | 当前不采用。只把必须提权的资源操作交给 Helper |
| 是否已解决系统网络恢复 | 仅验证过内存模型。真实代理、DNS、路由、TUN 和断电恢复均未实验 |

[实验入口](../../Experiments/Helper/README.md)与[特权步骤及注销](../../Experiments/Helper/StageC/README.md)。以下为原实验的脱敏记录，原始日志、签名产物和各次修订的包不入库。当前原型保留最终修订的服务实现，改为在构建时固定本机签名身份。

## 2. 证据和官方限制

**本机环境。** macOS 27.3（26C62），Apple silicon，SDK 27.3，Swift 6.4.4。App 与 Helper 均构建 arm64、x86_64，最低版本 15.0。阶段 B 另运行了 Rosetta 客户端。未在 Intel 真机或 macOS 15 上运行特权服务。实验来自用户开发目录，未复制至 /Applications，未向 /Library 手动安装文件。

**官方机制。** [SMAppService](https://developer.apple.com/documentation/servicemanagement/smappservice) 管理包内服务。[Apple DTS 的 daemon 示例](https://developer.apple.com/forums/thread/802443) 展示包内 plist、BundleProgram 和注册过程，示例使用开发团队签名。LaunchAgent 随用户会话运行，普通内嵌 XPC 服务适合非特权隔离。本方案由系统域 LaunchDaemon 承担 root 职责。系统批准和开机可访问性须单独考虑。

**SDK 明示限制。** 本机 SDK 的 `System/Library/Frameworks/ServiceManagement.framework/Headers/SMAppService.h` 明示包含 LaunchDaemon 的 App 必须公证，管理员批准后服务才具备加载资格，建议放在 /Applications 以便登录前访问。修改 daemon 可执行文件或 plist 需要重新注册，改变可执行文件时建议先注销。接口从 macOS 13 提供。应以目标 SDK 再核对这些条件。

**Developer ID 的具体门槛。** [Apple 公证要求](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution) 涉及 Developer ID、Hardened Runtime、安全时间戳等条件。当前本地证书无法满足标准公证流程。本次实测在缺少公证时仍取得 root 应答，这不构成官方豁免或未来系统的兼容承诺。不要用修改钥匙串信任、放宽系统安全策略或关闭 SIP 解决兼容问题。

**替代方案的取舍。** 若只需少量偏好写入，可评估 [SCPreferencesCreateWithAuthorization](https://developer.apple.com/documentation/systemconfiguration/scpreferencescreatewithauthorization%28_%3A_%3A_%3A_%3A%29)。单靠 App 持有授权无法保障 App 崩溃后的独立恢复。若 SMAppService 被目标系统明确阻止，可另行评审管理员授权安装的[传统系统 daemon](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingLaunchdJobs.html)，要求受保护的 root 所有文件和完整卸载路径。两条备用路径均未实测，不自动切换，不采用已弃用的 SMJobBless。

## 3. 实验回答了什么

阶段 B 使用普通用户进程和内嵌 XPC，阶段 C 使用真实系统域 daemon。两者的测试负载与权限范围不同。

| 场景 | 实际观察 | 接入含义 |
|---|---|---|
| 普通用户通信 | 1,000 次连续请求、32 个异步重复请求、断开、协议不合、慢响应和主动退出重连通过。一次重连约 10.06 秒 | 区分单次请求与服务重启的超时。未验证 root 崩溃后的自动恢复 |
| 首次登记 | 首次状态 notFound，后台日志指向记录缺失。register 返回 SMAppServiceErrorDomain 1，同时状态变为 requiresApproval，系统随后批准并加载任务 | 失败返回也可能产生注册记录。首次批准动作的来源未由日志确定 |
| 原包重注册 | 直接 enabled，从 runs=0 到 1，UID/EUID 0/0，随机 Ping 正确 | 在同机同包条件下可以沿用批准 |
| 仅重编客户端 | 两个客户端切片 CDHash 均变，指定要求不变，Helper 和两个 plist 原样保留，直接启用并得到 root 应答 | 支持频繁开发客户端，未证明应用移动或签名变化后仍成立 |
| 只替换 Helper | 外层 CodeResources 仍含旧摘要，静态严格验证通过，启动被 AMFI 阻止，后台批准失效 | 静态签名验证不能代替实际启动，禁止直接替换包内工具 |
| 修订 2 重签外层并批准 | 内层文件未再变化，外层摘要更新。手动批准后返回 C0DE0002-DA02- 标记和 root 身份 | 两项条件同时变化，不能把恢复单独归因于外层重签 |
| 修订 3 正确顺序更新 | 先签 Helper 再签 App，封装摘要正确。初次直接 enabled，但启动失败，随后 requiresApproval | 正确签名顺序也不能保证沿用旧批准 |
| 修订 3 原包恢复 | 原任务再次批准后仍失败。注销后完全相同的包重注册，直接 enabled，返回 C0DE0003-DA03- 标记，UID/EUID 0/0 | 支持把受控重注册作为修复手段，不能推出每次更新都需要同样操作 |
| root 身份对照 | 合法客户端前后连接同一进程。两类不匹配客户端共 6 次请求被拒，反向错误要求 2 次被拒 | 签名要求有效，但同证书同标识的独立程序也能通过 |

**修订 3 的故障分为两段。** 首次启动有 amfid -423、AMFI Launch Constraint Violation 和后台条目失效记录。批准后，原任务日志显示无法找到或执行相对路径，磁盘文件存在，未取得新的 AMFI 拒绝证据。两段都见过 EX_CONFIG 和超时。没有证据证明底层只按 CDHash 绑定批准，或唯一原因是缓存、路径或证书。实验用 UUID 前缀识别修订，兼容构建字段及协议都保持 1。

**结束时状态。** 最后一次注销成功，notRegistered，系统域无该任务、无 Mach 名称、无活动进程。后台管理记录保留 disabled / allowed / not notified，launchd 仍有 enabled 覆盖项。以上描述最后实验时的快照，历史记录不代表任务仍在运行。

## 4. 推荐的职责和权限划分

以下为正式接入建议。当前 Wayline 通过 AppEnvironment 注入 MihomoBridge，WaylineRuntime 使用 CoreBridge 管理普通用户会话。[本地运行说明](../local-runtime.md)与 [CoreProcess.swift](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/CoreProcess.swift) 是现状依据。

```text
Wayline.app（用户意图、授权提示、故障处理）
    └─ WaylineRuntime（会话、模式切换、能力判断）
        ├─ CoreBridge → WaylineBridgeMihomo → WaylineCore（普通用户，处理流量）
        └─ 特权能力接口 → macOS 适配器 → 系统域 XPC → WaylineHelper（root）
                                                      └─ 系统资源、事务和恢复
```

- AppEnvironment 注入服务管理和 XPC 实现。领域及应用模块只依赖小型协议，不引入 SwiftUI、AppKit 或具体系统服务对象。预览和测试使用隔离替身，不访问真实注册或用户配置。
- 保留无 Helper 的 HTTP、SOCKS5、Mixed 回环代理路径。订阅、凭据、规则编译、代理连接、Controller、内核更新与普通子进程管理在用户侧完成。数据流量不穿过 GUI 或控制 XPC。
- 系统代理、DNS 和路由的常规读取尽量留在用户侧。持久修改代理或 DNS 涉及授权，具体取决于接口和策略。路由写入和创建原生 utun 按特权资源处理，参考 Apple 公开的 [路由实现](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/net/rtsock.c) 和 [utun 实现](https://github.com/apple-oss-distributions/xnu/blob/main/bsd/net/if_utun.c)。不把公开源码当作当前机器已完成网络实验的证据。
- Helper 只持有必须跨 GUI 生命周期存在的系统资源和恢复责任。同一已验证应用进程可以同时持有系统代理与 TUN 会话，两项各自只允许一个活动所有者。普通进程归属可能无法解析，未知时不猜测，也不按进程名称或 PID 清理。
- **TUN 仍待验证。** [Go 依赖](../../WaylineCore/go.mod) 中 mihomo v1.19.35 的 `listener/sing_tun/server.go` 与 sing-tun v0.4.30 的 `tun_darwin.go` 有外部文件描述符路径。可评估 Helper 建立受控接口后向已核验的普通用户 Core 交付描述符。需分别验证 socket 选项、自动路由、DNS 所有权、复制描述符的关闭及失联回收。不要直接把用户配置中的整数视为有效权限，也不默认将整个 Core 提升为 root。

## 5. 包结构、签名与授权边界

### 包结构与发布检查

实验 [plist](../../Experiments/Helper/StageC/Daemon.plist)、[构建脚本](../../Experiments/Helper/StageC/build.sh)、[只读预检脚本](../../Experiments/Helper/StageC/preflight.sh) 可用于审查设计。正式工程使用独立于实验的标识，以下为建议布局，名称尚未落地。

```text
Wayline.app/Contents/
├── MacOS/Wayline
├── Helpers/WaylineCore
├── Helpers/WaylineHelper
└── Library/LaunchDaemons/<正式 Label>.plist
```

1. 保留现有 `local.wayline.app` 和 `local.wayline.core` 的身份区分。另定 Helper 签名标识、Label 和 Mach 服务名。plist 文件名与调用参数匹配，BundleProgram 固定到包内 Helper，MachServices 固定，禁止可变路径、环境和任意参数。
2. 在暂存目录构建完整 Universal 2 包，先签署 Core 与 Helper，再生成必要摘要，最后签署外层 App。精确选择固定签名身份，不自动退回 Ad-hoc。严格验证两个切片的最低版本、依赖、签名、标识和证书，核对 CodeResources 中记录的嵌套代码摘要。外层重新签名会改变主程序内嵌签名，即使没有重新编译客户端。
3. 本机证书为 `Wayline Local Code Signing`，无 Team Identifier，钥匙串评估为 `CSSMERR_TP_NOT_TRUSTED`。实验 [签名要求](../../Experiments/Helper/Sources/Shared.swift) 以指定标识和固定叶证书匹配。该指纹用于证书识别，文件完整性另用 SHA-256。启用 Hardened Runtime，实验未放宽库验证或授予特殊 entitlement。正式包需单独评估兼容性，不能照搬实验身份。
4. 正式安装宜采用稳定、受保护、启动时可访问的位置，评估 /Applications 下应用及全部父目录实际所有权、ACL、符号链接、动态依赖和可替换性。若普通用户可替换特权可执行文件或其依赖，不将这一布局用于真实网络操作。仅移动到 /Applications 不能证明权限安全。禁止传统系统 plist 指向用户可写的开发产物。
5. 签名私钥属于信任根。限制可使用该身份的本地程序，避免为来源未核验的代码签名。证书续期、轮换或丢失可能改变叶证书要求。保留可用的旧包用于恢复与注销，重新审查新指纹并同步两端，必要时重新安装并批准。不得按证书名称或客户端传入的指纹自动扩展信任。

### 双向 XPC 与操作授权

- [服务端](../../Experiments/Helper/StageC/Daemon.swift) 在监听器和入站连接上设置客户端要求，核对由系统提供的有效 UID。[客户端](../../Experiments/Helper/StageC/Manager.swift) 选择系统域 Mach 服务，恢复连接前设置 Helper 要求。参考 [NSXPCListener](https://developer.apple.com/documentation/foundation/nsxpclistener/setconnectioncodesigningrequirement%28_%3A%29)。同一连接的要求只设置一次，重连时新建并重新核验。实验的构建 UID 仅适合单机测试。正式服务须从可信安装或授权上下文确定所有者，不能让首个连接自行认领。
- **身份粒度。** [包外对照](../../Experiments/Helper/StageC/AuthClient.swift) 与原 App 拥有相同签名标识、叶证书和 UID 时可以访问服务。路径、PID、Bundle ID、版本字符串和自报身份均不能单独授权。签名也不能证明某次操作符合用户意图。不要分发带实验信任身份的测试程序。
- **拒绝证据。** 同证书错误标识和同标识 Ad-hoc 分别请求 status、identity、ping，均未得到业务回复。客户端 4097 仅表示中断，同一时段的 6 条服务端丢弃记录及 -67050 才把拒绝定位到签名要求。反向测试更改客户端对 Helper 的标识或证书要求，均返回 4102。未测试替换真实 daemon、私钥失陷、跨用户或另一张证书。
- **业务授权。** 正式服务在签名验证后另行限制会话、操作、协议版本、请求大小、枚举、目标服务、端口和允许修改的字段。首个握手仅交换版本、能力和实例标识。变更请求携带随机会话 ID、预期代次和请求 ID，服务端串行检查所有权，拒绝旧代次，重复请求返回已知结果。对产生持久影响的操作核验用户授权。不得向未认证客户端泄露其他会话数据。
- **明确禁止。** 不导出 shell、任意可执行路径、文件读写、环境变量、通用 HTTP 转发、任意网络配置、原始 YAML 或未经核验的配置执行。日志限于状态、耗时和脱敏错误码，排除凭据、订阅、控制令牌和私钥。

### Core 和 Controller

当前 [Go Controller](../../WaylineCore/controller.go) 的上游 UDS 在初始化阶段忽略 secret、短时放宽权限。同 UID 进程仍有极短访问窗口。保留用户侧隔离目录和受限接口，禁止把它用作 root 控制通道。Helper 不信任用户给出的 Socket 地址或来自 Controller 的请求。

若某项设计确需特权侧启动组件，先重新评审必要性。只允许固定、受保护的可执行文件与系统依赖，依据受信来源的标识、指定要求和摘要核验所有切片，避免校验后到执行前被替换。由特权侧独立重建最小参数和资源集合，拒绝用户可写的可执行副本、插件、符号链接与任意资源引用。普通用户私有目录及现有摘要校验不能单独满足此要求。

## 6. 注册、批准与可用性判断

仅在用户首次明确启用需要特权的功能时说明用途、影响及退出路径。系统批准由用户在通知或「系统设置 → 通用 → 登录项与扩展」中完成。程序不收集密码、不代为批准，不在每次 App 启动时反复申请。

| 观测 | 处理 |
|---|---|
| `notRegistered` | 当前无有效注册。先核验包、路径、身份、同名任务与可用的清理路径，再根据用户意图注册一次 |
| `notFound` | 解释为状态查询异常。检查 plist、BundleProgram、签名、路径及已有记录。实验首装在确认没有历史任务后单独尝试成功，不能通用映射为未注册 |
| register 抛出错误 | 保留错误域和错误码，重新读取状态。若已产生待批准记录，继续等待或允许取消，避免重复注册 |
| `requiresApproval` | 暂停特权请求。区分等待、用户拒绝、禁用和系统撤销。用户完成操作后复查实际 daemon，不根据设置开关推断结果 |
| `enabled` | 仅说明具备启动资格。按需任务空闲时 runs=0 可以正常。通过受限握手验证服务是否真正可用 |
| 连接中断、超时或身份不符 | 关闭连接，保留错误。重新核对状态、服务版本和任务启动记录。签名不符时停止，禁止降低要求重试 |
| 握手通过 | 确认服务身份、对端 EUID、协议兼容、实例和随机回显。再独立检查 Core、配置及目标网络资源，全部具备条件才允许接管 |

客户端通过连接属性交叉核对服务自报 PID 和 UID/EUID。诊断时可再核实 launchd 与进程表。有效状态取决于当前连接和实例，断开后重新判断。实验的 3 秒普通请求、20 秒启动等待、30 秒注销等待仅为测试值。超时不保证远端取消，涉及写入时先查请求结果。系统自动重试次数与 App 主动请求数分开记录。

## 7. 更新、异常修复与卸载

**推荐操作顺序，尚未在正式工程端到端实现。**

1. **更新前**保留旧签名包、路径和恢复记录，校验新包，区分仅客户端、Core、Helper、plist 或证书变化。比较协议支持范围。暂停新会话，完成已拥有网络状态的恢复和确认。若无法恢复，保留修复入口，不先删除旧服务。
2. **按变更范围处理。** 仅 GUI 更新且 Helper、plist、身份及协议兼容时，优先复核状态和握手，避免无条件重装。仅普通 Core 更新走用户侧签名和会话切换。Helper 或 plist 有变化时由旧包异步注销并等待完成，再整体替换已签名包，注册新版本。移动、缺失、损坏、轮换证书分别诊断，不能假定旧批准一定沿用。
3. **重新验证。** 注册后按第 6 节检查。若批准失效，停止进一步请求，提示用户复核。若已批准仍无法启动，检查签名、路径、系统日志和活动实例。遇到明确签名拒绝先解决身份或授权问题，禁止循环启动、自动绕过用户禁用或关闭验证。
4. **有界修复。** 仅在批准已确认、包完整、无活动接管且用户同意时，可保留同一包，尝试一次异步注销、复查、重新注册及握手。若仍失败，停用特权能力，保留脱敏诊断与旧包。需要回退时对旧包同样重新验证批准和协议。不要仅按 PID 强制结束进程。
5. **卸载。** 停止新请求，恢复本会话改动，关闭会话和资源，通过原包注销并等待回调。确认 notRegistered、系统域无该 Label、无匹配 Mach 名称、无所管进程。确认后再清理属于本服务的状态和应用。未注册时不重复注销。超时、状态冲突或恢复不完整时保留必要记录和可用的修复工具。
6. **残留判定。** 系统日志、后台项目历史或 enabled 覆盖项可能仍在。单独记录，不批量清理服务、不重置系统后台项目数据库。不通过发送唤醒请求来验证已停止。直接删除 App 可能丢失注销和恢复入口。

## 8. 网络故障恢复设计

**仅有[内存模拟测试](../../Experiments/Helper/Tests/Recovery.swift)支持以下部分判断。** 正式服务需要可恢复事务。实验 daemon 的 60 秒强制退出仅用于无状态探测，不能用于真实接管。按需 XPC 本身不能保证 Helper 崩溃后即使无人连接也能恢复网络。

- **所有权。** 绑定经系统认证的用户、客户端、连接、会话随机标识、代次、网络服务稳定标识及受管资源。旧请求不得越过新代次。重连需要重新认证并验证恢复凭据。进程存活结合连接中断、父子关系和进程实例身份判断，避免 PID 复用误杀。
- **写入前。** 在用户不可替换的 root 专用目录中保存最少量记录。建议目录 0700、文件 0600，核验所有者及父目录，避免跟随链接。持久化每个字段原值或缺失状态、拟写值、事务阶段和资源标识，再执行变更并回读实际值。按步骤原子更新并确保落盘，允许在任意一步中断后重放。敏感恢复数据只用于恢复，不进入日志。
- **恢复时。** 先确认服务、代次和资源仍归本会话。只恢复仍与最后写入值匹配的目标字段，原本缺失则删除对应字段。已恢复的跳过，外部修改或服务消失时保留现场并报告冲突。例：原代理 A、Wayline 写 B、VPN 改 C，退出时保留 C。值相同也可能有外部重写，证据不充分时不盲目覆盖。
- **失联时。** 正常退出主动恢复并确认。GUI 崩溃或强退后允许有限重连，过期回收自有资源。Core 已确认退出时优先解除失效代理，避免等待导致断网。Helper 崩溃或重启后先核对日志和会话再执行幂等恢复。休眠唤醒后重查时间和网络。授权被撤销可能无法立即恢复，应明确展示未处理项和手动修复入口。
- **模拟范围。** 测试涵盖 0/3/10/30 秒边界、重连身份和代次、重复恢复、撤权、外部修改及 JSON 往返。没有验证真实休眠、断电、持久化一致性、系统写入竞争或开机自动恢复。回收 TUN 时还须证明所有描述符副本的归属与关闭条件。

## 9. 正式接入审查清单

以下是验收条件，未排定开发顺序。

- [ ] 普通代理在未安装、拒绝授权、协议不合及服务不可用时仍能独立使用。界面分别显示服务批准、连接健康、Core 存活与实际接管结果。
- [ ] 正式构建核验两个架构的部署目标、动态依赖、嵌套签名、资源封装、安装位置可写性与信任边界。实验标识、UID 501、硬编码指纹示例及测试控制分支不直接移植。
- [ ] 真实服务端验证每项业务参数，限制请求速率和并发、拒绝重放与越权。Swift 6 回调隔离经过错误路径验证。实验包外客户端首次错误回调触发 SIGTRAP，显式使用 @Sendable 后重跑通过，[原管理端](../../Experiments/Helper/StageC/Manager.swift)相似回调仍需审查。
- [ ] 验证跨用户、同签名其他程序、密钥轮换、损坏包及未授权资源替换情形。不要将实验签名对照工具随正式 App 发布。
- [ ] 在适用的 macOS 15+ 与 Intel、Apple silicon 真机上验证首次授权、更新、迁移、重新批准、撤销、注销、故障恢复和系统重启。开发目录短时成功不能推导登录前可用。
- [ ] 真实系统代理或 TUN 接管单独验证恢复事务、异常退出、VPN 共存和人工修复能力。未具备对应保护时保持该项能力关闭。
