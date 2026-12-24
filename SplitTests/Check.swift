import SwiftUI

extension UserDefaults {
    static let splitTest = UserDefaults(suiteName: "SplitTests." + UUID().uuidString)!
}

@MainActor func checkSplit(_ host: NSView, _ model: AppModel, _ name: String) {
    func settle() {
        RunLoop.main.run(until: Date().addingTimeInterval(0.08))
        host.layoutSubtreeIfNeeded()
    }
    func grips(_ parent: NSView) -> [ColumnHandle.Grip] {
        if let g = parent as? ColumnHandle.Grip { return [g] }
        return parent.subviews.flatMap { grips($0) }
    }
    func handles() -> [ColumnHandle.Grip] {
        grips(host).sorted { $0.convert($0.bounds, to: nil).midX < $1.convert($1.bounds, to: nil).midX }
    }
    func move(_ g: ColumnHandle.Grip, _ delta: CGFloat, clicks: Int = 1) {
        let rect = g.convert(g.bounds, to: nil)
        precondition(rect.height >= 640 && rect.width == 11)
        let x = rect.midX + 3
        precondition(host.hitTest(host.convert(NSPoint(x: x, y: 300), from: nil)) === g)
        func event(_ type: NSEvent.EventType, _ offset: CGFloat) -> NSEvent {
            NSEvent.mouseEvent(with: type, location: NSPoint(x: x + offset, y: 300),
                modifierFlags: [], timestamp: 0, windowNumber: host.window!.windowNumber,
                context: nil, eventNumber: 1, clickCount: clicks, pressure: 1)!
        }
        let before = LibrarySplit.load()
        g.mouseDown(with: event(.leftMouseDown, 0))
        if clicks == 1 {
            g.mouseDragged(with: event(.leftMouseDragged, delta / 2))
            settle()
            g.mouseDragged(with: event(.leftMouseDragged, delta))
            settle()
            precondition(LibrarySplit.load() == before)
        }
        g.mouseUp(with: event(.leftMouseUp, delta))
        settle()
    }
    let left = handles()[0], right = handles()[1]
    let original = LibrarySplit().layout(host.bounds.width, hidden: false)
    if name == "Library" {
        move(left, 42)
        let saved = LibrarySplit.load()
        precondition(saved.devices == 262 && saved.sessions == original.sessions - 42)
        move(right, 58)
        precondition(LibrarySplit.load().sessions == original.sessions + 16)
        move(right, 0, clicks: 2)
        precondition(LibrarySplit.load().sessions == nil)
        move(left, 0, clicks: 2)
        precondition(LibrarySplit.load() == LibrarySplit())
        precondition(host.window!.makeFirstResponder(left))
        left.keyDown(with: NSEvent.keyEvent(with: .keyDown, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: host.window!.windowNumber, context: nil,
            characters: "", charactersIgnoringModifiers: "", isARepeat: false, keyCode: 124)!)
        settle()
        precondition(LibrarySplit.load().devices == 232)
        precondition(left.accessibilityPerformDecrement())
        settle()
        precondition(LibrarySplit.load().devices == 220)
        host.window!.makeFirstResponder(nil)
        move(left, 36)
        move(right, 60)
        let stored = LibrarySplit.load()
        let compact = stored.layout(1000, hidden: false)
        precondition(compact.devices + compact.sessions <= 508 && stored == LibrarySplit.load())
        model.sidebarHidden = true
        settle()
        precondition(handles().count == 1)
        move(handles()[0], 92)
        precondition(LibrarySplit.load().collapsedSessions == original.sessions + 92)
        model.sidebarHidden = false
        settle()
        precondition(handles().count == 2 && LibrarySplit.load().sessions == stored.sessions)
    } else if name == "DarkNarrow" {
        move(left, -900)
        move(right, 900)
        precondition(LibrarySplit.load().devices == 196 && LibrarySplit.load().sessions == 312)
    } else {
        move(left, 900)
        precondition(LibrarySplit.load().devices == 228 && LibrarySplit.load().sessions == 250)
    }
    print("PASS", name, LibrarySplit.load())
    UserDefaults.splitTest.removeObject(forKey: LibrarySplit.key)
}
