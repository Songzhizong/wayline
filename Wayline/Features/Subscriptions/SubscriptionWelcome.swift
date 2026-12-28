import SwiftUI

struct SubscriptionWelcome: View {
    @Environment(\.wayline) private var theme
    let add: () -> Void
    let chooseFile: () -> Void

    var body: some View {
        VStack(spacing: 16) {
            Image(systemName: "tray").font(.system(size: 52)).foregroundStyle(theme.colors.muted)
            Text("暂无订阅", tableName: "Subscriptions").font(theme.fonts.largeMetric).accessibilityAddTraits(.isHeader)
            Text("使用服务商提供的订阅链接，或从本地导入配置文件。", tableName: "Subscriptions")
                .foregroundStyle(theme.colors.muted).multilineTextAlignment(.center)
            HStack(spacing: 16) {
                Button(String(localized: "添加在线订阅", table: "Subscriptions"), systemImage: "link", action: add)
                    .buttonStyle(.waylinePrimary).keyboardShortcut("n")
                Button(String(localized: "导入本地文件", table: "Subscriptions"), systemImage: "folder", action: chooseFile)
                    .buttonStyle(.waylineSecondary).keyboardShortcut("o")
            }.controlSize(.large).padding(.top, 8)
        }
        .padding().frame(maxWidth: .infinity, maxHeight: .infinity).waylineCardSurface().padding()
    }
}
