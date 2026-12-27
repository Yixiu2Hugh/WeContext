import SwiftUI
import AppKit

enum WS {
    private static func pair(_ light: Int, _ dark: Int) -> Color {
        Color(nsColor: NSColor(name: nil) { appearance in
            let rgb = appearance.bestMatch(from: [.darkAqua, .aqua]) == .darkAqua ? dark : light
            return NSColor(srgbRed: CGFloat(rgb >> 16) / 255, green: CGFloat(rgb >> 8 & 255) / 255,
                           blue: CGFloat(rgb & 255) / 255, alpha: 1)
        })
    }
    static let blue = pair(0x2659D2, 0x92B8FF)
    static let action = pair(0x2B60DD, 0x305FCD)
    static let canvas = pair(0xFFFFFF, 0x1B1E24)
    static let sidebar = pair(0xF3F6FB, 0x15181E)
    static let surface = pair(0xF4F6FA, 0x262B34)
    static let selection = pair(0xE3EDFF, 0x253B5D)
    static let ink = pair(0x17243B, 0xF0F3F9)
    static let muted = pair(0x56657B, 0xAFBBCE)
    static let attention = pair(0x874100, 0xFFBE73)
    static let line = pair(0xDFE5EF, 0x383F4B)
}

import SyncCore

struct AgentIcon: View {
    let agent: AgentKind
    var size: CGFloat = 20
    @Environment(\.colorScheme) private var scheme
    private static func asset(_ key: String) -> NSImage {
        #if DEBUG
        let url = URL(fileURLWithPath: "Resources/\(key).png")
        #else
        let url = Bundle.main.url(forResource: key, withExtension: "png")
        #endif
        #if DEBUG
        let image = NSImage(contentsOf: url)
        #else
        let image = url.flatMap { NSImage(contentsOf: $0) }
        #endif
        let icon = image ?? NSImage(size: NSSize(width: 20, height: 20))
        let points = key.hasPrefix("icon-codex") ? 26 : 20
        icon.size = NSSize(width: points, height: points)
        icon.isTemplate = false
        return icon
    }
    private static let doubao = asset("icon-doubao")
    private static let doubaoWork = asset("icon-doubao-work")
    private static let work = asset("icon-workbuddy")
    private static let light = asset("icon-codex-light")
    private static let dark = asset("icon-codex-dark-color")
    // Compensate transparent insets without changing the allocated row slot.
    private var opticalScale: CGFloat {
        switch agent {
        case .codex: 1.31
        case .workbuddy: 1
        case .doubao, .doubaoWork: 1.22
        }
    }
    var body: some View {
        Image(nsImage: image)
            .renderingMode(.original).resizable().interpolation(.high)
            .frame(width: size, height: size)
            .scaleEffect(opticalScale)
            .accessibilityHidden(true)
    }
    private var image: NSImage {
        switch agent {
        case .doubao: Self.doubao
        case .doubaoWork: Self.doubaoWork
        case .workbuddy: Self.work
        case .codex: scheme == .dark ? Self.dark : Self.light
        }
    }
}
