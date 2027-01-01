import SwiftUI
import UniformTypeIdentifiers
import WaylineApplication
import WaylineDomain

struct SubscriptionImportRequest: Identifiable {
    let id = UUID()
    let urls: [URL]
}

struct SubscriptionImportDialog: View {
    @Environment(\.dismiss) private var dismiss
    @Environment(\.wayline) private var theme
    let store: SubscriptionStore
    @ViewState private var files: [File]
    @ViewState private var online = false
    @ViewState private var imported = 0

    @MainActor @Observable fileprivate final class File: Identifiable {
        let id = UUID()
        var request = UUID()
        var url: URL
        var name: String
        var preview: SubscriptionImport?
        var failure: String?
        var selected = true
        var checking: Bool { preview == nil && failure == nil }
        var ready: Bool { selected && preview != nil && SubscriptionImport.nameIssue(name) == nil }

        init(_ url: URL) {
            self.url = url
            name = url.deletingPathExtension().lastPathComponent
        }
    }

    init(store: SubscriptionStore, urls: [URL]) {
        self.store = store
        _files = State(initialValue: urls.map { File($0) })
    }

    var body: some View {
        if online {
            SubscriptionForm(store: store) { online = false }
        } else {
            let count = files.filter(\.ready).count
            let multiple = files.count > 1
            FrostDialog(size: .standard, title: String(localized: "从本地文件导入", table: "Subscriptions"),
                        subtitle: "", symbol: "folder", icon: AnyView(RoutingGlyph.localProfile.image), headerAccessory: AnyView(onlineLink),
                        error: store.loadFailed ? store.errorMessage : nil,
                        enabled: count > 0 && !files.contains(where: \.checking) && !store.loadFailed,
                        cancelTitle: imported == 0 ? String(localized: "取消") : String(localized: "完成"),
                        cancel: { dismiss() },
                        primary: multiple ? String(localized: "导入 \(count) 份订阅", table: "Subscriptions") :
                            String(localized: "导入订阅", table: "Subscriptions"), submit: submit) {
                if imported > 0 {
                    WaylineNotice(String(localized: "已导入 \(imported) 份订阅。", table: "Subscriptions"), kind: .success)
                }
                ForEach(files) { file in
                    ImportCard(file: file, multiple: multiple)
                }
                Label(String(localized: "导入后将保存文件副本，原文件的修改不会自动同步。", table: "Subscriptions"),
                      systemImage: "info.circle")
                    .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted)
            }
            .task(id: files.map(\.request)) {
                for file in files where file.checking {
                    let request = file.request
                    do {
                        let result = try await store.previewImport(file.url)
                        guard !Task.isCancelled, request == file.request else { return }
                        file.preview = result
                    } catch {
                        guard !Task.isCancelled, request == file.request else { return }
                        file.failure = sourceMessage(error)
                    }
                }
            }
        }
    }

    private var onlineLink: some View {
        Button(String(localized: "添加在线订阅", table: "Subscriptions"), systemImage: "link") { online = true }
            .buttonStyle(.waylineGhost)
    }

    private func submit() {
        let batch = UUID()
        var remaining = [File]()
        for file in files {
            guard file.ready, let preview = file.preview else {
                if file.selected { remaining.append(file) }
                continue
            }
            do {
                try store.confirmImport(preview, name: file.name, operation: batch)
                imported += 1
            } catch {
                file.failure = sourceMessage(error)
                remaining.append(file)
            }
        }
        if remaining.isEmpty { dismiss() }
        else { files = remaining }
    }

    private struct ImportCard: View {
        @Environment(\.wayline) private var theme
        @Bindable var file: File
        let multiple: Bool
        @ViewState private var choosing = false
        @ViewState private var pickerError: String?

        var body: some View {
            VStack(alignment: .leading, spacing: 10) {
                DialogSection {
                    row(String(localized: "名称")) {
                        if multiple {
                            Toggle(String(localized: "导入订阅", table: "Subscriptions"), isOn: $file.selected)
                                .toggleStyle(.checkbox).labelsHidden()
                        }
                        WaylineTextField(title: String(localized: "名称"), text: $file.name,
                                         issue: SubscriptionImport.nameIssue(file.name))
                    }
                    DialogDivider()
                    row(String(localized: "配置文件", table: "Subscriptions")) {
                        if multiple { RoutingGlyph.localProfile.icon(16) }
                        Text(file.url.lastPathComponent).lineLimit(1).truncationMode(.middle)
                            .help(file.url.lastPathComponent)
                        if let preview = file.preview {
                            Text(Int64(preview.byteCount), format: .byteCount(style: .file))
                                .font(theme.fonts.compactBody).foregroundStyle(theme.colors.muted).fixedSize()
                        }
                        Spacer(minLength: 0)
                        Button(String(localized: "重新选择…", table: "Subscriptions")) { choosing = true }
                            .buttonStyle(.waylineSecondary).controlSize(.small).fixedSize()
                    }
                    DialogDivider()
                    row(String(localized: "校验结果", table: "Subscriptions")) {
                        if file.checking {
                            ProgressView().controlSize(.small)
                        } else if file.preview != nil {
                            Label(String(localized: "校验通过", table: "Subscriptions"), systemImage: "checkmark.circle.fill")
                                .foregroundStyle(.green)
                        } else if let failure = file.failure {
                            Label(failure, systemImage: "exclamationmark.circle.fill").foregroundStyle(.red)
                        }
                    }
                    if let error = pickerError ?? (file.preview == nil ? nil : file.failure) {
                        WaylineNotice(error, kind: .error)
                    }
                }
                if let preview = file.preview {
                    DialogSection(title: String(localized: "资源摘要", table: "Subscriptions")) {
                        HStack(alignment: .bottom, spacing: 0) {
                            ForEach(ResourceKind.displayOrder) { kind in
                                if kind != .nodes { Divider() }
                                VStack(spacing: 4) {
                                    HStack(spacing: 4) {
                                        Image(systemName: kind.symbol).foregroundStyle(kind.tint)
                                        Text(kind.itemTitle).lineLimit(2).multilineTextAlignment(.center)
                                    }.font(theme.fonts.caption)
                                    Text(preview.summary[kind].formatted()).font(theme.fonts.section).monospacedDigit()
                                }.frame(maxWidth: .infinity)
                            }
                        }.fixedSize(horizontal: false, vertical: true)
                    }
                }
            }
            .fileImporter(isPresented: $choosing, allowedContentTypes: [.yaml]) { result in
                switch result {
                case .success(let url):
                    pickerError = nil
                    if file.name == file.url.deletingPathExtension().lastPathComponent {
                        file.name = url.deletingPathExtension().lastPathComponent
                    }
                    file.url = url
                    file.preview = nil
                    file.failure = nil
                    file.request = UUID()
                case .failure: pickerError = Subscription.Failure.fileRead.message
                }
            }
        }

        private func row(_ title: String, @ViewBuilder content: () -> some View) -> some View {
            HStack(spacing: 7) {
                Text(title).font(theme.fonts.formLabel).frame(width: 88, alignment: .leading)
                content()
            }
        }
    }
}
