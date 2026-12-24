# Mihomo 第三轮独立评审和隔离验收

2026-12-24，macOS 27.3 arm64、Swift 6.4.4，固定 [Mihomo v1.19.35](../../WaylineCore/go.mod)，仅使用公开接口、合成输入、回环服务器和隔离应用。保留[第一轮](mihomo-round-one.md)和[第二轮](mihomo-round-two.md)原始记录。以下比较明确区分前轮对照和本轮实测。

## 五阶段总表

| 阶段 | 最终判断 | 已验证行为与保留理由 |
| --- | --- | --- |
| 1 个人测速 | 完整测速复用原生 URLTest | 移除完整测速的独立预检。仅连接模式不访问目标，仍需要 ServerProbe。链路分跳观测单独保留。 |
| 2 DNS | 保留独立解析和出口适配 | 五种协议重跑。原生零容量仍能命中缓存，备用查询、取消及 DoH GET、重定向、内容检查与现有策略不同。代理拨号走内核，禁止失效后静默直连。 |
| 3 集合 | 部分复用 | 使用内核解析和执行，按原名、身份、来源及稳定顺序编译。不同期望码共享实例会串用健康状态。保留组内副本、受限正则和同源及文件边界。 |
| 4 规则 | 部分复用 | 原生执行表达式、匹配和已验证的经典规则值校验。内核可接受错误参数或跳过行，保留计数、引用、结构、来源定位、进程和 UDP 拒绝保护。 |
| 5 测速协同 | 部分复用 | 借用实际适配器，独立手测历史，不复用后台记录。DNS 通过自动组拨号仍可能改变后续出口，强制临时内核会改变节点解析。 |

## 评审和整合

起点为 main 的 `0543006`（身份修复后文件树相同），相对 `1597be2` 的已提交差异仅涉及方案文档。工作区有 74 个已跟踪改动、20 个新增文件，暂存区为空。按路径、权限和 SHA-256 建立 960 个文件的清单，摘要 `788297342123951e273434f5407fe890a806f0fd5b602f2ec36667bf3ed0f836`。两个新评审者在独立 detached Worktree 只读核对同一内容，生成物置于副本外。对无法判明作者的起始内容一律保留。主代理在主工作区串行补用例、修复并同步增量，没有收取整树补丁或覆盖前轮文档。

- 网络评审者独立复现换代未排空、二次 HEAD 和保留字冲突。复验 DNS 和测速 44 项，在含别名换代修复的 `8e8bb322` 快照另跑独立 Go 对照 5/5。
- 配置评审者核对来源与引用、规则定位、重载和资源权限，发现混合捕获编号差异和测试构造遗漏。在 `8e8bb322` 独立复验 Swift 34/34、Go 11/11、重新链接的签名会话 7/7。取消候选、接纳撤销并换代、拒绝跨网络和接口恢复均实际执行。
- 最后仅修改协议标签与双语断言。两份清单均为 `4a06d652`，网络评审者比对简中、英文 Localizable 源表与编译结果各 561 项。主工作区重跑双语界面、构建和应用会话。回收前核对副本内容、暂存区和忽略文件，只撤销已知同步内容。首次还原因副本初始 umask 不同中止，确认仅组及其他用户权限不同后还原副本权限，逐文件匹配干净基线再正常移除。未强制删除、提交或推送。

## 确认问题及回归

按触发后的实际风险排序。前两轮工作尚未提交，不能仅用 HEAD 判断具体引入轮次。

| 风险与来源 | 触发、证据及影响 | 修复与可复现用例 |
| --- | --- | --- |
| 高，既有排序和排除问题，内置名规范化后也影响 DIRECT | 纯显式组按反引号段重排可把直连提到首位。排除 Selector 时嵌套组仍可被选中，个人组还会漏掉内置成员排除。 | [ConfigurationCatalog](../../Packages/WaylineKit/Sources/WaylineApplication/ConfigurationCatalog.swift)、[PersonalCatalog](../../Packages/WaylineKit/Sources/WaylineApplication/PersonalCatalog.swift)保留显式优先级，按配置名及内核类型比较。核对[预览、选中项及编译顺序](../../Packages/WaylineKit/Tests/WaylineKitTests/ProviderIntegrationTests.swift)与[原生对照](../../WaylineCore/provider_native_test.go)。 |
| 高，集合改名兼容缺口 | ICU 与 regexp2 对特殊替换、越界及命名和普通捕获混排解释不同。改名后找不到默认节点会选到首位 DIRECT。 | [GroupSettings](../../Packages/WaylineKit/Sources/WaylineDomain/GroupSettings.swift)拒绝无法证明一致的写法。七组反例在编译前阻断。带反斜线、特殊占位符、前导零、越界或含 `(?<` 且引用非零编号的模板可能需改写，含部分原本可用的后顾断言。 |
| 高，前轮恢复保护缺口 | 同资源、不同网络或出站接口，端口冲突时曾恢复旧路径。 | [LocalProxy](../../Wayline/App/LocalProxy.swift)传递网络代号，[Bridge](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoBridge.swift)恢复前核对代号和接口。两项均停止并撤销出口，仍有效的同快照允许重新校验恢复。见[签名会话](../../Tests/RuntimeSessionTests.swift)。 |
| 高，出口版本与发布时机 | 候选被拒后主要出口错误。相同 YAML 取消候选曾撤掉当前别名，接纳撤销后旧版本也曾继续有效。 | [RuntimeSession](../../Packages/WaylineKit/Sources/WaylineRuntime/RuntimeSession.swift)接纳后才通过 didActivate 发布。Bridge 将别名变化送入安装流程，代价是可能需要重启。主要出口与已生效标签绑定，停止清除。见[应用会话](../../Tests/LocalAppTests.swift)及签名会话。 |
| 高，DNS 保护与换网缺口 | 旧编辑草稿遗漏新学到的专用后缀，测试域受保护时可能将专用应答算给被测服务器。相同 DNS 参数下切换网络，旧测速和连接仍可能复用。 | [DNSModel](../../Wayline/Features/DNS/DNSModel.swift)合并保护后缀、拒绝受保护的测速样例。服务与测速上下文包含网络代号，编辑器和列表丢弃迟到结果。[服务器会话](../../Tests/ServerSessionTests.swift)覆盖面板关闭状态。未观察或声称真实用户数据外发。 |
| 高，前轮手测换代未覆盖真实替换 | 阻塞统一延迟首包后成功替换，旧任务 1 秒仍未退出，解除阻塞时发第二包，排队旧请求可命中新图。 | [控制端](../../WaylineCore/controller.go)和[运行宿主](../../WaylineCore/run.go)在同一锁下核对运行代号、登记与撤销，Swift 调用方显式传代号。[实际替换](../../WaylineCore/delay_health_test.go)返回 204，旧请求 503，HEAD 2→1，残留 1→0，竞态样本 114.917 µs 排空。 |
| 中，既有诊断歧义 | 有明确地址的服务器 ID 与 baseline、private、policy 重名时三例目标查询均为零。 | [探测](../../WaylineCore/dns_service.go)只将空地址占位项当成指令。[三例](../../WaylineCore/dns_policy_test.go)各收到一次目标请求，显式诊断仍遵守保护。 |
| 低，已有翻译及测试问题 | 编辑器协议标签误译。测试在整份 YAML 搜索端口数字可能误中运行标识。新字段还导致一个测试构造缺参。 | [本地化](../../Wayline/Resources/Localizable.xcstrings)改为 Proxy protocol 并增加双语断言。[编译测试](../../Packages/WaylineKit/Tests/WaylineKitTests/CompilationTests.swift)核对实际监听字段，补齐 Active 初始化。 |

## 五组交叉验收

| 阶段 | 主工作区回环观测 |
| --- | --- |
| 1、5 | 完整 3 次、独立预检 0。仅连接 1 次、目标请求 0。401、403、405 各一次拨号、CONNECT 和 HEAD，3/3 可计时。统一延迟同连接两次 HEAD，第二次超时 504。两种内核 6/6 后续出口符合健康结果，A/B 每组 HEAD 3/1。取消前末包已到达，首包或第二包取消后不再发包，旧结果和手动历史均为零。换网关闭一次、排队派发零、重测两次请求两次。 |
| 2、5 | 运行与临时节点解析器/模拟系统计数分别 2/0、0/2。URL-Test 与 Fallback 的 A 拨号失败触发健康 HEAD 0/1，显式重测和后续流量走 B。轮询测速经 A，随后走 B。没有跨出口暗重试。 |
| 3、5 | 筛选后 A/B 实际 CONNECT 0/1。要求 204、403 的两组共享时仅一次 HEAD 却均判活，分开后两次 HEAD 仅一组判活。 |
| 3、4 | 集合、组和经典规则同时更新，热替换拒绝仍走 A，重启走 B，撤销后走 A 且旧组消失。固定身份缺失拒绝。签名来源定位 6/6，主规则、子规则、经典集合错误可定位 3/3。未知错误只给范围。资源内容变化或凭据撤销不恢复。 |
| 2、3、4 | 预热、挂起、重载、保护和恢复的请求流为 A、A、B、B，保护期无外发。带与不带 no-resolve 分别查 0/1 次并走 A/B。三种模式核对个人规则优先及 UDP 拒绝。显式切换误用旧出口 0/4，旧标签拒绝 2/2，含自动改选共 3 次拨号、POST 3/1/1。UDP、TCP 各只发首包，取消后约 36、32 µs 退出。测速与诊断总预算实测 5001、12001 ms，共四包。 |

## 同机基线与资源复核

起点是第三轮修复前的实际整合代码。两侧均在主工作区运行下表入口。经典规则起点取第二轮同一测试的记录，另列说明。耗时受签名、调度与系统负载影响，不据此推断公网收益。

| 项目 | 第三轮起点 | 整合后 |
| --- | --- | --- |
| DNS 冷缓存 200 次 P50 / P95 / P99，µs | 189.292 / 331.208 / 383.500 | 221.625 / 323.833 / 372.083 |
| DNS 暖缓存 200 次 P50 / P95 / P99，µs | 0.834 / 3.083 / 5.792 | 0.792 / 1.583 / 7.167 |
| 小配置 7 轮中位数，启动 / 手选 / 重载 / 停止，ms | 1568.522 / 3.569 / 1.786 / 3.987 | 1419.759 / 3.645 / 1.736 / 3.863 |
| 500 个节点、两组，3 轮中位数，解析 / 编译 / 启动 / 切换，ms | 87.731 / 163.034 / 3036.756 / 3142.920 | 85.625 / 160.365 / 3001.495 / 3097.693 |
| 大配置 CPU 秒 / 峰值 RSS MiB / 峰值 FD / 套接字，各列中位数 | 1.730 / 288.98 / 29 / 14 | 1.710 / 289.47 / 29 / 12 |

- DNS 两侧均 400/400，200 次上游请求。冷缓存中位数及暖缓存 P99 上升，未证明整体加速。单跑 classicalRuleCompilationSample，千行规则预热后 5 次中位数 34.332 ms，第二轮记录为 33.484 ms。
- 大配置各 111104 字节，不发业务连接。[采样器](../../Tests/Runtime/provider_benchmark.py)每 20 ms 合计驱动及子进程，含监听和控制套接字。起点峰值套接字 14、14、12，整合后 12、14、12。第二轮的 18 未复现。补充观察在临时驱动中对同一 RuntimeSession 循环调用 [benchmarkProviders](../../Tests/RuntimeSessionTests.swift) 五次，每次 stop 后等待 200 ms，以 fstat 统计驱动 0 至 4095 号描述符，每轮均为 3 个 FD、0 个套接字。合计采样峰值 30 个 FD、14 个套接字。
- 压力覆盖 30 次启动、100 次重载和 1000 次请求及快照。四次采样均为 22 个 FD、21 个 goroutine，RSS 27712→35376 KiB，CPU 1.2%→3.5%。另发 32 个回环 UDP 会话，空闲到期后连接 32→0、FD 54→22、goroutine 95→31。旧连接可能延迟释放，不能排除短时峰值或长期资源增长。

## 主工作区复现与结论

使用已有依赖缓存，GOWORK 和 GOPROXY 均为 off。下列命令分开执行，共用构建目标须先固定测试副本。所有构建和会话均未启用真实接管。

```sh
(cd WaylineCore && go test -mod=readonly -race -count=1 -run '^Test(DNS|Delay|Service|ChainTiming|ProcessGuard|LocalTCPPeer|PeerLookup)' .)
(cd WaylineCore && go test -mod=readonly -race -count=1 .)
(cd WaylineCore && go test -mod=readonly -count=1 -v -run '^TestDNSLoopbackLatency$' .)
./Scripts/test-configuration.sh
./Scripts/test.sh
./Scripts/test-runtime.sh
./Scripts/test-runtime.sh --race
./Scripts/test-runtime.sh --stress
./Scripts/test-runtime.sh --benchmark
for i in 1 2 3; do ./Scripts/test-runtime.sh --benchmark-providers; done
./Scripts/build.sh
./Scripts/test-menu-session.sh --server-checks
./Scripts/test-menu-session.sh --local-runtime
```

- Go 专项竞态 55 项、全量竞态 68 项通过。配置脚本覆盖回环沙箱和禁网校验，Swift 528 项通过，包含单独运行包时按条件跳过的两个签名检查。普通包实际执行 526 项。运行时普通、竞态、压力分别通过。
- 本机 arm64 构建、应用及内核签名验证通过。local-runtime 先执行默认菜单会话，再跑签名应用会话。中英文分别核对规则位置、无监听、错误候选的主要出口，深浅窗口、键盘焦点、缩放、服务器空状态、测速两列和 DNS 详情。隔离截图目检后不入库。1000 次选组穿插配置与规则编辑，组合和准备各 2 次，核验安装 1 次。刷新挂起时撤销凭据和停止均完成。
- 旧工程预览通过应用正常退出，未强退。使用 `-MockSubscriptionCount 0 -OpenDNS` 启动工程内 `.build/Wayline.app`，核实新进程已完成启动、可执行路径及 inode 匹配、无内核子进程。
- 相对起始清单变更 40 个文件，其中 34 个代码、测试或资源文件，6 个文档。仅新增本记录。当前工作区合计 79 个已跟踪改动、21 个未跟踪文件。无暂存，两个前轮记录内容不变。已核对新增文件、引用、脱敏和差异，前轮删除的 5 个文案键未发现残留直接引用。仅剩原主工作区。当前 HEAD 缺少所有未提交成果，不能仅以 HEAD 复现或用于要求 Git 清单一致的正式源码打包。

## 失败、未复现和未验边界

1. 已确认的红灯用例见上表。一次临时驱动使用构建期间可被替换的内核路径，校验报 untrustedCore。固定签名副本后通过，未降低校验要求。复验发现测试缺少 dnsVersion 参数，补齐后重新编译通过。工具链仍有 SwiftPM native 弃用、既有 Swift 警告及隔离应用启动时的系统沙箱提示，未作为验收依据。
2. **无法稳定复现**　起点 TestDNSParallelTraceAndDeadline 一次失败，原断言单跑 100 次未复现，不能证明曾实际发出备用查询。套接字和上下文到期通知有先后差异，[上游](../../WaylineCore/dns_upstream.go)补查实际截止时间，回归同时核对主备包数和截止时间，复跑 100 次通过。一次整份 YAML 标记断言失败未记录具体命中值，不能断定由随机数字触发。第二轮 18 个套接字峰值未复现。
3. **环境或材料缺失**　只有 Command Line Tools，未验完整 Xcode 共享 Scheme。无经过核验的同版官方二进制，未做额外官方文件禁网对照。当前合成导出为 3 份，历史 51 份缺清单和生成方式。未做 Intel、其他 macOS 版本、正式分发和长期运行验收。
4. **未授权的实机检查**　未读取真实订阅、访问公网出口、切换 VPN、操作真实系统代理或 DNS 接管、TUN、特权服务。真实休眠唤醒、分域变更、租约续接与故障后的系统恢复未验。模拟网络和回环结果只说明对应逻辑。
