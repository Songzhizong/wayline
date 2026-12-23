# Wayline Network Lab

从本目录执行。先读[研究结论和适用边界](../../docs/research/macos-network.md)。第一阶段为 Swift 6 与 Darwin C 只读观察，不依赖 Go。第二阶段的[回环 DNS 实验](GoProbe/README.md)和第三阶段的[出站核对](Phase3/README.md)需要预先准备 Go 缓存。默认测试无需填写任何真实目标。

## 构建与运行

用普通用户在本目录执行。无需运行 Wayline 或 VPN。不要用 sudo。

```sh
./lab.sh build
./lab.sh test
lab=.build/debug/network-lab
"$lab" capabilities
"$lab" snapshot --label A0
"$lab" verify
"$lab" mark A1
"$lab" diff A0 A1
"$lab" watch 36
```

已安装完整 Xcode 时脚本使用常规 SwiftPM。独立 Command Line Tools 需要指定 Testing.framework 搜索路径，6.4.x 还使用已弃用的 native 构建后端绕过本机 Swift Build 初始化问题。交叉构建可执行 `./lab.sh build --triple x86_64-apple-macosx15.0`。产物在 .build 下对应架构目录。交叉构建可能切换 debug 软链接，运行前再执行一次本机 build。

| 子命令 | 作用 |
|---|---|
| capabilities | 实际采样、显示分组行数和读取异常，检查通知注册。仅 watch 持续接收通知 |
| snapshot --label NAME | 将脱敏快照保存为 .lab/NAME.json，拒绝覆盖 |
| mark NAME | 同样采样，标为人工阶段，可在另一个终端使用。与 watch 按时间关联 |
| diff A B | 比较同一密钥和 schema 的快照，忽略采样时间、监听计数和标记。+ 新增，- 删除，~ 字段变化，? 数据可用性变化 |
| dns / routes / proxies | 采集完整快照，只展示对应脱敏分组与读取错误 |
| verify | 对照 scutil、netstat、route，输出各项结果，不写快照 |
| watch [秒数] | 默认 600 秒，可选 5–3600 秒。输出 watch-随机号-序号，每次采样保存独立快照。可用 Ctrl-C 结束 |

标签只用 1–64 个英文、数字、下划线和连字符，每次使用新标签。不要在标签中填写实际企业信息。上述示例 A0 和 A1 都只是当时状态，不能自行赋予 VPN 归属。成功输出中最后的空字典表示未报告读取错误。命令退出码 0 允许部分可用或对照不一致，须同时查看 issues 和 verify 各项。diff 只能读取本地实验自己生成的文件，不应导入外来 JSON。

## 如何读记录

- start、end、times 和 eventTimes 采用 Foundation Date 默认编码，即从 2001-01-01 UTC 起的秒数。times 是分组开始读取的时间。各来源非原子，path 是最近一次路径回调视图。
- services 按当前网络位置的服务 ID 关联，order 从 0 开始。enabled、state 中的动态 IP、interfaces 的 up/running、path 的可用接口和 lookup 出口分别解读。缺少关联保留未知。tunnel 仅表示 utun 名称类别。
- dns.saved、dns.dynamic、dns.resolvers、dns.files 分别来自持久协议、动态状态、scutil --dns、/etc/resolver 普通小文件。defaultView 表示普通查询区，区内可能有 Supplemental 和 mDNS。scoped 和 service 分开保留。编号会重排，diff 体现配置槽位变化。缺少某项不代表策略不存在。
- routes4/6 是路由表。/0 为默认，/-1 表示掩码未知，@ 为作用域。非 IP 网关标为 link-or-unknown。volatile 仅计数 LLINFO 和 WASCLONED，不记录邻居明细。lookup4/6 是固定文档地址 192.0.2.1 和 2001:db8::1 的无绑定 RTM_GET 查询。只有内核消息，不建立目标连接。无企业目标输入。
- proxy.saved、proxy.dynamic 和 proxy.system 分别表示保存值、动态服务和系统代理视图。协议 enabled 和 HTTP 等单项开关分开记录。PAC 只比较标识，未下载或运行。可选的 scoped 字典仅作补充，不依赖其存在。
- watch 收到事件后合并约 250 ms，在变化后约 1 秒和 3 秒复采。连续两次无关键差异且已静默约 3 秒才标 stable。每轮约 10 秒仍未收敛标 unsettled。每 30 秒补采。持续事件、慢读取和休眠可延后采样。事件时间每种每批最多保留前 256 条，计数独立。临近结束的未采样通知可能只计入终端汇总。stable 只说明观察值暂未变化，必须同时看 issues。无任何重载或修复动作。

## 安全边界

只调用读取 API、固定参数的系统程序和 RTM_GET。观察器不主动解析域名，不进行 HTTP、代理或企业网络探测，不启动内核、Helper 或 VPN，不修改系统网络设置。命令原文仅在内存中处理，标准错误不落盘。只读取网络状态所需字段，不读钥匙串、VPN 文件或应用通信内容。

.lab 目录权限 0700，文件 0600。首用生成 256 位随机密钥，HMAC-SHA256 截取 96 位，用于跨进程关联。保留地址族、前缀长度、时间、顺序、标志和拓扑关系。该目录包含密钥，仍属于敏感本地数据，勿上传、同步或加入版本库。没有自动过期机制。完成同一组实验并停止 watch 后可在本目录执行下列命令清理全部实验快照与密钥。清理后旧代号不可与新会话比较。

```sh
rm -f .lab/*.json .lab/key
rmdir .lab
```

## OpenVPN 配合步骤（R12，本轮已完成，以下供复测）

只在不影响工作时开始。已有 VPN 连接可先保留当前状态，另约断开窗口。无需提供服务名、公司地址或配置。由观察方运行 watch 并记录阶段，用户只在收到阶段提示时操作现有客户端。

1. 确认当前连接状态，未连接时先保持不动，记录断开基线。
2. 手动连接一次。等客户端显示已连接并告诉观察方。待采样稳定后再继续。
3. 手动断开一次。等待稳定，核对原路由、解析配置和代理是否恢复。
4. 再次连接，等待稳定，比较接口身份与下发设置的变化。
5. 按日常需要恢复原连接状态，记录最终快照。任何时刻出现工作影响就结束观察。

无需访问内部网站。切换 Wi-Fi、休眠、全隧道或其他 VPN 配置属于单独场景，本组不要求操作。
