# 独立实验

只需本仓库。各套原型独立构建，不参与 Wayline.app 的编译、打包或普通测试。先按[新 Mac 初始化](../docs/development.md#新-mac-初始化)准备所需工具，再在仓库根目录选择一项。

| 要复核的结论 | 入口 | 范围 |
| --- | --- | --- |
| Swift 快照模型、路由与目标保护 | `./Experiments/Network/lab.sh test` | 合成输入，使用普通用户 |
| OpenVPN 生命周期 | [Network 操作手册](Network/README.md) | 只读观察，使用者手动切换 VPN |
| DNS 解析角色与缓存 | [GoProbe](Network/GoProbe/README.md) | 回环服务，长测约六分钟 |
| DIRECT 与 Socket 对照 | `./Experiments/Network/Phase3/verify.sh` | 需先准备 Go 缓存，无需真实目标 |
| 应用内 XPC 与模拟恢复 | `./Experiments/Helper/Scripts/test-local.sh` | 本机签名，无需注册 |
| [TUN 离线准备](TUN/README.md) | `./Experiments/TUN/test.sh` | 本机签名、描述符交付、回环收发与合成路由恢复，无需注册 |
| [TUN 独立恢复](TUN/README.md#1b-独立恢复入口) | `./Experiments/TUN/build-recovery.sh --test` | 本机签名、跨进程撤销与残留检查，无需注册 |
| [TUN 裸接口实机验证](TUN/README.md#1b-无目标路由的实机验证) | `./Experiments/TUN/utun.sh --build` | 默认仅构建。实机参数需单独授权，会创建临时 utun |
| [TUN 单目标收发](TUN/README.md#1b-回环收发和拒绝对照) | `./Experiments/TUN/utun.sh --build-mihomo-traffic` | 离线规则测试与构建。实机参数需授权临时路由和测试流量 |
| [TUN 运行中故障](TUN/README.md#1c-运行中故障) | `./Experiments/TUN/utun.sh --build-mihomo-faults` | 离线监测测试与构建。实机模式另需授权故障注入 |
| [TUN 启动中断](TUN/README.md#1c-启动中断) | `./Experiments/TUN/utun.sh --build-mihomo-startup` | 离线构建。实机参数需授权临时网卡、单目标路由与进程中断 |
| [TUN Helper 生命周期](TUN/README.md#1c-helper-重启与租约过期) | `./Experiments/TUN/utun.sh --build-mihomo-lifetime` | 离线租约测试与构建。实机模式需另行授权临时路由、回环收发及实验服务中断 |
| [TUN 路由归属](TUN/README.md#1c-路由归属与旧会话) | `./Experiments/TUN/utun.sh --build-mihomo-ownership` | 离线构建。实机参数另需授权临时网卡、回环收发和实验目标改道 |
| [TUN 应用运行时](TUN/README.md#1d-签名应用单目标验证) | 先构建签名开发版应用 | 显式实机验证需授权临时 Helper、单目标接管及测试进程中断 |
| [TUN 出口与 DNS 路径](TUN/README.md#1d-默认路由接管前的出口验证) | 签名开发版与离线 Go 依赖 | 需授权单目标实机验证。保留默认路由和系统 DNS |
| [TUN 双目标事务](TUN/README.md#1d-双目标实机验证) | `./Experiments/TUN/build-recovery.sh --test` | 离线验证。实机需另行授权两个固定主机路由、临时 Helper 和竞争进程 |
| LaunchDaemon | [阶段 C](Helper/StageC/README.md) | 构建和预检可独立执行，注册会改变系统状态 |

先阅读[研究结论与限制](../docs/research/README.md)。在本地非同步目录运行。实验独立于正式工程的签名配置、数据目录和构建产物。不要以 sudo 启动实验脚本。

只提交可复现实验的源码、合成样例和脱敏总结。禁止提交快照、目标、密钥、原始输出、签名产物及系统日志。每次复测记录系统与工具链版本、架构、操作顺序、预期、结果和未覆盖项。不同机器的标识或计数无需相同。
