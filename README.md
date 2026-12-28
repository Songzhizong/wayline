<p align="center">
  <img src="Wayline/Resources/WaylineBrand.png" width="80" alt="">
</p>

<h1 align="center">Wayline</h1>

<p align="center">
  <strong>Keep your subscription’s routing rules. Choose your own proxies for the apps and sites that need them.</strong><br>
  A native macOS proxy client powered by <a href="https://github.com/MetaCubeX/mihomo">Mihomo</a>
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

![Wayline on a MacBook showing live traffic, a routing summary, recent connections, and service checks](docs/screenshots/en/hero.webp)

*Screenshots show Wayline running in an isolated preview with sample profiles and simulated traffic. Network settings are unchanged.*

## Why Wayline?

Your Clash profile already handles most of your traffic. What if you want to send one app through your own server, or add a few nodes to an existing proxy group? **Wayline lets you manage routing rules, servers, and two-hop chains without editing subscription YAML or writing scripts.**

### Route one app’s requests to a specific site

Suppose you want VS Code to use a two-hop chain for TCP connections to `login.example.org` on port `443`. Your browser should still follow your subscription’s rules for the same site. In **Routing Rules**, drag in VS Code, enter the domain, port, and protocol, then choose the chain. One rule covers it.

![A routing rule routes VS Code through a two-hop chain only for the specified domain and TCP port 443](docs/screenshots/en/rules.webp)

- **Combine only the conditions you need.** Match an app alone, or narrow the rule by domain, IP address, network, or port range. Drag rules to reorder them. Wayline flags overlaps and rules fully covered by an earlier one.
- **Share an exit across rules.** Put rules in a group to move them together or change their exit in one place. Each member keeps its own conditions and switch.
- **Keep your rules when you switch profiles.** Wayline stores routing rules separately and checks them first for traffic it receives. Rule, Global, and Direct modes determine what happens to everything else. You can pause all routing rules from the menu bar.

### Build a two-hop chain across profiles

Under **Proxies → My Proxies**, add your own servers or reference individual nodes from subscriptions and local profiles. Pick a relay and a final exit, then save the chain for reuse.

<p align="center">
  <img src="docs/screenshots/en/chain.webp" width="680" alt="The chain editor uses a relay from Example Profile A and an exit from Example Profile B">
</p>

The two hops can come from different subscriptions. You can also use a subscription node as the relay and your own server as the exit. Choose a test URL for each chain to measure end-to-end response time. When available, Wayline also shows how long it took to establish each hop. With a fixed exit, you can choose several relays across profiles and switch between them by priority or end-to-end latency.

### Add your proxies to an existing subscription group

Want a whole category of traffic to use that chain? Open **Profiles → Proxy Groups** and manage the group’s members. Under **My Proxies**, click **+** next to the chain and save. Select it in the original manual group to use it for the rules that already point there.

<p align="center">
  <img src="docs/screenshots/en/members.webp" width="740" alt="The group keeps its six subscription nodes on the left, with personal servers and a two-hop chain available to add on the right">
</p>

You can also add individual nodes from another subscription, exclude specific members, or define the entire list yourself. Your changes survive subscription updates. If a referenced node disappears, Wayline flags the broken reference instead of silently sending traffic directly.

## Check where your traffic goes

- **Trace a connection.** Group connections by app and inspect the matched rule and the actual outbound route reported by Mihomo. Create a routing rule, add an app or destination to an existing rule, or block a destination. Choose an exact domain, a wildcard at any supported level, or the domain and all its subdomains. You can clear the built-in blocklist at any time. An empty list blocks nothing.
- **Test a service.** Check a site from the overview to see which stage of a request took the most time or where it failed.
- **Manage DNS independently.** Apply DNS settings to Wayline alone or to the whole Mac. Route queries by domain, use encrypted DNS, manage host mappings, and compare results in the query log and diagnostics. Switching profiles leaves your DNS policy intact.

Use the menu bar to switch profiles and nodes or toggle individual rules. When moving to a new Mac, export your profiles, proxies, and rules together in a ZIP backup with an optional password.

## Install and get started

1. Download the Apple Silicon or Intel DMG for your Mac and the matching `.dmg.sha256` file from [Releases](https://github.com/Songzhizong/wayline/releases). Verify the SHA-256 checksum, open the DMG, and drag Wayline into Applications. **Builds are self-signed and have not been notarized by Apple.**

   <details>
   <summary>Verify the download or handle a macOS verification prompt</summary>

   If prompted, click **Done** first. Confirm you trust the source and put both files in the same folder. In Terminal, change to that folder, type `shasum -a 256 -c` followed by a space, drag the checksum file into Terminal, and press Return. Check that the correct DMG shows `OK` and confirm the checksum through an independent trusted channel.

   macOS may check the DMG and app separately. Once you have verified the source and checksum, go to **System Settings → Privacy & Security** and look for [**Open Anyway**](https://support.apple.com/en-us/102445) for that specific item. If the option is missing, contact the maintainer or device administrator. Leave the download quarantine attribute intact.

   Stop if verification fails or macOS reports damage, malware, or a device policy restriction. See the [installation guide](docs/distribution.md#安装) in Simplified Chinese.

   </details>

2. Open **Profiles**. Choose **Add Subscription** to paste a subscription URL or press **⌘O** to import a local YAML file. Select the profile and choose **Use This Profile**.
3. Choose **Start Local Proxy** from the menu bar. In a proxy-aware app, enter `127.0.0.1` and the HTTP, SOCKS5, or mixed port shown in Wayline’s settings. You can skip helper installation for this setup.
4. Visit a site in that app and check its route in **Connections**. To include apps that follow macOS proxy settings, install and authorize WaylineHelper, then enable the [system proxy](docs/system-proxy.md).

Wayline follows the system language by default. Choose English or Simplified Chinese in **Settings → General** and relaunch the app to switch languages. In **Settings → About**, check for updates or enable daily checks. Updates download only when you request them. See [updating Wayline](docs/distribution.md#在线升级) in Simplified Chinese.

Once the installed helper supports independent core updates, in-app updates and local installs with `--install` retain authorization when only the core changes.

**If an update changes the system service**, users who installed it will need to authorize it again. For a manual upgrade in this case, open **Settings → Advanced → System Service → More (…) → Remove Service for Manual Upgrade…** in the current app. In earlier versions, choose **Prepare to update…** under **Application management**.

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

Wayline’s original code and assets, including the app, WaylineKit, WaylineHelper, and WaylineCore, are licensed under the [GNU General Public License, version 3 only](LICENSE). Third-party dependencies, icons, and GeoIP data retain their respective licenses and attributions.
