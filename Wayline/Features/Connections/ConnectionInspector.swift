import SwiftUI
import WaylineDomain

struct ConnectionInspector: View {
    @Environment(\.wayline) private var theme
    let row: ConnectionRow
    let outdated: Bool
    let dismiss: () -> Void
    let perform: (ConnectionRuleAction) -> Void
    let disconnect: () -> Void
    let rule: (() -> Void)?
    let proxy: (() -> Void)?
    private var item: Connection { row.item }

    var body: some View {
        VStack(spacing: 0) {
            WaylineScrollView {
                VStack(alignment: .leading, spacing: theme.metrics.medium) {
                    HStack(spacing: 12) {
                        ConnectionSourceIcon(item: item, size: theme.metrics.detailIcon)
                        VStack(alignment: .leading, spacing: theme.metrics.titleGap) {
                            Text(row.source).font(theme.fonts.contentTitle).lineLimit(2)
                            HStack(spacing: 6) {
                                WaylineStatusBadge(item.statusBadge, style: .inline, marker: .dot)
                                Text("· " + row.duration).monospacedDigit()
                            }
                        }
                        Spacer()
                        Button(String(localized: "收起详情", table: "Connections"), systemImage: "xmark", action: dismiss)
                            .buttonStyle(.waylineIcon).controlSize(.small).keyboardShortcut(.cancelAction).help(String(localized: "收起详情", table: "Connections"))
                    }
                    if item.protection {
                        WaylineNotice(String(localized: "命中 UDP 保护，未使用指定出口。请检查出口的 UDP 支持。", table: "Rules"), kind: .info)
                    } else if item.exit.result == .reject {
                        WaylineNotice(String(localized: "此连接已被拦截。若与预期不符，请核对命中规则和顺序。", table: "Connections"), kind: .info)
                    } else if let failure = item.failure {
                        Label(failure, systemImage: "exclamationmark.circle").foregroundStyle(theme.colors.error)
                    }
                    if outdated {
                        Text("建立后规则或配置已变化，以下为建立时的路径。", tableName: "Connections")
                            .font(theme.fonts.caption).foregroundStyle(theme.colors.warning)
                    }
                    Text("分流路径", tableName: "Connections").font(theme.fonts.section)
                    path
                    Divider()
                    Text("连接信息", tableName: "Connections").font(theme.fonts.section)
                    VStack(spacing: 7) {
                        if item.isInternal {
                            field(String(localized: "连接类型", table: "Connections"), String(localized: "内核内部连接", table: "Connections"))
                            if item.relayPaths.count == 1, let path = item.relayPaths.first {
                                if let chain = path.chain { field(String(localized: "所属代理链", table: "Connections"), chain, region: path.region) }
                                field(String(localized: "最终节点", table: "Connections"), path.finalNode, region: path.region)
                            } else if !item.relayPaths.isEmpty {
                                field(String(localized: "候选路径", table: "Connections"), item.relayPaths.prefix(32).map {
                                    $0.chain ?? $0.finalNode ?? String(localized: "未知")
                                }.joined(separator: "、"))
                            }
                        } else {
                            field(String(localized: "连接来源", table: "Connections"), item.source.kind.title)
                            field(String(localized: "来源 IP", table: "Connections"), item.source.ip)
                            if let port = item.source.port { field(String(localized: "来源端口", table: "Connections"), String(port)) }
                            if let port = item.source.inboundPort { field(String(localized: "入站端口", table: "Connections"), String(port)) }
                            if item.source.kind != .lan {
                                field(String(localized: "实际进程", table: "Connections"), item.process.name)
                                if let evidence = item.process.evidence { field(String(localized: "识别依据", table: "Connections"), evidence.localizedTitle) }
                            }
                        }
                        field(String(localized: "目标 IP"), item.ip)
                        field(String(localized: "域名来源", table: "Connections"), item.domainSource)
                        field(String(localized: "累计上传", table: "Connections"), ConnectionRow.bytes(item.uploaded))
                        field(String(localized: "累计下载", table: "Connections"), ConnectionRow.bytes(item.downloaded))
                    }
                    DisclosureGroup(String(localized: "更多信息", table: "Connections")) {
                        VStack(spacing: 8) {
                            field(String(localized: "建立时间", table: "Connections"), item.started.formatted())
                            if let end = item.ended { field(String(localized: "结束时间", table: "Connections"), end.formatted()) }
                            if !item.isInternal {
                                field(String(localized: "接管方式"), NSLocalizedString(item.capture, comment: ""))
                            }
                            if !item.isInternal && item.source.kind != .lan {
                                field(String(localized: "所属应用", table: "Connections"), item.process.app)
                                if let id = item.process.bundleID { field("Bundle ID", id) }
                                field("PID", item.process.pid.map(String.init))
                                field(String(localized: "进程路径"), item.process.path)
                            }
                            if !item.ruleDetail.isEmpty { field(String(localized: "匹配依据", table: "Connections"), item.ruleDetail) }
                            if !item.candidates.isEmpty { field(String(localized: "候选规则", table: "Connections"), item.candidates.joined(separator: "、")) }
                            if let group = item.exit.group { field(String(localized: "策略组"), group) }
                            if !item.exit.hops.isEmpty && item.relayPaths.isEmpty { field(String(localized: "代理链"), item.exit.hops.joined(separator: " → ")) }
                            field(String(localized: "出站接口", table: "Connections"), item.interface)
                            field(String(localized: "公网出口", table: "Connections"), item.publicIP)
                        }
                    }.disclosureGroupStyle(WaylineDisclosureStyle())
                }.padding(theme.metrics.large)
            }
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 8) { ruleButtons; Spacer(minLength: 0); disconnectButton }.fixedSize()
                VStack(alignment: .trailing, spacing: 8) {
                    HStack(spacing: 8) { ruleButtons }
                    disconnectButton
                }
            }.controlSize(.regular).padding(theme.metrics.medium)
        }.font(theme.fonts.compactBody).background(theme.materials.control.opacity(0.45))
    }

    @ViewBuilder private var ruleButtons: some View {
        if !item.isInternal {
            Menu {
                ConnectionRuleMenu(perform: perform)
            } label: {
                HStack(spacing: 4) {
                    Text("分流规则")
                    Image(systemName: "chevron.down").font(.caption)
                }
            }.menuStyle(.button).menuIndicator(.hidden).buttonStyle(.waylinePrimary)
            if item.host != nil || item.ip != nil {
                Button { perform(.block) } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "nosign").foregroundStyle(theme.colors.error)
                        Text("拦截目标", tableName: "Connections")
                    }
                }.buttonStyle(.waylineSecondary)
            }
        }
    }

    @ViewBuilder private var disconnectButton: some View {
        if item.ended == nil {
            Button(String(localized: "断开连接", table: "Connections"), role: .destructive, action: disconnect)
                .buttonStyle(.waylineGhost)
        }
    }

    private func field(_ title: String, _ value: String?, region: ServerRegion? = nil) -> some View {
        WaylineInfoRow(title) {
            if let value, let region {
                MemberLabel(value, region: region).textSelection(.enabled).help(value)
            } else {
                Text(value ?? String(localized: "未知")).textSelection(.enabled)
            }
        }.font(theme.fonts.compactBody)
    }

    private var exitIcon: Image {
        if item.relayPaths.isEmpty {
            switch item.exit.result {
            case .direct: return RoutingGlyph.direct.image
            case .reject: return RoutingGlyph.reject.image
            default: break
            }
        }
        return RoutingGlyph.proxy.image
    }

    private var path: some View {
        let colors = [theme.colors.accent, theme.colors.indigo, item.exit.result.color(theme), theme.colors.mint]
        return HStack(spacing: 12) {
            Canvas { context, size in
                let h = size.height / 4
                let x = size.width / 2
                for index in 0..<4 {
                    let y = h * (CGFloat(index) + 0.5)
                    let point = CGPoint(x: x, y: y)
                    context.stroke(Path(ellipseIn: CGRect(x: x - 5, y: y - 5, width: 10, height: 10)),
                                   with: .color(colors[index]), lineWidth: 2.5)
                    guard index < 3 else { continue }
                    let offset: CGFloat = index == 1 ? 10 : -10
                    var line = Path()
                    line.move(to: CGPoint(x: x, y: y + 6))
                    line.addCurve(to: CGPoint(x: x, y: y + h - 6),
                        control1: CGPoint(x: x + offset, y: y + h * 0.38),
                        control2: CGPoint(x: x + offset, y: y + h * 0.62))
                    context.stroke(line, with: .linearGradient(Gradient(colors: [colors[index], colors[index + 1]]),
                                   startPoint: point, endPoint: CGPoint(x: x, y: y + h)), lineWidth: 2)
                    let mid = x + offset * 0.75
                    var arrow = Path()
                    arrow.move(to: CGPoint(x: mid - 4, y: y + h / 2 - 3))
                    arrow.addLine(to: CGPoint(x: mid + 4, y: y + h / 2 - 3))
                    arrow.addLine(to: CGPoint(x: mid, y: y + h / 2 + 5))
                    arrow.closeSubpath()
                    context.fill(arrow, with: .color(colors[index]))
                }
            }.frame(width: 32)
            VStack(spacing: 0) {
                station(item.isInternal ? String(localized: "内核内部连接", table: "Connections") : item.inbound + String(localized: " 入站", table: "Connections"), item.transport, RoutingGlyph.network.image, colors[0])
                station(item.origin == .kernel ? String(localized: "连接用途", table: "Connections") : item.origin.localizedTitle, item.rule, item.isInternal ? ProcessArtwork.core : RoutingGlyph.rule.image, colors[1], action: rule)
                station(item.relayPaths.isEmpty ? item.exit.result.outboundTitle : String(localized: "中转节点", table: "Connections"), item.exit.name, exitIcon, colors[2],
                        region: item.exit.region, action: proxy)
                station(String(localized: "目标地址"), item.target, RoutingGlyph.globe.image, colors[3])
            }
        }.frame(height: 224)
    }

    private func station(_ title: String, _ value: String, _ symbol: Image, _ color: Color,
                         region: ServerRegion? = nil, action: (() -> Void)? = nil) -> some View {
        let content = HStack(spacing: 10) {
            if let region {
                ServerRegionIcon(region: region, size: 22)
            } else {
                symbol.font(theme.fonts.fieldIcon).foregroundStyle(color).frame(width: 22, height: 22)
            }
            VStack(alignment: .leading, spacing: 2) {
                Text(title).font(theme.fonts.label)
                Text(verbatim: region == nil ? value : MemberIdentity.displayName(value))
                    .font(theme.fonts.compactBody).foregroundStyle(action == nil ? theme.colors.ink : color)
                    .lineLimit(1).truncationMode(.middle).help(value)
            }
            Spacer(minLength: 0)
            if action != nil { Image(systemName: "chevron.right").font(theme.fonts.caption) }
        }.padding(.horizontal, 10).frame(height: 46)
            .background(color.opacity(action == nil ? 0 : theme.materials.routeFill), in: Capsule())
        return Group {
            if let action { Button(action: action) { content }.buttonStyle(.plain) }
            else { content.textSelection(.enabled) }
        }.frame(height: 56)
    }
}
