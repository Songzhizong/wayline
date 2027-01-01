# WaylineCore 回环验收

运行 [`./Scripts/test-mihomo-baseline.sh`](../../Scripts/test-mihomo-baseline.sh) 可独立对照未应用 Wayline 补丁的 Mihomo 模块与当前工作区。默认要求全部 20 项和 HTTP 附加检查通过。`--require T01 T02` 会单独报告指定编号的覆盖缺失，仍执行完整矩阵，不按编号筛选。T04、T08 分项核对，HTTP 包含 6 个离线样例和 7 个下载路由样例。T09 的静态和 503 对照不能代替主用例。历史预期见[第一轮实测](../../docs/research/mihomo-baseline.md)，当前取舍见[第二轮](../../docs/requirements/archive/0.4.0/mihomo-integration-simplification-plan.md#已确定的取舍)。

T18 同时要求 Go 契约与 Swift 编译后的 `external_provider` 回环。T19 另按静态、内联、文件三种来源分别核对 `server`、`SERVER`、混合大小写、精确键优先。每项都要求经来源 DNS 解析并由 A 接收。指定前置代理时验证 A→B 且不查询来源 DNS。仅 Go 用例通过不能补齐这些路径。

运行 `python3 -B Tests/Runtime/test_gates.py -v` 单验缺项和退出判断。[启动失败契约](../../WaylineCore/main.go)要求 `failed` 事件及退出码 1。预期失败还要匹配错误码，撤销在途启动也要核对失败事件和退出码。退出 0、其他非零码、被信号终止或出现竞态报告均不能充当预期失败。就绪后的主动停止、强杀另按生命周期用例判断。

各入口使用的宿主不同，按验证目标组合执行。

| 入口 | 实际覆盖 |
| --- | --- |
| `./Scripts/test-configuration.sh` | 普通 Go 测试分回环和禁网两组，随后向完整 Swift 包测试提供签名 Core 与合成国家库。外部回放和发布包依赖可选输入 |
| `./Scripts/test-runtime.sh --stress` | 包含普通运行。签名 Debug Core 配 Swift Fixture 运行 `external_provider`，另有 `wayline_compare` 竞态对照、进程和 Swift 会话 |
| `./Scripts/test-runtime.sh --race` | 无附加标签的竞态测试和竞态 Core，未传 Fixture，不运行 `external_provider` |
| `./Scripts/test-mihomo-baseline.sh --require HTTP T{01..20}` | 同版未修改模块对照，无附加标签的 Core 配 Fixture 运行 `external_provider`，另用 `wayline_loopback` 对照预览，T17～T20 的 Go 契约逐项检查竞态版测试实际通过 |

T09、T10 确认原集合删除 B 时，分别检查无关路径和实际使用该组的路径都实收 A。另验未知身份、空组拨号依赖、失败切换和修复。签名会话另验候选失败后旧图恢复，以及候选和旧图均失败。不能用单次启动成功代替这些结果。

使用仓库根目录的 `Scripts/test-runtime.sh`。Python 入口为 `python3 -B Tests/Runtime/run.py CORE FIXTURE [--stress]`，需要 macOS、普通用户和启用断言的 Python 3。FIXTURE 与供 CoreChecker 校验的 WaylineCore 放在同一目录。仅传入本工程构建的程序。

- 宿主运行在单次使用的私有目录中。实验的 sandbox-exec 策略只允许回环和 Unix Socket，不能用于代替 check 的完整禁网策略。
- macOS 15 的沙盒会拒绝映射地址 `::ffff:127.0.0.1`。Go 1.27 探测双栈能力时会把绑定失败的 `EPERM` 视为系统仍支持该地址，导致后续 IPv4 UDP 发包被拒绝。测试沙盒对被拒绝的绑定返回 `EADDRNOTAVAIL`，让 Go 在此环境下使用 IPv4 套接字。若 UDP 断言失败，`delivered` 表示测试目标收到载荷，`received` 表示客户端收到回包。
- 仅使用临时生成的本地设置和虚构凭据。代理只向测试目标转发，A 还可连接 B 或明确拒绝的测试服务。app.invalid 由受控 SOCKS 服务在本地处理。自动组与其他用例使用同一签名内核和受控回环服务。
- 同一版 Mihomo 解析原始样例和 Swift 编译结果，对照成员顺序、默认选择和回环拨号。健康检查对照在解析前将样例 URL 换为受控回环地址，检查任务数、状态码、历史和退役，包括集合改名后的再次命中和被排除的显式成员。
- 运行 `./Scripts/test-mihomo-baseline.sh --require HTTP T{01..20}` 时，规则集生命周期对照包含两次原生 20 秒超时。核对下载出口和次数、零间隔重启、过期缓存、损坏与恢复、撤销在途请求及两个目标的实际出口。见[阶段 5C](../../docs/research/mihomo-baseline.md#阶段-5c-复验与交接)。
- 独立 DNS 与运行内核共用私有目录。规则集经域名节点下载时，在发布新代理映射前核对节点查询及 SOCKS 请求。手选、重载和受控重启完成后，先保持旧 DNS 映射并核对实际出口，再提交新映射。连续发包跨越重载和 DNS 接纳，逐个核对回包、接收记录和拨号目标。用 SOCKS 实测跟随智能策略的直连域名，分别统计默认 DNS、代理 CONNECT 和目标收包。覆盖冷暖缓存、在途取消、数字地址和 `no-resolve`。
- 每次请求使用独立的随机载荷。目标按最后一跳的实际来源端口关联受控代理发出的连接，TCP 双跳核对两个代理各自收到的 SOCKS 目标。UDP 双跳逐跳核对数据报的来源端口，独立于 ASSOCIATE 的 TCP 路径。负例同时检查目标记录和响应。无收包结论限于该用例的观察窗口。
- 生命周期覆盖 TCP/UDP 占用、停止、重载上传中退出和重启。UDP 校验使用同一个发送端口切换目标、Mixed 与 SOCKS 入口、规则和手选成员，并延迟发送旧回包以检查版本隔离。核对关闭共享时保存的认证不影响回环 TCP、UDP 和端口占用检测。开启局域网认证后的回环转发由签名监听测试覆盖。
- 压力选项运行 30 次启停、100 次重载和 1,000 次短请求及连接查询。RSS、CPU、描述符只反映短期采样。无需给普通 Swift 测试启动服务。
- 临时端口预留与实际绑定之间存在竞争。冲突时应先核对监听结果，禁止操作其他进程。应用匹配用例核对 HTTP、SOCKS 和 Mixed 的实际 processPath 和出口，另在 strict 和 always 下热加载、替换和移除进程条件，检查路径、名称及不匹配时的出口。Darwin 27 上曾用系统 Bash 和 Homebrew Bash 启动同一脚本复现不同的跨进程 TCP 表可见性。签名或启动方式变化后需重跑。

单独运行 `./Scripts/test-runtime.sh --race`，先在普通构建标签下重复冷启动原生健康检查，再以 Go -race 宿主测试 TCP、UDP、认证、手选和重载。并发测试在两套互不共享节点名称的配置间切换，逐条检查独立目标记录，禁止回退 DIRECT。报告仅保留在单次工作目录，检测到竞态或子进程退出异常即失败。该模式不包含主动杀进程、签名校验、Swift 编译器及压力用例。

构建后执行 `python3 -B Tests/Runtime/run.py WaylineCore/.build/WaylineCore --udp-expiry`，单独观察 32 个跨版本 UDP 会话的空闲回收。第一次发包会启动常驻 UDP 工作线程，因此预热后记录基线。
