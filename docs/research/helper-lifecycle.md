# WaylineHelper 生命周期核查

## Build 10 现场与旧版日志

本机 macOS 27.3 (26C62)、Swift 6.4.4、arm64。应用、Helper、Core 在磁盘通过严格签名校验，标识各自独立，同一自签叶证书，没有 Team ID。只将本次签名应用归档和筛选的日志留在本机私有构建目录。未读取业务凭据或导出后台数据库。

| 本机时间 | 可复核事实 |
| --- | --- |
| 00:40:43 至 00:41:02、00:54:35 | 旧版两个 Wayline 进程共出现 5 次 Register 错误 22。同一进程同一时刻 smd 报无法解析调用进程路径，errno 为 2。旧安装曾替换运行中的应用。新流程无需替换应用或从已移走的可执行文件提交注册 |
| 01:15:24、01:21:59 | 内核记录正式安装路径的 WaylineHelper 发生 AMFI Launch Constraint Violation。静态校验不能证明系统允许启动。没有证据将这两次约束错误归因于某个确定的哈希 |
| 02:03:05 | 后台管理进程注册时找到了旧的 disabled、disallowed 记录。Wayline 的 Register 返回错误 1 |
| 02:03:11 至 02:04:35 | authd 多次记录系统后台诊断工具申请 system.privilege.admin，其中一次被取消。Build 10 的等待代码会自动启动该工具 |
| 02:04:17、02:04:35 | 重新提交时后台管理进程找到 enabled、allowed 的记录。相同时刻 smd 的有效判定却为 enabled、disallowed，明确拒绝加载，Wayline 的 Register 返回错误 1。稍后查询任务返回 113 |
| 02:05 | 用户应用仍在，系统域授权覆盖项是 enabled，但系统域没有该任务，无 root Helper，first-launch 未消费，无恢复目录 |
| 02:05:58 后 | 旧进程异步注销成功，smd 完成 bootout。随后应用退出。同签名维护副本读到服务与登录项均未注册。经管理员确认后移除已备份的 Build 10 和旧安装标记，保留个人数据 |

历史错误 22、1 和 AMFI 拦截分别发生在调用路径解析、注册准入和实际启动阶段。以上为本机时间与进程对照，不可仅凭错误数字认定所有同码错误的原因。后台设置名称、活动标记、有效授权、系统任务、实际执行和 XPC 可用性属于不同观测结果。

旧版两次约束违规前，amfid 都报告 -423，无法建立受信任的签名链。Build 11 在本机实际成功启动的四次安装中也都记录了 -423，但没有对应的启动约束违规。证书链信任与固定叶证书的本地签名校验是两项检查。自签名的兼容风险仍在，未修改信任设置，也不把 -423 单独作为启动失败证据。

## 后台活动归组

本机后台管理进程在 02:17:59 回收了包内旧 daemon 及部分应用记录。在 02:18:42、02:24:37、02:25:24 登记新版独立服务时，它明确记录因可执行文件没有 Team ID 而忽略清单中的应用标识。最后一次记录指向 `/Library/LaunchDaemons/local.wayline.helper.plist`。应用与该服务的代码签名都没有 Team ID。相同的自签叶证书可以用于本地 XPC 相互认证，无法满足系统归组的签名条件。

02:31 复查时，Wayline.app 显示“上次后台运行：今天”，WaylineHelper 显示“正在后台运行”。仅有一份系统任务和一个 root Helper。应用级后台活动记录可跨安装保留，无法由名称判断始于哪一次安装。系统曾自行回收部分旧记录，回收时机不受应用控制。只使用原有标识管理应用自己的服务和登录项。

## 实现依据

- [Apple SMAppService](https://developer.apple.com/documentation/servicemanagement/smappservice) 和 [register()](https://developer.apple.com/documentation/servicemanagement/smappservice/register()) 说明内嵌守护进程需要获得批准。本机 SDK 的 ServiceManagement.framework/Headers/SMAppService.h 明示内嵌 LaunchDaemon 的应用必须公证，并要求修改可执行文件或清单后重新注册。当前签名无法满足 [Developer ID 公证要求](https://developer.apple.com/documentation/security/notarizing-macos-software-before-distribution)。未公证在此处是支持边界，无法单独证明实际失败原因。
- [Apple DTS 关于重注册的讨论](https://developer.apple.com/forums/thread/783539) 记录了异步注销后立即重注册失败的案例。[关于启动约束的讨论](https://developer.apple.com/forums/thread/799933) 说明启动方也可以施加约束。保留系统安全策略，避免在后台重写登记。
- [Apple 系统守护进程](https://developer.apple.com/library/archive/documentation/MacOSX/Conceptual/BPSystemStartup/Chapters/CreatingLaunchdJobs.html)、本机 launchd.plist(5)、launchctl(1) 和 [关联应用规范](https://developer.apple.com/documentation/servicemanagement/updating-helper-executables-from-earlier-versions-of-macos) 描述系统清单、固定路径、关联标识和系统域管理。采用传统系统清单并用 [statusForLegacyPlist](https://developer.apple.com/documentation/servicemanagement/smappservice/statusforlegacyplist(at:)) 检查停用状态。Apple 对关联要求 Team ID 匹配，自签名缺少 Team ID，不能承诺设置页的归组和名称。
- [sing-box for Apple](https://github.com/SagerNet/sing-box-for-apple/blob/8029ccb7bf4ea5a306ff269abc0807afb2622925/Library/Network/HelperServiceManager.swift) 管理包内服务并通过客户端查询实际运行版本。[Clash Verge Rev](https://github.com/clash-verge-rev/clash-verge-rev/blob/74031e0d042ccd3e0afcefd8ed7e6a803eb4e06e/src-tauri/src/core/service.rs) 区分系统安装文件、服务健康和维护动作。Wayline 采用独立安装、双向 [XPC 签名检查](https://developer.apple.com/documentation/foundation/nsxpcconnection/setcodesigningrequirement(_:))、安装实例和协议检查。只保留一种 Helper 安装方式，系统登录项仍用 SMAppService.mainApp。

实际安装和验收见[系统代理](../system-proxy.md)。[原型记录](privileged-helper.md)仅反映当时的实验。
