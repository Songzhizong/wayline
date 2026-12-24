# Wayline

**English** · [简体中文](README.zh-CN.md)

Wayline is a native macOS proxy client powered by [Mihomo](https://github.com/MetaCubeX/mihomo). Use a Clash or Mihomo profile for everyday traffic, then add exceptions by app, destination, or port. For example, you can send one app through a specific proxy while everything else follows your subscription’s rules.

**macOS 15 or later** · Apple silicon and Intel · [GPL-3.0-only](LICENSE)

![Design preview of Wayline’s overview with proxy status, traffic, and service checks](docs/design/overview.jpg)

*Overview design preview.*

## What you can do

- **Manage profiles.** Add a subscription URL or import a local YAML file. Refresh subscriptions automatically, switch profiles, and choose a node from a proxy group.
- **Route exceptions.** Match an app, destination, or port on its own, or combine them in one rule. Personal rules take priority in Rule, Global, and Direct modes.
- **Check where traffic went.** Inspect a connection’s matched rule and outbound route. Run a service check from the overview to see whether a site is reachable through the selected route.
- **Choose which apps use the proxy.** Point an individual app at a local HTTP, SOCKS5, or mixed port. Enable the optional macOS system proxy for apps that follow system settings. TUN capture is still in development.

## Install and try it

Wayline follows your macOS language preference and supports English and Simplified Chinese. To choose a language for Wayline, open System Settings → General → Language & Region → Applications, then relaunch the app.

1. Check [Releases](https://github.com/Songzhizong/wayline/releases) for the Apple Silicon or Intel DMG matching your Mac. Verify the SHA-256 checksum, open the DMG, and drag Wayline into Applications. Builds are self-signed and have not been notarized by Apple. See the [installation guide](docs/distribution.md) for Gatekeeper prompts, or [build from source](#build-from-source).

   **If macOS cannot verify the DMG or Wayline**, click **Done**. Confirm the download came from a trusted source and save the matching `.dmg.sha256` file beside the DMG. In Terminal, change to the download folder, type `shasum -a 256 -c` followed by a space, drag the checksum file into Terminal, and press Return. Check that the correct DMG shows `OK`. In **System Settings → Privacy & Security**, select [**Open Anyway**](https://support.apple.com/en-us/102445) only if it appears for that item. The DMG and app may prompt separately.

   Stop if verification fails or macOS reports damage, malware, or a device policy restriction. If **Open Anyway** is missing, contact the maintainer or device administrator. Leave the download quarantine attribute intact.

2. Open **Profiles**. Choose **Add Subscription** to add a subscription or press **⌘O** to import a local YAML file. Select the profile and choose **Use This Profile** to make it active.
3. Choose **Start Local Proxy** from the menu bar. In a proxy-aware app, set the proxy host to `127.0.0.1` and use the corresponding port from Wayline’s settings. You can skip helper installation for this setup.
4. Open a site in that app, then inspect the connection in Wayline. To use macOS system proxy settings, install and authorize WaylineHelper and enable the system proxy in Wayline.

For subsequent releases, open **Settings → About → Check for Updates**, then choose **Update**. Follow the download in the sidebar or status menu and select **Restart and Update** when ready. Enable **Automatic Updates** in About to check daily and download in the background. Wayline backs up the current app before restarting. An unchanged helper keeps its authorization. If the system proxy was active, Wayline reconnects it after the restart.

Wayline stores subscription URLs, configurations, and proxy credentials in local plaintext files. Release builds use `~/Library/Application Support/Wayline/` and development builds use `Local/` inside the checkout. Keep these directories out of bug reports and shared archives.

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

- [Profiles, proxy groups, and personal rules](docs/configuration-and-proxies.md)
- [Local proxy runtime and supported configurations](docs/local-runtime.md)
- [System proxy setup, recovery, and removal](docs/system-proxy.md)
- [Project structure](docs/project-structure.md) and [development guide](docs/development.md)

## License

Wayline’s original code and assets, including the app, WaylineKit, WaylineHelper, and WaylineCore, are licensed under the [GNU General Public License, version 3 only](LICENSE). Third-party dependencies, icons, and GeoIP data retain their respective licenses and attributions.
