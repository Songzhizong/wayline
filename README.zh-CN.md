# Wayline

[English](README.md) · **简体中文**

Wayline 是基于 [Mihomo](https://github.com/MetaCubeX/mihomo) 的 macOS 原生代理客户端。日常沿用 Clash 或 Mihomo 配置的分流规则，有例外时，再按应用、目标地址或端口添加个人规则。例如，你可以为一个应用指定代理节点，其余流量继续按订阅规则分流。

**macOS 15 及以上** · Apple 芯片与 Intel · [GPL-3.0-only](LICENSE)

![Wayline 系统概览设计稿，展示代理状态、实时流量和服务可用性检测](docs/design/overview.jpg)

*系统概览设计稿。*

## 主要功能

- **管理配置。** 添加订阅地址或导入本地 YAML 文件，自动刷新订阅、切换当前配置，也可以在策略组里手动选节点。
- **为特定流量指定出口。** 应用、目标地址和端口可以单独匹配，也可以组合成一条规则。在规则、全局和直连模式下，个人规则都优先生效。
- **核对实际分流。** 在连接详情中查看命中的规则和实际出口，或从系统概览发起服务检测，确认指定网站能否通过所选出口访问。
- **选择哪些应用走代理。** 为单个应用配置本地 HTTP、SOCKS5 或混合端口，也可以启用 macOS 系统代理，让遵循系统设置的应用接入。TUN 接管仍在开发中。

## 安装与首次使用

Wayline 支持简体中文和英文，默认跟随 macOS 的语言偏好。要为 Wayline 单独指定语言，可在「系统设置 → 通用 → 语言与地区 → 应用程序」中选择，随后重新打开应用。

1. 前往[发布页](https://github.com/Songzhizong/wayline/releases)选择适合本机芯片的 Apple Silicon 或 Intel DMG。核对 SHA-256 后打开镜像，将 Wayline 拖入「应用程序」。安装包使用自签名，尚未经过 Apple 公证。遇到系统拦截时请参阅[安装说明](docs/distribution.md)，也可以[从源码构建](#从源码构建)。

   **如果 macOS 提示无法验证 DMG 或 Wayline**，先点「完成」。确认下载来源可信，下载同名的 `.dmg.sha256` 文件并放在镜像旁。在终端进入下载目录，输入 `shasum -a 256 -c`（末尾留一个空格），将校验文件拖入终端并按回车。确认对应镜像显示 `OK` 后，打开「系统设置 → 隐私与安全性」，仅当目标文件旁出现[「仍要打开」](https://support.apple.com/zh-cn/102445)时才确认。镜像和应用可能分别提示。

   如果校验失败、文件损坏、系统提示恶意软件或设备策略禁止安装，请停止安装。没有「仍要打开」时，请联系发布者或设备管理员。请保留下载隔离标记。

2. 打开「配置来源」，点「添加订阅」粘贴订阅地址，或按 **⌘O** 导入本地 YAML 文件。选中要使用的配置，点「设为当前配置」。
3. 在菜单栏选择「启动本地代理」。打开支持手动设置代理的应用，将代理地址设为 `127.0.0.1`，端口填写 Wayline 设置中对应协议的监听端口。这种用法可以跳过服务安装。
4. 在刚配置的应用里访问一个网站，回到 Wayline 查看这条连接。需要使用 macOS 系统代理时，再安装并授权 WaylineHelper，然后在 Wayline 中启用系统代理。

后续可在「设置 → 关于 → 检查更新」选择「更新」，从侧栏或菜单栏查看下载进度，再选择「重启并更新」。也可在「关于」开启默认关闭的自动更新，每天后台检查并下载。Wayline 会备份当前应用并在更新后重启；服务未变时沿用已有授权，并恢复更新前已开启的系统代理。

订阅地址、配置和代理凭据以明文保存在本机。正式版使用 `~/Library/Application Support/Wayline/`，开发版使用工程内的 `Local/`。反馈问题或分享文件时，请勿附上这些目录。

## 从源码构建

在 macOS 上准备好支持 Swift 6 的 Xcode 或 Xcode Command Line Tools、Python 3，以及 [go.mod](WaylineCore/go.mod) 指定的 Go 工具链。在仓库根目录执行以下命令。首次构建会获取依赖并准备本地代码签名身份。

```sh
./Scripts/build.sh
open .build/Wayline.app
```

运行 `./Scripts/test.sh` 可执行 Swift 包测试。使用 Xcode 开发时，先完成一次命令行构建，再打开 `Wayline.xcodeproj` 并选择 **Wayline** Scheme。

## 文档

[文档导航](docs/README.md) · [DNS 管理](docs/dns.md) · [Mihomo 原生能力集成](docs/mihomo-native-integration.md)

- [配置、策略组与个人规则](docs/configuration-and-proxies.md)
- [本地代理运行机制与配置支持范围](docs/local-runtime.md)
- [系统代理的安装、恢复与卸载](docs/system-proxy.md)
- [工程结构](docs/project-structure.md)与[开发指南](docs/development.md)

## 许可证

Wayline 主应用、WaylineKit、WaylineHelper、WaylineCore 以及仓库内其他原创代码与资源均采用 [GNU 通用公共许可证第 3 版（GPL-3.0-only）](LICENSE)。第三方依赖、图标和 GeoIP 数据库保留各自的许可证与署名。
