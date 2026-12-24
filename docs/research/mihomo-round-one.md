# Mihomo 原生能力第一轮验收与接口交接

2026-12-24，从 `main` 的 `0543006`（身份修复后文件树相同） 开始，起点无暂存、未暂存或未跟踪改动。三份 detached Worktree 各 940 个文件，起始路径、权限与摘要一致。逐项接收相对各自快照的改动，公共接口、共同验收和文档在主工作区整合。仅使用 [go.mod](../../WaylineCore/go.mod) 固定的 v1.19.35 公开接口。下列结果限于合成输入和回环环境。第二、三轮未执行。

## A　完整测速复用原生 URLTest，独立检测保留

- [服务器会话](../../Tests/ServerSessionTests.swift)的混合批次含两个全局、一个自定义和一个仅连接节点。原实现会对三个完整测速节点各做一次独立预检。现有三次目标测速、零额外预检，仅连接调用一次独立检测、零目标请求。模拟两个目标成功、一个超时，加上独立检测成功，汇总正常 3、超时 1。准备失败时独立检测仍执行，未执行的三项可重测。
- [真实回环计数](../../WaylineCore/delay_server_test.go)中 401、403、405 各一次拨号、一次 CONNECT、一次 HEAD，3/3 有延迟。统一延迟在一次拨号上发两次 HEAD。第二次超时时控制端返回 504，原生历史仍有一条首次采样。服务检测的状态码判断和代理链分段计时保持独立。
- [NodesViewModel](../../Wayline/Features/Nodes/NodesViewModel.swift)逐项发布两列状态、地区依据和重测资格。收到响应显示可达，未发起的配置错误显示未执行，无法定位阶段的失败或超时显示未确认。控制端只提供有限状态，不解析文本推测入口失败或 TLS 阶段。仅连接的 SOCKS5 协商、TCP、QUIC 不证明账号可用。没有实际入口证据时清除旧地址，保留手动地区和配置 IP。取消不写失败，保留已完成和未过期的旧项，切换配置或编辑地址后不接收旧回包。

## B　保留独立 DNS 解析，修复出口撤销、预算与取消

[出口切换](../../WaylineCore/dns_switch_test.go)对同名手选和实例更换各发一次缓存查询和一次新查询。基线错误沿用旧出口 4/4，修复后 0/4，旧版本拨号 2/2 被拒。包含一次自动改选的最终对照共 3 次拨号，三个回环服务分别收到 3、1、1 次 POST。自动组内部改选允许延续旧连接，不以当前选择推测已建连接的出口。

- [运行图](../../WaylineCore/run.go)启动或显式替换时在图锁内原子更新私有版本标记，撤销旧中继，包括在途拨号。失效边界是发布新图之前，独立于界面轮询。拨号通道继续校验同父进程。控制端返回 `wayline-dns-version`。[MihomoBridge](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoBridge.swift)回读核验后才发布名称和版本，按实例所有者撤回。临时测速用独立目录和版本，不覆盖运行映射。
- [DNSModel](../../Wayline/Features/DNS/DNSModel.swift)按已加载出口过滤映射。配置应用期间避免混合新版本与旧标签，版本改变唤醒服务。网络快照变化或轮询间隔超过 10 秒时重新装载，清缓存及更新均撤销原批次。过时结果不能写入新缓存。共享查询只在最后一个调用方退出或批次失效后取消。UDP、TCP 均只发一个包，取消发生在首包后，基线超过 250 ms 仍阻塞，整合后分别约 41、29 µs 退出。另验在途代理拨号取消、清空与迟到回包、模拟网络撤销和恢复。
- [策略和诊断](../../WaylineCore/dns_policy_test.go)保留首条分域、逐条备用、系统专用解析优先于 Hosts、节点独立直连及加密限制。专用解析不可用、受保护的预检和未固定引导主机均未发送到模拟公网池。该轮计数只观察了模拟池的随机端口，不能单独证明引导解析未访问标准 53 端口。出口测速实测 5002 ms、1 包，普通诊断含备用 12001 ms、3 包。并行结果区分完成、取消和未观测，无连接证据只标尝试。UDP 与 DoQ 仅直连。

| 回环对照 | 固定版本差异与结论 |
| --- | --- |
| [UDP、TCP、DoT、DoQ](../../WaylineCore/dns_protocol_test.go) | UDP 截断切 TCP，TCP、DoT、DoQ 均可解析。固定引导与证书名分开，DoT、DoQ 错误证书均定位。原生容量 0 仍将第二次带 DO/CD 的同问题命中缓存，四种协议各只收到 1 次请求，独立查询各 2 次。不能代替关闭缓存、诊断或测速。 |
| DoH | Wayline 七例均按预期处理，POST 限定服务成功，降级和跨站重定向均未访问目标，拒绝错误类型、超大包、错 ID 和错问题。原生 GET 被 POST 限定服务拒绝，会访问两个重定向目标，接受错误类型、超大包和错问题。保留单次 RoundTrip。 |
| [用途和双栈](../../WaylineCore/dns_protocol_roles_test.go) | 原生 Main、Default、ProxyServer、DirectServer 各收到 1 次查询，数字地址不发包。慢 A 仍等待，慢 AAAA 可提前返回。私有通道按系统、规则、引导、节点、直连分别处理，保留现有双栈顺序、IPv6 开关和 ECH 限制。调用方取消后原生后台任务至少再存活 50 ms。 |
| 备用与合并 | 原生惰性备用对 NXDOMAIN 和空 NOERROR 各额外查询一次。现有策略两者均为零，SERVFAIL、REFUSED 各按授权备用一次。继续区分用途、DO/CD、TTL 和禁用缓存，去除客户端 ECS。不叠加第二套缓存、重试或跨实现回退。 |

## C　部分复用原生集合，保留受限编译和健康副本

基线新增的首批四项对照均失败。[导入](../../Packages/WaylineKit/Sources/WaylinePersistence/ProxyProviderYAML.swift)、预览和[运行编译](../../Packages/WaylineKit/Sources/WaylineBridgeMihomo/MihomoProviders.swift)统一处理原名、类型排除、覆写、清空拨号代理、显式 use 顺序和跨集合分段排序。动态成员待核验。筛选仍有 4096 字节限制、取消和进度时限。原生 regexp2 无等价的默认时限，内部运行名也不能用于原名匹配。冲突重复、改名碰撞、匹配中止、依赖环和不能保持显式成员顺序的交织阻止应用。空组默认 REJECT，来源明确允许才用 DIRECT。目录索引版本升至 v4。英文枚举按 Mihomo 类型解析，避免依赖翻译文本。

- [配置专项](../../Packages/WaylineKit/Tests/WaylineKitTests/ProviderIntegrationTests.swift)覆盖跨来源同名、别名、更新和固定身份失效。[check](../../WaylineCore/check.go)按最终清单核对组及集合的数量、顺序、运行名、手选和集合拨号依赖，保留规则集丢行检查及最终图审计。外部资源仍按来源授权和版本事务生成内联快照。
- [原生健康与出口](../../WaylineCore/provider_native_test.go)对同 URL、不同期望码 204 和 403 各触发一轮健康任务。共享实例发 1 次 HEAD，两组都判活。按组隔离发 2 次，仅要求 204 的组判活。选择第二出口时第一、第二出口分别收到 0、1 次 CONNECT。只输出使用中的组内切片，不另启全集任务。保留副本有成本，未开放 Provider 自主更新。

## D、E 可依赖的边界

- **D**　用 `RuntimeNames.poolMembers` 的来源 UUID、集合 ID、原名摘要和组 ID 关联 `CompilationRevision.sources`。来源默认成员消失可退到首个可选成员，用户固定身份失效须阻止错绑。保留外部授权、快照版本、末尾拒绝保护和恢复前重新核验。运行名称、显示名或行号单独都不能重建来源。本轮没有改规则语法。
- **E**　沿用 `NodeMeasurement`、`DNSRoutes` 和现有内核选择。运行与临时出口身份交叉检查见 [dns_routes](../../Tests/Runtime/run.py) 和 [RuntimeSessionTests](../../Tests/RuntimeSessionTests.swift)。显式重测始终发请求。不得把 UI 留存、整体历史、某一 URL 的健康记录或普通延迟直接替代另一种测试。自动组改选、临时内核节点解析与运行路径的完全等价性未证明。本轮没有改全局调度。

## 复现与代价

在仓库根目录运行。需要已缓存的固定依赖和开发签名。本轮 Go 全量竞态由起点 32 项增加至 56 项，Swift 515 项通过，包含签名内核离线校验的配置专项也通过。服务器会话使用临时目录和合成数据。菜单开关在本机未挂载时两种尺寸均回报 54×24，修正测试为挂载后与原生小尺寸比较，未修改应用控件。

```sh
(cd WaylineCore && go test -mod=readonly -race -count=1 -v ./...)
(cd WaylineCore && go test -mod=readonly -count=1 -v -run '^TestDNSLoopbackLatency$' .)
./Scripts/test.sh
./Scripts/test-configuration.sh
./Scripts/test-runtime.sh
./Scripts/test-runtime.sh --benchmark
./Scripts/test-runtime.sh --benchmark-providers
./Scripts/test-menu-session.sh
./Scripts/test-menu-session.sh --server-checks
./Scripts/build.sh
git diff --check
```

| 相同合成输入 | 起点 | 整合后 |
| --- | ---: | ---: |
| DNS 冷缓存 P50 / P95 / P99，µs | 133.583 / 266.958 / 395.250 | 172.250 / 332.667 / 356.625 |
| DNS 暖缓存 P50 / P95 / P99，µs | 0.667 / 1.125 / 2.583 | 0.750 / 1.084 / 4.291 |
| 小配置 7 轮中位数，启动 / 手选 / 重载 / 停止，ms | 1577.5 / 3.42 / 1.86 / 4.21 | 1423.9 / 4.97 / 2.21 / 4.35 |
| 大配置 3 轮中位数，解析含合并 / 编译 / 启动 / 手选，ms | 83.7 / 112.4 / 2883.8 / 2919.0 | 82.0 / 153.7 / 2944.0 / 3021.7 |
| 大配置 YAML 字节 / CPU 秒 / 最大 RSS MiB | 56032 / 1.453 / 284.05 | 111104 / 1.684 / 288.70 |
| 大配置采样峰值中位数，文件描述符 / 套接字 | 29 / 14 | 30 / 13 |

DNS 非竞态、冷暖各 200 次，两侧均 400/400 成功、上游 200 包。大配置为 500 个回环 HTTP 成员、两组引用同一集合，不主动发业务流量，业务连接均为零。启动及手选含准备与核验。每 20 ms 采样驱动及子进程，套接字包括本地控制通道和监听，短暂峰值可能漏采。比较起点可在独立快照使用同一 [基准函数](../../Tests/RuntimeSessionTests.swift) 和 [采样器](../../Tests/Runtime/provider_benchmark.py)，只移入该函数、入口分支及测试导入，DNS 基准只移入 [dns_benchmark_test.go](../../WaylineCore/dns_benchmark_test.go)。时间为本机样本，不能推断公网性能。

**未验范围**　只有 Command Line Tools，未验完整 Xcode 共享 Scheme。未提供可核验的同版官方二进制，未做独立发布文件对照。无真实订阅、公网出口、系统代理或 DNS 接管、VPN 切换、特权服务操作。实际休眠唤醒、系统发布与查询验证、续租、故障恢复仅有逻辑或模拟覆盖。未做第二、三轮的完整交叉、运行时压力和隔离验收。

**构建与会话**　本机 arm64 工程版构建和签名验证通过。正常退出请求后原会话仍有面板打开，无法确认编辑是否保存，未强退。另用 `-MockSubscriptionCount 0 -OpenDNS` 启动同一路径的新产物，核对进程已完成启动、可执行文件路径和文件编号匹配、无内核子进程、系统代理未变。验后仅正常退出隔离预览。原会话未切换到新版。三份临时 Worktree 已核对还原、正常移除，主工作区未暂存、提交或推送。
