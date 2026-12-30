<p align="center">
  <img src="Wayline/Resources/WaylineBrand.png" width="80" alt="">
</p>

<h1 align="center">Wayline</h1>

<p align="center">
  <strong>Keep your subscription’s routing rules. Choose the right proxy for each app and service.</strong><br>
  A native macOS proxy and routing client powered by <a href="https://github.com/MetaCubeX/mihomo">Mihomo</a>
</p>

<p align="center">
  <strong>English</strong> · <a href="README.zh-CN.md">简体中文</a><br>
  macOS 15 or later · Apple silicon and Intel · <a href="LICENSE">GPL-3.0-only</a>
</p>

<p align="center">
  <a href="https://github.com/Songzhizong/wayline/releases/latest"><strong>Download the latest release</strong></a> ·
  <a href="#install-and-get-started">Quick start</a> ·
  <a href="#documentation">Documentation</a> ·
  <a href="#build-from-source">Build from source</a>
</p>

![Wayline on a MacBook with live traffic and service checks in Overview and proxy groups in Wayline’s drop-down menu](docs/screenshots/en/hero.webp)

*Screenshots use sample profiles and simulated traffic in an isolated preview. No network settings were changed. The MacBook image combines the overview and menu in a desktop mockup.*

## Route an app or service through a specific proxy

Want several AI services to share one proxy? Open **Routing Rules**, expand **AI Services**, choose an outbound for the group, and enable it. The built-in service library supplies the destination addresses. You can turn individual services on or off and exclude specific addresses.

![The ChatGPT rule in AI Services, with hit counts on the left and the group’s outbound and linked service on the right](docs/screenshots/en/rules.webp)

For finer control, combine an app with a domain or IP address, a port, and a protocol in one rule. For example, send VS Code through a two-hop chain only when it connects to `login.example.org` on TCP port 443. Your browser can still follow your subscription’s rules for the same site.

Wayline checks enabled rules in order. Rule, Global, and Direct modes determine what happens to the remaining traffic. Your rules stay in place when you switch subscriptions, without edits to the subscription YAML.

## Compare proxies against the service you use

Click **Compare Routes** in Overview or in a proxy group. Choose a service, select nodes across subscriptions, and include the current route for comparison. **Testing leaves your routing in place.**

![Seven candidates from two subscriptions compared by latency, service response time, and HTTP result](docs/screenshots/en/selection.webp)

In this example, a node with just 28 ms of latency timed out when contacting the service. Another returned the expected response in 320 ms. From a manual group, choose **Switch Group** to use the selected node. From Overview, choose **Route Service** to route just that service. [A single test](docs/local-runtime.md#服务选线) can’t confirm whether you can sign in or how the route will perform over time.

## Combine subscription nodes with your own proxies

Open **Proxies** to switch groups, test multiple nodes, or sort by latency. Pick a node in a manual group and the rules that point to that group will use your selection.

![Proxy groups and a grid of nodes showing the current selection, latency measurements, and timeouts](docs/screenshots/en/proxies.webp)

Under **My Proxies**, add your own servers, including SSH proxies, or reference nodes from other subscriptions and local profiles. Choose a relay and a final exit to build a two-hop chain. Add that chain to an existing subscription group, or create a personal group with nodes from multiple sources.

## Check subscription health and review changes

Browsing another profile in **Subscriptions** keeps your active profile in use. Check the remaining data, expiration date, and available nodes by region before switching.

![Subscription overview showing data allowance, time remaining, node availability, and regions](docs/screenshots/en/subscriptions.webp)

**Update History** shows what changed and which of your settings are affected. If an update removes a node used by a chain, you can find the reference that needs fixing. Wayline won’t silently send traffic directly when a specified exit becomes unavailable. If a previous version is available, you can preview it before restoring it.

## See where a connection went

In **Connections**, expand an app and select a connection to see the rule it matched and the outbound reported by Mihomo. You can create a rule or block a destination from the same view.

![A Chrome connection traced from the TUN inbound through a matching profile rule to its proxy outbound](docs/screenshots/en/connections.webp)

After changing a rule, click **Verify Routing** in **Routing Rules**, then make a new connection from the original app. Wayline checks the new connection against the rule and marks the result as unknown if there isn’t enough evidence. [How routing verification works](docs/configuration-and-proxies.md#分流验证)

**Experimental Network Analytics (0.4.0, unreleased).** Compare traffic by app, website, service, or exit. The feature is off by default. Enable it from the welcome screen or **Settings → Advanced → Analytics**. Statistics stay on this Mac. Turn on **Record website details** separately to save domains and IP addresses. Turning analytics off hides reports and stops collection. History remains until it expires or you clear it.

## Everyday use on macOS

- **Menu bar and search.** Switch subscriptions or nodes, toggle rules, and check transfer rates from the menu bar. Press **⌘K** in the main window to find features and resources.
- **DNS.** Apply DNS settings to Wayline alone or to the whole Mac. Domain-specific policies and host mappings persist across subscription changes.
- **Backup and restore.** Export subscriptions, proxies, rules, and settings in a ZIP archive with an optional password. Merge or replace data when moving to another Mac.

## Install and get started

1. Download the Apple Silicon or Intel DMG for your Mac and the matching `.dmg.sha256` file from [Releases](https://github.com/Songzhizong/wayline/releases). Verify the SHA-256 checksum, open the DMG, and drag Wayline into Applications. **Builds are self-signed and have not been notarized by Apple.**

   <details>
   <summary>Verify the download or handle a macOS verification prompt</summary>

   If prompted, click **Done** first. Confirm you trust the source and put both files in the same folder. In Terminal, change to that folder, type `shasum -a 256 -c` followed by a space, drag the checksum file into Terminal, and press Return. Check that the correct DMG shows `OK` and confirm the checksum through an independent trusted channel.

   macOS may check the DMG and app separately. Once you have verified the source and checksum, go to **System Settings → Privacy & Security** and look for [**Open Anyway**](https://support.apple.com/en-us/102445) for that specific item. If the option is missing, contact the maintainer or device administrator. Leave the download quarantine attribute intact.

   Stop if verification fails or macOS reports damage, malware, or a device policy restriction. See the [installation guide](docs/distribution.md#安装) in Simplified Chinese.

   </details>

2. On first launch, add a subscription, import a local YAML file, or restore a backup. If you skip setup, open **Subscriptions** to add a profile or press **⌘O** to import a file. Check that the profile is marked **In use**.
3. Choose how to connect. For apps that follow macOS proxy settings, choose [System Proxy](docs/system-proxy.md), authorize WaylineHelper, then turn it on in **Overview**. For local use without admin access, start the local proxy and enter `127.0.0.1` and the HTTP, SOCKS5, or mixed port from Wayline’s settings in your app.
4. Visit a site in that app and check its route in **Connections**.

Wayline follows the system language by default. Choose English or Simplified Chinese in **Settings → General** and relaunch the app to switch languages. In **Settings → About**, check for updates or enable daily checks. Updates download only when you request them. See [updating Wayline](docs/distribution.md#在线升级) in Simplified Chinese.

<details>
<summary>When do I need to authorize the system service again?</summary>

Once the installed helper supports independent core updates, in-app updates and local installs with `--install` retain authorization when only the core changes.

**If an update changes the system service**, users who installed it will need to authorize it again. For a manual upgrade in this case, open **Settings → Advanced → System Service → More (…) → Remove Service for Manual Upgrade…** in the current app.

</details>

## Scope and privacy

- **TUN mode (preview).** For apps that ignore the system proxy, specify a local proxy port or authorize the system service and try [TUN](docs/system-proxy.md#基础-tun). Use TUN on its own or alongside the system proxy. Start with one network, automatic interface selection and default settings. A physical IPv4 connection is required. Wayline pauses standalone DNS protection while TUN is active and tries to restore it when you turn TUN off. See [DNS limitations](docs/dns.md#tun-会话与独立保护) in Simplified Chinese.
- **Routing rules** apply only to traffic that reaches Wayline. App conditions also require an identifiable source process.
- **Local plaintext storage.** Wayline stores subscription URLs, configurations, and proxy credentials in local plaintext files. Release builds use `~/Library/Application Support/Wayline/` and development builds use `Local/` inside the checkout. Keep these directories out of bug reports and shared archives.

## Build from source

On macOS, install Xcode or the Xcode Command Line Tools with Swift 6, Python 3, and the Go toolchain specified in [go.mod](WaylineCore/go.mod). Run these commands from the repository root. The first build fetches dependencies and prepares a local code-signing identity.

```sh
./Scripts/build.sh
open .build/Wayline.app
```

Run the Swift package tests with `./Scripts/test.sh`. For Xcode development, open `Wayline.xcodeproj` after the first command-line build and select the **Wayline** scheme.

## Documentation

[Documentation index](docs/README.md) · [DNS](docs/dns.md) · [Mihomo integration](docs/mihomo-native-integration.md)

The detailed guides are in Simplified Chinese.

- [Profiles, proxy groups, and routing rules](docs/configuration-and-proxies.md)
- [Local proxy runtime and supported configurations](docs/local-runtime.md)
- [System proxy setup, recovery, and removal](docs/system-proxy.md)
- [Project structure](docs/project-structure.md) and [development guide](docs/development.md)

## License

Each [GitHub release](https://github.com/Songzhizong/wayline/releases) provides a separate `Wayline-<version>-WaylineCore-source.tar.gz` with the core, its dependencies, and build scripts. In an official build, open **About Wayline → Open Source Licenses** to download the matching archive.

Wayline’s original code and assets, including the app, WaylineKit, WaylineHelper, and WaylineCore, are licensed under the [GNU General Public License, version 3 only](LICENSE). Third-party dependencies, icons, and GeoIP data retain their respective licenses and attributions.
