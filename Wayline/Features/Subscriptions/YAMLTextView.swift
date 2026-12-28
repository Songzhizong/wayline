import SwiftUI

/// Keep the YAML buffer plain. Syntax colours are temporary layout attributes, never saved to the source.
struct YAMLTextView: View {
    @Environment(\.wayline) private var theme
    @ViewState private var focused = false
    @Binding var text: String
    let editable: Bool
    var plain = false
    var jump: LineJump?
    var highlightedMatch: NSRange?

    struct LineJump {
        let id = UUID()
        let number: Int
    }

    var body: some View {
        YAMLPane(text: $text, editable: editable, plain: plain, jump: jump, highlightedMatch: highlightedMatch, focused: $focused)
            .clipShape(RoundedRectangle(cornerRadius: theme.metrics.fieldRadius))
            .modifier(WaylineFieldSurface(focused: focused))
    }
}

private struct YAMLPane: NSViewRepresentable {
    @Binding var text: String
    let editable: Bool
    let plain: Bool
    let jump: YAMLTextView.LineJump?
    let highlightedMatch: NSRange?
    @Binding var focused: Bool

    func makeNSView(context: Context) -> NSStackView {
        let scroll = NSScrollView()
        scroll.automaticallyAdjustsContentInsets = false
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = false
        scroll.borderType = .noBorder
        scroll.useWaylineScrollers()
        let view = YAMLBuffer(frame: .zero)
        view.plain = plain
        view.setAccessibilityLabel(plain ? String(localized: "规则内容", table: "Subscriptions") : "YAML")
        view.focusChanged = { value in
            DispatchQueue.main.async { focused = value }
        }
        view.isRichText = false
        view.isEditable = editable
        view.isSelectable = true
        view.writingToolsBehavior = .none
        view.isAutomaticQuoteSubstitutionEnabled = false
        view.isAutomaticDashSubstitutionEnabled = false
        view.isAutomaticTextReplacementEnabled = false
        view.isAutomaticSpellingCorrectionEnabled = false
        view.isContinuousSpellCheckingEnabled = false
        view.isAutomaticLinkDetectionEnabled = false
        view.allowsUndo = editable
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.isHorizontallyResizable = false
        view.isVerticallyResizable = true
        view.minSize = .zero
        view.isAutomaticTextCompletionEnabled = false
        view.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        view.autoresizingMask = [.width]
        view.textContainer?.containerSize = view.maxSize
        view.textContainer?.widthTracksTextView = true
        view.textContainerInset = NSSize(width: 6, height: 9)
        view.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        view.textColor = .textColor
        view.backgroundColor = .textBackgroundColor
        scroll.documentView = view
        let ruler = LineNumbers(frame: .zero)
        ruler.clipsToBounds = true
        ruler.clientView = view
        ruler.widthAnchor.constraint(equalToConstant: 54).isActive = true
        let pane = NSStackView(views: [ruler, scroll])
        pane.orientation = .horizontal
        pane.alignment = .height
        pane.spacing = 0
        pane.clipsToBounds = true
        scroll.contentView.postsBoundsChangedNotifications = true
        NotificationCenter.default.addObserver(ruler, selector: #selector(LineNumbers.invalidate),
            name: NSView.boundsDidChangeNotification, object: scroll.contentView)
        view.string = text
        view.changed = { [weak ruler] in text = $0; ruler?.reset() }
        // Focus after the sheet has attached and the scroll view has its final dimensions.
        DispatchQueue.main.async { [weak view, weak scroll] in
            guard let view, let scroll, view.lastJump == nil else { return }
            scroll.layoutSubtreeIfNeeded()
            if editable && !plain { view.window?.makeFirstResponder(view) }
            view.setSelectedRange(NSRange(location: 0, length: 0))
            scroll.contentView.scroll(to: .zero)
            scroll.reflectScrolledClipView(scroll.contentView)
        }
        return pane
    }

    func updateNSView(_ pane: NSStackView, context: Context) {
        guard let scroll = pane.arrangedSubviews.last as? NSScrollView, let view = scroll.documentView as? YAMLBuffer else { return }
        if !editable && view.string != text {
            view.string = text
            (pane.arrangedSubviews.first as? LineNumbers)?.reset()
        }
        if view.highlightedMatch != highlightedMatch {
            if let old = view.highlightedMatch, NSMaxRange(old) <= view.string.utf16.count {
                view.layoutManager?.removeTemporaryAttribute(.backgroundColor, forCharacterRange: old)
            }
            view.highlightedMatch = highlightedMatch
            if let range = highlightedMatch, NSMaxRange(range) <= view.string.utf16.count {
                view.layoutManager?.addTemporaryAttribute(.backgroundColor, value: NSColor.systemOrange.withAlphaComponent(0.6),
                                                           forCharacterRange: range)
                view.scrollRangeToVisible(range)
            }
        }
        if let jump, view.lastJump != jump.id {
            view.lastJump = jump.id
            let source = view.string as NSString
            var offset = 0
            for _ in 1..<jump.number where offset < source.length {
                offset = NSMaxRange(source.lineRange(for: NSRange(location: offset, length: 0)))
            }
            let range = source.lineRange(for: NSRange(location: offset, length: 0))
            DispatchQueue.main.async { [weak view] in
                guard let view, view.lastJump == jump.id, NSMaxRange(range) <= view.string.utf16.count else { return }
                view.window?.makeFirstResponder(view)
                view.setSelectedRange(range)
                view.scrollRangeToVisible(range)
            }
        }
    }
}

private final class YAMLBuffer: NSTextView {
    var plain = false
    var lastJump: UUID?
    var highlightedMatch: NSRange?
    var changed: ((String) -> Void)?
    var focusChanged: ((Bool) -> Void)?

    override func becomeFirstResponder() -> Bool {
        let accepted = super.becomeFirstResponder()
        if accepted { focusChanged?(true) }
        return accepted
    }

    override func resignFirstResponder() -> Bool {
        let accepted = super.resignFirstResponder()
        if accepted { focusChanged?(false) }
        return accepted
    }

    private var highlighted: NSRange?
    private let tokens = try? NSRegularExpression(pattern: #"(?m)(^\s*#.*$)|([\w.-]+)(?=:\s)|\b(true|false|[0-9]+)\b"#)

    override func didChangeText() {
        super.didChangeText()
        highlighted = nil
        changed?(string)
        needsDisplay = true
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "f" {
            let sender = NSMenuItem()
            sender.tag = event.modifierFlags.contains(.option) && isEditable
                ? NSTextFinder.Action.showReplaceInterface.rawValue : NSTextFinder.Action.showFindInterface.rawValue
            performTextFinderAction(sender)
            return true
        }
        return super.performKeyEquivalent(with: event)
    }

    override func draw(_ dirtyRect: NSRect) {
        guard !plain, let layout = layoutManager, let container = textContainer, let storage = textStorage else {
            super.draw(dirtyRect)
            return
        }
        let glyphs = layout.glyphRange(forBoundingRect: visibleRect.offsetBy(dx: -textContainerOrigin.x,
                                                                             dy: -textContainerOrigin.y), in: container)
        let range = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        if highlighted != range && range.length > 0 && range.length < 100_000 {
            highlighted = range
            layout.removeTemporaryAttribute(.foregroundColor, forCharacterRange: range)
            tokens?.enumerateMatches(in: storage.string, range: range) { match, _, _ in
                guard let match else { return }
                let color: NSColor = match.range(at: 1).location != NSNotFound ? .secondaryLabelColor :
                    match.range(at: 2).location != NSNotFound ? .systemBlue : .systemPurple
                layout.addTemporaryAttribute(.foregroundColor, value: color, forCharacterRange: match.range)
            }
        }
        super.draw(dirtyRect)
    }
}

private final class LineNumbers: NSView {
    weak var clientView: NSTextView?
    override var isFlipped: Bool { true }
    @objc func invalidate() { needsDisplay = true }

    // Reuse the previous viewport's first logical line while scrolling large payloads.
    private var firstOffset = 0
    private var firstNumber = 1
    func reset() {
        firstOffset = 0
        firstNumber = 1
        invalidate()
    }

    override func draw(_ dirtyRect: NSRect) {
        NSColor.textBackgroundColor.setFill()
        bounds.fill()
        guard let view = clientView, let layout = view.layoutManager,
              let container = view.textContainer else { return }
        let visible = view.visibleRect.offsetBy(dx: -view.textContainerOrigin.x, dy: -view.textContainerOrigin.y)
        let glyphs = layout.glyphRange(forBoundingRect: visible, in: container)
        let source = view.string as NSString
        let range = layout.characterRange(forGlyphRange: glyphs, actualGlyphRange: nil)
        let attributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .regular),
            .foregroundColor: NSColor.secondaryLabelColor
        ]
        while firstOffset > range.location {
            firstOffset = source.lineRange(for: NSRange(location: firstOffset - 1, length: 0)).location
            firstNumber -= 1
        }
        while firstOffset < range.location {
            let end = NSMaxRange(source.lineRange(for: NSRange(location: firstOffset, length: 0)))
            guard end > firstOffset && end <= range.location else { break }
            firstOffset = end
            firstNumber += 1
        }
        var line = firstNumber + (firstOffset < range.location ? 1 : 0)
        layout.enumerateLineFragments(forGlyphRange: glyphs) { rect, _, _, fragment, _ in
            let offset = layout.characterIndexForGlyph(at: fragment.location)
            guard offset == source.lineRange(for: NSRange(location: offset, length: 0)).location else { return }
            let number = String(line) as NSString
            number.draw(at: NSPoint(x: 50 - number.size(withAttributes: attributes).width,
                                    y: rect.minY - visible.minY + 1), withAttributes: attributes)
            line += 1
        }
    }
}
