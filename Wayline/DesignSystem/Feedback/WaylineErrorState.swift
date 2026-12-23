import SwiftUI

/// Use only when the affected region cannot display usable content.
struct WaylineErrorState<Actions: View>: View {
    let title: String
    let detail: String?
    let size: WaylineFeedbackSize
    let actions: Actions

    init(_ title: String, detail: String? = nil, size: WaylineFeedbackSize = .full,
         @ViewBuilder actions: () -> Actions = { EmptyView() }) {
        self.title = title
        self.detail = detail
        self.size = size
        self.actions = actions()
    }

    var body: some View {
        WaylineEmptyState(title: title, symbol: WaylineStatusTone.error.symbol, detail: detail,
                          size: size, tone: .error) { actions }
    }
}
