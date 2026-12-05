import AppKit

@MainActor
final class ProjectChoiceBar: NSScrollView {
    static let height: CGFloat = 34
    private static let allWidth: CGFloat = 32
    private static let spacing: CGFloat = 4
    private static let titleFont = NSFont.systemFont(ofSize: 13, weight: .semibold)

    static func preferredWidth(for names: [String]) -> CGFloat {
        names.reduce(allWidth) { $0 + spacing + projectWidth(for: $1) }
    }

    private static func projectWidth(for name: String) -> CGFloat {
        let titleWidth = (name as NSString).size(withAttributes: [.font: titleFont]).width
        return min(220, max(44, ceil(titleWidth) + 24))
    }

    init(frame: NSRect, names: [String], active: Int, preview: Int?, choose: @escaping (Int) -> Void) {
        super.init(frame: frame)
        drawsBackground = false
        hasHorizontalScroller = true
        scrollerStyle = .overlay
        verticalScrollElasticity = .none
        let widths = [Self.allWidth] + names.map { min(frame.width, Self.projectWidth(for: $0)) }
        let choicesWidth = widths.reduce(0, +) + CGFloat(names.count) * Self.spacing
        let width = max(frame.width, choicesWidth)
        let choices = NSView(frame: NSRect(x: 0, y: 0, width: width, height: frame.height))
        var x = (width - choicesWidth) / 2
        var center = frame.width / 2
        for (index, name) in (["Toutes les fenêtres"] + names).enumerated() {
            let button = ChoiceButton(name: name, all: index == 0, active: index == active, previewed: index == preview) {
                choose(index)
            }
            button.frame = NSRect(x: x, y: 2, width: widths[index], height: Self.height - 4)
            choices.addSubview(button)
            if index == (preview ?? active) { center = button.frame.midX }
            x = button.frame.maxX + Self.spacing
        }
        documentView = choices
        contentView.scroll(to: NSPoint(x: min(max(0, center - frame.width / 2), width - frame.width), y: 0))
        reflectScrolledClipView(contentView)
    }

    required init?(coder: NSCoder) { nil }

    private final class ChoiceButton: NSButton {
        private let choose: () -> Void

        init(name: String, all: Bool, active: Bool, previewed: Bool, choose: @escaping () -> Void) {
            self.choose = choose
            super.init(frame: .zero)
            isBordered = false
            if all {
                image = NSImage(systemSymbolName: "square.grid.2x2", accessibilityDescription: nil)?
                    .withSymbolConfiguration(.init(pointSize: 15, weight: .semibold))
                imagePosition = .imageOnly
                contentTintColor = .white
            } else {
                imagePosition = .noImage
                let paragraph = NSMutableParagraphStyle()
                paragraph.alignment = .center
                paragraph.lineBreakMode = .byTruncatingTail
                attributedTitle = NSAttributedString(string: name, attributes: [
                    .font: ProjectChoiceBar.titleFont, .foregroundColor: NSColor.white, .paragraphStyle: paragraph
                ])
                cell?.usesSingleLineMode = true
                cell?.lineBreakMode = .byTruncatingTail
            }
            wantsLayer = true
            layer?.cornerRadius = 8
            layer?.backgroundColor = (active ? NSColor.controlAccentColor
                : NSColor.black.withAlphaComponent(previewed ? 0.82 : 0.56)).cgColor
            if previewed && !active {
                layer?.borderWidth = 1
                layer?.borderColor = NSColor.white.withAlphaComponent(0.55).cgColor
            }
            let label = all ? "Rétablir toutes les fenêtres" : "Activer le projet \(name)"
            toolTip = active ? "\(name) · Actif" : label
            setAccessibilityLabel(label)
            if active { setAccessibilityHelp("Actif") }
            target = self
            action = #selector(selectProject)
        }

        required init?(coder: NSCoder) { nil }

        override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }

        @objc private func selectProject() { choose() }
    }
}
