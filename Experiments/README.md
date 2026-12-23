# 独立实验

只需本仓库。两套原型各自构建，不参与 Wayline.app 的编译、打包或普通测试。先按[新 Mac 初始化](../docs/development.md#新-mac-初始化)准备所需工具，再在仓库根目录选择一项。

| 要复核的结论 | 入口 | 范围 |
| --- | --- | --- |
| Swift 快照模型、路由与目标保护 | `./Experiments/Network/lab.sh test` | 合成输入，使用普通用户 |
| OpenVPN 生命周期 | [Network 操作手册](Network/README.md) | 只读观察，使用者手动切换 VPN |
| DNS 解析角色与缓存 | [GoProbe](Network/GoProbe/README.md) | 回环服务，长测约六分钟 |
| DIRECT 与 Socket 对照 | `./Experiments/Network/Phase3/verify.sh` | 需先准备 Go 缓存，无需真实目标 |
| 应用内 XPC 与模拟恢复 | `./Experiments/Helper/Scripts/test-local.sh` | 本机签名，无需注册 |
| LaunchDaemon | [阶段 C](Helper/StageC/README.md) | 构建和预检可独立执行，注册会改变系统状态 |

先阅读[研究结论与限制](../docs/research/README.md)。在本地非同步目录运行。实验独立于正式工程的签名配置、数据目录和构建产物。不要使用 sudo。

只提交可复现实验的源码、合成样例和脱敏总结。禁止提交快照、目标、密钥、原始输出、签名产物及系统日志。每次复测记录系统与工具链版本、架构、操作顺序、预期、结果和未覆盖项。不同机器的标识或计数无需相同。
