import WaylineBridgeMihomo
import WaylineMock
import WaylineRuntime

private extension MenuSessionTests {
    private actor SessionDNSFixture {
        var revision: UInt64 = 0
        var policy = DNSSettings()
        var loseReply = false
        func loseNextUpdate() { loseReply = true }
        var recording = false
        var size = 1
        var cursor: UInt64 = 0
        var checks = [Bool]()
        func probe(_ query: DNSRequest, revision: UInt64) throws -> DNSResponse {
            guard self.revision == revision, query.network.service == "Wi-Fi", query.domain == "example.com" else { throw DNSIssue("fixture") }
            if !query.addresses.isEmpty {
                guard query.addresses == ["192.0.2.12"], query.tests.isEmpty, !query.https else { throw DNSIssue("fixture") }
                checks.append(query.follow)
                let json = """
                {"OK":true,"Port":0,"Count":0,"Hits":0,"Size":0,
                 "Web":[{"Server":"","Route":"","Stage":"response","Failure":"","MS":90,"Code":200}]}
                """
                return try JSONDecoder().decode(DNSResponse.self, from: Data(json.utf8))
            }
            guard let server = query.tests.first else { throw DNSIssue("fixture") }
            let json = """
            {"OK":true,"Port":0,"Count":0,"Hits":0,"Size":0,
             "Records":[{"Name":"example.com","Kind":"A","Rule":"Sample","Source":"DNS A",
             "Route":"\(server.route)","Transport":"DoH","Status":"NOERROR","Address":"192.0.2.12",
             "MS":25,"Time":0,"TTL":30,"Hit":false}]}
            """
            return try JSONDecoder().decode(DNSResponse.self, from: Data(json.utf8))
        }

        var fail = false
        var delay = false

        func failNextRead() { fail = true }
        func delayNextRead() { delay = true }

        func send(_ operation: TUNDNSOperation, after: UInt64) async throws -> DNSResponse {
            precondition(after <= cursor)
            if fail { fail = false; throw DNSIssue("fixture") }
            var records = "[]"
            switch operation {
            case .clear: size = 0
            case .update(let next, let serial):
                precondition(serial > revision && next.scope == "core")
                revision = serial
                policy = next
                if next.record && !recording { cursor += 1 }
                recording = next.record
                if loseReply { loseReply = false; throw DNSIssue("fixture") }
            case .erase: break
            case .stats:
                if recording && cursor > after {
                    records = """
                    [{"Name":"login.example.org","Kind":"A","Rule":"Sample","Source":"DNS A",
                      "Route":"direct","Transport":"DoH","Status":"SERVFAIL","Address":"",
                      "Failure":"certificate","MS":25,"Time":\(Int(Date.now.timeIntervalSince1970 * 1000)),"TTL":0,"Hit":false}]
                    """
                }
            }
            let json = """
            {"OK":true,"Port":0,"Count":8,"Hits":2,"Size":\(size),"Records":\(records),
             "Revision":\(revision),"Cursor":\(cursor),"Recording":\(recording)}
            """
            if delay {
                delay = false
                await withCheckedContinuation { c in
                    DispatchQueue.main.asyncAfter(deadline: .now() + 0.25) { c.resume() }
                }
            }
            return try JSONDecoder().decode(DNSResponse.self, from: Data(json.utf8))
        }
    }

    private actor ServerCalls {
        private var calls = [String: Int]()
        func record(_ key: String) { calls[key, default: 0] += 1 }
        func drain() -> [String: Int] {
            defer { calls.removeAll() }
            return calls
        }
    }

    static func dnsHostChecks(_ dns: DNSModel, window: NSWindow, capture: (NSView, String) throws -> Void) async throws {
        let original = dns.settings
        defer { dns.setSystemHostsFixture([]); dns.change { $0 = original } }
        func mapping(_ name: String, _ addresses: String) -> DNSHost {
            var row = DNSHost()
            row.name = name
            row.addresses = addresses
            return row
        }
        let domain = "login.example.org"
        let system = [mapping(domain, "203.0.113.10"), mapping("localhost", "127.0.0.1 ::1"),
                      mapping("static.example.org", "203.0.113.20")].map { row in
            var copy = row
            copy.id = "readonly:" + row.name
            return copy
        }
        let login = mapping(domain, "192.0.2.12")
        var temporary = mapping("api.example.org", "192.0.2.20")
        temporary.expiry = Date.now.timeIntervalSince1970 + 2700
        var disabled = mapping("test.example.org", "192.0.2.40")
        disabled.enabled = false
        let custom = [login, temporary, mapping("docs.example.org", "192.0.2.30"), disabled]
        dns.setSystemHostsFixture(system)
        func groups(_ source: String = "", _ query: String = "", conflicts: Bool = false) -> DNSHostGroups {
            DNSHostGroups(custom: dns.settings.hosts, system: dns.systemHosts, source: source, search: query, conflictsOnly: conflicts)
        }
        guard groups().custom.isEmpty, groups().system == system, groups(conflicts: true).system.isEmpty
        else { throw Failure("仅系统 Hosts 时分组或筛选错误") }
        dns.change { $0.hosts = custom }
        // NavigationSplitView probes the minimum size before assigning the actual column width.
        for compact in [false, true] {
            let page = DNSPage(model: dns, compact: compact, tab: "Hosts")
            let minimum = NSHostingController(rootView: page).sizeThatFits(in: .zero)
            guard minimum.height <= 508 else { throw Failure("Hosts 提示撑高了主窗口的最小内容高度") }
        }
        let match = groups("Wayline", login.addresses, conflicts: true)
        guard groups().custom == custom, groups().system == system, match.custom == [login], match.system.isEmpty,
              match.systemAddresses[domain] == system[0].addresses,
              groups("系统 Hosts", "LOGIN", conflicts: true).system == [system[0]],
              groups(conflicts: true).custom == [login], groups(conflicts: true).system == [system[0]]
        else { throw Failure("Hosts 同名地址对照、来源或组合筛选错误") }
        dns.change { $0.hosts = [] }
        guard groups().custom.isEmpty, groups().system == system, groups().systemAddresses.isEmpty
        else { throw Failure("清空自定义映射后系统 Hosts 错误") }
        print("PASS DNS Hosts sections, matching addresses and combined filters")

        guard ProcessInfo.processInfo.environment["WAYLINE_SERVER_PREVIEW"] != nil else { return }
        for (name, width) in [("system", 980.0), ("mixed", 980.0), ("compact", 574.0), ("filtered", 574.0)] {
            let compact = width < 820
            if name == "system" {
                let more = (1...7).map { i in
                    var row = mapping("host-\(i).example.org", "192.0.2.\(i)")
                    row.id = "readonly:" + row.name
                    return row
                }
                dns.setSystemHostsFixture(system + more)
            } else { dns.setSystemHostsFixture(system) }
            dns.change { $0.hosts = name == "system" ? [] : custom }
            let view = NSHostingView(rootView: DNSPage(model: dns, compact: compact, tab: "Hosts",
                query: name == "filtered" ? "no-match" : "", selected: name == "system" ? "" : login.id)
                .background { WaylineWindowBackground() }.waylineTheme(.standard))
            view.sizingOptions = []
            window.appearance = NSAppearance(named: compact ? .darkAqua : .aqua)
            window.contentView = view
            let height = compact ? 508.0 : 740.0
            window.setContentSize(.init(width: width, height: height))
            try await Task.sleep(for: .milliseconds(180))
            view.layoutSubtreeIfNeeded()
            try capture(view, "hosts-" + name)
            guard view.bounds.width <= width + 1, view.bounds.height <= height + 1 else {
                throw Failure("Hosts 超出窗口 \(name) \(view.bounds.size)")
            }
            if name == "system" || name == "mixed" {
                let add = name == "system"
                let key = add ? "n" : "f"
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: add ? 45 : 3),
                    view.performKeyEquivalent(with: event) else { throw Failure("Hosts 快捷键不可用") }
                if add {
                    try await waitFor("未打开首条映射编辑器") { window.attachedSheet != nil }
                    if let sheet = window.attachedSheet { window.endSheet(sheet) }
                }
            }
        }
    }

    static func dnsRuleChecks(_ dns: DNSModel, window: NSWindow, capture: (NSView, String) throws -> Void) async throws {
        let original = dns.settings
        let page = DNSPage(model: dns, compact: false, tab: "分域规则")
        let domain = "login.example.org"
        var exact = page.newRule(domain)
        exact.kind = "exact"
        exact.route = "direct"
        var suffix = page.newRule("example.org")
        suffix.route = "main"
        var other = page.newRule("example.net")
        other.enabled = false
        var draft = original
        draft.rules = [exact, suffix, other]
        try dns.save(draft)
        func preview(_ input: String) -> DNSRulePreview? {
            DNSRulePreview(domain: input, settings: dns.settings, network: dns.network)
        }
        guard preview(" ") == nil, preview("LOGIN.example.org.") == .rule(0),
              preview("example.net") == .policy, preview("mail.example.org") == .rule(1),
              page.moveRule(exact.id, to: other.id), dns.settings.rules == [suffix, other, exact],
              preview(domain) == .rule(0), !page.moveRule(exact.id, to: exact.id),
              page.moveRule(exact.id, to: suffix.id), dns.settings == draft else {
            throw Failure("分域规则排序或首条命中错误")
        }
        var host = DNSHost()
        host.name = domain
        host.addresses = "192.0.2.12"
        dns.change { $0.hosts = [host] }
        guard preview(domain) == .hosts(host.addresses) else { throw Failure("预览跳过了 Hosts") }
        dns.change { $0.protected = "example.org" }
        guard preview(domain) == .protected else { throw Failure("预览未优先保护内网后缀") }
        try dns.save(original)
        print("PASS DNS rule order, local preview and protection precedence")

        guard ProcessInfo.processInfo.environment["WAYLINE_SERVER_PREVIEW"] != nil else { return }
        exact.name = "Sample A"
        suffix.name = "Sample B"
        other.name = "Sample C"
        for (name, width, populated, expanded) in [
            ("empty", 980.0, false, false), ("empty-compact", 574.0, false, false),
            ("list", 980.0, true, true), ("compact", 574.0, true, true),
            ("filtered", 574.0, true, false)
        ] {
            dns.change { $0.rules = populated ? [exact, suffix, other] : [] }
            let compact = width < 820
            let view = NSHostingView(rootView: DNSPage(model: dns, compact: compact, tab: "分域规则",
                query: name == "filtered" ? "no-match" : "", match: domain, previewExpanded: expanded)
                .background { WaylineWindowBackground() }.waylineTheme(.standard))
            window.appearance = NSAppearance(named: compact ? .darkAqua : .aqua)
            window.contentView = view
            let height = compact ? 508.0 : 740.0
            window.setContentSize(.init(width: width, height: height))
            try await Task.sleep(for: .milliseconds(180))
            view.layoutSubtreeIfNeeded()
            guard view.bounds.width <= width + 1, view.bounds.height <= height + 1 else {
                throw Failure("分域规则超出窗口")
            }
            try capture(view, "dns-rules-" + name)
            if name == "list" || name == "empty" {
                let key = populated ? "f" : "n"
                guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: populated ? 3 : 45),
                    view.performKeyEquivalent(with: event) else { throw Failure("分域规则快捷键不可用") }
                if !populated {
                    try await waitFor("未打开首条规则编辑器") { window.attachedSheet != nil }
                    if let sheet = window.attachedSheet { window.endSheet(sheet) }
                }
            }
        }
        try dns.save(original)
    }

    static func checkGroupRow(_ model: OverviewModel, in window: NSWindow, capture: (NSView, String) throws -> Void) async throws {
        let layout = ProxyLayout(width: 1040)
        let host = NSHostingView(rootView: ProxiesView(model: model, layout: layout)
            .background(Color(nsColor: .windowBackgroundColor)).waylineTheme(.standard))
        host.sizingOptions = []
        window.contentView = host
        window.setContentSize(.init(width: 1040, height: 540))
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(300))
        host.layoutSubtreeIfNeeded()
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure("无法捕获策略组") }
        let scale = CGFloat(image.pixelsWide) / host.bounds.width
        let inset = WaylineTheme.standard.metrics.medium
        let right = layout.groupWidth - inset
        // Locate the selected row by its accent fill in the empty leading inset.
        func rowCenter() throws -> Int {
            host.cacheDisplay(in: host.bounds, to: image)
            let rows = (0..<image.pixelsHigh).filter { y in
                guard let color = image.colorAt(x: Int((inset + 5) * scale), y: y) else { return false }
                return color.blueComponent - color.redComponent > 0.08
            }
            guard !rows.isEmpty else { throw Failure("未找到选中的策略组") }
            return rows[rows.count / 2]
        }
        let y = try rowCenter()
        func color(_ x: CGFloat) -> NSColor? { image.colorAt(x: Int(x * scale), y: y) }
        let target = right - 24
        let normal = color(target)
        func send(_ type: NSEvent.EventType, at y: Int) {
            let point = host.convert(NSPoint(x: target, y: CGFloat(y) / scale), to: nil)
            window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
        }
        send(.leftMouseDown, at: y)
        try await Task.sleep(for: .milliseconds(100))
        host.cacheDisplay(in: host.bounds, to: image)
        try capture(host, window.appearance?.name == .aqua ? "group-pressed" : "group-pressed-dark")
        send(.leftMouseUp, at: y)
        let pressed = color(target)
        guard pressed != normal, pressed == color(inset + 5), pressed == color(right - 5) else {
            throw Failure("策略组按下背景未覆盖整行")
        }
        guard let group = model.proxies.groups.first, model.browsing[model.profile] == group.id else {
            throw Failure("点击未打开策略组")
        }
        guard let find = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3),
            host.performKeyEquivalent(with: find) else { throw Failure("成员搜索快捷键不可用") }
        try await Task.sleep(for: .milliseconds(100))
        guard window.firstResponder is NSTextView else { throw Failure("⌘F 未聚焦成员搜索框") }
    }

    private static func checkMemberCheckboxes(_ host: NSView, in window: NSWindow) throws {
        guard let image = host.bitmapImageRepForCachingDisplay(in: host.bounds) else { throw Failure("无法捕获成员列表") }
        host.cacheDisplay(in: host.bounds, to: image)
        let scale = CGFloat(image.pixelsWide) / host.bounds.width
        let metrics = WaylineTheme.standard.metrics
        let rowHeight = Int(metrics.list.comfortable * scale)
        let inset = Int((metrics.section + metrics.small / 2) * scale)
        let checkbox = inset + Int(metrics.medium * scale)
        // The first and third rows are selected. Locate them by their leading background,
        // below the form fields, then compare each checkbox with its own row centre.
        let selected = (image.pixelsHigh / 3..<image.pixelsHigh).filter { y in
            guard let color = image.colorAt(x: inset, y: y) else { return false }
            return color.blueComponent - color.redComponent > 0.075
        }
        // The unified list also contains the selected DIRECT after four source nodes.
        guard let start = selected.first, let end = selected.last(where: { $0 < start + 4 * rowHeight - Int(scale) }),
              abs(end - start + 1 - 3 * rowHeight) <= 2 * Int(scale) else {
            throw Failure("未定位到已选成员行")
        }
        for top in stride(from: start, to: start + 3 * rowHeight, by: rowHeight) {
            let mark = (top..<(top + rowHeight)).filter { y in
                guard let base = image.colorAt(x: inset, y: y), let box = image.colorAt(x: checkbox, y: y) else { return false }
                return abs(box.redComponent - base.redComponent) > 0.05
            }
            guard let first = mark.first, let last = mark.last,
                  abs(CGFloat(first + last + 1 - 2 * top - rowHeight) / (2 * scale)) <= 2 else {
                throw Failure("成员复选框未在双行内容中垂直居中")
            }
        }
        // Select the second node via its label. Check the saved membership below.
        let point = host.convert(NSPoint(x: host.bounds.width / 8, y: CGFloat(start + rowHeight * 3 / 2) / scale), to: nil)
        for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
            window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
        }
    }

    // Measure the native viewport even while the overlay thumb is hidden.
    // Match the owning edge instead of assuming the first pane is the target.
    @discardableResult
    static func checkScrollEdge(_ host: NSView, _ name: String, inset: CGFloat = 0,
                                count: Int = 1) throws -> NSScrollView {
        var scrolls = [NSScrollView]()
        func collect(_ view: NSView) {
            guard !view.isHidden, !view.bounds.isEmpty else { return }
            if let scroll = view as? NSScrollView, scroll.hasVerticalScroller {
                scrolls.append(scroll)
                return
            }
            for child in view.subviews { collect(child) }
        }
        host.layoutSubtreeIfNeeded()
        collect(host)
        let gaps = scrolls.map { host.bounds.maxX - $0.convert($0.bounds, to: host).maxX }
        let matches = zip(scrolls, gaps).filter { abs($1 - inset) <= 1 }
        guard matches.count == count, let first = matches.first?.0,
              matches.allSatisfy({ $0.0.scrollerStyle == .overlay && $0.0.autohidesScrollers }) else {
            throw Failure("\(name) 滚动区域未贴边或未使用浮动滚动条，预期 \(count) 个右边距 \(inset) pt，实测 \(gaps)")
        }
        return first
    }

    static func scrollLayouts(_ session: AppSession, capture: (NSView, String) throws -> Void) async throws {
        let m = WaylineTheme.standard.metrics
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 510, height: 420),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        func show(_ view: some View, width: CGFloat, height: CGFloat) async throws -> NSView {
            let host = NSHostingView(rootView: view.waylineTheme(.standard))
            window.contentView = host
            window.setContentSize(.init(width: width, height: height))
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(180))
            return host
        }
        // The native list has its own row insets. Compare the actual row width
        // with a regular inset list rather than assuming a particular OS value.
        var baseline: CGFloat?
        for inset in [CGFloat.zero, m.section] {
            var rowWidth: CGFloat?
            let list = List(0..<40, id: \.self) { index in
                Text(verbatim: "Item \(index)").frame(maxWidth: .infinity)
                    .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { rowWidth = $0 }
                    .waylineScrollContent(parentInset: inset)
            }
            .waylineNativeList(parentInset: inset)
            .padding(.horizontal, m.section)
            let host = try await show(list, width: 360, height: 180)
            try checkScrollEdge(host, "原生列表", inset: m.section - inset)
            guard let rowWidth, rowWidth > 0, abs(rowWidth - (baseline ?? rowWidth)) <= 1 else {
                throw Failure("原生列表的滚动区域改变了行内容宽度")
            }
            baseline = rowWidth
        }
        let hits = SettingsSearch(drafts: session.drafts).results("DNS")
        let results = SettingsResults(hits: hits, selected: nil, pagesOnly: false, open: { _ in }, clear: {})
        let host = try await show(results, width: 230, height: 180)
        for width in [230.0, 390.0] {
            window.setContentSize(.init(width: width, height: 180))
            try await Task.sleep(for: .milliseconds(100))
            let scroll = try checkScrollEdge(host, "设置搜索")
            let before = scroll.contentSize.width
            scroll.contentView.scroll(to: NSPoint(x: 0, y: 60))
            scroll.reflectScrolledClipView(scroll.contentView)
            scroll.flashScrollers()
            try await Task.sleep(for: .milliseconds(100))
            guard scroll.contentView.bounds.minY > 0, scroll.contentSize.width == before else {
                throw Failure("设置搜索未滚动或滚动时正文宽度变化")
            }
            try checkScrollEdge(host, "设置搜索滚动后")
        }
        let help = WaylineHelpPopover(title: "Help") {
            ForEach(0..<40) { index in Text(verbatim: "Item \(index)") }
        }
        try checkScrollEdge(try await show(help, width: 360, height: 450), "帮助浮层")
        let lines = (0..<40).map { "Item \($0)" }
        let review = RuleRecognitionList(items: lines).padding(m.large)
        try checkScrollEdge(try await show(review, width: 400 + 2 * m.large, height: 320), "规则识别列表")
        let dialog = FrostDialog(size: .standard, title: "Sample", subtitle: "", symbol: "gear",
                                 error: lines.joined(separator: "\n"), primary: "OK", submit: {}) {
            ForEach(lines, id: \.self) { Text(verbatim: $0) }
        }
        try checkScrollEdge(try await show(dialog, width: m.sheetWidth, height: 720), "弹窗正文及长错误", count: 2)
        window.appearance = NSAppearance(named: .darkAqua)
        let library = try await show(ServiceLibrary(model: session.overview), width: m.editorSheet, height: 680)
        let outer = try checkScrollEdge(library, "服务库弹窗")
        guard let body = outer.documentView else { throw Failure("服务库正文缺失") }
        // The left column ends at the divider, 14 pt beyond the 310 pt search row.
        let inset = m.editorSheet - m.section - 310 - 14
        let list = try checkScrollEdge(body, "服务库左栏", inset: inset)
        let addresses = try checkScrollEdge(body, "服务库目标地址", inset: m.section)
        guard addresses.contentSize.height > 365 else { throw Failure("空引用仍挤占服务地址列表") }
        try capture(library, "service-library")
        let width = list.contentSize.width
        list.contentView.scroll(to: NSPoint(x: 0, y: 120))
        try await Task.sleep(for: .milliseconds(100))
        guard list.contentView.bounds.minY > 0, list.contentSize.width == width else {
            throw Failure("服务库左栏未滚动或滚动时正文宽度变化")
        }
        try checkScrollEdge(body, "服务库滚动后", inset: inset)
        try await checkServiceDetail(session.overview.personal.value.services, in: window, capture: capture)
        print("PASS scroll edges: native list, settings search, help, rule review, dialog body/footer and service library")
    }

    static func checkServiceDetail(_ services: RoutingServices, in window: NSWindow,
                                   capture: (NSView, String) throws -> Void) async throws {
        let members = (1...22).map { index in
            var rule = PersonalRule()
            rule.name = "示例规则 \(index)"
            rule.serviceIDs = ["openai"]
            return rule
        }
        var group = PersonalRule()
        group.name = "示例规则组"
        group.enabled = false
        group.members = members
        var revealed: UUID?
        let detail = ServiceDetail(services: services, id: "openai", rules: [group], term: "") { revealed = $0 }
        let host = NSHostingView(rootView: detail.background { WaylineWindowBackground(dialog: true) }.waylineTheme(.standard))
        host.sizingOptions = []
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = host
        window.contentMinSize = .zero
        window.setContentSize(.init(width: 413, height: 510))
        try await Task.sleep(for: .milliseconds(180))
        let addresses = try checkScrollEdge(host, "多条引用时的目标地址")
        let height = addresses.contentSize.height
        guard (365...415).contains(height) else { throw Failure("多条引用时地址视口高度异常 \(height)") }
        func click(x: CGFloat, y: CGFloat) async throws {
            let point = host.convert(NSPoint(x: x, y: y), to: nil)
            for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                    context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
            }
            try await Task.sleep(for: .milliseconds(180))
        }
        let top = addresses.convert(addresses.bounds, to: host).minY
        let tabs = top - WaylineTheme.standard.metrics.small - WaylineTheme.standard.metrics.secondaryHeight / 2
        try await click(x: 180, y: tabs)
        let rules = try checkScrollEdge(host, "引用规则")
        guard abs(rules.contentSize.height - height) <= 1 else { throw Failure("引用规则未使用完整视口") }
        try capture(host, "service-references")
        try await click(x: 80, y: top + 15)
        guard revealed == members.first?.id else { throw Failure("未按 ID 定位停用组中的规则") }
        window.setContentSize(.init(width: 413, height: 320))
        try await Task.sleep(for: .milliseconds(150))
        guard abs(host.bounds.height - 320) < 1 else { throw Failure("服务详情窗口未缩小 \(host.bounds)") }
        rules.contentView.scroll(to: NSPoint(x: 0, y: rules.contentView.documentRect.maxY - rules.contentSize.height))
        try await Task.sleep(for: .milliseconds(180))
        try capture(host, "service-last-reference")
        try await click(x: 80, y: host.bounds.maxY - 15)
        guard revealed == members.last?.id else { throw Failure("缩小窗口后无法定位末条引用") }
        try await click(x: 60, y: tabs)
        let restored = try checkScrollEdge(host, "切回目标地址")
        try capture(host, "service-addresses-compact")
        revealed = nil
        try await click(x: 80, y: top + 15)
        guard revealed == nil, restored.contentSize.height > 170 else { throw Failure("未切回地址列表") }
        try capture(host, "service-collapsed")
        print("PASS service detail: \(Int(height)) pt, tabs, disabled group, last reference and resize")
    }

    static func checkSubscriptions(in window: NSWindow, capture: (NSView, String) throws -> Void) async throws {
        for count in [0, 1, 3] {
            var environment = AppEnvironment.subscriptionPreview(count)
            if count == 1 {
                environment.repository = try SubscriptionFiles.providerPreview()
            } else if count > 1 {
                environment.subscriptions[0].expiresAt = .now.addingTimeInterval(86 * 86400)
                environment.subscriptions[1].host = "timeout.example.com"
                environment.subscriptions[1].name += String(repeating: " Example", count: 10)
                environment.repository = try SubscriptionFiles.libraryPreview(environment.subscriptions)
            }
            let session = AppSession(environment: environment)
            let store = session.subscriptions
            let model = session.overview
            if count > 0 {
                try await waitFor("未载入订阅目录") { model.configurations.count == count }
            }
            if count == 1, var file = store.selected {
                // Saving group membership also updates editedSizeKB on a file copy.
                file.editedSizeKB = 1
                guard !file.hasLegacyData(model.configurations.first) else { throw Failure("新导入误开放旧版编辑") }
                file.createdLocally = nil
                guard file.hasLegacyData(model.configurations.first) else { throw Failure("旧版文件的修复入口丢失") }
            }
            let host = NSHostingView(rootView: SubscriptionsView(store: store).environment(model)
                .background { WaylineWindowBackground() }.waylineTheme(.standard))
            host.sizingOptions = []
            window.contentView = host
            window.contentMinSize = .zero
            window.orderBack(nil)
            for width in [1020.0, 590.0] {
                window.appearance = NSAppearance(named: width == 1020 ? .aqua : .darkAqua)
                window.setContentSize(.init(width: width, height: width == 1020 ? 710 : 420))
                try await Task.sleep(for: .milliseconds(300))
                host.layoutSubtreeIfNeeded()
                try capture(host, "subscriptions-\(count)-\(Int(width))")
                guard abs(host.bounds.width - CGFloat(width)) < 1 else { throw Failure("订阅窗口超宽") }
                if count == 0 { continue }
                let scroll = try checkScrollEdge(host, "订阅概览")
                if width == 590 {
                    let before = scroll.contentSize.width
                    scroll.contentView.scroll(to: .init(x: 0, y: max(0, scroll.contentView.documentRect.maxY - scroll.contentSize.height)))
                    try await Task.sleep(for: .milliseconds(130))
                    guard scroll.contentSize.width == before else { throw Failure("订阅概览滚动时宽度变化") }
                    try capture(host, "subscriptions-\(count)-last")
                } else if count == 3 {
                    let active = model.profile
                    let point = host.convert(NSPoint(x: 88, y: 220), to: nil)
                    for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                        window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                            context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
                    }
                    try await Task.sleep(for: .milliseconds(200))
                    try capture(host, "subscriptions-browse")
                    guard store.selectedID == store.items[1].id, active == model.profile else {
                        throw Failure("浏览订阅时未切换详情或误改当前配置")
                    }
                }
            }
            if count == 3 {
                let failed = store.items[1]
                let profile = model.profile
                store.select(store.items[0].id)
                store.refreshAll()
                try await waitFor("批量更新未结束") { store.updateBatch?.complete == true }
                guard let round = store.updateBatch, round.failures == [failed.id], round.unchanged == 2,
                      store.items[1].cacheID == failed.cacheID, store.items[1].lastSuccessfulUpdate != nil,
                      model.profile == profile, store.selectedID == store.items[0].id else {
                    throw Failure("更新结果、保留副本或浏览选择错误")
                }
                for width in [1020.0, 590.0] {
                    window.appearance = NSAppearance(named: width == 1020 ? .aqua : .darkAqua)
                    window.setContentSize(.init(width: width, height: width == 1020 ? 710 : 480))
                    store.select(failed.id)
                    try await Task.sleep(for: .milliseconds(300))
                    try capture(host, "subscriptions-failure-\(Int(width))")
                    try checkScrollEdge(host, "更新失败与汇总")
                }
                store.dismissUpdateBatch()
                let fresh = Subscription(name: "示例订阅 D", host: "timeout.example.com")
                guard store.add(fresh, url: URL(string: "https://timeout.example.com/demo")) else {
                    throw Failure("无法创建首次下载样例")
                }
                try await waitFor("首次失败未记录") { store.selected?.failed == true && store.busy.isEmpty }
                guard store.selected?.cacheID == nil, store.selected?.lastSuccessfulUpdate == nil else {
                    throw Failure("首次失败错误沿用副本")
                }
                try await Task.sleep(for: .milliseconds(300))
                try capture(host, "subscriptions-first-failure")
            }
            guard let add = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                context: nil, characters: "n", charactersIgnoringModifiers: "n", isARepeat: false, keyCode: 45),
                window.performKeyEquivalent(with: add) else { throw Failure("订阅页未响应 ⌘N") }
            try await waitFor("无法用 ⌘N 打开新增订阅") { window.attachedSheet != nil }
            if let sheet = window.attachedSheet {
                try await Task.sleep(for: .milliseconds(240))
                if let view = sheet.contentView { try capture(view, "subscriptions-add-\(count)") }
                window.endSheet(sheet)
            }
            try await waitFor("新增订阅未关闭") { window.attachedSheet == nil }
        }
        var environment = AppEnvironment.subscriptionPreview(2)
        environment.subscriptions[1].host = "timeout.example.com"
        let session = AppSession(environment: environment)
        let store = session.subscriptions
        let failedID = store.items[1].id
        window.contentView = NSHostingView(rootView: MainWindow(session: session, initialPage: .subscriptions))
        window.setContentSize(.init(width: 900, height: 560))
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(300))
        store.refreshAll()
        try await waitFor("失败汇总未保留") { store.updateBatch?.failures == [failedID] && store.busy.isEmpty }
        try await Task.sleep(for: .milliseconds(250))
        if let view = window.contentView { try capture(view, "subscriptions-retry") }
        store.edit(failedID) { $0.host = "b.example.org" }
        store.refresh(failedID)
        try await waitFor("重试成功后汇总未收起") { store.updateBatch == nil && store.busy.isEmpty }
        guard store.items[1].history.first?.result.problem == nil else { throw Failure("重试未成功") }
        store.refreshAll()
        try await waitFor("全部无变化后汇总未收起") { store.updateBatch == nil && store.busy.isEmpty }
        try await Task.sleep(for: .milliseconds(250))
        if let view = window.contentView { try capture(view, "subscriptions-updated") }
        print("PASS subscriptions: empty, local, online, browse, resize, scroll and ⌘N")
    }

    static func checkSubscriptionReview(in window: NSWindow, capture: (NSView, String) throws -> Void) async throws {
        var environment = AppEnvironment.subscriptionPreview(1)
        let files = try SubscriptionFiles.libraryPreview(environment.subscriptions)
        guard let first = try files.load().first, let version = first.cacheID else { throw Failure("缺少更新样例") }
        let old = """
        proxies:
          - {name: 示例节点 01, type: http, server: example.org, port: 80}
          - {name: 示例节点 1, type: http, server: example.org, port: 80}
        proxy-groups: [{name: 示例策略组, type: select, proxies: [示例节点 01, DIRECT]}]
        rules: ['MATCH,示例策略组']
        """
        try files.writeCache(Data(old.utf8), for: first.id, version: version)
        environment.repository = files
        environment.previewLibrary = {
            var library = PersonalLibrary()
            let link = PersonalLibrary.Link(source: first.id, original: "示例节点 01", name: "示例代理")
            library.links = [link]
            let chain = PersonalLibrary.Chain(name: "示例代理链", relay: .node(first.id, "示例节点 1"), exit: .personal(link.id))
            library.chains = [chain]
            var row = PersonalRule()
            row.name = "示例规则"
            row.addresses = ["login.example.org"]
            row.exit = .personal(chain.id)
            return try library.replacingRules([row])
        }
        let session = AppSession(environment: environment)
        let model = session.overview, store = session.subscriptions
        try await waitFor("未载入更新前的引用") { model.configurations.count == 1 && model.personal.document != nil }
        store.refresh(first.id)
        try await waitFor("未完成订阅差异分析") { store.busy.isEmpty && model.configurations.first?.summary.nodes == 32 }
        guard let source = store.selected, let event = source.history.first, let change = event.change,
              let issue = change.impacts.first(where: { $0.subject.kind == .rule }),
              let group = change.sections.first(where: { $0.kind == .groups })?.items.first
        else { throw Failure("缺少引用路径或变更记录") }
        let index = await model.subscriptionImpactContext.current()
        guard issue.path.count == 4, index.status(issue) == .broken else { throw Failure("未识别多级引用失效") }
        func mount(_ view: some View, _ name: String, _ width: CGFloat, _ height: CGFloat) async throws -> NSView {
            let host = NSHostingView(rootView: view.environment(model).background { WaylineWindowBackground() }.waylineTheme(.standard))
            host.sizingOptions = []
            window.contentView = host
            window.appearance = NSAppearance(named: (width < 700 && !["restore-full", "replace-address", "replace-local"].contains(name)) ||
                name.hasSuffix("detail") ? .darkAqua : .aqua)
            window.setContentSize(.init(width: width, height: height))
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(290))
            host.layoutSubtreeIfNeeded()
            try capture(host, "review-" + name)
            return host
        }
        _ = try await mount(SubscriptionsView(store: store), "recent", 900, 720)
        for width in [740.0, 525.0] {
            let history = SubscriptionHistory(source: source, index: index, focus: event.id).padding(16)
            let host = try await mount(history, "history-\(Int(width))", width, width == 740 ? 650 : 425)
            let scroll = try checkScrollEdge(host, "更新记录")
            let originalWidth = scroll.contentSize.width
            scroll.contentView.scroll(to: .init(x: 0, y: max(0, scroll.contentView.documentRect.maxY - scroll.contentSize.height)))
            try await Task.sleep(for: .milliseconds(120))
            guard originalWidth == scroll.contentSize.width else { throw Failure("更新记录滚动时宽度变化") }
            try capture(host, "review-last-\(Int(width))")
        }
        guard let rule = change.sections.first(where: { $0.kind == .rules })?.items.first,
              let edited = change.sections.first(where: { $0.kind == .nodes })?.items.first(where: { $0.actions.contains(.modified) }),
              let removed = change.sections.first(where: { $0.kind == .nodes })?.items.first(where: { $0.actions.contains(.removed) })
        else { throw Failure("缺少变更明细样例") }
        let memberName = "示例节点 01 "
        guard group.match(SubscriptionSearch(memberName + SubscriptionChange.Action.removed.title), kind: .groups) != nil,
              group.match(SubscriptionSearch(memberName + SubscriptionChange.Action.added.title), kind: .groups) == nil
        else { throw Failure("策略组搜索串联了不同成员的变动") }
        let fragment = SubscriptionFragment(group, kind: .groups, changedOnly: true).lines
        let before = fragment.compactMap(\.left), after = fragment.compactMap(\.right)
        guard before.contains(where: { $0.changed && $0.text.contains("示例节点 01") }),
              after.contains(where: { $0.changed && $0.text.contains("示例节点 2") }),
              !after.contains(where: { $0.text.contains("DIRECT") }),
              SubscriptionFragment(removed, kind: .nodes, changedOnly: true).lines.allSatisfy({ $0.right == nil }),
              SubscriptionFragment(edited, kind: .nodes, changedOnly: false).lines.allSatisfy({
                  $0.left?.text.contains("example.org") != true && $0.right?.text.contains("example.org") != true
              })
        else { throw Failure("变更片段内容、脱敏或单侧显示错误") }
        let requests: [(String, SubscriptionReview)] = [
            ("changes", .init(event: event)),
            ("change-detail", .init(event: event, kind: .groups, selected: group.id)),
            ("node-change", .init(event: event, kind: .nodes, selected: edited.id)),
            ("removed", .init(event: event, kind: .nodes, selected: removed.id)),
            ("rule-detail", .init(event: event, kind: .rules, selected: rule.id)),
            ("impacts", .init(event: event, impacts: true)),
            ("impact-detail", .init(event: event, impacts: true, selected: issue.id))
        ]
        for (name, request) in requests {
            let dialog = SubscriptionReviewDialog(source: source, request: request, change: change, index: index)
            let host = try await mount(dialog, name, 800, 660)
            _ = try checkScrollEdge(host, "更新明细")
        }
        guard let prior = source.previousVersion, prior.id == version else { throw Failure("缺少可恢复版本") }
        let restoration = try await store.preview(.restore, for: source)
        guard restoration.change?.impacts.contains(where: { $0.subject.kind == .rule && $0.reason == .restored }) == true,
              restoration.blocked == nil else { throw Failure("未预览当前规则的恢复") }
        let restore = SubscriptionReplacementDialog(store: store, source: source, action: .restore)
        let compact = try await mount(restore.environment(\.dialogHeight, 490), "restore", 510, 466)
        let scroll = try checkScrollEdge(compact, "恢复上一版本")
        let width = scroll.contentSize.width
        scroll.contentView.scroll(to: .init(x: 0, y: max(0, scroll.contentView.documentRect.maxY - scroll.contentSize.height)))
        try await Task.sleep(for: .milliseconds(170))
        guard scroll.contentSize.width == width else { throw Failure("恢复预览滚动时宽度变化") }
        try capture(compact, "review-restore-end")
        _ = try await mount(restore.preferredColorScheme(.light), "restore-full", 510, 696)
        _ = try await mount(SubscriptionReminderDialog(store: store, item: source, previous: try store.address(for: source)), "address", 510, 650)
        guard try files.load().first == source else { throw Failure("预览写入了订阅") }
        try await store.confirm(restoration)
        guard let restored = store.selected, !restored.automatic, restored.previousVersion?.id == source.cacheID,
              let address = URL(string: "https://new.example.org/subscription") else { throw Failure("恢复后自动更新或版本不正确") }
        try await waitFor("未重新载入恢复内容") { model.configurations.first?.version == restored.cacheID }
        _ = try await mount(SubscriptionReplacementDialog(store: store, source: restored, action: .address(address)),
                            "replace-address", 510, 696)
        let folder = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let a = folder.appending(path: "示例配置.yaml")
        let b = folder.appending(path: "示例配置新版.yaml")
        try Data(old.utf8).write(to: a)
        try Data("proxies: [{name: 示例节点 02, type: direct}]".utf8).write(to: b)
        await store.importFiles([a])
        guard let local = store.selected, local.isLocal else { throw Failure("本地预览导入失败") }
        try await waitFor("未载入本地预览") { model.configurations.contains { $0.id == local.id } }
        _ = try await mount(SubscriptionReplacementDialog(store: store, source: local, action: .file(b)),
                            "replace-local", 510, 590)
        let replacement = try await store.preview(.file(b), for: local)
        try await store.confirm(replacement)
        guard let updated = store.selected else { throw Failure("未替换本地文件") }
        environment.previewLibrary = {
            var library = PersonalLibrary()
            library.links = [.init(source: updated.id, original: "示例节点 02", name: "示例代理")]
            return library
        }
        let localSession = AppSession(environment: environment)
        let other = localSession.overview
        try await waitFor("未载入本地引用") { other.personal.document != nil && other.configurations.count == 2 }
        let blocked = try await localSession.subscriptions.preview(.restore, for: updated)
        guard blocked.blocked != nil, blocked.change?.impacts.first?.subject.kind == .link,
              blocked.dependencies.contains(where: { $0.kind == .link }) else {
            throw Failure("未定位阻塞恢复的引用")
        }
        let dialog = SubscriptionReplacementDialog(store: localSession.subscriptions, source: updated, action: .restore)
        _ = try await mount(dialog.environment(other), "restore-blocked", 510, 600)
        print("PASS subscription changes: original resources, shared exit, history, change and impact details")
    }

    static func checkSubscriptionMonitoring(in window: NSWindow, capture: (NSView, String) throws -> Void) async throws {
        var environment = AppEnvironment.subscriptionPreview(1)
        environment.subscriptions[0].expiresAt = .now.addingTimeInterval(6 * 86400)
        let files = try SubscriptionFiles.libraryPreview(environment.subscriptions)
        environment.repository = files
        let session = AppSession(environment: environment)
        let model = session.overview, store = session.subscriptions, nodes = model.nodes
        await nodes.load()
        try await waitFor("未载入检测样例") { model.configurations.first?.subscriptionNodes.count == 32 }
        guard let item = store.selected, let catalog = model.configurations.first else { throw Failure("缺少订阅") }
        let targets = catalog.subscriptionNodes
        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { target in
                guard let i = targets.firstIndex(where: { $0.id == target.id }) else { return nil }
                if i == 5 { return nil }
                if i == 6 { throw Failure("示例失败") }
                return i == 3 ? 2000 : 30 + i
            })
        }
        func mount(_ view: some View, _ label: String, _ width: CGFloat, _ height: CGFloat, dark: Bool = false) async throws -> NSView {
            let host = NSHostingView(rootView: view.environment(model).background { WaylineWindowBackground() }.waylineTheme(.standard))
            host.sizingOptions = []
            window.contentView = host
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.setContentSize(.init(width: width, height: height))
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(400))
            host.layoutSubtreeIfNeeded()
            try capture(host, "health-" + label)
            return host
        }
        _ = try await mount(SubscriptionsView(store: store), "untested", 900, 708)
        guard nodes.tested.isDisjoint(with: targets.map(\.id)) else { throw Failure("浏览触发检测") }
        let count = try await nodes.measure(targets, concurrency: 4)
        guard count == 30, let snapshot = store.lastChecks[item.id],
              snapshot.anomalies == [targets[5].id, targets[6].id],
              try await files.lastCheck(catalog) == snapshot else { throw Failure("未保留完整检测结果") }
        _ = try await mount(SubscriptionsView(store: store), "complete", 900, 708)
        nodes.clearDelays()
        _ = try await mount(SubscriptionsView(store: store), "expired", 740, 610, dark: true)
        let partial = Array(targets.prefix(9))
        _ = try await nodes.measure(partial, concurrency: 2)
        let summary = nodes.summary(for: targets, speed: model.settings.settings.kernel.speedTest)
        guard summary.normal + summary.slow == 7, summary.count == 9, summary.retry.count == 2,
              store.lastChecks[item.id] == snapshot else { throw Failure("部分检测污染了完整快照") }
        let overview = try await mount(SubscriptionsView(store: store), "partial", 900, 708)
        _ = try checkScrollEdge(overview, "订阅健康度")
        let doc = try await store.originalDocument(for: item)
        let previous = SubscriptionNodeFilter(title: String(localized: "上次异常", table: "Subscriptions"),
                                              ids: snapshot.anomalies, snapshot: snapshot)
        let resources = try await SubscriptionResources(doc)
        func listing(_ filter: SubscriptionNodeFilter? = nil) -> some View {
            SubscriptionNodeList(resources: resources, catalog: catalog, filter: .constant(filter),
                                 criteria: .constant(.init()), favoritesOnly: .constant(false)) { _, _ in }.padding(16)
        }
        _ = try await mount(listing(previous), "anomalies", 740, 370, dark: true)
        _ = try await mount(listing(.init(title: "—", ids: [])), "empty", 520, 385)
        let list = try await mount(listing(), "nodes", 760, 480)
        let viewport = try checkScrollEdge(list, "订阅节点列表", inset: 16)
        guard let table = viewport.documentView as? NSTableView, table.numberOfRows == targets.count else {
            throw Failure("节点列表未展示原始节点")
        }
        table.selectRowIndexes([0, 2], byExtendingSelection: false)
        table.selectRowIndexes(IndexSet(2...5), byExtendingSelection: true)
        try await Task.sleep(for: .milliseconds(200))
        guard table.numberOfSelectedRows == 5 else { throw Failure("节点未保留多选") }
        try capture(list, "health-selection")
        _ = try await mount(listing(), "narrow", 490, 420, dark: true)
        nodes.clearDelays()
        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { node in
                if node.id != targets[0].id { try await Task.sleep(for: .seconds(10)) }
                return 40
            })
        }
        let task = Task { try await nodes.measure(targets, concurrency: 1) }
        try await waitFor("未开始检测") { nodes.pending.count == targets.count - 1 }
        _ = try await mount(listing(), "running", 760, 420)
        nodes.cancelBatch()
        do { _ = try await task.value; throw Failure("未停止检测") } catch is CancellationError {}
        guard nodes.delays[targets[0].id] == 40, store.lastChecks[item.id] == snapshot,
              try await files.lastCheck(catalog) == snapshot else { throw Failure("停止后丢失已完成的结果") }
        _ = try await mount(SubscriptionReminderDialog(store: store, item: item), "disabled", 510, 474, dark: true)
        try store.setReminders(for: item, automatic: true, hours: 12, usagePercent: 90, daysBeforeExpiry: 7)
        guard let enabled = store.selected else { throw Failure("未保存提醒") }
        _ = try await mount(SubscriptionReminderDialog(store: store, item: enabled), "settings", 510, 474)
        print("PASS subscription monitoring: full, partial, stop, expiry, history, selection and reminders")
    }

    static func checkSubscriptionResources(in window: NSWindow, capture: (NSView, String) throws -> Void) async throws {
        var environment = AppEnvironment.subscriptionPreview(1)
        let files = try SubscriptionFiles.libraryPreview(environment.subscriptions)
        guard let item = try files.load().first, let version = item.cacheID else { throw Failure("缺少订阅内容样例") }
        let rules = (1...105).map { "  - DOMAIN,n\($0).example.org,DIRECT" }.joined(separator: "\n")
        let text = """
        proxies:
          - {name: 示例节点 01, type: http, server: example.org, port: 443, tls: true, password: example}
          - {name: 示例节点 02, type: socks5, server: example.org, port: 80}
        proxy-groups:
          - {name: 示例策略组 A, type: select, proxies: [示例节点 01, 示例策略组 B, DIRECT], use: [示例集合 A]}
          - {name: 示例策略组 B, type: select, proxies: [示例节点 01, 示例节点 02], use: [示例集合 B]}
        proxy-providers:
          示例集合 A:
            type: http
            url: https://example.org/subscription
            interval: 86400
            filter: 示例
            health-check: {enable: true, url: https://example.org, interval: 300}
            payload: [{name: 示例备用节点, type: http, server: example.org, port: 443}]
          示例集合 B:
            type: inline
            payload: [{name: 示例内联节点, type: http, server: example.org, port: 443}]
        rule-providers:
          示例规则集 A: {type: inline, behavior: classical, payload: ['DOMAIN,login.example.org', 'DST-PORT,443']}
          示例规则集 B: {type: http, url: https://example.org/rules, interval: 3600, behavior: domain}
        rules:
        \(rules)
          - AND,((NETWORK,UDP),(RULE-SET,示例规则集 A)),DIRECT
          - RULE-SET,示例规则集 A,示例策略组 B
          - MATCH,示例策略组 A
        """
        try files.writeCache(Data(text.utf8), for: item.id, version: version)
        environment.repository = files
        environment.previewLibrary = {
            var library = PersonalLibrary()
            library.links = [.init(source: item.id, original: "示例节点 01", name: "示例代理")]
            return library
        }
        let session = AppSession(environment: environment)
        let model = session.overview, store = session.subscriptions
        await model.nodes.load()
        try await waitFor("未载入资源样例") { model.configurations.first?.subscriptionNodes.count == 2 }
        let doc = try await store.originalDocument(for: item)
        let resources = try await SubscriptionResources(doc)
        let impacts = await model.subscriptionImpactContext.current()
        let catalog = model.configurations.first
        func mount(_ view: some View, _ name: String, _ width: CGFloat, _ height: CGFloat, dark: Bool = false) async throws -> NSView {
            let host = NSHostingView(rootView: view.environment(model).background { WaylineWindowBackground() }.waylineTheme(.standard))
            host.sizingOptions = []
            window.contentView = host
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.setContentSize(.init(width: width, height: height))
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(300))
            host.layoutSubtreeIfNeeded()
            try capture(host, "resource-" + name)
            return host
        }
        for kind in ResourceKind.displayOrder {
            let contents = SubscriptionOriginal(item: item, store: store, kind: .constant(kind), impacts: impacts, showYAML: {})
            let host = try await mount(contents.padding(16), kind.rawValue, 760, 420)
            try checkScrollEdge(host, kind.rawValue, inset: 16)
            if kind == .ruleProviders { _ = try await mount(contents.padding(16), "compact", 480, 380, dark: true) }
        }
        func dialog(_ page: SubscriptionPage) -> some View {
            SubscriptionResourceDialog(resources: resources, source: item, store: store, catalog: catalog,
                                       impacts: impacts, first: page, showRules: { _ in }, locate: { _ in })
        }
        for kind in ResourceKind.displayOrder {
            let id = kind == .rules ? 106 : 0
            let page = SubscriptionPage(kind: kind, row: id, order: Array(doc[kind].indices))
            let detail = try await mount(dialog(page), kind.rawValue + "-info", 676, kind == .rules ? 480 : 634)
            if kind != .rules && kind != .nodes {
                page.tab = .references
                try await Task.sleep(for: .milliseconds(200))
                try capture(detail, "resource-" + kind.rawValue + "-references")
            }
            if kind == .nodes {
                page.tab = .yaml
                page.yamlQuery = "server"
                try await Task.sleep(for: .milliseconds(350))
                try capture(detail, "resource-yaml")
            }
        }
        let page = SubscriptionPage(kind: .rules, row: 106, order: [106, 105])
        page.move(1)
        guard page.key.index == 105 else { throw Failure("上下项未按打开时的顺序浏览") }
        var locate: ResourceKey? = .init(.rules, 106)
        let binding = Binding(get: { locate }, set: { locate = $0 })
        let list = SubscriptionResourceList(resources: resources, kind: .rules, catalog: catalog,
                                            filter: .constant(.init()), locate: binding) { _, _ in }
        let view = try await mount(list.padding(16), "located", 720, 420, dark: true)
        let scroll = try checkScrollEdge(view, "跨页定位", inset: 16)
        guard let table = scroll.documentView as? NSTableView, table.numberOfRows == 8, table.selectedRow == 6 else {
            throw Failure("未定位到原始规则第 107 行")
        }
        var empty = SubscriptionResources.Filter()
        empty.query = "absent"
        let missing = SubscriptionResourceList(resources: resources, kind: .groups, catalog: catalog,
                                               filter: .constant(empty), locate: .constant(nil)) { _, _ in }
        _ = try await mount(missing.padding(16), "empty", 520, 380)
        let raw = SubscriptionOriginal(item: item, store: store, kind: .constant(.nodes), yaml: true)
        _ = try await mount(raw, "full-yaml", 800, 570, dark: true)
        print("PASS subscription contents: original, details, references, YAML, rule paging and empty filters")
    }

    static func checkSubscriptionLifecycle(in window: NSWindow, capture: (NSView, String) throws -> Void) async throws {
        var environment = AppEnvironment.subscriptionPreview(2)
        let files = try SubscriptionFiles.libraryPreview(environment.subscriptions)
        let items = try files.load()
        guard items.count == 2 else { throw Failure("缺少隔离订阅样例") }
        let item = items[1]
        environment.repository = files
        environment.previewLibrary = {
            var library = PersonalLibrary()
            library.links = [.init(source: items[0].id, original: "示例节点 1", name: "示例代理")]
            return library
        }
        let session = AppSession(environment: environment)
        let model = session.overview, store = session.subscriptions
        await model.nodes.load()
        try await waitFor("未载入订阅或个人代理") {
            model.configurations.count == 2 && !model.personal.busy && model.personal.document != nil
        }
        model.profile = ""
        guard let source = model.configurations.first(where: { $0.id == item.id }) else { throw Failure("缺少订阅目录") }
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let file = root.appending(path: "示例本地配置.yaml")
        let bad = root.appending(path: "示例文件.yml")
        let empty = root.appending(path: "示例空配置.yaml")
        try Data("proxies: [".utf8).write(to: bad)
        try Data("proxies: []".utf8).write(to: empty)
        let doc = try await store.originalDocument(for: item)
        try Data(doc.text.utf8).write(to: file)
        func mount(_ view: some View, _ name: String, _ height: CGFloat, dark: Bool = false) async throws {
            let host = NSHostingView(rootView: view.environment(model).background { WaylineWindowBackground() }.waylineTheme(.standard))
            host.sizingOptions = []
            window.contentView = host
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.setContentSize(.init(width: 510, height: height))
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(400))
            host.layoutSubtreeIfNeeded()
            try capture(host, "lifecycle-" + name)
        }
        try await mount(SubscriptionImportDialog(store: store, urls: [file]), "import", 475)
        try await mount(SubscriptionImportDialog(store: store, urls: [bad, empty]), "batch", 648, dark: true)
        guard store.items == items, try files.load() == items else { throw Failure("预览提前写入了来源") }
        try await mount(SubscriptionDeletionDialog(item: item, store: store) {}, "empty", 315, dark: true)
        for node in source.subscriptionNodes.prefix(2) { await model.nodes.toggle(node) }
        guard store.removalReferences(for: item.id).filter({ $0.kind == .favorite }).count == 2,
              store.removalReason(for: item.id) == nil, store.removalReason(for: items[0].id) != nil
        else { throw Failure("收藏与受保护的引用未正确区分") }
        try await mount(SubscriptionDeletionDialog(item: item, store: store) {}, "delete", 525)
        try await mount(SubscriptionDeletionDialog(item: items[0], store: store) {}, "protected", 485, dark: true)
        try await mount(SubscriptionImportDialog(store: store, urls: [empty]), "compact", 325, dark: true)
    }

    static func checkSubscriptionLegacy(in window: NSWindow, capture: (NSView, String) throws -> Void) async throws {
        var environment = AppEnvironment.subscriptionPreview(2)
        let files = try SubscriptionFiles.libraryPreview(environment.subscriptions)
        let first = try files.load()
        guard first.count == 2 else { throw Failure("缺少旧版配置样例") }
        var online = first[0]
        var doc = try await files.document(online)
        doc = try await files.saveOverrides(.delete(.nodes, [4, 5]), document: doc)
        for name in ["示例附加节点 A", "示例附加节点 B"] {
            doc = try await files.saveOverrides(.fields(.nodes, nil, ["name": name, "type": "http",
                "server": "example.org", "port": "80"]), document: doc)
        }
        doc = try await files.saveOverrides(.fields(.groups, nil, ["name": "示例附加策略组 A",
            "type": "select", "proxies": "示例附加节点 A"]), document: doc)
        let version = UUID()
        let updated = doc.text.replacingOccurrences(of: "示例节点 7,", with: "示例附加节点 A,")
        try files.writeCache(Data(updated.utf8), for: online.id, version: version)
        online.cacheID = version
        try files.save([online, first[1]], replacing: first, checking: nil)
        let seed = SubscriptionStore(repository: files)
        let external = try await seed.catalog(for: first[1])
        await seed.createLocal(name: "示例本地配置", copying: nil)
        func edit(_ change: SourceChange) async throws {
            guard let item = seed.selected else { throw Failure("缺少本地来源") }
            let snapshot = try await seed.document(for: item)
            guard seed.beginEditing(snapshot) else { throw Failure("无法编辑本地来源") }
            defer { seed.endEditing(item.id) }
            try await seed.save(change, document: snapshot)
        }
        try await edit(.raw("""
        proxies: [{name: 示例节点 01, type: http, server: example.org, port: 80}]
        proxy-groups:
          - {name: 示例策略组 A, type: select, proxies: [DIRECT]}
          - {name: 示例策略组 B, type: select, proxies: [DIRECT]}
        rules: []
        """))
        guard let saved = seed.selected, let token = external.nodes.first?.id else { throw Failure("缺少关联节点") }
        var links = try await seed.document(for: saved).links
        var a = MemberSettings(type: "select")
        a.additions = [UUID().uuidString + ":example"]
        links.groups["示例策略组 A"] = a
        var b = MemberSettings(type: "select")
        b.additions = [token]
        links.groups["示例策略组 B"] = b
        try await edit(.links(links))
        links.ruleTargets["示例出口"] = token
        try await edit(.localRule(nil, "DOMAIN,example.org,示例出口", links))
        guard let local = seed.selected else { throw Failure("未保存示例关联") }
        environment.repository = files
        environment.previewLibrary = { PersonalLibrary() }
        let session = AppSession(environment: environment)
        let model = session.overview, store = session.subscriptions
        try await waitFor("未载入旧版配置") { model.configurations.count == 3 && !model.personal.busy }
        let conflictDoc = try await store.document(for: online)
        guard let paused = conflictDoc.conflicts[.nodes]?.first else { throw Failure("缺少重名资源") }
        let entry = LegacyResource(.nodes, paused)
        let affected = try await store.previewRename(entry, to: "示例附加节点 C", document: conflictDoc)
        guard affected.count == 1 && affected.first?.kind == .groups else { throw Failure("改名范围不符") }
        let localDoc = try await store.document(for: local)
        let associations = await LegacyAssociation.list(localDoc, sources: model.configurations, personal: model.personal.catalog)
        guard associations.count == 3 && associations.filter({ !$0.valid }).count == 1 else { throw Failure("旧版本地关联不符") }
        func mount(_ view: some View, _ name: String, _ height: CGFloat, dark: Bool = false) async throws {
            let host = NSHostingView(rootView: view.environment(model).background { WaylineWindowBackground() }.waylineTheme(.standard))
            host.sizingOptions = []
            window.contentView = host
            window.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
            window.setContentSize(.init(width: 640, height: height))
            window.orderBack(nil)
            try await Task.sleep(for: .milliseconds(440))
            host.layoutSubtreeIfNeeded()
            try checkScrollEdge(host, name)
            try capture(host, "legacy-" + name)
        }
        var empty = online
        empty.cacheID = nil
        try await mount(SubscriptionDetail(item: empty, store: store, initial: .overview, back: {}), "empty", 380)
        try await mount(SubscriptionDetail(item: online, store: store, initial: .overview, back: {}), "online", 592)
        try await mount(SubscriptionDetail(item: local, store: store, initial: .overview, back: {}), "local", 612)
        try await mount(SubscriptionConflictDialog(store: store, document: conflictDoc, resource: entry,
                                                    label: online.name), "conflict", 570, dark: true)
        try await mount(SubscriptionDetail(item: online, store: store, initial: .overview, back: {}), "compact", 380, dark: true)
        try await mount(SubscriptionDetail(item: local, store: store, initial: .overview, back: {}), "compact-local", 390, dark: true)
        guard try files.load() == seed.items,
              try await files.document(online).overrideDigest == conflictDoc.overrideDigest
        else { throw Failure("浏览改写了旧版配置") }
    }

    static func checkPersonalGroupEditor(in window: NSWindow, capture: (NSView, String) throws -> Void) async throws {
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: root) }
        let files = SubscriptionFiles(data: root, subscriptions: root.appending(path: "sources"))
        var sources = [Subscription]()
        for suffix in ["A", "B"] {
            var item = Subscription(name: "示例订阅 " + suffix, host: "example.org", automatic: false)
            let version = UUID()
            item.cacheID = version
            try files.register(item.id, url: URL(string: "https://example.org/" + suffix)!)
            let yaml = """
            proxies:
              - {name: 示例节点 01, type: http, server: example.org, port: 8080}
              - {name: 示例节点 02, type: socks5, server: example.org, port: 1080}
            """
            try files.writeCache(Data(yaml.utf8), for: item.id, version: version)
            sources.append(item)
        }
        try files.save(sources, replacing: [], checking: nil)
        var environment = AppEnvironment.preview
        environment.repository = files
        environment.previewLibrary = { PersonalLibrary() }
        let session = AppSession(environment: environment)
        let model = session.overview
        try await waitFor("未载入示例订阅") { model.personal.document != nil && session.subscriptions.items.count == 2 }
        try await scrollLayouts(session, capture: capture)
        for tab in [SourceTab.overview, .nodes] {
            let detail = SubscriptionDetail(item: sources[0], store: session.subscriptions, initial: tab, back: {})
            let host = NSHostingView(rootView: detail.environment(model)
                .background { WaylineWindowBackground() }.waylineTheme(.standard))
            window.contentView = host
            window.setContentSize(.init(width: tab == .overview ? 640 : 800, height: 430))
            try await waitFor("未载入配置详情滚动区域") {
                (try? checkScrollEdge(host, tab.rawValue, inset: tab == .overview ? 0 : WaylineTheme.standard.metrics.large)) != nil
            }
            try capture(host, tab == .overview ? "scroll-source" : "scroll-resources")
        }
        let refs = sources.map { PersonalLibrary.GroupNode(source: $0.id, original: "示例节点 01") }
        let yaml = "{name: Sample, type: select, proxies: ['\(refs[0].key)', '\(refs[1].key)', DIRECT], default-selected: '\(refs[1].key)'}"
        for (mode, width, height) in [("create", 860.0, 660.0), ("edit", 860.0, 660.0), ("compact", 560.0, 480.0)] {
            if mode == "edit" {
                try await model.personal.save(.resource(.fragment(.groups, nil, yaml), nodes: refs), revision: model.personal.value.revision)
                try await waitFor("未载入跨订阅成员") { model.personal.groups.first?.members.count == 3 }
                guard session.subscriptions.removalBlocker?(sources[0].id) != nil,
                      session.subscriptions.nodeBlocker?(sources[1].id, ["示例节点 01"]) != nil,
                      session.subscriptions.nodeBlocker?(sources[1].id, ["示例节点 02"]) == nil else {
                    throw Failure("跨订阅成员引用保护不正确")
                }
            }
            let sheet = PersonalSheet(action: .edit(.groups, mode == "create" ? nil : 0), revision: model.personal.value.revision)
            let host = NSHostingView(rootView: PersonalDialog(overview: model, sheet: sheet, completed: { _ in })
                .environment(\.membershipViewport, CGSize(width: width + 48, height: height + 24))
                .waylineTheme(.standard))
            window.appearance = NSAppearance(named: mode == "edit" ? .darkAqua : .aqua)
            window.contentView = host
            window.setContentSize(.init(width: width, height: height))
            try await Task.sleep(for: .milliseconds(500))
            host.layoutSubtreeIfNeeded()
            try capture(host, "personal-editor-" + mode)
            if mode == "edit" { try checkMemberCheckboxes(host, in: window) }
            guard host.bounds.width <= width + 1, host.bounds.height <= height + 1 else { throw Failure("策略组编辑器超出窗口") }
            guard let find = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "f", charactersIgnoringModifiers: "f", isARepeat: false, keyCode: 3),
                host.performKeyEquivalent(with: find) else { throw Failure("策略组搜索快捷键不可用") }
            try await Task.sleep(for: .milliseconds(100))
            guard let search = window.firstResponder as? NSTextView else { throw Failure("策略组搜索框未聚焦") }
            search.insertText("02", replacementRange: search.selectedRange())
            try await Task.sleep(for: .milliseconds(100))

            func selectTab(_ index: Int) async throws {
                let x = width * (CGFloat(index) + 0.5) / 3
                let point = host.convert(NSPoint(x: x, y: mode == "compact" ? 124 : 162), to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
                }
                try await Task.sleep(for: .milliseconds(260))
                host.layoutSubtreeIfNeeded()
                guard host.bounds.width <= width + 1, host.bounds.height <= height + 1 else { throw Failure("切换策略组标签后超出窗口") }
            }
            try await selectTab(1)
            try capture(host, "personal-settings-" + mode)
            let scroll = try checkScrollEdge(host, "个人策略组更多设置")
            if mode == "compact" {
                scroll.contentView.scroll(to: NSPoint(x: 0, y: 90))
                scroll.reflectScrolledClipView(scroll.contentView)
                scroll.flashScrollers()
                try await Task.sleep(for: .milliseconds(150))
                try capture(host, "personal-settings-scrolled")
            }
            try await selectTab(2)
            try capture(host, "personal-yaml-" + mode)
            guard let buffer = window.firstResponder as? NSTextView, buffer.string.contains("select") else {
                throw Failure("未切换到策略组 YAML")
            }
            if mode == "edit" {
                let edited = try PersonalEditor.draft(.groups, yaml: buffer.string, fields: ["exclude-filter":"02$"]).yaml
                buffer.insertText("proxies: [", replacementRange: NSRange(location: 0, length: buffer.string.utf16.count))
                try await selectTab(0)
                guard buffer.window === window, buffer.string == "proxies: [" else { throw Failure("切换时丢失错误的 YAML 草稿") }
                buffer.insertText(edited, replacementRange: NSRange(location: 0, length: buffer.string.utf16.count))
                try await selectTab(1)
                try capture(host, "personal-filtered")
            }
            try await selectTab(0)
            guard host.performKeyEquivalent(with: find) else { throw Failure("返回后无法搜索成员") }
            try await Task.sleep(for: .milliseconds(150))
            guard (window.firstResponder as? NSTextView)?.string == "02" else { throw Failure("切换标签后丢失成员搜索词") }
            if mode == "edit" {
                let revision = model.personal.value.revision
                guard let save = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [.command],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1),
                    host.performKeyEquivalent(with: save) else { throw Failure("策略组保存快捷键不可用") }
                try await waitFor("编辑策略组未保存") { model.personal.value.revision != revision }
                let added = PersonalLibrary.GroupNode(source: sources[0].id, original: "示例节点 02")
                guard Set(model.personal.value.groupNodes) == Set(refs + [added]),
                      model.personal.document?[.groups].first?.values["exclude-filter"] == "02$",
                      model.personal.document?[.groups].first?.values["default-selected"] == refs[1].key else {
                    throw Failure("编辑后丢失跨订阅成员或默认选择")
                }
            }
        }
    }

    static func checkPersonalGroups(in window: NSWindow, capture: (NSView, String) throws -> Void) async throws {
        for (appearance, width) in [(NSAppearance.Name.aqua, 1040.0), (.darkAqua, 574.0)] {
            let layout = ProxyLayout(width: width)
            let count = layout.compact ? 1 : 18
            var environment = AppEnvironment.preview
            environment.previewLibrary = {
                var library = PersonalLibrary()
                library.groups = (1...count).map { .init(yaml: "{name: Sample \($0), type: select, proxies: [DIRECT, REJECT]}") }
                return library
            }
            let session = AppSession(environment: environment)
            let model = session.overview
            try await waitFor("个人组未载入") { model.personal.groups.count == count }
            let group = model.personal.groups[count / 2]
            model.settings.updateState { $0.proxyListLayout = true }
            model.browsing[model.profile] = "auto"
            model.proxyJump = group.id
            let host = NSHostingView(rootView: ProxiesView(model: model, layout: layout)
                .background(Color(nsColor: .windowBackgroundColor)).waylineTheme(.standard))
            window.appearance = NSAppearance(named: appearance)
            window.contentView = host
            window.setContentSize(.init(width: width, height: layout.compact ? 540 : 440))
            try await waitFor("未打开个人组成员") { model.proxyJump == nil && model.browsing["personal"] == group.id }
            try await Task.sleep(for: .milliseconds(250))
            host.layoutSubtreeIfNeeded()
            guard host.bounds.width <= width + 1 else { throw Failure("个人组超出窗口") }
            if layout.compact {
                try capture(host, "personal-groups-574")
                let library = model.personal.value
                try await model.personal.save(.remove(library.groups[0].id), revision: library.revision)
                try await waitFor("最后一个个人组未移除") { model.personal.groups.isEmpty }
                try await Task.sleep(for: .milliseconds(250))
                try capture(host, "personal-groups-empty")
                continue
            }

            func switchTo(_ mine: Bool) async throws {
                let metrics = WaylineTheme.standard.metrics
                let point = host.convert(NSPoint(x: layout.groupWidth * (mine ? 0.75 : 0.25),
                    y: metrics.large + metrics.segmentHeight / 2), to: nil)
                for type in [NSEvent.EventType.leftMouseDown, .leftMouseUp] {
                    window.sendEvent(NSEvent.mouseEvent(with: type, location: point, modifierFlags: [],
                        timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber,
                        context: nil, eventNumber: 1, clickCount: 1, pressure: 1)!)
                }
                try await Task.sleep(for: .milliseconds(300))
            }
            func sidebar() throws -> NSScrollView {
                try checkScrollEdge(host, "策略组侧栏", inset: width - layout.groupWidth)
            }
            func scroll(_ view: NSScrollView, to y: CGFloat) async throws {
                guard let document = view.documentView, document.bounds.height - view.contentSize.height >= y else {
                    throw Failure("测试滚动距离超出视口，请检查样例高度")
                }
                // Direct clip-view changes can be undone by SwiftUI's bound ScrollPosition.
                let delta = view.contentView.bounds.minY - y
                guard let wheel = CGEvent(scrollWheelEvent2Source: nil, units: .pixel, wheelCount: 1,
                                          wheel1: Int32(delta.rounded()), wheel2: 0, wheel3: 0),
                      let event = NSEvent(cgEvent: wheel) else { throw Failure("无法创建策略组滚动事件") }
                view.scrollWheel(with: event)
                try await waitFor("策略组列表未滚动到 \(y) pt") { abs(view.contentView.bounds.minY - y) <= 1 }
                try await Task.sleep(for: .milliseconds(180))
                let actual = view.contentView.bounds.minY
                guard abs(actual - y) <= 1 else { throw Failure("策略组滚动位置未保持，预期 \(y) pt，实测 \(actual) pt") }
            }
            try await scroll(sidebar(), to: 320)
            try capture(host, "personal-groups-1040")
            try await switchTo(false)
            guard try sidebar().contentView.bounds.minY == 0 else { throw Failure("当前配置沿用了个人组滚动位置") }
            try await scroll(checkScrollEdge(host, "配置组成员"), to: 80)
            try await switchTo(true)
            try capture(host, "personal-groups-restored")
            let restored = try sidebar().contentView.bounds.minY
            guard abs(restored - 320) <= 1 else { throw Failure("个人组滚动位置未恢复，实测 \(restored)") }
            try await switchTo(false)
            let detail = try checkScrollEdge(host, "配置组成员")
            try capture(host, "configured-groups-restored")
            guard abs(detail.contentView.bounds.minY - 80) <= 1, model.browsing[model.profile] == "auto",
                  model.browsing["personal"] == group.id else { throw Failure("切回配置组未恢复选择或成员滚动位置，实测 \(detail.contentView.bounds.minY)") }
        }
    }

    private static func serverFormLayouts() throws {
        let document = try PersonalEditor.document(.init())
        let metrics = WaylineTheme.Metrics()
        let width = DialogSize.large.width(metrics) - 2 * metrics.section
        for type in NodeSettings.protocols {
            for useKey in (type == "ssh" ? [false, true] : [false]) {
                var fields = NodeSettings(type).defaults
                if useKey { fields["private-key"] = "fixture" }
                let form = NodeForm(document: document, index: nil, readOnly: false, values: .constant(fields),
                                    automaticPort: .constant(true), options: .constant(.init()), selectProtocol: { _ in },
                                    personal: true, serverPreferences: .constant(.init()))
                let host = NSHostingController(rootView: form.waylineTheme(.standard))
                let size = host.sizeThatFits(in: .init(width: width, height: 1200))
                // Leave room for the fixed header, footer and insets in a 720 pt workspace.
                guard size.width <= width + 1, size.height <= 540 else {
                    throw Failure("\(type) 默认表单超出弹窗可见区域：\(size)")
                }
            }
        }
    }

    static func serverChecks() async throws {
        try serverFormLayouts()
        var environment = AppEnvironment.preview
        environment.runtime = RuntimeSession(bridge: MockBridge())
        let root = URL.temporaryDirectory.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false,
                                                attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: root) }
        environment.repository = SubscriptionFiles(data: root, subscriptions: root.appending(path: "sources"))
        environment.previewLibrary = {
            var library = PersonalLibrary()
            for (i, name) in ["示例节点 01", "示例节点 02", "示例代理", "备用代理"].enumerated() {
                let host = ["us.example.com", "jp.example.com", "192.0.2.12", "edge.example.com"][i]
                let port = [1080, 443, 2080, 8080][i]
                var entry = PersonalLibrary.Entry(yaml: "{name: \(name), type: socks5, server: \(host), port: \(port)}")
                if i == 1 { entry.preferences = .init(country: "JP", mode: .custom, address: "https://service.example/health") }
                if i == 3 { entry.preferences = .init(mode: .connection) }
                library.servers.append(entry)
            }
            return library
        }
        environment.lookupCountries = { addresses in
            addresses.map { $0 == "192.0.2.12" ? "CA" : "DE" }
        }
        let session = AppSession(environment: environment)
        let model = session.overview, nodes = model.nodes
        let yaml = """
        proxy-groups: [{name: Sample, type: select, proxies: [DIRECT, REJECT]}]
        rules: ['MATCH,Sample']
        """
        for name in ["A", "B"] {
            let url = root.appending(path: name + ".yaml")
            try Data(yaml.utf8).write(to: url)
            await session.subscriptions.importFiles([url])
        }
        try await waitFor("未载入服务器和隔离配置") {
            model.personal.catalog?.servers.count == 4 && model.configurations.count == 2
        }
        model.profile = model.configurations[0].key
        try await waitFor("未启用第一份隔离配置") {
            model.current != nil && model.isCurrent(model.generation, store: session.subscriptions)
        }
        guard let all = model.personal.catalog?.servers else { throw Failure("代理服务器目录为空") }
        let speed = model.settings.settings.kernel.speedTest
        let calls = ServerCalls()
        nodes.prepare = { targets, _ in
            await calls.record("prepare")
            guard targets.isEmpty || targets == Array(all.prefix(3)) else { throw Failure("仅检测连接的服务器不应参与目标测速") }
            return NodeMeasurement(latency: { node in
                await calls.record("global")
                if node.id == all[0].id { return 86 }
                guard node.id == all[2].id else { throw Failure("使用了错误的测速方式") }
                return nil
            }, connection: { endpoint in
                await calls.record(endpoint.host == "edge.example.com" ? "connection" : "preflight")
                return ServerProbe(.reachable, ip: "203.0.113.10")
            }, custom: { node, address in
                await calls.record("custom")
                guard node.id == all[1].id, address == "https://service.example/health" else { throw Failure("自定义测速地址丢失") }
                return 42
            }, close: { await calls.record("close") })
        }
        let count = try await nodes.measure(all, concurrency: 2)
        guard count == 3, await calls.drain() == ["prepare": 1, "global": 2, "custom": 1, "connection": 1, "close": 1],
              nodes.delays[all[0].id] == 86, nodes.delays[all[1].id] == 42,
              nodes.connections[all[0].id] == .reachable, nodes.connections[all[1].id] == .reachable,
              nodes.connections[all[2].id] == .unconfirmed, nodes.delayText(all[2].id) == String(localized: "超时"),
              nodes.skipped == [all[3].id], !nodes.needsRetry(all[3].id) else {
            throw Failure("完整测速额外预检、延迟或连接状态错误")
        }
        try await waitFor("未完成离线地区查询") { model.personal.countries.count == 2 }
        guard model.personal.resolved == [all[3].id: "203.0.113.10"],
              all.map(model.personal.region) == [.unknown, .country("JP"), .country("CA"), .country("DE")] else {
            throw Failure("地区未按手动设置、入口 IP 和实际连接区分")
        }
        let summary = nodes.summary(for: all, speed: speed)
        guard summary.normal == 3, summary.timeouts == 1, summary.retry == [all[2]], summary.latest != nil,
              nodes.measurementStatus(all[3].id, speed: speed) == .normal else {
            throw Failure("未正确汇总超时及仅检测连接的成员")
        }
        _ = try await nodes.measure([all[3]], concurrency: 1)
        guard await calls.drain() == ["prepare": 1, "connection": 1, "close": 1] else { throw Failure("仅连接模式调用了目标测速") }
        print("PASS server checks: full=3 preflight=0 connection-only=1 target=0")
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 746, height: 540),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let list = PersonalList(model: model, page: .servers, present: { _ in })
        let host = NSHostingView(rootView: list.background { WaylineWindowBackground() }.waylineTheme(.standard))
        window.contentView = host
        window.orderBack(nil)
        func capture(_ view: NSView, _ name: String) throws {
            guard let folder = ProcessInfo.processInfo.environment["WAYLINE_SERVER_PREVIEW"],
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(
                to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
        for (appearance, width) in [(NSAppearance.Name.aqua, 746.0), (.darkAqua, 574.0)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(.init(width: width, height: 540))
            try await Task.sleep(for: .milliseconds(300))
            host.layoutSubtreeIfNeeded()
            guard host.bounds.width <= width + 1 else { throw Failure("服务器列表超出窗口") }
            try checkScrollEdge(host, "服务器表格", inset: WaylineTheme.standard.metrics.large)
            try capture(host, "servers-\(Int(width))")
        }
        window.selectNextKeyView(nil)
        try await Task.sleep(for: .milliseconds(100))
        guard let responder = window.firstResponder, responder !== window else {
            throw Failure("无法通过键盘聚焦服务器列表控件")
        }
        window.selectPreviousKeyView(nil)
        try await checkServerResults(model, all: all) { name in
            host.layoutSubtreeIfNeeded()
            try capture(host, name)
        }
        for appearance in [NSAppearance.Name.aqua, .darkAqua] {
            window.appearance = NSAppearance(named: appearance)
            try await checkGroupRow(model, in: window, capture: capture)
        }
        try await checkPersonalGroups(in: window, capture: capture)
        try await checkSubscriptions(in: window, capture: capture)
        try await checkSubscriptionReview(in: window, capture: capture)
        try await checkSubscriptionMonitoring(in: window, capture: capture)
        try await checkSubscriptionResources(in: window, capture: capture)
        try await checkSubscriptionLifecycle(in: window, capture: capture)
        try await checkSubscriptionLegacy(in: window, capture: capture)
        try await checkPersonalGroupEditor(in: window, capture: capture)

        guard let local = model.local else { throw Failure("缺少隔离的本地会话") }
        var scoped = DNSNetwork()
        scoped.protected = ["zone.example.org"]
        scoped.zones = ["zone.example.org": ["192.0.2.1"]]
        var draft = session.dns.settings
        draft.learned = scoped.protected
        try session.dns.save(draft)
        session.dns.observeNetwork(scoped)
        let (started, signal) = AsyncStream<Void>.makeStream()
        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { _ in
                await calls.record("request")
                signal.finish()
                try? await Task.sleep(for: .seconds(10))
                return 999
            }, close: { await calls.record("close") })
        }
        let interrupted = Task { try await nodes.measure([all[0], all[2]], concurrency: 1) }
        for await _ in started {}
        let prior = local.networkRevision
        scoped.zones["zone.example.org"] = ["192.0.2.2"]
        session.dns.observeNetwork(scoped)
        let next = local.networkRevision
        session.dns.observeNetwork(scoped)
        guard next == local.networkRevision else { throw Failure("相同分域快照重复失效") }
        do { _ = try await interrupted.value; throw Failure("网络变化未取消旧批次") }
        catch is CancellationError {}
        guard local.networkRevision != prior, nodes.tested.isEmpty, nodes.sortingDelays.isEmpty,
              nodes.connections.isEmpty, nodes.pending.isEmpty, nodes.active.isEmpty,
              await calls.drain() == ["request": 1, "close": 1] else {
            throw Failure("网络变化后残留结果或继续派发")
        }
        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { _ in await calls.record("request"); return 55 })
        }
        for _ in 0..<2 { _ = try await nodes.measure([all[0]], concurrency: 1) }
        guard nodes.delays[all[0].id] == 55, await calls.drain() == ["request": 2] else {
            throw Failure("重测复用了旧历史")
        }
        model.settings.update { $0.kernel.unifiedDelay.toggle() }
        try await waitFor("更改统一延迟后仍保留旧结果") { nodes.tested.isEmpty }
        print("PASS network change: requests=1 queued=0 closed=1 stale=0 retests=2")

        let dns = session.dns
        guard dns.preview, let server = dns.settings.servers.first else { throw Failure("缺少隔离的 DNS 出口") }
        try await dnsHostChecks(dns, window: window, capture: capture)
        try await dnsRuleChecks(dns, window: window, capture: capture)
        try await dnsQueryChecks(dns, window: window, capture: capture)
        guard DNSTestHistory([]) == .empty,
              DNSTestHistory([-1, -1]) == .failed,
              DNSTestHistory([113]) == .single(attempt: 1, ms: 113),
              DNSTestHistory([-1, 0, -1]) == .single(attempt: 2, ms: 0),
              DNSTestHistory([10, -1, 0, 15, -1]) == .trend([10, 0, 15]),
              DNSPage.latencyStatus(enabled: true, value: -1).tone == .error,
              DNSPage.latencyStatus(enabled: false, value: 15).tone == .neutral
        else { throw Failure("DNS 测速历史或最新状态错误") }
        if ProcessInfo.processInfo.environment["WAYLINE_SERVER_PREVIEW"] != nil {
            for (name, width, selection, values) in [
                ("collapsed", 980.0, "", [113]),
                ("single", 980.0, "tencent", [113]),
                ("trend", 980.0, "tencent", [98, 106, 117, 101, 89, 108, 128, 101, 99, 113]),
                ("compact", 574.0, "cloudflare", [113]),
                ("failed", 574.0, "google", [113]),
                ("untested", 574.0, "ali", [113])
            ] {
                let servers = NSHostingView(rootView: DNSPage(model: dns, compact: width < 820, tab: "服务器",
                    selected: selection, samples: ["cloudflare": [820, 1218], "google": [-1], "tencent": values])
                    .background { WaylineWindowBackground() }.waylineTheme(.standard))
                window.appearance = NSAppearance(named: width < 820 ? .darkAqua : .aqua)
                window.contentView = servers
                window.setContentSize(.init(width: width, height: 800))
                try await Task.sleep(for: .milliseconds(200))
                servers.layoutSubtreeIfNeeded()
                guard servers.bounds.width <= width + 1 else { throw Failure("DNS 服务器列表超出窗口") }
                try capture(servers, "dns-servers-" + name)
            }
        }
        let page = NSHostingView(rootView: DNSPage(model: dns, compact: true)
            .background { WaylineWindowBackground() }.waylineTheme(.standard))
        window.contentView = page
        window.setContentSize(.init(width: 655, height: 540))
        local.setTestApplying(true)
        dns.notice = .outletUnavailable
        try await Task.sleep(for: .milliseconds(200))
        guard dns.notice == .outletUnavailable else { throw Failure("出口切换未结束时提前清除了提示") }
        try capture(page, "dns-outlet")
        local.setTestApplying(false)
        try await waitFor("出口恢复后旧提示未消失") { dns.notice == nil }
        dns.setTestProtectionError(String(localized: "本地 DNS 监听失败。", table: "DNS"))
        dns.notice = .outletUnavailable
        dns.clearMeasurementNotice()
        guard dns.notice == nil else { throw Failure("测速完成后仍保留测速错误") }
        dns.change { $0.capacity = 0 }
        dns.clearMeasurementNotice()
        guard case .settings = dns.notice else { throw Failure("测速清除了无关的保存失败提示") }
        try dns.save(dns.settings)
        guard dns.notice == nil, dns.protectionError != nil else { throw Failure("保存成功未单独清除保存提示") }
        dns.setTestProtectionError(nil)
        print("PASS DNS notice recovery and protection error isolation")
        var baseline = DNSNetwork()
        baseline.service = "Wi-Fi"
        baseline.protected = ["example.org"]
        local.simulateTUN(.startingTUN, network: baseline)
        try await Task.sleep(for: .milliseconds(120))
        try capture(page, "dns-starting")
        local.simulateTUN(.managedByTUN, network: baseline)
        do {
            // An isolated disk-backed model with no external network worker.
            let files = DNSFiles(root: root.appending(path: "test-dns"))
            var isolated = environment
            isolated.dnsFiles = files
            let finish = model.power.finishTUN
            let active = DNSModel(isolated, overview: model)
            defer { active.stopTUNStatistics(); model.power.finishTUN = finish }
            let service = SessionDNSFixture()
            active.observeTUNDNS(probe: { _, serial, request, adapter in
                guard adapter == nil else { throw DNSIssue("fixture") }
                return try await service.probe(request, revision: serial)
            }) { _, operation, cursor in try await service.send(operation, after: cursor) }
            var next = active.settings
            next.record = true
            try await active.apply(next)
            guard try files.read() == next else { throw Failure("记录偏好未落盘") }
            let rows = try await active.probe("example.com", servers: [DNSServer("policy")], https: true)
            guard rows.first?.address == "192.0.2.12" else { throw Failure("未使用当前会话诊断") }
            var web = [String]()
            for mode in DNSHTTPSMode.allCases {
                try await active.verifyHTTPS("example.com", addresses: ["192.0.2.12"], mode: mode) { ip, check in
                    if check.code == 200 { web.append(ip) }
                }
            }
            try await active.verifyHTTPS("example.org", addresses: ["192.0.2.12"], mode: .rules) { _, _ in
                preconditionFailure("protected")
            }
            guard await service.checks == [true, false], web.count == 2 else { throw Failure("TUN HTTPS 验证模式错误") }
            var measured = Set<String>()
            try await active.measure(["direct", "main"], server: next.servers[0], config: next) { id, row in
                if row?.route == id && row?.ms == 25 { measured.insert(id) }
            }
            guard measured == ["direct", "main"] else { throw Failure("测速未按当前会话出口归属") }
            await service.loseNextUpdate()
            next.ttl = 300
            do { try await active.apply(next); throw Failure("丢失响应后仍提交") } catch is DNSIssue {}
            guard try files.read() == active.settings, active.settings.ttl == 0, await service.policy.ttl == 0 else {
                throw Failure("设置回滚与内核不一致")
            }
        }
        let fixture = SessionDNSFixture()
        let saved = dns.settings
        dns.observeTUNDNS { _, op, cursor in try await fixture.send(op, after: cursor) }
        try await waitFor("TUN 统计未接入") { dns.canManageStatistics }
        guard !dns.recording, dns.total == 8, dns.hits == 2, dns.size == 1,
              dns.trend.first?.count == 8, dns.cacheHitRate != "—" else { throw Failure("TUN 统计不符") }
        guard !dns.readOnly, !dns.canToggle else { throw Failure("TUN 编辑或电源状态错误") }
        var edited = saved
        edited.capacity = 128
        edited.ttl = 150
        edited.retention = 900
        edited.servers[0].name = "Sample DNS"
        edited.ipv6.toggle()
        try await dns.apply(edited)
        guard dns.settings == edited, await fixture.policy.ttl == 150 else { throw Failure("未热更新") }
        await fixture.loseNextUpdate()
        do { try await dns.apply(saved); throw Failure("未报告丢失的应答") } catch is DNSIssue {}
        guard dns.settings == edited, await fixture.policy.ttl == 150 else { throw Failure("未恢复上次配置") }
        try await dns.apply(saved)
        dns.change { $0.record = true }
        try await waitFor("TUN 开启记录失败") { dns.recording && dns.currentRecords.count == 1 }
        guard dns.currentRecords.first?.failureTitle == String(localized: "TLS 证书验证失败", table: "DNS"),
              dns.settings.record, !dns.readOnly else { throw Failure("未显示失败原因或未保存记录偏好") }
        for (appearance, width) in [(NSAppearance.Name.darkAqua, 574.0), (.aqua, 980.0)] {
            window.appearance = NSAppearance(named: appearance)
            page.rootView = DNSPage(model: dns, compact: width < 800)
                .background { WaylineWindowBackground() }.waylineTheme(.standard)
            window.setContentSize(.init(width: width, height: 820))
            try await Task.sleep(for: .milliseconds(250))
            page.layoutSubtreeIfNeeded()
            guard page.bounds.width <= width + 1 else { throw Failure("TUN 保护卡片超出窗口") }
            try capture(page, "dns-tun-\(Int(width))")
        }
        let queries = NSHostingView(rootView: DNSPage(model: dns, compact: true, tab: "查询记录")
            .background { WaylineWindowBackground() }.waylineTheme(.standard))
        window.contentView = queries
        window.setContentSize(.init(width: 610, height: 520))
        try await Task.sleep(for: .milliseconds(250))
        try capture(queries, "dns-queries")
        window.setContentSize(.init(width: 1040, height: 700))
        try await Task.sleep(for: .milliseconds(200))
        try capture(queries, "dns-tun-detail")
        let controls = NSHostingView(rootView: DNSEditor(model: dns, panel: .advanced("缓存与记录")).waylineTheme(.standard))
        window.contentView = controls
        window.setContentSize(controls.fittingSize)
        window.appearance = NSAppearance(named: .darkAqua)
        try await Task.sleep(for: .milliseconds(220))
        try capture(controls, "dns-tun-cache")
        let diagnostics = NSHostingView(rootView: DNSDiagnostics(model: dns, domain: "example.com", create: { _ in })
            .waylineTheme(.standard))
        window.contentView = diagnostics
        window.setContentSize(diagnostics.fittingSize)
        try await Task.sleep(for: .milliseconds(200))
        try capture(diagnostics, "dns-tun-diagnostics")
        let serverEditor = NSHostingView(rootView: DNSEditor(model: dns, panel: .server(dns.settings.servers[0])).waylineTheme(.standard))
        window.contentView = serverEditor
        window.setContentSize(serverEditor.fittingSize)
        try await Task.sleep(for: .milliseconds(200))
        try capture(serverEditor, "dns-tun-server")
        guard let key = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
            timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
            characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1),
              serverEditor.performKeyEquivalent(with: key) else { throw Failure("TUN 运行中无法使用保存快捷键") }
        let vpn = NSHostingView(rootView: DNSEditor(model: dns, panel: .advanced("VPN 与局域网")).waylineTheme(.standard))
        window.contentView = vpn
        window.setContentSize(vpn.fittingSize)
        try await Task.sleep(for: .milliseconds(200))
        try capture(vpn, "dns-tun-vpn")
        dns.clear()
        try await waitFor("TUN 清空缓存错误") { dns.canManageStatistics && dns.size == 0 }
        guard dns.currentRecords.count == 1, dns.total == 8 else { throw Failure("清空缓存影响查询统计") }
        let frozen = NSHostingView(rootView: DNSPage(model: dns, compact: false, tab: "查询记录", paused: dns.currentRecords)
            .background { WaylineWindowBackground() }.waylineTheme(.standard))
        window.contentView = frozen
        window.setContentSize(.init(width: 1040, height: 720))
        func queryTable(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            for child in view.subviews { if let table = queryTable(child) { return table } }
            return nil
        }
        try await waitFor("TUN 暂停快照未显示") { queryTable(frozen)?.numberOfRows == 1 }
        let beforeErase = dns.recordsRevision
        dns.erase()
        try await waitFor("TUN 清空记录失败") { dns.canManageStatistics && dns.currentRecords.isEmpty }
        try await waitFor("TUN 暂停快照未清空") { queryTable(frozen)?.numberOfRows == 0 }
        guard dns.recordsRevision != beforeErase, dns.hits == 2 else { throw Failure("暂停快照未失效") }
        await fixture.failNextRead()
        DNSChannel.wake()
        try await waitFor("未反映 TUN 读取失败") { dns.unavailableStatistics }
        guard dns.protection == .managedByTUN, dns.cacheHitRate == "—" else { throw Failure("读取失败影响接管") }
        DNSChannel.wake()
        try await waitFor("读取未恢复") { dns.canManageStatistics }
        dns.change { $0.record = false }
        try await waitFor("TUN 关闭记录失败") { dns.canManageStatistics && !dns.recording }
        try await Task.sleep(for: .milliseconds(150))
        try capture(frozen, "dns-tun-off")
        await fixture.delayNextRead()
        dns.change { $0.record = true }
        try await Task.sleep(for: .milliseconds(50))
        dns.stopTUNStatistics()
        local.simulateTUN(.off)
        try await Task.sleep(for: .milliseconds(300))
        guard dns.total == 0, !dns.hasStatistics, dns.settings == saved else { throw Failure("迟到结果回填") }
        window.appearance = NSAppearance(named: .aqua)
        print("PASS TUN DNS hot updates, rollback, statistics, persistent recording, errors, clear, erase and late responses")
        let original = dns.settings
        let advanced = NSHostingView(rootView: DNSEditor(model: dns, panel: .advanced("保护与解析")).waylineTheme(.standard))
        window.contentView = advanced
        window.setContentSize(advanced.fittingSize)
        try await Task.sleep(for: .milliseconds(180))
        // Change the backing preference to distinguish the open draft from a recreated editor.
        dns.change { $0.ipv6.toggle() }
        local.simulateTUN(.managedByTUN, network: baseline)
        try await Task.sleep(for: .milliseconds(250))
        try capture(advanced, "dns-readonly")
        func saveShortcut() throws -> Bool {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: .command,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: "s", charactersIgnoringModifiers: "s", isARepeat: false, keyCode: 1)
            else { throw Failure("无法模拟保存快捷键") }
            return advanced.performKeyEquivalent(with: event)
        }
        guard try !saveShortcut(), dns.settings.ipv6 != original.ipv6 else { throw Failure("只读时仍能提交草稿") }
        local.simulateTUN(.off)
        try await Task.sleep(for: .milliseconds(200))
        try capture(advanced, "dns-editable")
        guard try saveShortcut() else { throw Failure("TUN 停止后无法使用保存快捷键") }
        try await waitFor("TUN 切换丢失了原有草稿") { dns.settings == original }
        print("PASS DNS TUN overview, query history, read-only shortcut and draft recovery")
        let staleDraft = dns.settings
        var learned = staleDraft
        learned.learned = ["example.com", "zone.example.org"]
        try dns.save(learned)
        let guarded = dns.protectedDraft(staleDraft)
        guard guarded.isProtected("dns.zone.example.org", network: .init()) else {
            throw Failure("旧草稿丢失了新学习的专用引导后缀")
        }
        do {
            _ = try dns.measurementSettings(staleDraft, network: .init())
            throw Failure("专用查询被计为服务器测速")
        } catch is DNSIssue {}
        let before = dns.probeContext
        local.networkChanged()
        guard before.network == dns.network, before != dns.probeContext else {
            throw Failure("相同 DNS 参数下换网未使结果失效")
        }
        print("PASS draft preserves learned zones, protected sample skipped, same DNS network invalidated")
        let tests = DNSOutletMeasurements()
        let picker = NSHostingView(rootView: DNSOutletPicker(model: dns, server: server, tests: tests,
            open: .constant(false)).padding().waylineTheme(.standard))
        window.contentView = picker
        for (appearance, width) in [(NSAppearance.Name.aqua, 574.0), (.darkAqua, 420.0)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(.init(width: width, height: 180))
            try await Task.sleep(for: .milliseconds(150))
            picker.layoutSubtreeIfNeeded()
            guard picker.bounds.width <= width + 1 else { throw Failure("DNS 出口超出窗口") }
            // The preview rejects real queries. Even an error belongs only
            // to the network that produced it, including with the panel shut.
            tests.start(["direct"], model: dns, server: server, config: dns.settings)
            try await waitFor("预览未拦截 DNS 测速") { tests.error != nil && !tests.running }
            local.networkChanged()
            try await waitFor("网络变化后仍显示旧 DNS 结果") { tests.error == nil && tests.pending.isEmpty }
        }

        var target = server
        target.id = "preview-outlet"
        target.transport = "DoH"
        target.route = "group:personal:sample"
        tests.load(model: dns, server: target)
        tests.filter = .init()
        let candidates = tests.visible(favorites: dns.favoriteOutlets)
        guard Set(candidates.map(\.id)).isSuperset(of: ["direct", "main", target.route, "group:A:sample"]) else {
            throw Failure("全部出口缺少内置或策略组出口")
        }
        let panel = NSHostingView(rootView: DNSOutletPanel(model: dns, draft: dns.settings,
            server: .constant(target), tests: tests, close: {}).waylineTheme(.standard))
        panel.sizingOptions = []
        window.contentView = panel
        for (appearance, height) in [(NSAppearance.Name.aqua, 580.0), (.darkAqua, 380.0)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(.init(width: 800, height: height))
            tests.filter = .init()
            try await Task.sleep(for: .milliseconds(180))
            panel.layoutSubtreeIfNeeded()
            try capture(panel, "dns-outlets-\(Int(height))")
            tests.filter.kind = .group
            tests.filter.sources = ["personal"]
            guard tests.visible(favorites: dns.favoriteOutlets).map(\.id) == [target.route] else {
                throw Failure("个人策略组筛选不准确")
            }
            try await Task.sleep(for: .milliseconds(150))
            try capture(panel, "dns-outlets-group-\(Int(height))")
            tests.filter.toggleSource("A")
            guard Set(tests.visible(favorites: dns.favoriteOutlets).map(\.id)) == [target.route, "group:A:sample"] else {
                throw Failure("多来源策略组筛选不准确")
            }
            tests.filter.search = "no-match"
            try await Task.sleep(for: .milliseconds(150))
            try capture(panel, "dns-outlets-empty-\(Int(height))")
        }
        print("PASS DNS outlet sources, personal group filter and compact layout")

        let sample = """
        {"Name":"example.org","Kind":"A","Rule":"","Source":"A","Route":"direct","Transport":"TCP",
         "Status":"NOERROR","Address":"192.0.2.12","MS":4,"Time":0,"TTL":30,"Hit":false,
         "Probe":{"Policy":true,"Attempts":[
           {"Server":"A","Route":"direct","Stage":"response","Failure":"","MS":4,"Code":0,"Connected":true},
           {"Server":"B","Route":"direct","Stage":"response","Failure":"cancelled","MS":3,"Code":0,"Connected":true},
           {"Server":"C","Route":"direct","Stage":"response","Failure":"unobserved","MS":0,"Code":0,"Connected":false}]}}
        """
        let record = try JSONDecoder().decode(DNSRecord.self, from: Data(sample.utf8))
        let diagnostic = DNSDiagnostics(model: session.dns, domain: "example.org", create: { _ in }).testDetails(record)
        let details = NSHostingView(rootView: diagnostic.padding()
            .background { WaylineWindowBackground() }.waylineTheme(.standard))
        details.sizingOptions = []
        window.contentView = details
        window.setContentSize(.init(width: 574, height: 340))
        for appearance in [NSAppearance.Name.darkAqua, .aqua] {
            window.appearance = NSAppearance(named: appearance)
            try await Task.sleep(for: .milliseconds(150))
            details.layoutSubtreeIfNeeded()
            guard details.bounds.width <= 575, details.bounds.height <= 341 else { throw Failure("DNS 连接详情超出窗口") }
            try capture(details, appearance == .aqua ? "dns-light" : "dns-dark")
        }
        func answer(_ source: String, _ address: String, _ ms: Int, status: String = "NOERROR", policy: Bool = false) throws -> DNSRecord {
            let json = """
            {"Name":"example.org","Kind":"\(address.contains(":") ? "AAAA" : "A")","Rule":"","Source":"\(source)","Route":"group","Transport":"DoH",
             "Status":"\(status)","Address":"\(address)","MS":\(ms),"Time":0,"TTL":120,"Hit":false,
             "Probe":{"Policy":\(policy),"Attempts":[{"Server":"\(source)","Route":"group","Stage":"response",
              "Failure":"","MS":\(ms),"Code":0,"Connected":true,"Chain":["node","group"]}]}}
            """
            return try JSONDecoder().decode(DNSRecord.self, from: Data(json.utf8))
        }
        let ips = "192.0.2.10, 192.0.2.11"
        let results = try [answer("Cloudflare", ips, 86, policy: true), answer("Cloudflare", ips, 82),
                           answer("Google", ips, 96), answer("阿里 DNS", "203.0.113.20", 24),
                           answer("腾讯 DNS", "203.0.113.20", 32)]
        let normal = DNSComparisonSummary(results)
        let mixed = try [answer("A", "192.0.2.11, 192.0.2.10, 192.0.2.11", 0),
                         answer("B", ips, 12), answer("C", "", 2, status: "NXDOMAIN"), answer("D", "", 3)]
        let partial = DNSComparisonSummary(mixed)
        guard normal.targets.map(\.ip) == ["192.0.2.10","192.0.2.11","203.0.113.20"],
              normal.targets.map({ $0.sources.count }) == [3,3,2], normal.successes == 5, normal.maximum == 96,
              partial.targets.map(\.ip) == ["192.0.2.11","192.0.2.10"], partial.targets.first?.sources == ["A","B"],
              partial.successes == 2, mixed.last?.diagnosticResult.tone == .neutral else {
            throw Failure("DNS 来源、地址去重或空响应统计不符")
        }
        func check(_ ms: Int, _ code: Int, _ failure: String = "") throws -> DNSProbeAttempt {
            let json = """
            {"Server":"","Route":"","Stage":"tls","Failure":"\(failure)","MS":\(ms),"Code":\(code)}
            """
            return try JSONDecoder().decode(DNSProbeAttempt.self, from: Data(json.utf8))
        }
        let web = try ["192.0.2.10": check(168, 200), "192.0.2.11": check(192, 200),
                       "203.0.113.20": check(245, 0, "closed")]
        guard web["203.0.113.20"]?.httpsResult.tone == .warning, web["192.0.2.10"]?.httpsResult.tone == .success,
              try check(1, 403).httpsResult.tone == .warning, try check(0, 0, "skipped").httpsResult.tone == .neutral
        else { throw Failure("HTTPS 状态错误") }
        let long = try answer("Cloudflare", "2001:db8:1:2:3:4:5:6, 2001:db8:7:8:9:a:b:c", 12000, policy: true)
        for (name, rows, appearance, mode) in [("comparison", results, NSAppearance.Name.aqua, DNSHTTPSMode.off),
                                         ("direct", results, .darkAqua, .direct),
                                         ("partial", mixed, .darkAqua, .rules), ("ipv6", [long], .aqua, .rules)] {
            let checks = try Dictionary(uniqueKeysWithValues: DNSComparisonSummary(rows).targets.map {
                ($0.ip, try web[$0.ip] ?? check(96, 200))
            })
            let dialog = NSHostingView(rootView: DNSDiagnostics(model: dns, examples: rows, mode: mode, checks: checks)
                .waylineTheme(.standard))
            window.appearance = NSAppearance(named: appearance)
            window.contentView = dialog
            try await Task.sleep(for: .milliseconds(200))
            window.setContentSize(dialog.fittingSize)
            try await Task.sleep(for: .milliseconds(150))
            dialog.layoutSubtreeIfNeeded()
            guard dialog.bounds.width <= 801, dialog.bounds.height <= 740, dialog.bounds.height > 400 else {
                throw Failure("DNS 诊断内容尺寸异常 \(dialog.bounds)")
            }
            try capture(dialog, "dns-" + name)
            if name == "comparison" {
                let initialHeight = dialog.fittingSize.height
                guard let enter = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
                    timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                    characters: "\r", charactersIgnoringModifiers: "\r", isARepeat: false, keyCode: 36),
                    dialog.performKeyEquivalent(with: enter) else { throw Failure("无法通过回车重新诊断") }
                // A simulated probe fails. The footer should explain why and leave the last results intact.
                try await waitFor("重试失败时未保留上次结果和错误提示") { dialog.fittingSize.height > initialHeight }
                window.setContentSize(dialog.fittingSize)
                try await Task.sleep(for: .milliseconds(150))
                try capture(dialog, "dns-retry")
                local.networkChanged()
                try await waitFor("网络切换后仍保留旧诊断结果") { dialog.fittingSize.height < 400 }
                window.setContentSize(dialog.fittingSize)
                try await Task.sleep(for: .milliseconds(150))
                try capture(dialog, "dns-reset")
            }
        }
        print("PASS DNS comparison, IP and source deduplication, empty responses and independent HTTPS modes")

        let empty = AppSession(environment: .preview)
        try await waitFor("空服务器目录未载入") { empty.overview.personal.catalog?.servers.isEmpty == true }
        let blank = NSHostingView(rootView: PersonalList(model: empty.overview, page: .servers, present: { _ in })
            .background { WaylineWindowBackground() }.waylineTheme(.standard))
        window.contentView = blank
        window.setContentSize(.init(width: 574, height: 540))
        try await Task.sleep(for: .milliseconds(200))
        blank.layoutSubtreeIfNeeded()
        guard blank.bounds.width <= 575 else { throw Failure("空服务器列表超出窗口") }
        try capture(blank, "servers-empty")
        window.contentView = host
        window.setContentSize(.init(width: 900, height: 740))
        if ProcessInfo.processInfo.environment["WAYLINE_SERVER_PREVIEW"] != nil {
            var relays = [PersonalLibrary.Hop]()
            for prefix in ["A", "B"] {
                let url = root.appending(path: "Sample-" + prefix + ".yaml")
                let names = ["01", "02"].map { prefix + $0 }
                let rows = names.map { "{name: \($0), type: http, server: relay.example.org, port: 8080}" }
                try Data("proxies: [\(rows.joined(separator: ", "))]\nrules: ['MATCH,DIRECT']".utf8).write(to: url)
                await session.subscriptions.importFiles([url])
                guard let source = session.subscriptions.items.first(where: { $0.name.contains("Sample-" + prefix) }) else {
                    throw Failure("缺少中转样例")
                }
                relays += names.map { .node(source.id, $0) }
            }
            for mode in PersonalLibrary.Chain.Mode.allCases {
                var chain = PersonalLibrary.Chain(name: "Sample", relay: relays[0], exit: .personal(model.personal.value.servers[2].id))
                if mode != .fixed { chain.configure(mode, additional: [relays[1], relays[2]]) }
                let draft = PersonalSheet(action: .chain(chain), revision: model.personal.value.revision)
                let editor = NSHostingView(rootView: PersonalDialog(overview: model, sheet: draft, completed: { _ in })
                    .waylineTheme(.standard))
                let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 650),
                                     styleMask: [.titled], backing: .buffered, defer: false)
                panel.isReleasedWhenClosed = false
                panel.contentView = editor
                window.beginSheet(panel, completionHandler: nil)
                defer { window.endSheet(panel) }
                for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                    panel.appearance = NSAppearance(named: appearance)
                    try await Task.sleep(for: .milliseconds(450))
                    editor.layoutSubtreeIfNeeded()
                    guard editor.bounds.width <= 801 else { throw Failure("中转编辑超出弹窗") }
                    try capture(editor, "chain-" + mode.rawValue + (appearance == .aqua ? "" : "-dark"))
                }
            }
        }
        let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 640, height: 680),
                             styleMask: [.titled], backing: .buffered, defer: false)
        sheet.isReleasedWhenClosed = false
        let request = PersonalSheet(action: .edit(.nodes, 1), revision: model.personal.value.revision)
        let editor = NSHostingView(rootView: PersonalDialog(overview: model, sheet: request, completed: { _ in })
            .waylineTheme(.standard))
        sheet.contentView = editor
        window.beginSheet(sheet, completionHandler: nil)
        defer { window.endSheet(sheet) }
        try await Task.sleep(for: .milliseconds(450))
        editor.layoutSubtreeIfNeeded()
        if CommandLine.arguments.contains("--server-checks") {
            let english = Bundle.main.preferredLocalizations.first == "en"
            guard String(localized: "代理协议") == (english ? "Proxy protocol" : "代理协议") else {
                throw Failure("服务器编辑器协议标签与当前语言不符")
            }
        }
        try capture(editor, "server-editor")
        guard window.attachedSheet === sheet else { throw Failure("未挂载服务器编辑器") }
    }

    static func checkServerResults(_ model: OverviewModel, all: [ProxyNode], capture: (String) throws -> Void) async throws {
        let nodes = model.nodes, speed = model.settings.settings.kernel.speedTest
        let first = all[0].id, custom = all[1].id, last = all[3].id
        let calls = ServerCalls()
        let sample = ProxyNode(id: "sample", name: "Sample", region: "", source: "A", transport: "http")
        let originalDelays = nodes.delays
        var draft = speed
        draft.url = "https://test.example.org/"
        nodes.prepare = { targets, target in
            guard targets.count == all.count, target?.effectiveURL == draft.url else {
                throw Failure("策略组未统一使用草稿目标")
            }
            return NodeMeasurement(latency: { _ in 23 })
        }
        let group = nodes.groupMeasurements()
        _ = try await group.measure(all, concurrency: 2, test: draft)
        guard nodes.delays == originalDelays, all.allSatisfy({ group.delays[$0.id] == 23 }) else {
            throw Failure("策略组测速未隔离或使用了单个服务器的偏好")
        }
        nodes.prepare = { _, test in NodeMeasurement(latency: { _ in test == nil ? 42 : nil }) }
        _ = try await nodes.measure([sample], concurrency: 1, test: draft)
        let health = nodes.subscriptionSummary(for: [sample], speed: speed)
        guard nodes.summary(for: [sample], speed: draft).timeouts == 1,
              health.count == 0, health.latest == nil, health.retry.isEmpty,
              nodes.subscriptionStatus(sample.id, speed: speed) == nil else {
            throw Failure("设置草稿试测混入订阅健康度")
        }
        _ = try await nodes.measure([sample], concurrency: 1)
        guard nodes.subscriptionSummary(for: [sample], speed: speed).count == 1,
              nodes.subscriptionStatus(sample.id, speed: speed) != nil else {
            throw Failure("常规测速未恢复订阅健康度")
        }
        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { _ in throw RuntimeFailure.communication },
                            custom: { _, _ in nil })
        }
        _ = try await nodes.measure([all[0], all[1]], concurrency: 2)
        let failures = nodes.summary(for: [all[0], all[1]], speed: speed)
        guard nodes.connections[first] == .unconfirmed, nodes.connections[custom] == .unconfirmed,
              nodes.delays[first] == nil, nodes.delays[custom] == nil,
              nodes.delayText(first) == String(localized: "失败"), nodes.delayText(custom) == String(localized: "超时"),
              failures.failures == 1, failures.timeouts == 1, failures.retry == [all[0], all[1]] else {
            throw Failure("测速失败后残留旧成功，或失败与超时混淆")
        }

        let failedOnly = nodes.summary(for: all.prefix(2), speed: speed, retryScope: .failure)
        let timedOutOnly = nodes.summary(for: all.prefix(2), speed: speed, retryScope: .timeout)
        guard failedOnly.failures == 1, failedOnly.timeouts == 1, failedOnly.retry == [all[0]],
              timedOutOnly.retry == [all[1]], nodes.summary(for: all, speed: speed, retryScope: .normal).retry.isEmpty else {
            throw Failure("状态筛选应保留各类计数，且仅重测筛选范围内的异常节点")
        }

        nodes.prepare = { targets, _ in
            guard targets.isEmpty else { throw RuntimeFailure.invalid }
            return NodeMeasurement(latency: { _ in throw RuntimeFailure.unavailable }, connection: { _ in
                await calls.record("connection")
                return ServerProbe(.port)
            })
        }
        let count = try await nodes.measure(all, concurrency: 2)
        let unavailable = nodes.summary(for: all, speed: speed)
        guard count == 1, await calls.drain() == ["connection": 1], nodes.connections[last] == .port,
              all.prefix(3).allSatisfy({ nodes.connections[$0.id] == .notRun && nodes.delayText($0.id) == String(localized: "未执行") }),
              unavailable.retry.isEmpty, unavailable.failures == 0, unavailable.timeouts == 0,
              model.personal.resolved.isEmpty, model.personal.region(all[3]) == .unknown else {
            throw Failure("目标准备失败影响了独立检测，或将旧地址当成本次入口")
        }
        try await Task.sleep(for: .milliseconds(150))
        try capture("servers-unavailable")
        nodes.prepare = { _, _ in NodeMeasurement(latency: { _ in throw RuntimeFailure.unavailable }) }
        _ = try await nodes.measure([all[0]], concurrency: 1)
        guard nodes.connections[first] == .notRun else { throw Failure("出口不可用时误报已发起连接") }

        nodes.prepare = { _, _ in throw RuntimeFailure.unavailable }
        _ = try await nodes.measure([all[3]], concurrency: 1)
        guard nodes.connections[last] == .notRun, !nodes.needsRetry(last) else {
            throw Failure("内核不可用时不应绕过内核执行连接检测")
        }

        for state in [ServerProbe.State.quic, .unsupported, .timedOut, .dns, .refused, .negotiation] {
            nodes.prepare = { _, _ in
                NodeMeasurement(latency: { _ in throw RuntimeFailure.unavailable }, connection: { _ in ServerProbe(state) })
            }
            _ = try await nodes.measure([all[3]], concurrency: 1)
            let summary = nodes.summary(for: [all[3]], speed: speed)
            let retry = !state.positive && state != .unsupported
            guard nodes.connections[last] == state, nodes.skipped == [last], nodes.needsRetry(last) == retry,
                  summary.retry == (retry ? [all[3]] : []), summary.timeouts == (state == .timedOut ? 1 : 0),
                  summary.failures == (retry && state != .timedOut ? 1 : 0) else {
                throw Failure("独立检测的汇总或重测范围不符")
            }
        }

        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { _ in await calls.record("global"); return 91 },
                            custom: { _, _ in await calls.record("custom"); return 43 })
        }
        _ = try await nodes.measure(Array(all.prefix(3)), concurrency: 1)
        guard await calls.drain() == ["global": 2, "custom": 1], nodes.connections[first] == .reachable,
              nodes.summary(for: all, speed: speed).retry == [all[3]] else { throw Failure("重新测速未按目标实际发起请求") }
        nodes.prepare = { _, _ in throw CancellationError() }
        do { _ = try await nodes.measure(all, concurrency: 1); throw Failure("准备阶段取消被误报为失败") }
        catch is CancellationError {}
        guard nodes.delays[custom] == 43, nodes.connections[last] == .negotiation else { throw Failure("准备阶段取消后覆盖旧结果") }

        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { _ in 71 }, custom: { _, _ in
                try? await Task.sleep(for: .seconds(30))
                return 999 // Simulate a late success after cancellation.
            }, close: { await calls.record("close") })
        }
        let batch = Task { try await nodes.measure(all, concurrency: 1) }
        try await waitFor("未逐项发布完成结果") { nodes.active.contains(custom) && nodes.delays[first] == 71 }
        guard nodes.delayText(custom) == String(localized: "测速中", table: "Nodes"),
              nodes.delayText(all[2].id) == String(localized: "等待中") else { throw Failure("未区分测速与排队状态") }
        try await Task.sleep(for: .milliseconds(150))
        try capture("servers-pending")
        nodes.cancelMeasurement()
        do { _ = try await batch.value; throw Failure("未取消测速") } catch is CancellationError {}
        guard await calls.drain() == ["close": 1], !nodes.measuring, nodes.pending.isEmpty, nodes.active.isEmpty,
              nodes.delays[first] == 71, nodes.delays[custom] == 43, nodes.connections[custom] == .reachable,
              nodes.summary(for: all, speed: speed).retry == [all[3]] else {
            throw Failure("取消丢失已完成项、覆盖旧有效项或未关闭会话")
        }

        guard let other = model.configurations.first(where: { $0.key != model.profile }) else {
            throw Failure("缺少第二份隔离配置")
        }
        let switching = Task { try await nodes.measure([all[1]], concurrency: 1) }
        try await waitFor("未开始切换配置测试") { nodes.active.contains(custom) }
        model.profile = other.key
        do { _ = try await switching.value; throw Failure("切换配置未取消在途请求") } catch is CancellationError {}
        guard await calls.drain() == ["close": 1], model.profile == other.key,
              nodes.delays[custom] == 43, nodes.connections[custom] == .reachable else {
            throw Failure("切换配置后接收旧请求或覆盖仍然有效的结果")
        }

        let stale = Task { try await nodes.measure([all[1]], concurrency: 1) }
        try await waitFor("未开始地址变更测试") { nodes.active.contains(custom) }
        let address = "https://service.example.org/new?check=1"
        let yaml = model.personal.value.servers[1].yaml
        try await model.personal.save(.resource(.fragment(.nodes, 1, yaml),
            preferences: .init(country: "JP", mode: .custom, address: address)), revision: model.personal.value.revision)
        do { _ = try await stale.value; throw Failure("地址变化未取消旧请求") } catch is CancellationError {}
        guard await calls.drain() == ["close": 1], nodes.connections.isEmpty, !nodes.tested.contains(custom),
              nodes.delays[custom] == nil else { throw Failure("地址变化后仍发布旧结果") }
        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { _ in nil }, custom: { _, target in
                guard target == address else { throw Failure("未使用新地址") }
                await calls.record("custom")
                return 41
            })
        }
        _ = try await nodes.measure([all[1]], concurrency: 1)
        guard await calls.drain() == ["custom": 1], nodes.delays[custom] == 41 else { throw Failure("取消后未实际重测新地址") }
    }
}

private extension MenuSessionTests {
    static func sourceSelectionChecks() throws {
        var selection = Set<String>()
        var sidebar = SourceSelection<String>()
        let order = ["personal", "B", "A", "C"]
        func click(_ id: String?, _ flags: NSEvent.ModifierFlags, _ expected: Set<String>) throws {
            sidebar.select(id, in: order, selection: &selection, modifiers: flags)
            guard selection == expected else { throw Failure("来源单选、多选或连续选择不符合侧栏顺序") }
        }
        try click("personal", [], ["personal"])
        try click("A", [], ["A"])
        try click("A", [], ["A"])
        try click("C", .command, ["A", "C"])
        try click("A", .command, ["C"])
        try click("B", .shift, ["B", "A", "C"])
        try click("A", .shift, ["A", "C"])
        try click(nil, .shift, [])
        try click("B", .shift, ["B"])
        try click("B", .command, [])
    }

    static func chainChecks() async throws {
        try sourceSelectionChecks()
        let targets: [(String, String?)] = [
            (KernelSettings.SpeedTest.defaultURL, "cloudflare"),
            ("https://CP.CLOUDFLARE.COM:443/check", "cloudflare"),
            ("https://gitlab.com/", "gitlab"),
            ("https://speed.example.org/check?host=www.google.com", nil),
            ("https://cp.cloudflare.com.example.org/generate_204", nil)
        ]
        for (address, brand) in targets {
            let target = ChainTarget.display(address)
            guard target.address == address, target.icon == brand,
                  (BrandLogo(target.icon) != nil) == (brand != nil) else {
                throw Failure("代理链测速目标图标匹配错误或改变了测速地址")
            }
        }
        for preset in ChainTarget.presets {
            let target = ChainTarget.display(preset.address)
            guard target.name == preset.name, BrandLogo(target.icon) != nil else {
                throw Failure("代理链预设测速目标缺少名称或品牌图标")
            }
        }

        var environment = AppEnvironment.preview
        environment.previewLibrary = {
            var value = PersonalLibrary()
            for (i, name) in ["香港示例节点 02", "美国示例节点", "东京示例节点", "美国示例出口"].enumerated() {
                value.servers.append(.init(yaml: "{name: '\(name)', type: http, server: host\(i).example, port: 8080}"))
            }
            for (i, name) in ["示例链路 A", "示例链路 B", "示例链路 C"].enumerated() {
                var entry = PersonalLibrary.Chain(name: name, relay: value.endpoints[0], exit: value.endpoints[i+1])
                entry.testAddress = [ServiceTarget.defaults[2].address, ServiceTarget.defaults[3].address, nil][i]
                value.chains.append(entry)
            }
            value.groups.append(.init(yaml: "{name: '示例策略组', type: select, proxies: ['东京示例节点']}"))
            return value
        }
        let session = AppSession(environment: environment)
        let model = session.overview, nodes = model.nodes
        try await waitFor("代理链目录未载入") { model.personal.catalog?.chains.count == 3 }
        guard let all = model.personal.catalog?.chains else { throw Failure("代理链为空") }
        guard all.map(model.personal.memberRegion) == [.country("US"), .country("JP"), .country("US")] else {
            throw Failure("代理链成员的地区应取最后一跳，不能取中转地区或链名")
        }
        let saved = model.personal.value.chains.map(\.testAddress)
        let global = ServiceTarget.defaults[1].address
        nodes.globalTestAddress = { global }
        guard model.settings.update({ $0.kernel.speedTest.url = global }) else { throw Failure("全局地址无效") }
        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { _ in throw Failure("未使用链路测速") }, chain: { node, address, kind in
                guard let i = all.firstIndex(where: { $0.id == node.id }) else { throw Failure("未知代理链") }
                if address == "https://override.example/" {
                    return ChainMeasurement(relayMS: nil, exitMS: nil, responseMS: nil, timedOut: true)
                }
                guard address == saved[i] ?? global else { throw Failure("目标不匹配") }
                if kind == .hops {
                    if i == 1 { return ChainMeasurement(relayMS: 54, exitMS: nil, responseMS: nil, timedOut: true) }
                    return ChainMeasurement(relayMS: 32, exitMS: 168, responseMS: 2014)
                }
                return ChainMeasurement(relayMS: nil, exitMS: nil, responseMS: [271,102,218][i])
            })
        }
        let count = try await nodes.measure(all, concurrency: 2)
        guard count == 3, nodes.chainResults[all[2].id]?.address == global else { throw Failure("未按各自目标测速") }
        await nodes.diagnose(all[0], address: saved[0] ?? global)
        await nodes.diagnose(all[1], address: saved[1] ?? global)
        guard nodes.diagnostics[all[0].id]?.result?.exitMS == 168,
              nodes.diagnostics[all[1].id]?.result?.relayMS == 54,
              nodes.diagnostics[all[1].id]?.result?.timedOut == true,
              nodes.delays[all[0].id] == 271, nodes.delays[all[1].id] == 102,
              nodes.chainResults[all[0].id]?.result.relayMS == nil, !nodes.needsRetry(all[1].id) else {
            throw Failure("分跳诊断未独立保留结果或影响了常规测速")
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 746, height: 680),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: PersonalList(model: model, page: .chains, present: { _ in })
            .background { WaylineWindowBackground() }.waylineTheme(.standard))
        window.contentView = host
        window.orderBack(nil)
        func capture(_ view: NSView, _ name: String) throws {
            guard let folder = ProcessInfo.processInfo.environment["WAYLINE_SERVER_PREVIEW"],
                  let rep = view.bitmapImageRepForCachingDisplay(in: view.bounds) else { return }
            view.cacheDisplay(in: view.bounds, to: rep)
            try rep.representation(using: .png, properties: [:])?.write(
                to: URL(fileURLWithPath: folder).appendingPathComponent(name + ".png"))
        }
        for (appearance, width) in [(NSAppearance.Name.aqua, 746.0), (.darkAqua, 574.0)] {
            window.appearance = NSAppearance(named: appearance)
            window.setContentSize(.init(width: width, height: 680))
            try await Task.sleep(for: .milliseconds(350))
            host.layoutSubtreeIfNeeded()
            guard host.bounds.width <= width + 1 else { throw Failure("代理链列表超出窗口") }
            try checkScrollEdge(host, "代理链列表")
            try capture(host, "chains-\(Int(width))")
        }
        try WaylineMenu(session: session).verifyMemberMenu(chain: all[0])
        try await memberChecks(model, chain: all[0], capture: capture)
        _ = try await nodes.measure(all, concurrency: 3, chainOverride: "https://override.example/")
        guard nodes.chainResults.count == 3, nodes.chainResults.values.allSatisfy({
            $0.address == "https://override.example/" && $0.result.relayMS == nil && $0.result.exitMS == nil
        }), nodes.diagnostics[all[1].id]?.result?.relayMS == 54,
           nodes.delayText(all[0].id) == String(localized: "超时"), model.personal.value.chains.map(\.testAddress) == saved else {
            throw Failure("统一测速覆盖了目标或丢失部分耗时")
        }
        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { _ in 42 }, chain: { _, _, _ in
                try await Task.sleep(for: .seconds(5))
                throw Failure("未取消诊断")
            })
        }
        let diagnostic = Task { await nodes.diagnose(all[0], address: global) }
        try await waitFor("未启动独立诊断") { nodes.diagnosing == all[0].id }
        nodes.cancelBatch()
        guard nodes.diagnosing == all[0].id else { throw Failure("取消测速影响了分跳诊断") }
        nodes.cancelDiagnostic()
        await diagnostic.value
        guard nodes.diagnosing == nil, nodes.diagnostics[all[0].id]?.result?.exitMS == 168 else {
            throw Failure("取消分跳诊断清除了上次结果")
        }
        nodes.prepare = { _, _ in NodeMeasurement(latency: { _ in 42 }) }
        _ = try await nodes.measure(all, concurrency: 2)
        let speed = model.settings.settings.kernel.speedTest
        await nodes.diagnose(all[0], address: saved[0] ?? global)
        guard let skipped = nodes.diagnostics[all[0].id], skipped.result == nil,
              nodes.chainResults.isEmpty, nodes.summary(for: all, speed: speed).count == 0,
              all.allSatisfy({ nodes.delayText($0.id) == String(localized: "未执行") &&
                  !nodes.failed.contains($0.id) && !nodes.needsRetry($0.id) &&
                  DelayLabel(nodes: nodes, id: $0.id, speed: speed).tint == nil }) else {
            throw Failure("缺少链路探测时误报失败或保留旧测速结果")
        }
        try await Task.sleep(for: .milliseconds(150))
        try capture(host, "chains-skipped")
        window.setContentSize(.init(width: 920, height: 790))
        if ProcessInfo.processInfo.environment["WAYLINE_SERVER_PREVIEW"] != nil {
            let group = SourceRow(id: 0, title: "选择节点", type: "select", detail: "",
                                  values: ["proxies": "DIRECT"], yaml: "")
            var document = SourceDocument(id: UUID(), version: UUID(), text: "", preview: "",
                                          resources: [.groups: [group]], hasDNS: false, hasTUN: false)
            var options = MemberSettings(type: group.type)
            options.additions = [all[0].id, all[1].id]
            document.links.groups[group.title] = options
            let members = NSHostingView(rootView: MembershipEditor(model: model, document: document, group: group)
                .waylineTheme(.standard))
            let panel = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 860, height: 660),
                                 styleMask: [.titled], backing: .buffered, defer: false)
            panel.isReleasedWhenClosed = false
            panel.contentView = members
            window.beginSheet(panel, completionHandler: nil)
            defer { window.endSheet(panel) }
            for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                panel.appearance = NSAppearance(named: appearance)
                try await Task.sleep(for: .milliseconds(350))
                members.layoutSubtreeIfNeeded()
                guard window.attachedSheet === panel else { throw Failure("未挂载成员管理弹窗") }
                try capture(members, appearance == .aqua ? "chain-members" : "chain-members-dark")
            }
        }
        var draft = model.personal.value.chains[0]
        draft.testAddress = "https://service.example/health"
        let value = model.personal.value
        let group = PersonalLibrary.Chain(name: "示例链路", relay: .group(PersonalLibrary.key(value.groups[0].id)),
                                          exit: .personal(value.endpoints[3]))
        var fallback = PersonalLibrary.Chain(name: "示例链路", relay: value.endpoints[0], exit: value.endpoints[3])
        fallback.configure(.fallback, additional: [.personal(value.endpoints[1]), .personal(value.endpoints[2])])
        var automatic = fallback
        automatic.configure(.automatic, additional: Array(fallback.relays.dropFirst()))
        for (name, chain) in [("editor", draft), ("group", group), ("fallback", fallback), ("automatic", automatic)] {
            let request = PersonalSheet(action: .chain(chain), revision: value.revision)
            let editor = NSHostingView(rootView: PersonalDialog(overview: model, sheet: request, completed: { _ in })
                .waylineTheme(.standard))
            let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 800, height: 700),
                                 styleMask: [.titled], backing: .buffered, defer: false)
            sheet.isReleasedWhenClosed = false
            sheet.contentView = editor
            window.beginSheet(sheet, completionHandler: nil)
            sheet.appearance = NSAppearance(named: name == "group" || name == "automatic" ? .darkAqua : .aqua)
            try await Task.sleep(for: .milliseconds(450))
            editor.layoutSubtreeIfNeeded()
            try capture(editor, "chain-" + name)
            guard window.attachedSheet === sheet, editor.bounds.width <= 801 else { throw Failure("代理链编辑器布局异常") }
            window.endSheet(sheet)
            try await Task.sleep(for: .milliseconds(240))
        }
    }
}

private extension MenuSessionTests {
    static func memberChecks(_ model: OverviewModel, chain: ProxyNode, capture: (NSView, String) throws -> Void) async throws {
        let names = ["🇭🇰 香港示例节点 01", "🇯🇵 日本示例节点 01", "新加坡示例节点 01", "🇺🇸 美国示例节点 01", "🇬🇧 英国示例节点 01", "🇩🇪 德国示例节点 01"]
        let targets = names.enumerated().map { i, name in
            ProxyNode(id: "test-\(i)", name: name, region: "", source: "样例", transport: "ss")
        }
        let identity = MemberIdentity(.node(targets[0]), personal: model.personal)
        guard identity.title == "香港示例节点 01", identity.region == .country("HK"),
              MemberIdentity(.node(chain), personal: model.personal).region == .country("US") else {
            throw Failure("成员旗帜或显示名称错误")
        }
        let nodes = model.nodes
        let prepare = nodes.prepare
        defer { nodes.prepare = prepare }
        nodes.prepare = { _, _ in
            NodeMeasurement(latency: { node in
                let delays: [Int?] = [38, 67, 55, 312, 1366, nil]
                return delays[targets.firstIndex(of: node)!]
            })
        }
        _ = try await nodes.measure(targets, concurrency: 2)
        let result = nodes.summary(for: targets, speed: model.settings.settings.kernel.speedTest)
        guard result.normal == 3, result.slow == 2, result.timeouts == 1, result.retry == [targets[5]] else {
            throw Failure("节点分级或重测范围不符")
        }
        let thresholds = model.settings.settings.kernel.speedTest
        guard targets.map({ nodes.measurementStatus($0.id, speed: thresholds) }) ==
                [.normal, .normal, .normal, .slow, .slow, .timeout],
              nodes.measurementStatus("untested", speed: thresholds) == nil else {
            throw Failure("快捷筛选与统计分级不一致，或包含未测速成员")
        }
        let members = targets.map(ProxyMember.node) + [.direct, .reject, .node(chain)]
        let group = ProxyGroup(id: "sample", name: "🔰 选择节点", members: members,
                               currentID: chain.id, addedIDs: [chain.id])
        let data = ProxySelection(profile: "sample", groups: [group], state: SessionState())
        let selected = data.memberLabel(group, personal: model.personal)
        let route = GlobalRoute(selection: data, sources: [], library: model.personal.catalog,
                                primary: "group:" + group.id, pin: nil)
        let label = route.result.memberLabel(personal: model.personal, title: route.label)
        let source = GlobalRoute.Result.available(.node(targets[0]))
            .memberLabel(personal: model.personal, title: "🇯🇵 样例 / " + targets[0].name)
        let rule = PersonalRule.Exit.personal(model.personal.value.chains[0].id)
        let missing = model.outlet(.node(source: UUID(), name: targets[0].name))
        guard group.displayMembers == [.node(chain)] + Array(members.dropLast()), group.members == members,
              selected.title == chain.name, selected.region == .country("US"),
              label.title == group.name + " · " + chain.name, label.region == selected.region,
              source.title == "🇯🇵 样例 / 香港示例节点 01", source.region == .country("HK"),
              model.outlet(rule).visibleRegion == selected.region,
              missing.invalid, missing.visibleRegion == nil, missing.title == targets[0].name,
              MemberIdentity(.group(id: "g", name: "🇯🇵 组")).label().title == "🇯🇵 组",
              MemberIdentity(.direct).label().region == nil, targets[0].name == names[0] else {
            throw Failure("概览、全局出口或规则的显示顺序、名称、地区或失效状态有误")
        }
        let speed = model.settings.settings.kernel.speedTest
        let badge = MemberDelay(node: targets[0], nodes: nodes, speed: speed, compact: true)
        let timeout = MemberDelay(node: targets[5], nodes: nodes, speed: speed)
        guard badge.text == "38 ms", badge.level == .fast, timeout.text == String(localized: "超时"), timeout.level == .unavailable else {
            throw Failure("紧凑和标准延迟徽章未沿用同一测速分级")
        }
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 828, height: 610),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.title = "模拟 · 未接管网络"
        window.isReleasedWhenClosed = false
        defer { window.close() }
        let host = NSHostingView(rootView: NodesView(model: model, route: route, group: group, browse: { _ in })
            .background { WaylineWindowBackground() }.waylineTheme(.standard))
        window.contentView = host
        window.orderBack(nil)
        let previous = model.settings.state.proxyListLayout
        defer { model.settings.updateState { $0.proxyListLayout = previous } }
        for (appearance, width, list) in [(NSAppearance.Name.aqua, 828.0, false), (.aqua, 736.0, false),
                                          (.darkAqua, 600.0, false), (.darkAqua, 580.0, true)] {
            window.appearance = NSAppearance(named: appearance)
            model.settings.updateState { $0.proxyListLayout = list }
            window.setContentSize(.init(width: width, height: 610))
            try await Task.sleep(for: .milliseconds(300))
            host.layoutSubtreeIfNeeded()
            guard host.bounds.width <= width + 1 else { throw Failure("节点列表超出窗口") }
            try capture(host, "members-\(Int(width))")
        }
        if ProcessInfo.processInfo.environment["WAYLINE_SERVER_PREVIEW"] != nil {
            let request = OverviewModel.ExitRequest(profile: route.profile, origin: route.profile, route: route)
            var draft = PersonalRule()
            draft.exit = rule
            let views = [
                ("exit", AnyView(GlobalExitDialog(model: model, request: request))),
                ("details", AnyView(MemberDetails(model: model, member: .node(chain), browse: { _ in }))),
                ("rule-picker", AnyView(RuleOutletCard(model: model, rule: draft, page: .constant(nil), choose: { _ in })
                    .padding().frame(width: 340)))
            ]
            window.setContentSize(.init(width: 760, height: 710))
            for (name, view) in views {
                let content = NSHostingView(rootView: view.waylineTheme(.standard))
                let sheet = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 480, height: 480),
                                     styleMask: [.titled], backing: .buffered, defer: false)
                sheet.isReleasedWhenClosed = false
                sheet.contentView = content
                window.beginSheet(sheet, completionHandler: nil)
                for appearance in [NSAppearance.Name.aqua, .darkAqua] {
                    sheet.appearance = NSAppearance(named: appearance)
                    try await Task.sleep(for: .milliseconds(320))
                    content.layoutSubtreeIfNeeded()
                    guard window.attachedSheet === sheet else { throw Failure("出口或详情弹窗未挂载") }
                    try capture(content, name + (appearance == .aqua ? "" : "-dark"))
                }
                window.endSheet(sheet)
                try await Task.sleep(for: .milliseconds(250))
            }
        }
    }
}


private extension MenuSessionTests {
    /// Wall time from a state change through three main-loop turns and native layout/display.
    static func benchmarkProxyWindow() async throws {
        _ = NSApplication.shared
        var environment = AppEnvironment.preview
        environment.previewDashboard = {
            let members: [ProxyMember] = (0..<2_000).map { i in
                .node(.init(id: "n-\(i)", name: "东京 \(i)", region: "日本", source: "Sample", transport: "http"))
            }
            let groups = (0..<40).map {
                ProxyGroup(id: "g-\($0)", name: "策略组 \($0)", members: members, currentID: "n-1999")
            }
            let profiles = [SessionState().mockProfile: [Policy: String]()]
            return DashboardData(routes: [], profiles: profiles, address: "localhost",
                                 groups: profiles.mapValues { _ in groups }, connections: 0, traffic: { _ in (0, 0) })
        }
        let session = AppSession(environment: environment)
        let model = session.overview
        let window = NSWindow(contentRect: .init(x: 0, y: 0, width: 1280, height: 780),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        defer { window.close() }
        window.contentView = NSHostingView(rootView: MainWindow(session: session, initialPage: .logs))
        window.orderBack(nil)
        try await Task.sleep(for: .milliseconds(500))
        guard model.proxies.groups.count == 40 else { throw Failure("性能样本未载入") }

        func measure(_ label: String, _ change: () -> Void) async throws {
            let start = ContinuousClock.now
            change()
            for _ in 0..<3 {
                try await Task.sleep(for: .milliseconds(1))
                window.contentView?.layoutSubtreeIfNeeded()
                window.displayIfNeeded()
            }
            print(label, start.duration(to: .now))
        }
        for i in 1...5 {
            try await measure("日志 → 代理") { session.navigation.destination = .proxies }
            guard session.navigation.destination == nil else { throw Failure("代理未挂载") }
            try await measure("切组") { model.browsing[model.profile] = "g-\(i)" }
            try await measure("切换布局") { model.settings.updateState { $0.proxyListLayout = $0.proxyListLayout != true } }
            try await measure("代理 → 日志") { session.navigation.destination = .logs }
        }
    }
}

private extension MenuSessionTests {
    static func dnsQueryChecks(_ dns: DNSModel, window: NSWindow, capture: (NSView, String) throws -> Void) async throws {
        let original = dns.settings
        dns.change { $0.record = true }
        dns.simulateIndependent(true)
        defer {
            dns.simulateIndependent(false)
            dns.setQueryFixture([])
            dns.change { $0 = original }
        }
        func record(_ index: Int) throws -> DNSRecord {
            let domain = index == 3 ? "login.example.org" : "api-\(index).example.org"
            let error = index % 9 == 4
            let json = """
            {"Name":"\(domain)","Kind":"\(index % 2 == 0 ? "AAAA" : "A")","Rule":"Sample",
             "Source":"DNS \(index % 3 == 0 ? "A" : "B")","Route":"direct","Transport":"DoH",
             "Status":"\(error ? "SERVFAIL" : "NOERROR")","Address":"\(error ? "" : index % 2 == 0 ? "2001:db8::1" : "192.0.2.12")",
             "MS":\(error ? 1500 : index % 5 == 0 ? 0 : 18),"Time":\(1750000000000 - index * 1000),"TTL":60,"Hit":\(!error && index % 5 == 0)}
            """
            return try JSONDecoder().decode(DNSRecord.self, from: Data(json.utf8))
        }
        let rows = try (0..<2000).map(record)
        let filter = DNSQueryFilter(text: "LOGIN", kind: "A", source: "DNS A", errorsOnly: false)
        let errors = DNSQueryFilter(text: "sample", kind: "AAAA", source: "DNS B", errorsOnly: true)
        guard filter.apply(to: rows).map(\.id) == [rows[3].id],
              errors.apply(to: rows).first?.id == rows[4].id,
              DNSQueryFilter(text: "192.0.2.12", kind: "A", source: "", errorsOnly: true).apply(to: rows).isEmpty
        else { throw Failure("查询记录搜索或组合筛选错误") }
        guard DNSQueryFilter.recent(in: rows, errorsOnly: false).map(\.id) == rows.prefix(6).map(\.id),
              DNSQueryFilter.recent(in: rows, errorsOnly: true).map(\.id) == [4, 13, 22, 31, 40, 49].map({ rows[$0].id }),
              DNSQueryFilter.recent(in: Array(rows.prefix(4)), errorsOnly: true).isEmpty
        else { throw Failure("概览应先筛选异常，再取最近六条查询") }
        func findTable(_ view: NSView) -> NSTableView? {
            if let table = view as? NSTableView { return table }
            for child in view.subviews { if let table = findTable(child) { return table } }
            return nil
        }
        dns.setQueryFixture(rows)
        if ProcessInfo.processInfo.environment["WAYLINE_SERVER_PREVIEW"] != nil {
            let samples = Dictionary(uniqueKeysWithValues: zip(dns.settings.servers.map(\.id), [[32], [46], [16], [18]]))
            for (width, errorsOnly) in [(1040.0, false), (932.0, true), (574.0, false)] {
                let overview = NSHostingView(rootView: DNSPage(model: dns, compact: width < 820,
                    extra: errorsOnly, samples: samples)
                    .background { WaylineWindowBackground() }.waylineTheme(.standard))
                window.appearance = NSAppearance(named: width < 1000 ? .darkAqua : .aqua)
                window.contentView = overview
                window.setContentSize(.init(width: width, height: width < 800 ? 840 : 760))
                try await Task.sleep(for: .milliseconds(250))
                overview.layoutSubtreeIfNeeded()
                guard overview.bounds.width <= width + 1 else { throw Failure("DNS 概览超出窗口") }
                try capture(overview, "dns-overview-\(Int(width))")
            }
        }
        let view = NSHostingView(rootView: DNSPage(model: dns, compact: false, tab: "查询记录", requestedQuery: rows[2].id)
            .background { WaylineWindowBackground() }.waylineTheme(.standard))
        view.sizingOptions = []
        window.appearance = NSAppearance(named: .aqua)
        window.contentView = view
        window.setContentSize(.init(width: 1040, height: 760))
        try await waitFor("未加载 2,000 条查询") { findTable(view)?.numberOfRows == 2000 }
        guard let table = findTable(view) else { throw Failure("未找到查询表格") }
        guard table.selectedRow == 2 else { throw Failure("从概览进入查询详情时未定位到指定记录") }
        table.selectRowIndexes([3], byExtendingSelection: false)
        try await Task.sleep(for: .milliseconds(150))
        view.layoutSubtreeIfNeeded()
        guard view.bounds.height <= 761, table.selectedRow == 3, table.rows(in: table.visibleRect).length > 9 else {
            throw Failure("查询记录选择或列表高度错误")
        }
        try capture(view, "queries-wide")
        let batch = try (2000..<2012).map(record)
        dns.setQueryFixture(batch + rows.dropLast(12))
        try await waitFor("实时插入丢失选中记录") { table.selectedRow == 15 }
        let start = ContinuousClock.now
        for row in stride(from: 0, to: 2000, by: 25) {
            table.scrollRowToVisible(row)
            table.layoutSubtreeIfNeeded()
            table.displayIfNeeded()
        }
        print("DNS query scroll (80 jumps, 2000 rows): \(start.duration(to: .now))")
        table.scrollRowToVisible(1999)
        table.scrollRowToVisible(700)
        try await Task.sleep(for: .milliseconds(80))
        let offset = table.visibleRect.minY
        guard offset > 0 else { throw Failure("未滚动到查询历史") }
        dns.setQueryFixture(try (2012..<2024).map(record) + batch + rows.dropLast(24))
        try await waitFor("浏览历史时新查询挤入当前列表") { table.numberOfRows == 1988 }
        guard abs(table.visibleRect.minY - offset) < 1, table.selectedRow == 15 else {
            throw Failure("滚动位置或选中记录发生跳变")
        }
        try capture(view, "queries-history")
        view.rootView = DNSPage(model: dns, compact: true, tab: "查询记录")
            .background { WaylineWindowBackground() }.waylineTheme(.standard)
        window.appearance = NSAppearance(named: .darkAqua)
        window.setContentSize(.init(width: 574, height: 508))
        try await Task.sleep(for: .milliseconds(200))
        view.layoutSubtreeIfNeeded()
        // The domain is the only flexible column. Measure the space left after fixed fields and insets.
        let width = table.visibleRect.width
        let metrics = WaylineTheme.standard.metrics
        let columns = NSHostingController(rootView: DNSQueryColumns(row: nil, width: width)
            .padding(.horizontal, metrics.large))
        let minimum = columns.sizeThatFits(in: .init(width: 0, height: metrics.list.journal))
        guard view.bounds.width <= 575, view.bounds.height <= 509, width - minimum.width >= 120,
              table.rowHeight == metrics.list.journal else { throw Failure("窄窗口挤压查询域名或行高异常") }
        try capture(view, "queries-narrow")
        func shortcut(_ key: String, _ code: UInt16, _ modifiers: NSEvent.ModifierFlags) throws {
            guard let event = NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: modifiers,
                timestamp: ProcessInfo.processInfo.systemUptime, windowNumber: window.windowNumber, context: nil,
                characters: key, charactersIgnoringModifiers: key, isARepeat: false, keyCode: code),
                  view.performKeyEquivalent(with: event) else { throw Failure("查询记录快捷键无响应") }
        }
        try shortcut("i", 34, [.option, .command])
        try await waitFor("收起详情未扩大列表") { table.visibleRect.width > 500 }
        try capture(view, "queries-collapsed")
        try shortcut("\u{F700}", 126, [.command, .numericPad, .function])
        try await waitFor("未回到最新查询") { table.visibleRect.minY < 1 && table.numberOfRows == 2000 && table.selectedRow == 0 }
        try shortcut("i", 34, [.option, .command])
        try await waitFor("未重新打开查询详情") { table.visibleRect.width < 400 }
        try shortcut("f", 3, .command)
        // Clearing from Advanced must also drop the snapshot behind the sheet.
        let frozen = NSHostingView(rootView: DNSPage(model: dns, compact: false, tab: "查询记录", paused: rows)
            .background { WaylineWindowBackground() }.waylineTheme(.standard))
        window.contentView = frozen
        try await waitFor("未加载暂停快照") { findTable(frozen)?.numberOfRows == rows.count }
        dns.erase()
        try await waitFor("清空后仍展示暂停快照") { findTable(frozen)?.numberOfRows == 0 }
        window.contentView = view
        try await waitFor("清空后仍展示历史记录") { findTable(view)?.numberOfRows == 0 }
        try capture(view, "queries-empty")
        print("PASS DNS query filters, selection, live rollover, history, resize and clear")
    }
}
