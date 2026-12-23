# 第二阶段回环实验

只在独立工程运行。普通用户、macOS、Command Line Tools、Python 3、Go 1.27.5 及已缓存并匹配 go.sum 的依赖。无缺失依赖时可离线构建。首次使用请先按[新 Mac 初始化](../../../docs/development.md#新-mac-初始化)单独准备依赖，实验脚本保持离线。不要直接启动 .build 中的探针。

```sh
cd GoProbe  # 从 Experiments/Network 开始
./build.sh
python3 -I suite.py quick
python3 -I suite.py long
```

quick 约半分钟，long 需至少 360 秒。两者分别更新 Reports/phase2-quick.jsonl 和 phase2-long.jsonl。失败时检查退出状态，报告中 Pass 表示满足用例断言，受控错误也可能是预期结果。long 每行 Events 为同一进程截至该时刻的累计记录，不可将各行查询数相加。AtMS 从各自进程启动起算。服务代号仅在同组内比较。Case 为用例，Result 为最终结果，Question 为合成标签与类型或 SOCKS5 角色，Action 表示计划响应或收到的地址类型。仅记录到达本实验端点的请求，未做系统抓包。

## 隔离

- build.sh 限定 GOPROXY=off、GOSUMDB=off、GOTOOLCHAIN=local、GOWORK=off、-mod=readonly。使用本地模块缓存、正式工程同版依赖清单的独立副本，CGO_ENABLED=1、macOS 15、外部链接。仅构建本机架构。无签名身份、钥匙串或管理员操作。
- [run-local](run-local) 清空继承环境，为每个用例建立临时 HOME 和 TMPDIR。固定 [loop.sb](loop.sb) 在 macOS sandbox-exec 下默认拒绝网络，仅放行 localhost，限制常见系统解析服务与配置文件访问。每次套件先执行全禁网和回环放行两组本地 bind 对照，失败即停。此工具依赖本机支持，不提供无沙箱回退。对照仅验证本地绑定权限，未尝试向外部地址发送流量。
- DNS 和回显服务只使用系统分配的 IPv4 回环端口。DNS 不递归。文档地址只作合成答案，从不用于实际拨号。代理请求通过固定目标检查，仅允许本例的目标。SOCKS5 对端在本地完成协议交互，双跳用同一连接内嵌两次握手，不转发外部请求。禁用系统 hosts、进程识别、配置下载、NTP、TUN 和外部控制。没有读取第一阶段私有快照。
- 原版探针使用未修改的 mihomo v1.19.35 模块。显式 DNS 端点和 SystemResolver 均指向本地夹具。Go 运行环境设置 netdns=go，A5 另固定 Dial。不会将合成名称交给 macOS 系统 DNS。A1 和 A4 仅测数字地址。DNSServiceGetAddrInfo、系统默认域名、真实分域与 Network.framework 域名路径跳过。
- B16–B18 用独立 synthetic 构建。[overlay.py](overlay.py) 只复制上游模块到 .build，替换 DNS 输入、服务器地址到本地端口的映射和两台兜底端点。保留原有时间常量、客户端列表及回退选择。未写 Go 模块缓存。该变体不可用于生产。原始 SystemResolver 不在真实配置上运行。
- 只允许固定用例。无外部 URL、订阅、企业名、用户目标或服务端口参数。若沙箱不可用、依赖未缓存、没有可用回环端口或断言失败，保持失败状态，不降级至外部服务。

## 文件

[Native.swift](Native.swift) 为独立原生对照。[fixture.go](fixture.go) 提供合成 DNS 及记录器。[main.go](main.go) 包含解析矩阵。[flow.go](flow.go) 包含官方 Mixed 入站、规则、DIRECT 和代理握手。[refresh.go](refresh.go) 仅编译进 synthetic 版本。结论和跳过项见 [第二阶段报告](../../../docs/research/macos-network.md)。
