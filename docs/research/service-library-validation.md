# 服务库首包发布与在线更新验收

**2026-12-28（北京时间），服务库首包已发布，定时发布已开启。** [Service library 正式运行](https://github.com/Songzhizong/wayline/actions/runs/52156185667)由维护者手动触发，使用 [main 的 e29f87b](https://github.com/Songzhizong/wayline/commit/e29f87b5b0b4f8c228623db1d9167b62b933c0cf)。本次仅发布服务数据，未创建 Wayline 应用标签或 Release。后续操作见[发布操作](../requirements/service-library.md#发布操作)。

## 首包与审核结果

| 核对项 | 结果 |
| --- | --- |
| 分支顺序 | [a10431c](https://github.com/Songzhizong/wayline/commit/a10431c78baf9c29efa43dc5526fca197b06ced0) 写入数据包和许可声明，[94b3401](https://github.com/Songzhizong/wayline/commit/94b340195026c359c1b23e89d4524995715bec01) 仅新增签名清单，激活时间为 2026-12-27 18:59:21 UTC |
| [清单](https://github.com/Songzhizong/wayline/blob/94b340195026c359c1b23e89d4524995715bec01/manifest.json)与[数据包](https://github.com/Songzhizong/wayline/blob/94b340195026c359c1b23e89d4524995715bec01/b1cc8c67-4f19-7306-f056-c7a678d63043.json) | 格式 1，官方修订 `b1cc8c67-4f19-7306-f056-c7a678d63043`，46,910 字节，与 `e29f87b` 的内置包逐字节一致 |
| 数据包 SHA-256 | `7813eacbb6e83577f067bc3993258a72054fee018e450801cdab7cc605837cfa` |
| 目录 | 6 类 32 个服务，714 条地址条件，包括 144 个精确域名、556 个域名后缀、9 个 IPv4 网段和 5 个 IPv6 网段 |
| 上游 | V2Fly `20261225104325` 与 Telegram 官方前缀表，来源摘要与内置包一致 |
| 审核报告 | [检查模式](https://github.com/Songzhizong/wayline/actions/runs/52155660949)和正式运行的 `report.json` 逐字节一致，`held` 和 `changed` 均为空。首次发布为已有内置数据建立签名清单 |

`coveredIgnored` 共 11 条。YouTube 1 条、Spotify 3 条、Instagram 2 条、Facebook 2 条、TikTok 1 条、GitHub 2 条。已逐条核对[审核决定](../../Configuration/Services/review.json)和实际父域。忽略这些广告或遥测条目不会从域名后缀中扣除对应地址，它们仍可能匹配。

[最初的检查](https://github.com/Songzhizong/wayline/actions/runs/52155453562)因 GitHub Releases API 匿名限流返回 403。修复后仅为固定的上游版本查询附加 Actions 临时令牌，重定向和数据下载不携带令牌。8 项生成器测试通过。用首包作为上版重新生成，未产生新包或清单。这次复验在本地执行，未触发第二次正式发布。

## 客户端在线验证

在 macOS 27.3、arm64 上，用独立签名的临时测试应用加载项目公钥、[更新模型](../../Wayline/App/ServiceLibraryModel.swift)、[验签与存储实现](../../Packages/WaylineKit/Sources/WaylinePersistence/ServiceUpdates.swift)和真实 Mihomo 内核。通过正式下载地址访问 GitHub，使用隔离数据与示例规则。仅启动本地代理，未设置系统代理或接管 TUN。

| 场景 | 观察结果 |
| --- | --- |
| 正式下载与验签 | 首次请求提示下载失败，原因未定位。随后清单、数据包及声明均返回 HTTP 200，内容与分支一致。OpenSSL 和客户端 CryptoKit 验签通过 |
| 内置版本与线上相同 | 手动检查记录成功时间，重复检查未产生多余候选，有效修订不变 |
| 隔离旧版，代理停止 | 将示例服务地址替换为测试值并设置较早的修订时间。手动检查和到期的后台检查均取得正式包，通过预检后生效，保留上一份数据 |
| 隔离旧版，代理运行中 | 下载后只暂存，当前会话和磁盘有效库保持旧版。停止并再次启动本地代理后使用首包，候选清除 |
| 备份与官方版本混合 | 保持官方修订相同，为一个服务模拟恢复内容。在线检查仍生成可接替该服务的候选，未将恢复内容误认作完整官方数据 |
| 损坏与回退 | 分别篡改签名和包内容，均被拒绝。当前库损坏时回退上一版，两份都损坏时回退内置库 |

四条在线路径（同版、停止、运行中、后台检查）保存的签名清单和包体与正式文件一致，用户规则内容及修订保持不变。后台检查的首次测试只等了 45 秒，短于调度器的 60 秒轮询周期。将测试等待上限延至 135 秒后通过，未修改客户端间隔。5 项[服务库测试](../../Packages/WaylineKit/Tests/WaylineKitTests/ServiceLibraryTests.swift)也通过。

## 验证边界

在线验收使用一次性测试程序构造旧版数据，未发布第二个官方版本。仓库中的 `--local-runtime` 回归使用临时密钥，不覆盖正式下载地址。首次正式运行验证了手动签名与推送，尚未观察 GitHub 定时触发和后续真实修订。临时测试应用验证了更新路径，未覆盖正式安装包升级或第三方应用的登录、播放和地区差异。复测见[服务库验收](../acceptance.md#服务库验收)，未完成事项统一维护在[服务库专题](../requirements/service-library.md#剩余工作)。
