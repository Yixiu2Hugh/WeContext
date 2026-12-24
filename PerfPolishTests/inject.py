import sys,pathlib
# Two files carry the hooks the stress check counts: Timeline (row frames and
# preference time) and OutlineNavigation (scrollTo calls).
timeline=pathlib.Path(sys.argv[1]).read_text()
timeline=timeline.replace('.onPreferenceChange(ReadingPosition.self) { values in','.onPreferenceChange(ReadingPosition.self) { values in\n                    PerfFrames.values = values.mapValues { $0.frame }\n                    PerfCounters.preference += 1\n                    let probeStart = ProcessInfo.processInfo.systemUptime\n                    defer { PerfCounters.preferenceTime += ProcessInfo.processInfo.systemUptime - probeStart }')
# The search hit's own frame inside a long folded summary (third-round candidate); the
# baseline has no such preference and gets no hook.
if '.onPreferenceChange(ReadingHit.self) { hit in' in timeline:
    timeline=timeline.replace('.onPreferenceChange(ReadingHit.self) { hit in','.onPreferenceChange(ReadingHit.self) { hit in\n                    PerfFrames.hit = hit.frame')
pathlib.Path(sys.argv[2]).write_text(timeline)
if len(sys.argv) > 4:
    nav=pathlib.Path(sys.argv[3]).read_text()
    nav=nav.replace('proxy.scrollTo(id, anchor: .top)','PerfCounters.scrollTo += 1; proxy.scrollTo(id, anchor: .top)')
    nav=nav.replace('clip.scroll(to: clip.constrainBoundsRect(bounds).origin)','PerfCounters.clipScroll += 1; clip.scroll(to: clip.constrainBoundsRect(bounds).origin)')
    nav=nav.replace('        generation += 1\n        let ticket = generation','        generation += 1\n        PerfCounters.generation = generation\n        let ticket = generation')
    nav=nav.replace('    @MainActor func userScrolled(to position: CGFloat?, duringJump: Bool) {\n        generation += 1','    @MainActor func userScrolled(to position: CGFloat?, duringJump: Bool) {\n        generation += 1\n        PerfCounters.userTakeover += 1\n        PerfCounters.generation = generation')
    pathlib.Path(sys.argv[4]).write_text(nav)
