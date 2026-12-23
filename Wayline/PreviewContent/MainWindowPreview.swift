import SwiftUI

#if DEBUG && canImport(DeveloperToolsSupport) && !COMMAND_LINE_BUILD
#Preview(String(localized: "概览")) {
    MainWindow(environment: .preview)
}
#Preview(String(localized: "单订阅")) {
    MainWindow(environment: .subscriptionPreview(1), initialPage: .subscriptions)
}
#Preview(String(localized: "首次添加")) {
    MainWindow(environment: .subscriptionPreview(0), initialPage: .subscriptions)
}
#endif
