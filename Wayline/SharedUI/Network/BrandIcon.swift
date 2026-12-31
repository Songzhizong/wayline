import SwiftUI
import WaylineDomain

// Display only. Never contact a host or infer routing from its icon.
enum BrandIcon {
    struct Brand: Identifiable, Sendable {
        let id: String
        let title: String
        let hosts: [String]
        private let keywords: String

        init(_ id: String, _ title: String, _ hosts: [String], _ aliases: String = "") {
            self.id = id
            self.title = title
            self.hosts = hosts
            keywords = ([title, id, aliases] + hosts).joined(separator: " ").lowercased()
        }

        func matches(_ query: String) -> Bool {
            query.isEmpty || keywords.contains(query.lowercased())
        }
    }

    static let brands: [Brand] = [
        .init("openai", "ChatGPT", ["chatgpt.com", "openai.com", "oaistatic.com", "oaiusercontent.com"], "OpenAI 聊天助手"),
        .init("claude", "Claude", ["claude.ai", "claude.com", "anthropic.com"], "Anthropic 克劳德"),
        .init("google-ai", "Google AI", ["gemini.google.com", "ai.google.dev"], "Gemini 谷歌双子座"),
        .init("grok", "Grok", ["grok.com", "x.ai"]),
        .init("perplexity", "Perplexity", ["perplexity.ai"]),
        .init("cursor", "Cursor", ["cursor.com", "cursor.sh"]),
        .init("github-copilot", "GitHub Copilot", ["githubcopilot.com", "copilot.github.com"]),
        .init("youtube", "YouTube", ["youtube.com", "youtu.be", "ytimg.com", "googlevideo.com", "youtube-nocookie.com"], "油管"),
        .init("netflix", "Netflix", ["netflix.com", "nflxvideo.net", "nflximg.net"], "奈飞 网飞"),
        .init("disney-plus", "Disney+", ["disneyplus.com"], "迪士尼"),
        .init("spotify", "Spotify", ["spotify.com", "scdn.co", "spotifycdn.com"], "声田"),
        .init("prime-video", "Prime Video", ["primevideo.com"], "亚马逊视频"),
        .init("twitch", "Twitch", ["twitch.tv", "ttvnw.net"]),
        .init("telegram", "Telegram", ["telegram.org", "t.me"], "电报"),
        .init("x", "X", ["x.com", "twitter.com", "twimg.com", "t.co"], "Twitter 推特"),
        .init("instagram", "Instagram", ["instagram.com", "cdninstagram.com"], "照片墙 IG"),
        .init("facebook", "Facebook", ["facebook.com", "fb.com", "fbcdn.net"], "脸书"),
        .init("whatsapp", "WhatsApp", ["whatsapp.com", "whatsapp.net"]),
        .init("discord", "Discord", ["discord.com", "discord.gg", "discordapp.com", "discordapp.net"]),
        .init("reddit", "Reddit", ["reddit.com", "redd.it", "redditstatic.com", "redditmedia.com"]),
        .init("tiktok", "TikTok", ["tiktok.com", "tiktokcdn.com"], "国际版抖音"),
        .init("github", "GitHub", ["github.com", "githubassets.com", "githubusercontent.com"]),
        .init("gitlab", "GitLab", ["gitlab.com"]),
        .init("docker", "Docker", ["docker.com", "docker.io"]),
        .init("npm", "npm", ["npmjs.com", "npmjs.org"]),
        .init("steam", "Steam", ["steampowered.com", "steamcommunity.com", "steamstatic.com", "steamcontent.com"], "蒸汽平台"),
        .init("epic-games", "Epic Games", ["epicgames.com"]),
        .init("playstation", "PlayStation", ["playstation.com", "playstation.net"]),
        .init("xbox", "Xbox", ["xbox.com", "xboxlive.com"]),
        .init("notion", "Notion", ["notion.so", "notion.com"]),
        .init("slack", "Slack", ["slack.com", "slack-edge.com"]),
        .init("dropbox", "Dropbox", ["dropbox.com", "dropboxusercontent.com"]),
        .init("google", "Google", ["dns.google", "google.com", "google.cn", "google.com.hk", "google.co.uk", "google.co.jp", "gstatic.com", "googleapis.com", "googleusercontent.com", "google.com.tw"], "谷歌"),
        .init("cloudflare", "Cloudflare", ["cloudflare.com", "cloudflare.net", "cloudflare-dns.com"]),
        .init("ali", "Alibaba Cloud", ["dns.alidns.com", "aliyun.com", "alibabacloud.com", "aliyuncs.com"], "阿里云 Aliyun"),
        .init("tencent", "Tencent Cloud", ["doh.pub", "cloud.tencent.com", "cloud.tencent.cn", "myqcloud.com"], "腾讯云 DNSPod"),
        .init("tencentqq", "Tencent QQ", ["qq.com", "qq.com.cn", "qlogo.cn", "qpic.cn"], "腾讯QQ 腾讯企鹅"),
        .init("wechat", "WeChat", ["wechat.com", "weixin.qq.com", "weixin.com", "wechatpay.com"], "微信"),
        .init("netease", "NetEase", ["163.com", "netease.com", "126.com", "163yun.com"], "网易 163"),
        .init("neteasecloudmusic", "NetEase Cloud Music", ["music.163.com", "music.126.net"], "网易云音乐"),
        .init("baidu", "Baidu", ["baidu.com", "bdstatic.com", "baidubce.com"], "百度"),
        .init("bilibili", "Bilibili", ["bilibili.com", "bilivideo.com", "hdslb.com", "b23.tv"], "哔哩哔哩 B站"),
        .init("zhihu", "Zhihu", ["zhihu.com", "zhimg.com"], "知乎"),
        .init("taobao", "Taobao", ["taobao.com", "tb.cn"], "淘宝"),
        .init("alipay", "Alipay", ["alipay.com", "alipayobjects.com"], "支付宝"),
        .init("alibabadotcom", "Alibaba.com", ["alibaba.com", "1688.com"], "阿里巴巴 1688"),
        .init("sinaweibo", "Sina Weibo", ["weibo.com", "weibo.cn"], "新浪微博"),
        .init("xiaohongshu", "Xiaohongshu", ["xiaohongshu.com", "xhscdn.com", "xhslink.com"], "小红书 REDnote"),
        .init("meituan", "Meituan", ["meituan.com"], "美团"),
        .init("kuaishou", "Kuaishou", ["kuaishou.com"], "快手"),
        .init("bytedance", "ByteDance", ["bytedance.com", "bytedance.net"], "字节跳动"),
        .init("csdn", "CSDN", ["csdn.net"]),
        .init("juejin", "Juejin", ["juejin.cn"], "掘金"),
        .init("gitee", "Gitee", ["gitee.com"], "码云"),
        .init("sogou", "Sogou", ["sogou.com"], "搜狗"),
        .init("huawei", "Huawei", ["huawei.com", "huawei.cn"], "华为"),
        .init("xiaomi", "Xiaomi", ["mi.com", "xiaomi.com", "miui.com"], "小米"),
        .init("lenovo", "Lenovo", ["lenovo.com", "lenovo.com.cn"], "联想"),
        .init("oppo", "OPPO", ["oppo.com"]),
        .init("vivo", "vivo", ["vivo.com.cn", "vivo.com"]),
        .init("oneplus", "OnePlus", ["oneplus.com"], "一加"),
        .init("apple", "Apple", ["apple.com", "apple.com.cn", "apple-cloudkit.com", "mzstatic.com", "apple-dns.net", "aaplimg.com"], "苹果"),
        .init("icloud", "iCloud", ["icloud.com", "icloud.com.cn", "icloud-content.com"]),
        .init("microsoft", "Microsoft", ["microsoft.com", "microsoftonline.com", "live.com", "windows.com", "windowsupdate.com", "msftconnecttest.com", "office.com", "office365.com"], "微软"),
        .init("microsoftbing", "Microsoft Bing", ["bing.com", "bing.net"], "必应 Bing"),
        .init("microsoftazure", "Microsoft Azure", ["azure.com", "azure.net"], "微软云"),
        .init("microsoftoutlook", "Microsoft Outlook", ["outlook.com", "outlook.live.com", "outlook.office.com", "hotmail.com"], "微软邮箱"),
        .init("gmail", "Gmail", ["gmail.com", "mail.google.com"], "谷歌邮箱"),
        .init("googledrive", "Google Drive", ["drive.google.com"], "谷歌云端硬盘"),
        .init("googlemaps", "Google Maps", ["maps.google.com"], "谷歌地图"),
        .init("googleplay", "Google Play", ["play.google.com"], "谷歌商店"),
        .init("googlecloud", "Google Cloud", ["cloud.google.com"], "谷歌云 GCP"),
        .init("googlefonts", "Google Fonts", ["fonts.googleapis.com", "fonts.gstatic.com"], "谷歌字体"),
        .init("amazon", "Amazon", ["amazon.com", "amazon.co.jp", "amazon.co.uk", "amazon.de", "amazon.cn"], "亚马逊"),
        .init("amazonwebservices", "Amazon Web Services", ["aws.amazon.com", "amazonaws.com"], "亚马逊云 AWS"),
        .init("ebay", "eBay", ["ebay.com"], "易贝"),
        .init("paypal", "PayPal", ["paypal.com", "paypalobjects.com"], "贝宝"),
        .init("stripe", "Stripe", ["stripe.com"]),
        .init("shopify", "Shopify", ["shopify.com"]),
        .init("aliexpress", "AliExpress", ["aliexpress.com"], "速卖通"),
        .init("linkedin", "LinkedIn", ["linkedin.com", "licdn.com"], "领英"),
        .init("pinterest", "Pinterest", ["pinterest.com", "pinimg.com"]),
        .init("threads", "Threads", ["threads.net", "threads.com"]),
        .init("signal", "Signal", ["signal.org"]),
        .init("line", "LINE", ["line.me", "line-apps.com"]),
        .init("snapchat", "Snapchat", ["snapchat.com"]),
        .init("tumblr", "Tumblr", ["tumblr.com"]),
        .init("mastodon", "Mastodon", ["mastodon.social"]),
        .init("bluesky", "Bluesky", ["bsky.app", "bsky.social"]),
        .init("medium", "Medium", ["medium.com"]),
        .init("quora", "Quora", ["quora.com"]),
        .init("wikipedia", "Wikipedia", ["wikipedia.org"], "维基百科"),
        .init("wikimediafoundation", "Wikimedia Foundation", ["wikimedia.org"], "维基媒体基金会"),
        .init("openstreetmap", "OpenStreetMap", ["openstreetmap.org"]),
        .init("duckduckgo", "DuckDuckGo", ["duckduckgo.com"]),
        .init("mozilla", "Mozilla", ["mozilla.org", "mozilla.com"]),
        .init("firefox", "Firefox", ["firefox.com"], "火狐"),
        .init("brave", "Brave", ["brave.com"]),
        .init("opera", "Opera", ["opera.com"]),
        .init("proton", "Proton", ["proton.me", "protonmail.com"]),
        .init("deepl", "DeepL", ["deepl.com"]),
        .init("zoom", "Zoom", ["zoom.us", "zoom.com"], "视频会议"),
        .init("figma", "Figma", ["figma.com"]),
        .init("canva", "Canva", ["canva.com"], "可画"),
        .init("adobe", "Adobe", ["adobe.com", "adobe.io"]),
        .init("behance", "Behance", ["behance.net"]),
        .init("dribbble", "Dribbble", ["dribbble.com"]),
        .init("unsplash", "Unsplash", ["unsplash.com"]),
        .init("vimeo", "Vimeo", ["vimeo.com", "vimeocdn.com"]),
        .init("soundcloud", "SoundCloud", ["soundcloud.com", "sndcdn.com"]),
        .init("crunchyroll", "Crunchyroll", ["crunchyroll.com"]),
        .init("imdb", "IMDb", ["imdb.com"]),
        .init("nintendo", "Nintendo", ["nintendo.com", "nintendo.co.jp", "nintendo.net"], "任天堂"),
        .init("ea", "EA", ["ea.com"]),
        .init("ubisoft", "Ubisoft", ["ubisoft.com"], "育碧"),
        .init("riotgames", "Riot Games", ["riotgames.com"], "拳头游戏"),
        .init("roblox", "Roblox", ["roblox.com", "rbxcdn.com"]),
        .init("nvidia", "NVIDIA", ["nvidia.com"], "英伟达"),
        .init("intel", "Intel", ["intel.com"], "英特尔"),
        .init("amd", "AMD", ["amd.com"]),
        .init("samsung", "Samsung", ["samsung.com"], "三星"),
        .init("raspberrypi", "Raspberry Pi", ["raspberrypi.com", "raspberrypi.org"], "树莓派"),
        .init("stackoverflow", "Stack Overflow", ["stackoverflow.com"]),
        .init("stackexchange", "Stack Exchange", ["stackexchange.com"]),
        .init("bitbucket", "Bitbucket", ["bitbucket.org"]),
        .init("atlassian", "Atlassian", ["atlassian.com", "atlassian.net"]),
        .init("jetbrains", "JetBrains", ["jetbrains.com"]),
        .init("huggingface", "Hugging Face", ["huggingface.co"]),
        .init("kaggle", "Kaggle", ["kaggle.com"]),
        .init("vercel", "Vercel", ["vercel.com"]),
        .init("netlify", "Netlify", ["netlify.com"]),
        .init("digitalocean", "DigitalOcean", ["digitalocean.com"]),
        .init("fastly", "Fastly", ["fastly.com"]),
        .init("heroku", "Heroku", ["heroku.com"]),
        .init("supabase", "Supabase", ["supabase.com"]),
        .init("firebase", "Firebase", ["firebase.google.com"]),
        .init("sentry", "Sentry", ["sentry.io"]),
        .init("postman", "Postman", ["postman.com"]),
        .init("pypi", "PyPI", ["pypi.org", "pythonhosted.org"]),
        .init("python", "Python", ["python.org"]),
        .init("rust", "Rust", ["rust-lang.org", "crates.io"]),
        .init("go", "Go", ["go.dev", "golang.org"], "Golang"),
        .init("nodedotjs", "Node.js", ["nodejs.org"]),
        .init("swift", "Swift", ["swift.org"]),
        .init("homebrew", "Homebrew", ["brew.sh"]),
        .init("ubuntu", "Ubuntu", ["ubuntu.com"]),
        .init("debian", "Debian", ["debian.org"]),
        .init("archlinux", "Arch Linux", ["archlinux.org"]),
        .init("kubernetes", "Kubernetes", ["kubernetes.io"], "K8s"),
        .init("linux", "Linux", ["linux.org"]),
        .init("speedtest", "Speedtest", ["speedtest.net"], "测速"),
    ].sorted { $0.title.localizedStandardCompare($1.title) == .orderedAscending }

    private static let domains = Dictionary(uniqueKeysWithValues: brands.flatMap { brand in
        brand.hosts.map { ($0, brand.id) }
    })

    static func lookup(_ host: String) -> String? {
        var suffix = host.lowercased()[...]
        if suffix.last == "." { suffix = suffix.dropLast() }
        while let dot = suffix.firstIndex(of: ".") {
            if let icon = domains[String(suffix)] { return icon }
            suffix = suffix[suffix.index(after: dot)...]
        }
        return nil
    }

    static func lookup(address: String) -> String? {
        let value = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let host = URLComponents(string: value)?.host else { return nil }
        return lookup(host)
    }

    static func identifier(for target: ServiceTarget) -> String? {
        target.icon ?? lookup(address: target.address)
    }

    @MainActor private static var images = [String: NSImage]()

    @MainActor static func image(_ name: String) -> NSImage? {
        if let image = images[name] { return image }
        guard let url = Bundle.main.url(forResource: "Brand-" + name, withExtension: "svg"),
              let image = NSImage(contentsOf: url) else { return nil }
        images[name] = image
        return image
    }

    fileprivate static let monochrome: Set<String> = [
        "apple", "baidu", "cursor", "ea", "epic-games", "github", "github-copilot", "grok", "instagram",
        "jetbrains", "medium", "mozilla", "openai", "prime-video", "roblox", "rust", "speedtest",
        "steam", "threads", "ubisoft", "unsplash", "vercel", "wikimediafoundation", "wikipedia", "x"
    ]
}

struct BrandLogo: View {
    let name: String
    let image: NSImage
    @Environment(\.colorScheme) private var scheme

    init?(_ name: String?) {
        guard let name, let image = BrandIcon.image(name) else { return nil }
        self.name = name
        self.image = image
    }

    var body: some View {
        Image(nsImage: image)
            .renderingMode(scheme == .dark && BrandIcon.monochrome.contains(name) ? .template : .original)
            .resizable().scaledToFit()
            .foregroundStyle(.primary)
            .background(backdrop, in: RoundedRectangle(cornerRadius: 4))
    }

    private var backdrop: Color {
        if scheme == .dark && ["amazonwebservices", "deepl", "disney-plus", "heroku", "notion", "samsung", "sentry", "tiktok"].contains(name) {
            return .white
        }
        if scheme == .light && ["imdb", "meituan", "snapchat"].contains(name) { return .black }
        return .clear
    }
}
