# 系统代理与 WaylineHelper

自 Build 11 起，Wayline 使用经管理员明确授权、独立安装的系统 LaunchDaemon。本机自签名，无公证和 Team ID。参见 [Build 10 故障证据和选型](research/helper-lifecycle.md)。下文区分服务可用性和实际网络接管。服务就绪时应用仍可处于停止状态。

## 首次安装正式版

1. 解压对应架构的 ZIP 或打开 DMG，将 Wayline 拖入 Applications。使用 DMG 时先推出镜像，按[安装说明](distribution.md#安装)处理系统提示，从 `/Applications/Wayline.app` 打开。正式数据位于 `~/Library/Application Support/Wayline/`，与工程 Local 分离。请勿关闭 Gatekeeper 或修改信任设置。
2. 首次安装和升级重新授权时，引导只处理系统服务，保留原有代理端口。点“稍后设置”可直接使用本地模式。点“安装并授权”后，在系统弹窗中确认安装。主应用无需替换、提权或重启。只在服务通过验证后自动完成引导。启动代理时若内核无法绑定端口，再按提示处理冲突。
3. 如果提示后台活动受限，在“登录项与扩展”允许 WaylineHelper。另列的 Wayline.app 对应主应用的后台活动，不能代替 Helper 的授权。系统确认后自动检查，回到前台也会刷新。已安装但任务未加载时可在“设置 → 高级 → 系统服务”选择“启动服务”。不会自动修改授权、重新安装或切换服务标识。

### 从旧安装迁移

Build 10 及更早版本可能存在内嵌服务和 root 所有的应用。先用原版停止接管、确认恢复、注销旧服务并完成卸载，保留个人数据。旧版等待界面若重复出现管理员弹窗，请取消并跳过服务引导。确认没有系统任务、Helper 进程及受保护安装文件再安装新版。新服务拒绝覆盖其他安装或旧恢复目录。不要在旧记录不明时删除文件。当前主程序不会再调用旧版本的包内服务注册接口。

## 权限与开发版安装

[服务托管](architecture.md#托管实例与控制权限)覆盖主代理内核。系统代理与 TUN 独立续租和恢复，独立 DNS 解析进程仍属于安装用户。旧版恢复未确认时不覆盖安装或删除恢复记录。

- [ServiceInstaller](../Wayline/App/ServiceInstaller.swift) 由 AppEnvironment 注入。仅前台明确安装、启动缺失任务或移除服务时请求管理员授权。验证应用、内核及 Helper 的签名标识与固定叶证书。在 root 私有暂存目录复核二进制、摘要、权限和固定清单。主应用仍属安装用户。
- 清单 `/Library/LaunchDaemons/local.wayline.helper.plist` 为 root 所有，0644。程序 `/Library/Wayline/WaylineHelper` 和 `/Library/Wayline/WaylineCore` 均为 root 所有，0755。安装时生成独立 UUID，记录安装用户与应用路径。清单指定固定参数、Mach 服务及 AssociatedBundleIdentifiers。只向系统域提交这一份清单，交由 launchd 启动和故障重启。
- [HelperClient](../Packages/WaylineKit/Sources/WaylineSystemProxy/HelperClient.swift) 区分文件缺失、安装不完整、系统限制和待核验。使用 SMAppService.statusForLegacyPlist(at:) 读取有效状态。仅引导或明确发起的授权等待每两秒查询，离开、跳过或维护时结束。无后台提权、全局数据库读取或修复。只有 SMAppService.mainApp 管理登录启动。
- 每次 [XPC 操作](../Packages/WaylineKit/Sources/WaylineSystemProxy/HelperClient.swift)校验签名、用户或 root 身份、随机数、进程身份、安装 UUID 和对应协议。v2 处理系统代理和维护，v3 处理独立 DNS，v5 管理托管内核，v6 管理 TUN 会话，v7 只更新托管内核。旧 v4 不再用于启停。健康检查和托管启动校验已安装的 Helper 与 Core，接管还要求系统明确允许。普通用户本地代理不要求安装服务。

### 基础 TUN

**日常入口已使用服务托管和原生 Listener。** 服务从受保护位置启动固定的 `run-managed-v1`，不执行客户端指定的路径。应用经独立管道提交配置并接收启动结果。托管状态下核验当前受监督进程的签名和监听，独立 DNS 仍核验桌面用户的进程。仅本地代理也可保持托管，移除或重装前先完全停止。

[监督器](../Packages/WaylineKit/Sources/WaylineHelper/TUNSupervisor.swift)发放一次启动授权。内核创建设备前标记本次会话，正常关闭并确认设备释放后清除标记。首次启动预算 30 秒，正常租期 12 秒，应用约每 3 秒续租。配置应用期间由重载流程核对内核状态，心跳继续检查网络，Helper 仍逐次核对授权和挂载标记。同一应用可同时持有系统代理和 TUN 会话。TUN 与独立 DNS 保护互斥。

撤销后先允许内核自行关闭 Listener。无响应时限时停止本次进程。[恢复检查](../Packages/WaylineKit/Sources/WaylineHelper/ManagedCore.swift)用审计令牌确认旧实例，仍有挂载标记时调用 `verify-native-detach-v1` 只读检查设备和关联路由。恢复未确认时保留记录，拒绝新接管和卸载。`--recover` 同时保留旧外部 FD 日常记录恢复。真实授权、异常退出与整机恢复仍待验证。

### 开发服务

首次运行 `./Scripts/build.sh` 并直接打开 `.build/Wayline.app`，在「设置 → 高级 → 系统服务」点击「安装并授权」。只在前台明确操作时请求管理员确认。若系统限制后台活动，请允许 **WaylineDevSvc**。后续正常退出再从相同路径构建打开，无需复制 GUI 或重复注册。已有服务不会被构建脚本替换。旧脚本 `Scripts/install-helper-app.sh --install` 仅打开已签名的工程版。

| 项目 | Debug | Release |
| --- | --- | --- |
| 应用签名标识 | `local.wayline.app.dev` | `local.wayline.app` |
| 内核签名标识 | `local.wayline.core.dev` | `local.wayline.core` |
| 任务与 Helper 签名标识 | `local.wayline.helper.dev` | `local.wayline.helper` |
| 受保护程序 | `/Library/WaylineDev/WaylineDevSvc` | `/Library/Wayline/WaylineHelper` |
| 托管内核 | `/Library/WaylineDev/WaylineCore` | `/Library/Wayline/WaylineCore` |
| 托管进程记录 | `/private/var/run/local.wayline.helper.dev.core` | `/private/var/run/local.wayline.helper.core` |
| 旧 FD 恢复目录 | `/private/var/run/local.wayline.tun.dev` | `/private/var/run/local.wayline.tun.release` |

Debug 使用独立的 Mach 服务、安装记录和恢复目录。Helper 只信任安装用户、固定签名证书与开发标识，额外核对调用进程位于安装时记录的应用路径。该路径只用于比对，运行中的 root 服务不从工程目录加载程序。同路径重建应用时，Helper 与 Core 的签名代码均兼容才复用服务。旧安装缺少托管 Core 或版本不符时，可在「设置 → 高级 → 系统服务」重新安装。变更证书、路径或不兼容协议前先用原开发版移除服务。系统撤销批准时需重新允许。

两套服务的写入均由系统网络偏好锁和代理冲突检测保护。开发版还在锁内检查正式版恢复记录。已有代理时不自动覆盖。启动 TUN 前应完全停止另一版本的代理，避免其出站再被捕获。两个版本共用原生 TUN 互斥锁，不能同时创建日常 TUN。

## 状态与恢复

[SystemCapture](../Wayline/App/SystemCapture.swift) 按顺序执行变更。Runtime 验证监听后才申请接管。HTTP 和 HTTPS 优先共用 HTTP 端口，SOCKS5 优先独立端口，各自可回退 Mixed。开启认证时拒绝接管。启用的远程代理、PAC 或自动发现会阻止接管，保留原设置。自动选择取 IPv4、IPv6 主服务中首个可用物理服务。手动选择可多选，必须包含该服务。不按 utun 编号识别 VPN。

[本地代理冲突](../Packages/WaylineKit/Sources/WaylineProxyService/LocalProxyConflict.swift)仅在本次接管单个网络服务、系统生效和保存的代理端点一致、已启用项均为本次要接管的 HTTP、HTTPS 或 SOCKS 且指向 `127.0.0.1` 时提供以下操作。主窗口可选「保留现状」，不修改系统设置。本地监听保持运行。

| 现有端口 | 主窗口与菜单栏操作 | 停止接管或异常恢复 |
| --- | --- | --- |
| 各协议均指向本次已验证的 Wayline 监听 | 重新接管 | 关闭已确认的代理项 |
| 均为其他端口且可独占绑定 | 清理并接管 | 关闭已确认的代理项 |
| 均为其他端口且已占用 | 临时切换 | 恢复原代理 |

混合或无法核实的情况保留原设置。Helper 仅在内存中保留上一次请求，确认时重新核对调用进程、接管参数、签名监听、网络服务、代理端点和端口状态。确认仅适用于这一次请求，后续网络切换不复用。端口占用情况不能证明设置由哪个软件写入。

[事务](../Packages/WaylineKit/Sources/WaylineProxyService/Transaction.swift) 持有文件锁与 SCPreferences 锁，先保存恢复目标和写入意图，再提交、应用和读回。只有已保存配置与动态全局代理都匹配才发布成功。恢复文件为 root 私有 `/Library/Wayline/Recovery/recovery.plist`，目录 0700，文件 0600，含原始配置，禁止复制进日志或备份。校验失败时停止自动写入。按服务 ID 逐项恢复，以启用标志、地址和端口为一组，例外列表与简单主机名单独比较。外部变化保留，发生冲突时退出整次接管。系统没有可供该接口使用的写入者身份，完全相同的外部重写无法识别。

网络事件合并后重读。默认开启「网络恢复或切换时自动重新接管」。已接管后 IPv4 和 IPv6 主服务都消失时，Helper 保留租约和原服务上的代理，继续核验监听归属和已保存配置，应用显示等待网络。同一服务回来时核验动态代理，不重复写入。主服务变化时先核对旧配置，再恢复原服务并按当前范围检查新服务和代理冲突。外部修改、主服务超出手动选择范围、租约失效或恢复未确认时停止自动接管。用户关闭开关会释放相应租约。首次开启仍需有可用主服务。

网络短暂变化不会触发内核重启。正常关闭接管默认保留本地代理。受控重启先恢复系统设置，重新核验监听后才恢复接管，期间可能直连。热重载保持监听。Controller 样本失败时有限复查，接管期间至多每分钟尝试一次受控重启。没有 Kill Switch。

| 情况 | 处理与边界 |
| --- | --- |
| 正常退出 | 先恢复后停内核。未能确认恢复时不写正常退出标记 |
| GUI 强退、XPC 中断或卡住 | 应用约每 3 秒单独续租，每次重新握手，不依赖内核采样和 TUN 心跳。Helper 每 2 秒检查，签名监听消失或 12 秒租约到期后恢复。新 GUI 不认领旧租约 |
| Helper 或双方崩溃、重启 | 依赖 launchd 在批准仍有效时重启服务，检查残留，失败约 30 秒后重试。唤醒复核，睡眠跨越租期可结束接管 |
| 授权撤销、包损坏、日志损坏 | 无法保证独立恢复。重新批准或使用下方应急方法。不要删除恢复文件以绕过错误 |
| 异常退出后再次启动 | 暂停自动接管，启动时检查服务。确认恢复后再手动启动。登录项与 Helper 独立管理 |

### 系统代理热切换

内核处于「仅本地代理」且回环监听配置与运行中完全一致时，开启系统代理直接复用监听。冷启动、端口变化和局域网共享仍走原检查。接管前继续核对运行版本、签名和监听归属。关闭接管按原偏好决定是否保留本地代理。

菜单栏在鼠标松开时结束跟踪并执行命令，保留键盘和辅助功能操作。Helper 提交后立即读回，尚未生效时由全局代理变更通知唤醒并重新核验。注册后再读一次以覆盖注册前的变化，漏通知时每 75 毫秒复查，等待上限 900 毫秒。更新已安装的开发服务需按原流程移除并重装。

[Intel 开发版热切换实测](research/system-proxy-validation.md#系统代理热切换)记录菜单栏与概览的开关耗时及恢复范围。

## 独立应急恢复

仅在授权修复本机网络后执行。先停止发起新接管，正常退出 Wayline。GUI 无法运行时，直接使用已安装的受保护 Helper，无需 Controller、GUI 或可用的 XPC 服务。

```sh
sudo /Library/Wayline/WaylineHelper --recover
```

上述命令适用于 Build 11 正式服务。独立开发服务使用 `sudo /Library/WaylineDev/WaylineDevSvc --recover`。旧版仅使用已核验的原受保护副本中的 Helper。

对照接管前的记录，在「系统设置 → 网络 → 对应服务 → 详细信息 → 代理」分别检查 HTTP、HTTPS、SOCKS、自动发现、PAC、绕过列表和简单主机名。若安装包不可用或日志损坏，逐服务手动还原确认属于本次操作的字段，保留其他程序后改的设置。无法确认的项目先保留。不要批量关闭代理或删除网络服务。用正常客户端复查连通性。原始 PAC 和地址只供本地核对。

## 更新与卸载

- 当前版本发起[在线升级](distribution.md#在线升级)时，先比对新版与已安装 Helper 和托管 Core 的签名代码、证书、标识和 launchd 配置。Helper 与清单一致且内核验签通过时，恢复系统网络并停止旧内核，保留原服务安装 UUID。当前版本在在线更新和[本地覆盖安装](distribution.md#本地自用-dmg)后核对该 UUID 和首次设置记录，按[代理启动策略](settings-center.md#代理启动策略)决定是否接管。旧版传来的恢复参数也只用于核对服务身份。接管前仍需通过端口、权限和运行时检查。
- **独立更新托管内核。** 在线升级和本地 `--install` 在仅 Core 变化时，先替换应用，由新位置的签名应用通过[独立入口](../Wayline/App/UpdateLaunch.swift)向已授权的 Helper 发送内核数据。应用核对服务安装 UUID、后台权限、签名和包内摘要。[Helper](../Packages/WaylineKit/Sources/WaylineHelper/CoreUpdate.swift) 只在原内核退出、代理与 DNS 租约结束、恢复通过后写入受保护目录的固定暂存文件，校验发布证书、内核标识、架构和可执行类型，原子交换后复验，失败则换回。应用替换回滚时再按旧包同步。正常启动、接管和健康检查仍要求包内与已安装内核的签名代码一致。首次升级到支持该接口的 Helper 仍需重新授权。直接在 Finder 拖入应用不执行该同步步骤。
- 正式版 Helper 和 Core 仅重新签名时，正常退出原应用后即可覆盖更新。新版按应用的签名证书和服务标识验证包内及已安装的两个程序，逐架构校验签名并比较 CodeDirectory 摘要，再完成原有的 XPC 握手和恢复检查。通过后复用已授权的服务。若 Helper 或任务清单变化，或通过 Finder 手动替换含不同 Core 的应用，替换前可在原应用的「设置 → 高级 → 系统服务 → 更多（…）」中选择「为手动升级移除服务…」。较早版本的入口是「应用管理」中的「准备更新…」。已覆盖且提示服务版本不符时，可在首次设置或高级设置选择“重新安装”。应用先核对旧服务的恢复状态并移除，再安装新版和检查连接。旧服务协议不兼容时，需用原版恢复并移除。旧版的 Helper 文件校验记录不能证明新增的跨权限托管路径已通过实机验收。
- 「为手动升级移除服务…」先校验当前包，生成并验证用户应用支持目录下的 `Previous-Wayline.zip`（0600），仅保留一份。备份失败保留现状。随后记录当前运行类型、停止接管和内核、移除特权服务并核验退出。保留登录项和数据。若旧服务已移除，即使最初选择了「稍后设置」，新版也会等待重新授权，验证成功后执行所选启动策略。
- “移除服务”只移除系统任务和服务文件。“卸载 Wayline”还会注销登录项并将应用移到废纸篓。默认保留个人数据，只有主动勾选并再次确认才清除用户数据和偏好。外部备份保留。取消或某一步失败时，已经完成的步骤不会自动逆转。
- 移除前先确认恢复。活动服务必须通过认证的 drain 检查。未运行的服务只能在管理员复核任务和进程均不存在、身份匹配、恢复记录不存在后移除。仅卸载指定清单，等待进程退出，再次核对恢复目录。存在异常文件、恢复未完成、签名或来源不匹配时停止。不会根据 PID 杀进程。
- 若已安装的 Helper 签名完整、服务标识正确，但发布证书与当前应用不同，首次设置和高级设置会提示用原版恢复并移除。若网络已恢复，可在「登录项与扩展」停用旧 WaylineHelper，从服务卡片的更多菜单移除，或继续应用内卸载。输入独立核实的旧安装说明中的 40 位证书指纹后，管理员流程重新验证旧 Helper 的所有架构、受保护的安装记录、所有者和固定清单。只在任务和进程均不存在、无待恢复记录时清理。旧指纹只在本次移除期间使用。重新安装后按系统提示允许后台活动。
- 直接拖走 GUI 无法卸载独立服务。运行中的客户端检测到移走时尝试恢复并退出，Helper 继续承担租约和恢复保护。请从原路径打开同签名、同版本的应用完成卸载。

### 卸载后的后台活动

本机 macOS 27.3 对自签名 Build 11 分别显示两行。Wayline.app 显示主应用的[后台活动](https://support.apple.com/en-us/125671)和最近运行时间，与“登录时打开”分开。WaylineHelper 对应独立的系统服务，负责系统代理设置与故障恢复。两行同时存在时只有一个 root 服务。清单已声明主应用标识，系统因缺少 Team ID 忽略了关联，见[系统日志与归组条件](research/helper-lifecycle.md#后台活动归组)。

`./Scripts/check-uninstall.sh` 不提权，只核对本应用的安装路径、系统任务和 root 进程。退出码 0 表示检查范围内未发现残留，1 表示发现残留，2 表示无法确认。个人数据单独报告。后台活动名称与历史由 macOS 管理，卸载不保证条目消失。Apple [后台任务管理说明](https://support.apple.com/guide/deployment/manage-login-items-background-tasks-mac-depdca572563/web) 中的全局重置不适用于单应用卸载。无需操作其他应用或编辑共享数据库。

### 开发版清理

在安装服务的工程路径停止接管，核验恢复，从系统服务的更多菜单移除开发服务。确认 `system/local.wayline.helper.dev`、对应清单和 `/Library/WaylineDev` 均已移除。工程应用和 Local 数据保留。旧版受保护调试副本仅在原版注销后使用 `./Scripts/archive-helper-app.sh --development` 归档，勿用于独立开发服务或正式安装。

## 验收入口

普通回归用 `./Scripts/test.sh`、`./Scripts/test-configuration.sh`、`./Scripts/test-runtime.sh`、`./Scripts/build.sh`、`./Scripts/test-helper.sh` 和 `./Scripts/test-menu-session.sh --local-runtime`。隔离测试使用临时记录和模拟系统设置，监听归属测试使用真实签名回环内核。实机客户端可只编译 `./Scripts/verify-system-proxy.sh --compile-only`。

以下步骤仅在分别获得安装注册、实际接管、目标访问及故障实验授权后执行。

1. 在本机私下记录各服务原始设置、网络位置和 VPN 状态。准备好应急命令和独立终端。确认没有冲突，在安装副本完成注册和健康核验。先测试仅本地代理不会变更系统设置。
2. 使用已确认可用的出口，选择不在例外列表内的独立 HTTPS 静态测试资源，提前取得响应体 SHA-256。开启系统代理。不要设置显式代理。用环境变量 WAYLINE_TEST_URL 和 WAYLINE_TEST_SHA256 提供无凭据、无查询参数的测试地址与摘要，执行 `./Scripts/verify-system-proxy.sh --live`。脚本使用 URLSession 默认代理解析，拒绝重定向，检查代理指标、200 和响应摘要，不输出正文或地址。
3. 同时在 Wayline 连接页确认该时段的新连接、目标、实际规则、出口和收发字节。必要时对照独立目标服务器的访问记录和来源。三方证据不一致时不能判通过。关闭接管后核对系统设置、原路径和本地保留偏好。
4. 分别复测端口变化、热重载、退出、外部修改单协议、网络切换、OpenVPN 连接与断开、休眠唤醒。故障实验逐项独立授权，确认对象身份后模拟 GUI、Core、Helper 和双方失联、撤权和重启。每次检查系统恢复、日志残留和外部设置，未恢复前不进入下一项。

实机结果按版本保留在[系统代理与服务实机验收](research/system-proxy-validation.md)。[Build 11](research/system-proxy-validation.md#build-11-实机验收)覆盖服务生命周期，实际接管与恢复见[旧版本网络验收](research/system-proxy-validation.md#旧版本网络验收记录)。
