<p align="center">
  <img src="Wayline/Resources/WaylineBrand.png" width="80" alt="">
</p>

<h1 align="center">Wayline</h1>

<p align="center">
  <strong>沿用订阅的分流规则，为需要的应用和网站指定自己的出口。</strong><br>
  基于 <a href="https://github.com/MetaCubeX/mihomo">Mihomo</a> 的 macOS 原生代理客户端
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

![Wayline 在 MacBook 上的系统概览，显示实时流量、分流概况、最近连接和服务可用性](docs/screenshots/zh/hero.webp)

*界面截自 Wayline 的隔离预览，使用示例配置和模拟流量，未接管网络。*

## 为什么选择 Wayline？

已有的 Clash 订阅能处理大部分流量，但你想让几个应用走自己的代理，或给某个策略组多加几个节点？在 Wayline 中，你可以保留原有分流，只调整这些例外。**分流规则、代理服务器和双跳代理链都可以在界面里管理，无需改写订阅 YAML 或编写脚本。**

### 让指定应用访问特定网站时走代理

假设你希望 VS Code 访问 `login.example.org` 的 TCP 443 端口时走双跳代理，浏览器访问同一个网站仍按订阅规则分流。在「分流规则」中拖入 VS Code，填入域名、端口和协议，再选定代理链，一条规则就够了。

![分流规则详情，VS Code 访问指定域名的 TCP 443 端口时使用双跳代理](docs/screenshots/zh/rules.webp)

- **按需组合条件。** 可以只选应用，也可以加上域名、IP、网段或端口范围。拖动调整优先级，Wayline 会提示被前一条规则覆盖或部分重叠的条件。
- **多条规则共用出口。** 将规则移入同一规则组，即可整组排序、启停或更换出口。每条规则保留自己的匹配条件和开关。
- **切换订阅仍可复用。** 分流规则独立保存。进入 Wayline 的流量先匹配已启用的分流规则，「规则」「全局」「直连」只决定其他流量的去向。需要临时停用时，可从菜单栏暂停全部分流规则。

### 把不同来源的节点连成双跳代理

在「代理 → 我的代理」中添加自己的服务器，或直接引用订阅和本地配置中的独立节点。选择前置中转和最终出口，就能保存一条可重复使用的代理链。

<p align="center">
  <img src="docs/screenshots/zh/chain.webp" width="680" alt="代理链编辑器，从示例订阅 A 选择中转，从示例订阅 B 选择最终出口">
</p>

两跳可以来自不同订阅，也可以用订阅节点中转、自己的服务器做最终出口。你可以为每条链设置测速目标，查看全链路响应时间，以及能够区分的中转和出口建连耗时。固定最终出口后，还可跨配置选择多个中转，按优先级故障转移，或根据整条链的延迟自动选择。

### 把自己的代理加进订阅策略组

想让订阅中已有的一整类流量使用这条链？打开「配置来源 → 策略组 → 管理成员」，在右侧「我的代理」中点击代理链旁的 **＋**，保存后就能在原来的手动选择组里选用它。指向这个组的订阅规则都可以沿用。

<p align="center">
  <img src="docs/screenshots/zh/members.webp" width="740" alt="管理成员窗口，左侧保留订阅的六个节点，右侧可添加个人服务器和双跳代理">
</p>

你还可以加入其他订阅的独立节点、排除个别原始成员，或完全自定义列表。订阅更新时保留这些调整。如果上游删除了引用的节点，Wayline 会提示修复，不会把指定出口静默改成直连。

## 检查分流结果

- **从连接反查规则。** 按应用查看连接，核对命中的规则和内核报告的实际出口。可以从连接创建分流规则、向已有规则添加应用或目标地址，也可以直接拦截目标。域名可选精确匹配、各级子域名或主域名及所有子域名。预置的拦截名单可以清空，空名单不会拦截任何连接。
- **检查服务可用性。** 在概览中测试指定网站，查看请求在哪个阶段耗时或失败。
- **独立管理 DNS。** 选择仅供 Wayline 使用或保护整个系统，配置分域解析、加密 DNS 和 Hosts，查看查询记录、比较解析结果。切换订阅不会覆盖本地 DNS 策略。

日常可从菜单栏切换配置和节点、启停分流规则。换机时可将配置、代理和规则一起导出为 ZIP 备份，并按需设置密码。

## 安装与快速开始

1. 从[发布页](https://github.com/Songzhizong/wayline/releases)下载适合本机的 Apple Silicon 或 Intel DMG 和对应的 `.dmg.sha256` 文件。核对 SHA-256 后打开镜像，将 Wayline 拖入「应用程序」。**安装包使用自签名，尚未经过 Apple 公证。**

   <details>
   <summary>如何校验下载，或处理 macOS 无法验证的提示</summary>

   如果弹出提示，先点「完成」。确认下载来源可信，将两个文件放在一起，在终端进入下载目录。输入 `shasum -a 256 -c` 并加一个空格，将校验文件拖入终端后按回车。确认对应镜像显示 `OK`，并通过独立可信渠道核对摘要。

   镜像与应用可能分别触发提示。仅在确认来源和校验结果后，前往「系统设置 → 隐私与安全性」，查看对应项目是否提供[「仍要打开」](https://support.apple.com/zh-cn/102445)。若没有此选项，请联系发布者或设备管理员。请保留下载隔离标记。

   校验失败、文件损坏、系统提示恶意软件或设备策略禁止安装时，请停止安装。详见[安装说明](docs/distribution.md#安装)。

   </details>

2. 打开「配置来源」，点「添加订阅」粘贴订阅地址，或按 **⌘O** 导入本地 YAML 文件。选中配置，点「设为当前配置」。
3. 从菜单栏选择「启动本地代理」。在支持代理的应用中填写 `127.0.0.1` 和 Wayline 设置中对应的 HTTP、SOCKS5 或混合端口。仅使用本地代理时可跳过系统服务安装。
4. 在该应用里访问网站，回到「连接」核对出口。若要让遵循 macOS 代理设置的应用自动接入，请安装并授权 WaylineHelper，再启用[系统代理](docs/system-proxy.md)。

界面默认跟随系统语言，可在「设置 → 通用」选择简体中文或英文，重新打开 Wayline 生效。在「设置 → 关于」可手动检查更新或开启每日自动检查，点击更新后才会下载。详见[在线升级](docs/distribution.md#在线升级)。

已安装支持独立更新内核的系统服务后，在线升级和本地 `--install` 可在仅内核变化时保留授权。

**如果新版更换了系统服务**，已安装该服务的用户需要重新授权。这种情况下，手动覆盖安装前请在原应用中选择「设置 → 高级 → 系统服务 → 更多（…）→ 为手动升级移除服务…」。较早版本请在「设置 → 高级 → 应用管理」中选择「准备更新…」。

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
