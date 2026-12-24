import SwiftUI

final class OutlineAligner {
    private var correction: Task<Void, Never>?
    private(set) var target: String?
    var processStarts = [String: Int]()
    var indices = [String: Int]()
    private(set) var frames = [String: ReadingLocation]()
    private var measuredBounds: CGRect?
    private weak var measuredScroll: NSScrollView?
    weak var scroll: NSScrollView?
    var width: CGFloat = 0
    var height: CGFloat = 0
    var lastID: String?
    var pinned: String?
    private var release: Task<Void, Never>?
    /// The search hit being brought into view, after the step that holds it has opened and
    /// laid out. It belongs to the navigation that asked for it: the user's own scrolling, a
    /// choice in the outline, a new jump or a new hit voids it, and a voided task neither
    /// scrolls nor clears what the newer navigation set.
    private var hitTask: Task<Void, Never>?
    var hitPending: Bool { hitTask != nil }
    /// Whether a search hit may still be brought into view for the navigation now showing.
    /// Opened by a new navigation (a new hit, a new keyword, a resize), closed for good by the
    /// reader's own scrolling: after that, the hit's layout may keep changing and reporting new
    /// frames, and none of them reopens it, so the reader is not pulled back to the hit.
    private var searchRevealOpen = false
    /// True while a jump is still issuing corrections for its target.
    var correcting: Bool { correction != nil }
    /// Counts jumps and user takeovers. A correction belongs to the number it
    /// started with, so once either happens again its queued steps are void.
    private var generation = 0

    @MainActor func releaseAfterScroll() {
        guard pinned != nil, release == nil else { return }
        release = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(80))
            guard !Task.isCancelled, let self else { return }
            if let id = self.pinned, !self.aligned(id) { self.pinned = nil }
            self.release = nil
        }
    }

    func aligned(_ id: String) -> Bool {
        guard let frame = frames[id]?.frame else { return false }
        if abs(frame.minY) <= 1 { return true }
        guard let lastID, let last = frames[lastID] else { return false }
        return last.frame.maxY <= height - 15 && frame.minY >= -1 && frame.minY < height
    }

    @MainActor func report(_ values: [String: ReadingLocation]) {
        frames = values
        measuredScroll = scroll
        measuredBounds = scroll?.contentView.bounds
    }

    @MainActor func visibleEdge(_ id: String, before: Bool) -> (row: Int, position: CGFloat)? {
        guard frames[id] == nil, let index = indices[id], let scroll,
              measuredScroll === scroll, let bounds = measuredBounds,
              bounds == scroll.contentView.bounds, bounds.height > 0 else { return nil }
        var edge: (row: Int, position: CGFloat)?
        for (key, location) in frames {
            let frame = location.frame
            guard frame.maxY > 0, frame.minY < bounds.height else { continue }
            guard let row = indices[key], before ? row < index : row > index else { return nil }
            if let current = edge, before ? current.row >= row : current.row <= row { continue }
            edge = (row, before ? frame.maxY : frame.minY)
        }
        return edge
    }

    /// Brings a hit inside a tall row into the viewport, vertically only: the row itself was
    /// aligned to the top, and the hit may be further down than one screen. The frame is in
    /// the transcript's own coordinates. Nothing happens for a hit already on screen.
    /// Brings a hit into view shortly, once the step that holds it has opened. The task is
    /// this generation's: `userScrolled`, `request` and `cancel` void it, so it never scrolls
    /// after the reader took over and never cancels a newer outline navigation.
    @MainActor func revealHitLater(_ frame: CGRect) {
        // A navigation the reader took over from is over: the hit's frames may still change
        // as the scroll settles, and they must not schedule a correction under a newer
        // generation. Only a new navigation opens it again.
        guard searchRevealOpen else { return }
        hitTask?.cancel()
        let ticket = generation
        hitTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(120))
            guard !Task.isCancelled, let self, self.generation == ticket, self.hitTask != nil, self.searchRevealOpen else { return }
            self.hitTask = nil
            self.revealHit(frame)
        }
    }

    /// A new navigation asks for its hit: opened again, whatever an earlier takeover closed.
    @MainActor func openSearchReveal() { searchRevealOpen = true }

    @MainActor func revealHit(_ frame: CGRect) {
        guard frame != .zero, let scroll = scroll, height > 0 else { return }
        let clip = scroll.contentView
        // The frame is in the viewport's coordinates (0 is its top edge). The bar over the
        // transcript hides the top of the viewport; keep the hit below it.
        let visibleTop: CGFloat = 44, visibleBottom = height - 8
        guard frame.minY < visibleTop || frame.maxY > visibleBottom else { return }
        var bounds = clip.bounds
        bounds.origin.y = clip.bounds.minY + frame.midY - height / 2
        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
        scroll.reflectScrolledClipView(clip)
        // The row is no longer the top of the viewport, so it must not be re-aligned to it.
        pinned = nil
        target = nil
        correction?.cancel()
        correction = nil
    }

    func cancel() {
        release?.cancel()
        release = nil
        correction?.cancel()
        correction = nil
        hitTask?.cancel()
        hitTask = nil
        target = nil
    }

    /// The user took over with a real gesture. Stops the pending correction and
    /// voids every step it still has queued.
    @MainActor func userScrolled(to position: CGFloat?, duringJump: Bool) {
        generation += 1
        cancel()
        pinned = nil
        // The reader took over: this navigation's search hit is not brought back into view,
        // however its frames change from here on.
        searchRevealOpen = false
    }

    @MainActor func request(_ id: String, proxy: ScrollViewProxy, resizing: Bool = false) {
        cancel()
        generation += 1
        let ticket = generation
        pinned = id
        target = id
        correction = Task { @MainActor [weak self] in
            await Task.yield()
            guard !Task.isCancelled, self?.generation == ticket, let self else { return }
            weak var departure = self.scroll
            let canRecover = !resizing && self.visibleEdge(id, before: true) != nil
            var recovered = false
            var previousEdge: (row: Int, origin: CGFloat)?
            let delays = [32, 60, 90, 120]
            for (pass, delay) in delays.enumerated() {
                guard self.generation == ticket, !Task.isCancelled else { return }
                if !self.aligned(id) {
                    var offset = resizing ? self.frames[id]?.frame.minY : nil
                    // A measured row can already be visible even when the
                    // lazy stack's estimated offset is several screens away.
                    // Only use a measurement belonging to this exact viewport.
                    if let scroll = departure, scroll === self.scroll,
                       scroll === self.measuredScroll, self.measuredBounds == scroll.contentView.bounds,
                       let frame = self.frames[id]?.frame {
                        offset = frame.minY
                    } else if canRecover, !recovered, pass > 0, pass < delays.count - 1,
                              let scroll = departure, scroll === self.scroll {
                        let height = scroll.contentView.bounds.height
                        if pass == 1, self.frames.isEmpty, height > 0,
                           let document = scroll.documentView,
                           scroll.documentVisibleRect.maxY >= document.bounds.maxY - 1 {
                            // A jump from a very tall cell can strand the clip at
                            // an estimated bottom with no cells. Re-enter the
                            // document by one viewport to resume measurement.
                            offset = -height
                        } else if pass == 2, let edge = self.visibleEdge(id, before: false) {
                            offset = edge.position - height
                        } else if let edge = self.visibleEdge(id, before: true) {
                            let origin = scroll.contentView.bounds.minY
                            if let previousEdge, previousEdge.row == edge.row, origin > previousEdge.origin {
                                offset = min(height, edge.position)
                            }
                            previousEdge = (edge.row, origin)
                        }
                        recovered = offset != nil
                    }
                    if let offset, let scroll = self.scroll {
                        let clip = scroll.contentView
                        var bounds = clip.bounds
                        bounds.origin.y += offset
                        clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
                        scroll.reflectScrolledClipView(clip)
                    } else {
                        proxy.scrollTo(id, anchor: .top)
                    }
                } else if !resizing {
                    break
                }
                try? await Task.sleep(for: .milliseconds(delay))
                guard !Task.isCancelled, self.generation == ticket else { return }
            }
            // A top-aligned estimate can repeatedly land just past the
            // destination after rows collapse. Only on a missed jump, bring
            // it inside the viewport, then use the newly measured frame.
            if !resizing, !self.aligned(id), let scroll = departure, scroll === self.scroll {
                if self.frames[id] == nil {
                    proxy.scrollTo(id, anchor: .center)
                }
                // Wait for a current frame before using its offset. Re-check
                // after layout compensation, and relinquish on any new input.
                for _ in 0..<3 {
                    try? await Task.sleep(for: .milliseconds(32))
                    guard self.generation == ticket, !Task.isCancelled else { return }
                    guard self.scroll === scroll, !self.aligned(id) else { break }
                    let clip = scroll.contentView
                    guard self.measuredScroll === scroll, self.measuredBounds == clip.bounds,
                          let frame = self.frames[id]?.frame else { continue }
                    var bounds = clip.bounds
                    bounds.origin.y += frame.minY
                    clip.scroll(to: clip.constrainBoundsRect(bounds).origin)
                    scroll.reflectScrolledClipView(clip)
                }
            }
            // A missed target must not win the next resize over the visible row.
            if !self.aligned(id) { self.pinned = nil }
            self.target = nil
            self.correction = nil
        }
    }
}

struct ReadingScrollProbe: NSViewRepresentable {
    let aligner: OutlineAligner

    func makeNSView(context: Context) -> Probe { Probe() }
    func updateNSView(_ view: Probe, context: Context) {
        view.aligner = aligner
        aligner.scroll = view.enclosingScrollView
    }

    final class Probe: NSView {
        weak var aligner: OutlineAligner?
        override func hitTest(_ point: NSPoint) -> NSView? { nil }

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            NotificationCenter.default.removeObserver(self, name: NSScrollView.willStartLiveScrollNotification, object: nil)
            guard let scroll = enclosingScrollView, window != nil else { return }
            aligner?.scroll = scroll
            NotificationCenter.default.addObserver(self, selector: #selector(stopAlignment),
                name: NSScrollView.willStartLiveScrollNotification, object: scroll)
        }

        @objc private func stopAlignment() {
            // Only a real gesture posts this: a programmatic scrollTo never
            // raises willStartLiveScroll, verified against NSScrollView. So a
            // live-scroll start always means the user took over and the pending
            // correction must stop at once, even mid-correction. A click made
            // after a flick still wins, because that flick's notification
            // arrived before the click and cancels only what preceded it.
            guard let aligner else { return }
            aligner.userScrolled(to: aligner.scroll?.contentView.bounds.minY, duringJump: aligner.correcting)
        }
    }
}
