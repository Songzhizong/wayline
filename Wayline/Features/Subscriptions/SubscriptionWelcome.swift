import SwiftUI
import WaylineApplication
import WaylineDomain

struct SubscriptionWelcome: View {
    @Environment(\.wayline) private var theme
    let store: SubscriptionStore
    let chooseFile: () -> Void
    let create: () -> Void
    @FocusState private var focused: Bool
    @ViewState private var link = ""
    @ViewState private var invalid = false

    var body: some View {
        GeometryReader { geo in
            let compact = geo.size.height < 610
            let width = min(geo.size.width * 0.79, geo.size.height * 0.76, 710)
            VStack(spacing: 0) {
                illustration
                    .frame(width: width, height: width * 0.46)
                    .padding(.bottom, compact ? 22 : 38)
                Text(String(localized: "profiles.empty.title", defaultValue: "Add Your First Profile", table: "Subscriptions"))
                    .font(compact ? theme.fonts.compactWelcome : theme.fonts.welcome)
                    .accessibilityAddTraits(.isHeader)
                Text(String(localized: "profiles.empty.instructions", defaultValue: "Paste a subscription URL or drag a YAML file here from Finder.", table: "Subscriptions"))
                    .font(compact ? theme.fonts.body : theme.fonts.section.weight(.regular))
                    .foregroundStyle(theme.colors.muted)
                    .multilineTextAlignment(.center)
                    .padding(.top, 10)
                input
                    .frame(width: min(geo.size.width - 80, 650))
                    .padding(.top, compact ? 22 : 32)
                HStack {
                    Button(String(localized: "导入本地文件", table: "Subscriptions"), systemImage: "doc.badge.plus", action: chooseFile)
                    Button(String(localized: "新建本地配置", table: "Subscriptions"), systemImage: "plus", action: create)
                }
                    .buttonStyle(.waylineGhost).controlSize(.small).disabled(store.importing)
                    .padding(.top, 38)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .padding(.bottom, compact ? 14 : 32)
        }
        .foregroundStyle(theme.colors.ink)
    }

    private static let folder: Image = {
        guard let path = Bundle.main.url(forResource: "SubscriptionFolder", withExtension: "png"),
              let image = NSImage(contentsOf: path) else {
            return Image(systemName: "folder.fill")
        }
        return Image(nsImage: image)
    }()

    private var illustration: some View {
        Self.folder
            .resizable().interpolation(.high).scaledToFit()
            .accessibilityHidden(true)
    }

    private var input: some View {
        HStack(spacing: theme.metrics.medium) {
            Image(systemName: "link").font(theme.fonts.rowIcon).foregroundStyle(theme.colors.muted)
            SecureField(String(localized: "粘贴订阅链接", table: "Subscriptions"), text: $link)
                .textFieldStyle(.plain).font(theme.fonts.section.weight(.regular))
                .focused($focused).onSubmit(add)
                .onChange(of: link) { invalid = false }
                .onKeyPress(.escape) { focused = false; return .handled }
            PasteSubscriptionLink(text: $link) { focused = true }
            Button(action: add) {
                HStack(spacing: 10) {
                    Text("添加订阅", tableName: "Subscriptions")
                    Image(systemName: "arrow.right")
                }
                .font(theme.fonts.section)
                .foregroundStyle(.white)
                .padding(.horizontal, 20).frame(height: 46)
                .background(theme.colors.action, in: RoundedRectangle(cornerRadius: theme.metrics.cardRadius))
            }.buttonStyle(.plain)
        }
        .padding(.leading, 19).padding(.trailing, 7).padding(.vertical, 7)
        .background(theme.materials.control, in: RoundedRectangle(cornerRadius: theme.metrics.welcomeRadius))
        .overlay {
            RoundedRectangle(cornerRadius: theme.metrics.welcomeRadius)
                .stroke(invalid ? theme.colors.error : (focused ? theme.colors.accent : theme.materials.divider), lineWidth: 1.2)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            if !invalid, subscriptionURL(link)?.scheme?.lowercased() == "http" {
                Text("HTTP 会明文传输订阅链接和配置，建议使用 HTTPS。", tableName: "Subscriptions")
                    .foregroundStyle(theme.colors.warning).offset(y: 28)
            } else if invalid {
                Text("请输入有效的 HTTP 或 HTTPS 订阅链接", tableName: "Subscriptions")
                    .foregroundStyle(theme.colors.error).offset(y: 28)
            }
        }
    }

    private func add() {
        guard let url = subscriptionURL(link) else {
            invalid = true
            focused = true
            return
        }
        if store.addSource(url) { link = "" }
    }
}
