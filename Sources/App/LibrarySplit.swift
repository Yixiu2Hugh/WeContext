import SwiftUI
import AppKit

struct LibrarySplit: Codable, Equatable {
    static let key = "library.columnWidths.v1"
    var devices: CGFloat?
    var sessions: CGFloat?
    var collapsedSessions: CGFloat?
    static let minimumWidth: CGFloat = 720
    static let threeColumnWidth: CGFloat = 196 + 250 + 490 + 2

    static func load(_ defaults: UserDefaults = .standard) -> Self {
        guard let data = defaults.data(forKey: key),
              let value = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return value
    }

    func save(_ defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) { defaults.set(data, forKey: Self.key) }
    }

    // Resolve against the window without writing transient constraints to disk.
    struct Layout {
        let devices: CGFloat
        let sessions: CGFloat
        let maxSessions: CGFloat
        let hidden: Bool
    }

    func layout(_ width: CGFloat, hidden: Bool) -> Layout {
        let budget = width - 490 - (hidden ? 1 : 2)
        let side = hidden ? 0 : max(196, min(devices ?? (width < 1120 ? 200 : 220), 380, budget - 250))
        // In two columns the reader can yield up to 21 points. Never let a
        // transient constraint overwrite the user's preferred column widths.
        let limit = max(250, min(640, budget - side))
        let preferred = hidden ? collapsedSessions : sessions
        let list = max(250, min(preferred ?? min(364, max(278, width * 0.27)), limit))
        return Layout(devices: side, sessions: list, maxSessions: limit, hidden: hidden)
    }

    enum Edge { case left, right }

    func moving(_ edge: Edge, by delta: CGFloat?, from start: Layout) -> Self {
        var result = self
        if edge == .left {
            guard let delta else {
                result.devices = nil
                result.sessions = nil
                return result
            }
            let shift = max(196 - start.devices, start.sessions - 640,
                            min(delta, 380 - start.devices, start.sessions - 250))
            guard shift != 0 else { return self }
            result.devices = start.devices + shift
            result.sessions = start.sessions - shift
        } else {
            let next = delta.map { max(250, min(start.sessions + $0, start.maxSessions)) }
            guard next != start.sessions else { return self }
            if start.hidden { result.collapsedSessions = next } else { result.sessions = next }
        }
        return result
    }
}

struct ColumnHandle: NSViewRepresentable {
    let edge: LibrarySplit.Edge
    let layout: LibrarySplit.Layout
    @Binding var widths: LibrarySplit

    func makeNSView(context: Context) -> Grip { Grip() }

    func updateNSView(_ view: Grip, context: Context) {
        let initial = widths
        let label = edge == .left ? "设备栏宽度" : "会话列表宽度"
        view.setAccessibilityLabel(label)
        view.setAccessibilityValue(NSNumber(value: Double(edge == .left ? layout.devices : layout.sessions)))
        view.toolTip = label + " · 拖动或按左右键调整，双击或按回车恢复默认"
        view.change = { delta, finished in
            let next = initial.moving(edge, by: delta, from: layout)
            if widths != next { widths = next }
            if finished && next != initial { next.save() }
        }
    }

    final class Grip: NSView {
        typealias Change = (CGFloat?, Bool) -> Void
        var change: Change?
        // Freeze both the visible starting widths and window coordinate for the entire gesture.
        private var drag: (x: CGFloat, apply: Change)?
        private var tracking: NSTrackingArea?
        private var hover = false { didSet { needsDisplay = true } }
        override var acceptsFirstResponder: Bool { true }
        override var mouseDownCanMoveWindow: Bool { false }

        override init(frame: NSRect) {
            super.init(frame: frame)
            setAccessibilityElement(true)
            setAccessibilityRole(.slider)
            setAccessibilityOrientation(.horizontal)
            setAccessibilityHelp("左右键调整，回车恢复默认")
        }
        required init?(coder: NSCoder) { fatalError() }

        override func updateTrackingAreas() {
            super.updateTrackingAreas()
            if let tracking { removeTrackingArea(tracking) }
            let area = NSTrackingArea(rect: .zero, options: [.inVisibleRect, .mouseEnteredAndExited, .activeInKeyWindow],
                                      owner: self, userInfo: nil)
            addTrackingArea(area)
            tracking = area
        }
        override func resetCursorRects() { addCursorRect(bounds, cursor: .resizeLeftRight) }
        override func mouseEntered(with event: NSEvent) { hover = true }
        override func mouseExited(with event: NSEvent) { hover = false }
        override func becomeFirstResponder() -> Bool { needsDisplay = true; return true }
        override func resignFirstResponder() -> Bool { needsDisplay = true; return true }
        override func draw(_ dirtyRect: NSRect) {
            guard hover || drag != nil || window?.firstResponder === self else { return }
            NSColor(WS.blue).withAlphaComponent(drag == nil ? 0.72 : 1).setFill()
            NSRect(x: bounds.midX - 1.5, y: 0, width: 3, height: bounds.height).fill()
        }
        override func mouseDown(with event: NSEvent) {
            if event.clickCount == 2 { change?(nil, true) }
            else if let change { drag = (event.locationInWindow.x, change) }
            needsDisplay = true
        }
        override func mouseDragged(with event: NSEvent) {
            if let drag { drag.apply(event.locationInWindow.x - drag.x, false) }
        }
        override func mouseUp(with event: NSEvent) {
            if let drag { drag.apply(event.locationInWindow.x - drag.x, true) }
            drag = nil
            hover = bounds.contains(convert(event.locationInWindow, from: nil))
        }
        override func keyDown(with event: NSEvent) {
            switch event.keyCode {
            case 123: change?(-12, true)
            case 124: change?(12, true)
            case 36, 76: change?(nil, true)
            default: super.keyDown(with: event)
            }
        }
        override func accessibilityPerformIncrement() -> Bool { change?(12, true); return true }
        override func accessibilityPerformDecrement() -> Bool { change?(-12, true); return true }
    }
}
