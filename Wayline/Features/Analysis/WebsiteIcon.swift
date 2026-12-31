import SwiftUI
import WaylineDomain
import WaylinePersistence

// Display only. Never contact an observed host or use its icon to classify traffic.
enum WebsiteIcon: Hashable {
    case routing(String)
    case original(String)
    case tinted(String, UInt32)

    static let brands: [(WebsiteIcon, [String])] = [
        (.routing("openai"), ["chatgpt.com", "openai.com", "oaistatic.com", "oaiusercontent.com"]),
        (.routing("claude"), ["claude.ai", "claude.com", "anthropic.com"]),
        (.routing("google-ai"), ["gemini.google.com", "ai.google.dev"]),
        (.routing("grok"), ["grok.com", "x.ai"]),
        (.routing("perplexity"), ["perplexity.ai"]),
        (.routing("cursor"), ["cursor.com", "cursor.sh"]),
        (.routing("github-copilot"), ["githubcopilot.com", "copilot.github.com"]),
        (.routing("youtube"), ["youtube.com", "youtu.be", "ytimg.com", "googlevideo.com", "youtube-nocookie.com"]),
        (.routing("netflix"), ["netflix.com", "nflxvideo.net", "nflximg.net"]),
        (.routing("disney-plus"), ["disneyplus.com"]),
        (.routing("spotify"), ["spotify.com", "scdn.co", "spotifycdn.com"]),
        (.routing("prime-video"), ["primevideo.com"]),
        (.routing("twitch"), ["twitch.tv", "ttvnw.net"]),
        (.routing("telegram"), ["telegram.org", "t.me"]),
        (.routing("x"), ["x.com", "twitter.com", "twimg.com", "t.co"]),
        (.routing("instagram"), ["instagram.com", "cdninstagram.com"]),
        (.routing("facebook"), ["facebook.com", "fb.com", "fbcdn.net"]),
        (.routing("whatsapp"), ["whatsapp.com", "whatsapp.net"]),
        (.routing("discord"), ["discord.com", "discord.gg", "discordapp.com", "discordapp.net"]),
        (.routing("reddit"), ["reddit.com", "redd.it", "redditstatic.com", "redditmedia.com"]),
        (.routing("tiktok"), ["tiktok.com", "tiktokcdn.com"]),
        (.routing("github"), ["github.com", "githubassets.com", "githubusercontent.com"]),
        (.routing("gitlab"), ["gitlab.com"]),
        (.routing("docker"), ["docker.com", "docker.io"]),
        (.routing("npm"), ["npmjs.com", "npmjs.org"]),
        (.routing("steam"), ["steampowered.com", "steamcommunity.com", "steamstatic.com", "steamcontent.com"]),
        (.routing("epic-games"), ["epicgames.com"]),
        (.routing("playstation"), ["playstation.com", "playstation.net"]),
        (.routing("xbox"), ["xbox.com", "xboxlive.com"]),
        (.routing("notion"), ["notion.so", "notion.com"]),
        (.routing("slack"), ["slack.com", "slack-edge.com"]),
        (.routing("dropbox"), ["dropbox.com", "dropboxusercontent.com"]),
        (.original("Service-google"), ["google.com", "google.cn", "google.com.hk", "google.co.uk", "google.co.jp", "gstatic.com", "googleapis.com", "googleusercontent.com", "google.com.tw"]),
        (.original("Service-cloudflare"), ["cloudflare.com", "cloudflare.net", "cloudflare-dns.com"]),
        (.original("Service-ali"), ["aliyun.com", "alibabacloud.com", "aliyuncs.com"]),
        (.original("Service-tencent"), ["cloud.tencent.com", "cloud.tencent.cn", "myqcloud.com"]),
        (.tinted("Website-tencentqq", 0x1EBAFC), ["qq.com", "qq.com.cn", "qlogo.cn", "qpic.cn"]),
        (.tinted("Website-wechat", 0x07C160), ["wechat.com", "weixin.qq.com", "weixin.com", "wechatpay.com"]),
        (.original("Website-netease"), ["163.com", "netease.com", "126.com", "163yun.com"]),
        (.tinted("Website-neteasecloudmusic", 0xD43C33), ["music.163.com", "music.126.net"]),
        (.tinted("Website-baidu", 0x2932E1), ["baidu.com", "bdstatic.com", "baidubce.com"]),
        (.tinted("Website-bilibili", 0x00A1D6), ["bilibili.com", "bilivideo.com", "hdslb.com", "b23.tv"]),
        (.tinted("Website-zhihu", 0x0084FF), ["zhihu.com", "zhimg.com"]),
        (.tinted("Website-taobao", 0xE94F20), ["taobao.com", "tb.cn"]),
        (.tinted("Website-alipay", 0x1677FF), ["alipay.com", "alipayobjects.com"]),
        (.tinted("Website-alibabadotcom", 0xFF6A00), ["alibaba.com", "1688.com"]),
        (.tinted("Website-sinaweibo", 0xE6162D), ["weibo.com", "weibo.cn"]),
        (.tinted("Website-xiaohongshu", 0xFF2442), ["xiaohongshu.com", "xhscdn.com", "xhslink.com"]),
        (.tinted("Website-meituan", 0xFFD100), ["meituan.com"]),
        (.tinted("Website-kuaishou", 0xFF4906), ["kuaishou.com"]),
        (.tinted("Website-bytedance", 0x3C8CFF), ["bytedance.com", "bytedance.net"]),
        (.tinted("Website-csdn", 0xFC5531), ["csdn.net"]),
        (.tinted("Website-juejin", 0x007FFF), ["juejin.cn"]),
        (.tinted("Website-gitee", 0xC71D23), ["gitee.com"]),
        (.tinted("Website-sogou", 0xFB6022), ["sogou.com"]),
        (.tinted("Website-huawei", 0xFF0000), ["huawei.com", "huawei.cn"]),
        (.tinted("Website-xiaomi", 0xFF6900), ["mi.com", "xiaomi.com", "miui.com"]),
        (.tinted("Website-lenovo", 0xE2231A), ["lenovo.com", "lenovo.com.cn"]),
        (.tinted("Website-oppo", 0x2D683D), ["oppo.com"]),
        (.tinted("Website-vivo", 0x415FFF), ["vivo.com.cn", "vivo.com"]),
        (.tinted("Website-oneplus", 0xF5010C), ["oneplus.com"]),
        (.tinted("Website-apple", 0x000000), ["apple.com", "apple.com.cn", "apple-cloudkit.com", "mzstatic.com", "apple-dns.net", "aaplimg.com"]),
        (.tinted("Website-icloud", 0x3693F3), ["icloud.com", "icloud.com.cn", "icloud-content.com"]),
        (.tinted("Website-microsoft", 0x5E5E5E), ["microsoft.com", "microsoftonline.com", "live.com", "windows.com", "windowsupdate.com", "msftconnecttest.com", "office.com", "office365.com"]),
        (.tinted("Website-microsoftbing", 0x258FFA), ["bing.com", "bing.net"]),
        (.tinted("Website-microsoftazure", 0x0078D4), ["azure.com", "azure.net"]),
        (.tinted("Website-microsoftoutlook", 0x0078D4), ["outlook.com", "outlook.live.com", "outlook.office.com", "hotmail.com"]),
        (.tinted("Website-gmail", 0xEA4335), ["gmail.com", "mail.google.com"]),
        (.tinted("Website-googledrive", 0x4285F4), ["drive.google.com"]),
        (.tinted("Website-googlemaps", 0x4285F4), ["maps.google.com"]),
        (.tinted("Website-googleplay", 0x414141), ["play.google.com"]),
        (.tinted("Website-googlecloud", 0x4285F4), ["cloud.google.com"]),
        (.tinted("Website-googlefonts", 0x4285F4), ["fonts.googleapis.com", "fonts.gstatic.com"]),
        (.tinted("Website-amazon", 0xFF9900), ["amazon.com", "amazon.co.jp", "amazon.co.uk", "amazon.de", "amazon.cn"]),
        (.tinted("Website-amazonwebservices", 0x232F3E), ["aws.amazon.com", "amazonaws.com"]),
        (.tinted("Website-ebay", 0xE53238), ["ebay.com"]),
        (.tinted("Website-paypal", 0x003087), ["paypal.com", "paypalobjects.com"]),
        (.tinted("Website-stripe", 0x635BFF), ["stripe.com"]),
        (.tinted("Website-shopify", 0x7AB55C), ["shopify.com"]),
        (.tinted("Website-aliexpress", 0xFF4747), ["aliexpress.com"]),
        (.tinted("Website-linkedin", 0x0A66C2), ["linkedin.com", "licdn.com"]),
        (.tinted("Website-pinterest", 0xBD081C), ["pinterest.com", "pinimg.com"]),
        (.tinted("Website-threads", 0x000000), ["threads.net", "threads.com"]),
        (.tinted("Website-signal", 0x3B45FD), ["signal.org"]),
        (.tinted("Website-line", 0x00C300), ["line.me", "line-apps.com"]),
        (.tinted("Website-snapchat", 0xFFFC00), ["snapchat.com"]),
        (.tinted("Website-tumblr", 0x36465D), ["tumblr.com"]),
        (.tinted("Website-mastodon", 0x6364FF), ["mastodon.social"]),
        (.tinted("Website-bluesky", 0x0285FF), ["bsky.app", "bsky.social"]),
        (.tinted("Website-medium", 0x000000), ["medium.com"]),
        (.tinted("Website-quora", 0xB92B27), ["quora.com"]),
        (.tinted("Website-wikipedia", 0x000000), ["wikipedia.org"]),
        (.tinted("Website-wikimediafoundation", 0x000000), ["wikimedia.org"]),
        (.tinted("Website-openstreetmap", 0x7EBC6F), ["openstreetmap.org"]),
        (.tinted("Website-duckduckgo", 0xDE5833), ["duckduckgo.com"]),
        (.tinted("Website-mozilla", 0x000000), ["mozilla.org", "mozilla.com"]),
        (.tinted("Website-firefox", 0xFF7139), ["firefox.com"]),
        (.tinted("Website-brave", 0xFB542B), ["brave.com"]),
        (.tinted("Website-opera", 0xFF1B2D), ["opera.com"]),
        (.tinted("Website-proton", 0x6D4AFF), ["proton.me", "protonmail.com"]),
        (.tinted("Website-deepl", 0x0F2B46), ["deepl.com"]),
        (.tinted("Website-zoom", 0x0B5CFF), ["zoom.us", "zoom.com"]),
        (.tinted("Website-figma", 0xF24E1E), ["figma.com"]),
        (.tinted("Website-canva", 0x00C4CC), ["canva.com"]),
        (.tinted("Website-adobe", 0xFF0000), ["adobe.com", "adobe.io"]),
        (.tinted("Website-behance", 0x1769FF), ["behance.net"]),
        (.tinted("Website-dribbble", 0xEA4C89), ["dribbble.com"]),
        (.tinted("Website-unsplash", 0x000000), ["unsplash.com"]),
        (.tinted("Website-vimeo", 0x1AB7EA), ["vimeo.com", "vimeocdn.com"]),
        (.tinted("Website-soundcloud", 0xFF5500), ["soundcloud.com", "sndcdn.com"]),
        (.tinted("Website-crunchyroll", 0xF47521), ["crunchyroll.com"]),
        (.tinted("Website-imdb", 0xF5C518), ["imdb.com"]),
        (.tinted("Website-nintendo", 0xE60012), ["nintendo.com", "nintendo.co.jp", "nintendo.net"]),
        (.tinted("Website-ea", 0x000000), ["ea.com"]),
        (.tinted("Website-ubisoft", 0x000000), ["ubisoft.com"]),
        (.tinted("Website-riotgames", 0xEB0029), ["riotgames.com"]),
        (.tinted("Website-roblox", 0x000000), ["roblox.com", "rbxcdn.com"]),
        (.tinted("Website-nvidia", 0x76B900), ["nvidia.com"]),
        (.tinted("Website-intel", 0x0071C5), ["intel.com"]),
        (.tinted("Website-amd", 0xED1C24), ["amd.com"]),
        (.tinted("Website-samsung", 0x1428A0), ["samsung.com"]),
        (.tinted("Website-raspberrypi", 0xA22846), ["raspberrypi.com", "raspberrypi.org"]),
        (.tinted("Website-stackoverflow", 0xF58025), ["stackoverflow.com"]),
        (.tinted("Website-stackexchange", 0x1E5397), ["stackexchange.com"]),
        (.tinted("Website-bitbucket", 0x0052CC), ["bitbucket.org"]),
        (.tinted("Website-atlassian", 0x0052CC), ["atlassian.com", "atlassian.net"]),
        (.tinted("Website-jetbrains", 0x000000), ["jetbrains.com"]),
        (.tinted("Website-huggingface", 0xFFD21E), ["huggingface.co"]),
        (.tinted("Website-kaggle", 0x20BEFF), ["kaggle.com"]),
        (.tinted("Website-vercel", 0x000000), ["vercel.com"]),
        (.tinted("Website-netlify", 0x00C7B7), ["netlify.com"]),
        (.tinted("Website-digitalocean", 0x0080FF), ["digitalocean.com"]),
        (.tinted("Website-fastly", 0xFF282D), ["fastly.com"]),
        (.tinted("Website-heroku", 0x430098), ["heroku.com"]),
        (.tinted("Website-supabase", 0x3FCF8E), ["supabase.com"]),
        (.tinted("Website-firebase", 0xDD2C00), ["firebase.google.com"]),
        (.tinted("Website-sentry", 0x362D59), ["sentry.io"]),
        (.tinted("Website-postman", 0xFF6C37), ["postman.com"]),
        (.tinted("Website-pypi", 0x3775A9), ["pypi.org", "pythonhosted.org"]),
        (.tinted("Website-python", 0x3776AB), ["python.org"]),
        (.tinted("Website-rust", 0x000000), ["rust-lang.org", "crates.io"]),
        (.tinted("Website-go", 0x00ADD8), ["go.dev", "golang.org"]),
        (.tinted("Website-nodedotjs", 0x5FA04E), ["nodejs.org"]),
        (.tinted("Website-swift", 0xF05138), ["swift.org"]),
        (.tinted("Website-homebrew", 0xFBB040), ["brew.sh"]),
        (.tinted("Website-ubuntu", 0xE95420), ["ubuntu.com"]),
        (.tinted("Website-debian", 0xA81D33), ["debian.org"]),
        (.tinted("Website-archlinux", 0x1793D1), ["archlinux.org"]),
        (.tinted("Website-kubernetes", 0x326CE5), ["kubernetes.io"]),
        (.tinted("Website-linux", 0xFCC624), ["linux.org"]),
        (.tinted("Website-speedtest", 0x141526), ["speedtest.net"]),
    ]

    private static let domains = Dictionary(uniqueKeysWithValues: brands.flatMap { icon, hosts in
        hosts.map { ($0, icon) }
    })

    static func lookup(_ host: String) -> WebsiteIcon? {
        var suffix = host.lowercased()[...]
        if suffix.last == "." { suffix = suffix.dropLast() }
        while let dot = suffix.firstIndex(of: ".") {
            if let icon = domains[String(suffix)] { return icon }
            suffix = suffix[suffix.index(after: dot)...]
        }
        return nil
    }

    @MainActor private static var images = [String: NSImage]()

    @MainActor static func image(_ name: String) -> NSImage? {
        if let image = images[name] { return image }
        guard let url = PersonalFiles.resource(name, extension: "svg"),
              let image = NSImage(contentsOf: url) else { return nil }
        images[name] = image
        return image
    }
}

struct WebsiteLogo: View {
    let host: String
    let services: RoutingServices
    let size: CGFloat
    @Environment(\.colorScheme) private var scheme

    var body: some View {
        Group {
            switch WebsiteIcon.lookup(host) {
            case .routing(let id):
                if let service = services.service(id) {
                    RoutingLogo(service: service, size: size)
                } else { fallback }
            case .original(let name):
                if let image = WebsiteIcon.image(name) {
                    Image(nsImage: image).resizable().scaledToFit()
                } else { fallback }
            case .tinted(let name, let hex):
                if let image = WebsiteIcon.image(name) {
                    Image(nsImage: image).renderingMode(.template).resizable().scaledToFit()
                        .foregroundStyle(tint(hex))
                } else { fallback }
            case nil:
                fallback
            }
        }.frame(width: size, height: size).accessibilityHidden(true)
    }

    private var fallback: some View {
        Image(systemName: "globe").font(.system(size: size * 0.8)).foregroundStyle(.secondary)
    }

    private func tint(_ hex: UInt32) -> Color {
        let red = Double(hex >> 16) / 255, green = Double(hex >> 8 & 255) / 255, blue = Double(hex & 255) / 255
        let brightness = 0.213 * red + 0.715 * green + 0.072 * blue
        if scheme == .dark && brightness < 0.36 { return .white }
        if scheme == .light && brightness > 0.75 { return .primary }
        return Color(red: red, green: green, blue: blue)
    }
}
