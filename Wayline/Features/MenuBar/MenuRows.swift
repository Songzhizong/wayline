import AppKit

@MainActor
private final class MenuAction: NSObject {
    let perform: @MainActor () -> Void
    init(_ perform: @escaping @MainActor () -> Void) { self.perform = perform }
    @objc func invoke(_ sender: NSMenuItem) { perform() }
}

@MainActor extension NSMenu {
    func divide() { addItem(.separator()) }

    @discardableResult
    func note(_ title: String) -> NSMenuItem {
        let row = addItem(withTitle: title, action: nil, keyEquivalent: "")
        row.isEnabled = false
        return row
    }

    @discardableResult
    func command(_ title: String, key: String = "", icon: NSImage? = nil, checked: Bool = false, enabled: Bool = true,
                 perform: @escaping @MainActor () -> Void) -> NSMenuItem {
        let target = MenuAction(perform)
        let row = addItem(withTitle: title, action: #selector(MenuAction.invoke(_:)), keyEquivalent: key)
        if let icon {
            row.image = icon
            // Region icons identify the exit. AppKit can hide them even in builds linked with SDK 26.
            if #available(macOS 27, *) {
                #if canImport(AppKit, _version: 2775)
                row.preferredImageVisibility = .visible
                #else
                row.setValue(1, forKey: "preferredImageVisibility") // NSMenuItemImageVisibilityVisible
                #endif
            }
        }
        row.representedObject = target
        row.target = target
        row.isEnabled = enabled
        row.state = checked ? .on : .off
        return row
    }

    // NSMenu normally delays the target action until selection feedback finishes.
    // Dispatch the same action on release and retain the native keyboard command.
    func captureCommand(_ title: String, style: MenuCommandView.Style = .capture,
                        perform: @escaping @MainActor () -> Void) -> NSMenuItem {
        let row = command(title, perform: perform)
        row.view = MenuCommandView(title, style: style) { [weak row] in
            guard let row, row.isEnabled, let menu = row.menu else { return }
            menu.cancelTrackingWithoutAnimation()
            perform()
        }
        return row
    }

    func branch(_ title: String, value: String? = nil, valueIcon: NSImage? = nil, style: NSMenuItem.ColumnStyle = .selection) -> NSMenu {
        let row = addItem(withTitle: title, action: nil, keyEquivalent: "")
        if let value { row.columns(title, value, style: style, valueIcon: valueIcon) }
        let menu = NSMenu(title: title)
        menu.autoenablesItems = false
        row.submenu = menu
        if value != nil { row.view = BranchView() }
        return menu
    }
}

@MainActor extension NSMenuItem {
    enum ColumnStyle { case selection, summary, member }

    /// Standard menu rows preserve keyboard navigation, type selection and system scrolling.
    func columns(_ name: String, _ value: String, style: ColumnStyle = .selection, badge: NSImage? = nil,
                 valueIcon: NSImage? = nil) {
        let font = NSFont.menuFont(ofSize: 0)
        let detail = style == .member
        let minor = style == .selection ? font : NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular)
        let valueLimit: CGFloat = switch style {
        case .selection: 118
        case .summary: 156
        case .member: 65
        }
        func fit(_ text: String, _ font: NSFont, _ limit: CGFloat) -> String {
            let line = text.replacingOccurrences(of: "\t", with: " ").replacingOccurrences(of: "\n", with: " ")
            if (line as NSString).size(withAttributes: [.font: font]).width <= limit { return line }
            var length = min(64, line.count)
            while length > 1 {
                let result = line.prefix(length / 2) + "…" + line.suffix(length / 2)
                if (String(result) as NSString).size(withAttributes: [.font: font]).width <= limit { return String(result) }
                length -= 2
            }
            return "…"
        }
        let paragraph = NSMutableParagraphStyle()
        // AppKit reserves a separate image column. Keep the tab stop inside the 340 pt submenu.
        let width: CGFloat = detail ? 268 : 230
        paragraph.tabStops = [NSTextTab(textAlignment: .right, location: width)]
        let iconWidth = valueIcon.map { $0.size.width + 4 } ?? 0
        let right = fit(value, minor, valueLimit - iconWidth)
        let used = iconWidth + ceil((right as NSString).size(withAttributes: [.font: minor]).width)
        let left = fit(name, font, width - (detail ? valueLimit : used) - 14)
        let label = NSMutableAttributedString(string: left + "\t", attributes: [.font: font, .paragraphStyle: paragraph])
        if !detail {
            label.addAttribute(.foregroundColor, value: NSColor.labelColor, range: NSRange(location: 0, length: label.length))
        }
        if let badge {
            let attachment = NSTextAttachment()
            attachment.image = badge
            attachment.bounds = NSRect(x: 0, y: -4, width: badge.size.width, height: badge.size.height)
            label.append(NSAttributedString(attachment: attachment))
        } else {
            var attributes: [NSAttributedString.Key: Any] = [.font: minor, .paragraphStyle: paragraph]
            if !detail { attributes[.foregroundColor] = NSColor.secondaryLabelColor }
            if let valueIcon {
                let attachment = NSTextAttachment()
                attachment.image = valueIcon
                attachment.bounds = NSRect(origin: NSPoint(x: 0, y: -3), size: valueIcon.size)
                label.append(NSAttributedString(attachment: attachment))
                label.append(NSAttributedString(string: " ", attributes: attributes))
            }
            label.append(NSAttributedString(string: right, attributes: attributes))
        }
        attributedTitle = label
        setAccessibilityLabel(name + "，" + value)
        if left != name || right != value { toolTip = name + " · " + value }
    }
}

// AppKit reserves the keyboard shortcut column even for rows with submenus.
// Keep the native item and submenu, and position the value relative to its chevron.
@MainActor
private final class BranchView: NSView {
    private let arrow = NSImageView()
    private let leading: CGFloat = 30
    private let trailing: CGFloat = 40

    init() {
        super.init(frame: NSRect(x: 0, y: 0, width: 302, height: 24))
        autoresizingMask = [.width]
        arrow.image = NSImage(systemSymbolName: "chevron.right", accessibilityDescription: nil)
        arrow.symbolConfiguration = .init(pointSize: 11, weight: .bold)
        arrow.setAccessibilityElement(false)
        addSubview(arrow)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        arrow.frame = NSRect(x: bounds.width - 30, y: 4, width: 14, height: 16)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard let item = enclosingMenuItem, let title = item.attributedTitle else { return }
        let text = NSMutableAttributedString(attributedString: title)
        let range = NSRange(location: 0, length: text.length)
        let style = NSMutableParagraphStyle()
        style.tabStops = [NSTextTab(textAlignment: .right, location: bounds.width - leading - trailing)]
        text.addAttribute(.paragraphStyle, value: style, range: range)
        if item.isHighlighted {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 6, yRadius: 6).fill()
            text.addAttribute(.foregroundColor, value: NSColor.selectedMenuItemTextColor, range: range)
        }
        arrow.contentTintColor = item.isHighlighted ? .selectedMenuItemTextColor : .labelColor
        text.draw(at: NSPoint(x: leading, y: floor((bounds.height - text.size().height) / 2)))
    }
}

@MainActor
final class MenuCommandView: NSView {
    enum Style { case measurement, capture, rule, dns }
    private let label = NSTextField(labelWithString: "")
    private let detail = NSTextField(labelWithString: "")
    private let regionIcon: NSImageView?
    private let action: () -> Void
    private var enabled = true
    private var pressed = false
    private let style: Style
    private var showsState: Bool { style != .measurement }
    private var warning = false

    init(_ title: String, style: Style = .measurement, action: @escaping () -> Void) {
        regionIcon = style == .rule ? NSImageView() : nil
        self.style = style
        self.action = action
        let width: CGFloat = switch style {
        case .capture: 180
        case .rule, .dns: 288
        case .measurement: 340
        }
        super.init(frame: NSRect(x: 0, y: 0, width: width, height: 24))
        autoresizingMask = [.width]
        label.font = .menuFont(ofSize: 0)
        detail.font = style == .measurement ? .monospacedDigitSystemFont(ofSize: 11, weight: .regular) : label.font
        detail.alignment = .right
        if style == .rule || style == .dns {
            regionIcon?.setAccessibilityElement(false)
            if let regionIcon { addSubview(regionIcon) }
            label.lineBreakMode = .byTruncatingMiddle
            detail.lineBreakMode = .byTruncatingMiddle
        }
        addSubview(label)
        if style != .capture { addSubview(detail) }
        setAccessibilityElement(true)
        setAccessibilityRole(.menuItem)
        update(title)
    }

    required init?(coder: NSCoder) { nil }

    override func layout() {
        super.layout()
        if style == .rule || style == .dns {
            // Leave room for the text field's horizontal insets before truncating.
            let width = min(style == .dns ? bounds.width - 152 : 128, ceil(detail.intrinsicContentSize.width) + 6)
            detail.frame = NSRect(x: bounds.width - width - 14, y: 3, width: width, height: 18)
            var start = detail.frame.minX
            if let regionIcon, regionIcon.image != nil {
                start -= 19
                regionIcon.frame = NSRect(x: start, y: 4.5, width: 15, height: 15)
            }
            label.frame = NSRect(x: 28, y: 3, width: start - 42, height: 18)
            return
        }
        label.frame = NSRect(x: 28, y: (bounds.height - 18) / 2, width: bounds.width - (showsState ? 40 : 138), height: 18)
        detail.frame = NSRect(x: bounds.width - 110, y: (bounds.height - 16) / 2, width: 96, height: 16)
    }

    func update(_ title: String, _ value: String = "", enabled: Bool = true) {
        guard label.stringValue != title || detail.stringValue != value || enabled != self.enabled else { return }
        label.stringValue = title
        detail.stringValue = value
        self.enabled = enabled
        enclosingMenuItem?.isEnabled = enabled
        setAccessibilityEnabled(enabled)
        setAccessibilityLabel(title + (value.isEmpty ? "" : "，" + value))
        if style == .rule || style == .dns { needsLayout = true }
        needsDisplay = true
    }

    func syncRule(_ outlet: RuleOutlet) {
        let region = outlet.visibleRegion
        regionIcon?.image = region?.menuImage
        let value = outlet.checking ? String(localized: "检查出口中", table: "Rules")
            : outlet.invalid ? String(localized: "出口待修复", table: "Rules")
            : region == nil ? outlet.title : MemberIdentity.displayName(outlet.title)
        syncState(value)
        needsLayout = true
    }

    func syncState(_ value: String = "", warning: Bool = false) {
        guard let item = enclosingMenuItem else { return }
        self.warning = warning
        update(item.title, value, enabled: item.isEnabled)
        setAccessibilityValue(item.state == .mixed ? 2 : item.state.rawValue)
        needsDisplay = true
    }

    override func draw(_ dirtyRect: NSRect) {
        let selected = enabled && enclosingMenuItem?.isHighlighted == true
        if selected {
            NSColor.selectedContentBackgroundColor.setFill()
            NSBezierPath(roundedRect: bounds.insetBy(dx: 5, dy: 0), xRadius: 6, yRadius: 6).fill()
        }
        label.textColor = selected ? .selectedMenuItemTextColor : enabled ? .labelColor : .disabledControlTextColor
        if showsState, let state = enclosingMenuItem?.state, state != .off {
            let mark = NSAttributedString(string: state == .mixed ? "–" : "✓", attributes: [
                .font: NSFont.systemFont(ofSize: 13, weight: .semibold), .foregroundColor: label.textColor ?? .labelColor
            ])
            mark.draw(at: NSPoint(x: 12, y: floor((bounds.height - mark.size().height) / 2)))
        }
        regionIcon?.alphaValue = enabled ? 1 : 0.5
        regionIcon?.contentTintColor = selected ? .selectedMenuItemTextColor : .secondaryLabelColor
        detail.textColor = selected ? .selectedMenuItemTextColor : warning ? .systemOrange :
            enabled || style == .dns ? .secondaryLabelColor : .disabledControlTextColor
    }

    override func hitTest(_ point: NSPoint) -> NSView? { super.hitTest(point) == nil ? nil : self }
    override func mouseDown(with event: NSEvent) { pressed = true }
    override func mouseUp(with event: NSEvent) {
        defer { pressed = false }
        if (pressed || showsState) && bounds.contains(convert(event.locationInWindow, from: nil)) { _ = accessibilityPerformPress() }
    }
    override func accessibilityPerformPress() -> Bool {
        guard enabled, enclosingMenuItem?.isHidden != true else { return false }
        action()
        return true
    }
    override var acceptsFirstResponder: Bool { enabled }
    override func keyDown(with event: NSEvent) {
        if [36, 49, 76].contains(event.keyCode) { _ = accessibilityPerformPress() }
        else { super.keyDown(with: event) }
    }
}
