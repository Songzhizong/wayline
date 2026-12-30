<p align="center">
  <img src="Wayline/Resources/WaylineBrand.png" width="80" alt="">
</p>

<h1 align="center">Wayline</h1>

<p align="center">
  <strong>沿用订阅的分流规则，为每个应用和服务选择合适的出口。</strong><br>
  基于 <a href="https://github.com/MetaCubeX/mihomo">Mihomo</a> 的 macOS 原生代理与分流客户端
</p>

<p align="center">
  <a href="README.md">English</a> · <strong>简体中文</strong><br>
  macOS 15 及以上 · Apple 芯片与 Intel · <a href="LICENSE">GPL-3.0-only</a>
</p>

<p align="center">
  <a href="https://github.com/Songzhizong/wayline/releases/latest"><strong>下载最新版本</strong></a> ·
  <a href="#安装与快速开始">快速开始</a> ·
  <a href="docs/README.md">使用文档</a> ·
  <a href="#从源码构建">从源码构建</a>
</p>

![MacBook 上的 Wayline 概览与展开的菜单栏，显示实时流量、服务可用性和各策略组的出口](docs/screenshots/zh/hero.webp)

*截图来自隔离预览，使用示例配置和模拟流量，未接管网络。首图将概览和快捷菜单合成在 MacBook 屏幕中。*

## 为应用和服务指定出口

想让几个 AI 服务共用一个出口？在「分流规则」中展开预置的「AI 服务」组，选择组出口，再启用规则组。内置服务库已经整理了常用服务的目标地址。组内每条规则都能单独开关，也可以排除特定地址。

![AI 服务组中的 ChatGPT 规则，左侧显示各条规则的命中次数，右侧显示组出口和关联服务](docs/screenshots/zh/rules.webp)

需要更精确的条件时，可以组合应用、域名、IP、端口和协议。例如，只让 VS Code 访问 `login.example.org` 的 TCP 443 端口时走双跳代理，浏览器访问同一网站仍按订阅规则分流。

Wayline 按顺序匹配已启用的规则。「规则」「全局」「直连」决定其余流量的去向。切换订阅后，自己的规则仍可复用，无需编辑订阅 YAML。

## 比较节点访问同一服务的表现

在概览或策略组中打开「服务选线」，选定检测目标，再从不同订阅中勾选候选节点。也可以加入当前分流路径作为对照。**检测期间，现有分流保持不变。**

![跨两个订阅比较七个候选出口，显示常规延迟、服务响应时间和 HTTP 结果](docs/screenshots/zh/selection.webp)

图中一个节点的常规延迟只有 28 毫秒，访问目标服务却超时了。另一个节点在 320 毫秒内返回了符合预期的响应。从概览发起检测时，可以用选中的节点为该服务设置分流。从手动策略组发起时，还可以直接切换组内节点。[单次检测](docs/local-runtime.md#服务选线)只能说明这次请求的结果，无法确认登录状态或长期稳定性。

## 组合订阅节点和自己的代理

在「代理」中切换策略组，批量测速，或按延迟排序。选中手动策略组中的节点后，指向该组的规则就会使用你的选择。

![代理页的策略组和节点网格，显示当前节点、延迟和超时结果](docs/screenshots/zh/proxies.webp)

在「我的代理」中，可以添加自己的服务器（包括 SSH 代理），也可以引用其他订阅或本地配置中的节点。将一个节点用作中转、另一个用作最终出口，就得到一条双跳代理链。把它加入现有订阅策略组，或用个人策略组统一管理多个来源的节点。

## 查看订阅健康度和更新影响

在「订阅」里浏览其他配置不会切换正在使用的订阅。你可以先看剩余流量、有效期和各地区的可用节点，再决定是否切换。

![订阅概览显示当前订阅的额度、到期时间、节点可用性和地区分布](docs/screenshots/zh/subscriptions.webp)

「更新记录」列出资源变化及其对个人配置的影响。如果上游删除了代理链引用的节点，可以据此找到需要修复的地方。指定出口失效时，Wayline 不会擅自改走直连。有可恢复的上一版本时，也可以先预览再恢复。

## 核对连接实际走了哪条路

打开「连接」，按应用展开连接，选择一个请求，查看它命中的规则和内核报告的实际出口。也可以直接从连接创建规则或拦截目标。

![按应用查看代理连接，右侧展示所选连接从 TUN 入站、匹配规则到代理出口的路径](docs/screenshots/zh/connections.webp)

修改规则后，在「分流规则」中点「验证分流」，再回到原应用发起新连接。Wayline 会用新连接核对匹配结果。证据不足时，结果会标为未知。[了解分流验证](docs/configuration-and-proxies.md#分流验证)

在 **0.4.0 开发版**中，可试用实验性功能「网络分析」，按应用、网站、服务和出口查看流量。功能默认关闭，可从介绍页或「设置 → 高级 → 网络分析」启用。统计仅保存在本机。保存域名和 IP 还需单独开启「记录网站访问明细」。关闭后不再采集或展示报表，已有数据保留至到期或手动清除。

## 在 Mac 上日常使用

- **菜单栏与搜索**。在菜单栏切换订阅和节点、启停规则或查看网速。在主窗口按 **⌘K** 搜索功能和资源。
- **DNS**。可以仅为 Wayline 配置解析，也可以保护整个系统。分域解析和 Hosts 设置在切换订阅后仍然保留。
- **备份与恢复**。将订阅、个人代理、规则和设置导出为 ZIP，换机时可合并或覆盖。备份可设置密码。

## 安装与快速开始

1. 从[发布页](https://github.com/Songzhizong/wayline/releases)下载适合本机的 Apple Silicon 或 Intel DMG 和对应的 `.dmg.sha256` 文件。核对 SHA-256 后打开镜像，将 Wayline 拖入「应用程序」。**安装包使用自签名，尚未经过 Apple 公证。**

   <details>
   <summary>如何校验下载，或处理 macOS 无法验证的提示</summary>

   如果弹出提示，先点「完成」。确认下载来源可信，将两个文件放在一起，在终端进入下载目录。输入 `shasum -a 256 -c` 并加一个空格，将校验文件拖入终端后按回车。确认对应镜像显示 `OK`，并通过独立可信渠道核对摘要。

   镜像与应用可能分别触发提示。仅在确认来源和校验结果后，前往「系统设置 → 隐私与安全性」，查看对应项目是否提供[「仍要打开」](https://support.apple.com/zh-cn/102445)。若没有此选项，请联系发布者或设备管理员。请保留下载隔离标记。

   校验失败、文件损坏、系统提示恶意软件或设备策略禁止安装时，请停止安装。详见[安装说明](docs/distribution.md#安装)。

   </details>

2. 首次打开时添加订阅、导入本地 YAML 或从备份恢复。若选择「稍后设置」，可在「订阅」中添加配置或按 **⌘O** 导入文件。确认目标订阅标为「使用中」。
3. 选择接入方式。要让遵循 macOS 代理设置的应用自动接入，选择[系统代理](docs/system-proxy.md)，授权 WaylineHelper 后在概览手动开启。也可选择「仅本地代理」，无需授权。启动本地代理后，在指定应用中填写 `127.0.0.1` 和 Wayline 设置中对应的 HTTP、SOCKS5 或混合端口。
4. 在该应用里访问网站，回到「连接」核对出口。

界面默认跟随系统语言，可在「设置 → 通用」选择简体中文或英文，重新打开 Wayline 生效。在「设置 → 关于」可手动检查更新或开启每日自动检查，点击更新后才会下载。详见[在线升级](docs/distribution.md#在线升级)。

<details>
<summary>升级时是否需要重新授权系统服务？</summary>

已安装支持独立更新内核的系统服务后，在线升级和本地 `--install` 可在仅内核变化时保留授权。

**如果新版更换了系统服务**，已安装该服务的用户需要重新授权。这种情况下，手动覆盖安装前请在原应用中选择「设置 → 高级 → 系统服务 → 更多（…）→ 为手动升级移除服务…」。

</details>

## 使用范围与隐私

- **TUN 模式（试用）。** 忽略系统代理的应用可手动指定本地代理端口，也可在安装并授权系统服务后尝试 [TUN](docs/system-proxy.md#基础-tun)。它可单独开启，也可与系统代理同时运行。建议使用单一网络、自动出站网卡和默认参数，需要可用的物理 IPv4 网络。TUN 期间暂停独立 DNS 保护，正常关闭后尝试恢复。详见 [DNS 限制](docs/dns.md#tun-会话与独立保护)。
- **分流规则的适用范围。** 规则仅作用于进入 Wayline 的流量。应用条件还要求能识别来源进程。
- **本机明文存储。** 订阅地址、配置和代理凭据保存在本机。正式版使用 `~/Library/Application Support/Wayline/`，开发版使用工程内的 `Local/`。反馈问题或分享文件时，请勿附上这些目录。

## 从源码构建

在 macOS 上准备好支持 Swift 6 的 Xcode 或 Xcode Command Line Tools、Python 3，以及 [go.mod](WaylineCore/go.mod) 指定的 Go 工具链。在仓库根目录执行以下命令。首次构建会获取依赖并准备本地代码签名身份。

```sh
./Scripts/build.sh
open .build/Wayline.app
```

运行 `./Scripts/test.sh` 可执行 Swift 包测试。使用 Xcode 开发时，先完成一次命令行构建，再打开 `Wayline.xcodeproj` 并选择 **Wayline** Scheme。

## 文档

[文档导航](docs/README.md) · [DNS 管理](docs/dns.md) · [Mihomo 原生能力集成](docs/mihomo-native-integration.md)

- [配置、策略组与分流规则](docs/configuration-and-proxies.md)
- [本地代理运行机制与配置支持范围](docs/local-runtime.md)
- [系统代理的安装、恢复与卸载](docs/system-proxy.md)
- [工程结构](docs/project-structure.md)与[开发指南](docs/development.md)

## 许可证

Wayline 主应用、WaylineKit、WaylineHelper、WaylineCore 以及仓库内其他原创代码与资源均采用 [GNU 通用公共许可证第 3 版（GPL-3.0-only）](LICENSE)。第三方依赖、图标和 GeoIP 数据库保留各自的许可证与署名。

[GitHub 发布页](https://github.com/Songzhizong/wayline/releases) 单独提供 `Wayline-<版本号>-WaylineCore-source.tar.gz`，包含内核、依赖与构建脚本。正式版可在「关于 Wayline → 开源许可」下载对应版本的内核源码。
