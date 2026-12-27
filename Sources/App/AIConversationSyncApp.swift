import SwiftUI
import SyncCore

@main
enum Entry {
    @MainActor static func main() {
        #if DEBUG
        if CommandLine.arguments.contains("--render-fixtures") { try! renderFixtures(); return }
        if CommandLine.arguments.contains("--reader-check") { try! checkReader(); return }
        #endif
        if smoke {
            let application = NSApplication.shared
            application.setActivationPolicy(.prohibited)
            let model = AppModel()
            model.restore()
            for scheme in [ColorScheme.light, .dark] {
                let host = NSHostingView(rootView: RootView().environmentObject(model).environment(\.colorScheme, scheme))
                host.frame = CGRect(x: 0, y: 0, width: 1240, height: 800)
                host.layoutSubtreeIfNeeded()
                guard host.fittingSize.width > 0 else { exit(1) }
            }
            print("SMOKE onboarding=\(model.choosing) configured=\(model.root != nil) importing=\(model.busy)")
            return
        }
        _ = NSApplication.shared
        AppAppearance.load(from: .standard).apply()
        AIConversationSyncApp.main()
    }
}

struct AIConversationSyncApp: App {
    @StateObject private var model = AppModel()
    #if WECONTEXT_SPARKLE
    @NSApplicationDelegateAdaptor(UpdateAppDelegate.self) private var updates
    #endif
    var body: some Scene {
        Window(productName, id: "library") {
            RootView().environmentObject(model)
                .frame(minWidth: LibrarySplit.minimumWidth, minHeight: 650)
                .disabled(model.restartingForUpdate)
                .onAppear {
                    model.restore()
                    #if WECONTEXT_SPARKLE
                    updates.client.attach(model)
                    #endif
                }
                #if WECONTEXT_SPARKLE
                .onReceive(NotificationCenter.default.publisher(for: NSWindow.didBecomeMainNotification)) { _ in
                    updates.client.showPendingOffer()
                }
                #endif
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
                    model.memory.setDirectory(nil)
                    model.memory.hide()
                }
                .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in model.foreground() }
                .onChange(of: model.choosing || model.preferences || model.handoff) { if !$0 { model.resumeMonitoring() } }
                .onReceive(Timer.publish(every: 300, on: .main, in: .common).autoconnect()) { _ in model.tick() }
        }
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 1240, height: 800)
        .commands {
            #if WECONTEXT_SPARKLE
            CommandGroup(after: .appInfo) {
                Button("检查更新…") { updates.client.checkManually(model) }
            }
            #endif
            CommandMenu("会话") {
                Group {
                    // syncNow() checks the library first and archives only when this Mac may, so the one
                    // name covers both. No ellipsis: it opens no further dialog.
                    Button("检查并同步资料库") { model.syncNow() }.keyboardShortcut("r")
                    Button("搜索会话") { model.focusSearch = UUID() }.keyboardShortcut("f")
                    Button(model.sidebarHidden ? "显示侧栏" : "收起侧栏") { model.sidebarHidden.toggle() }
                        .keyboardShortcut("s", modifiers: [.command, .control])
                    Divider()
                    Button("上一段会话") { model.stepSelection(-1) }.keyboardShortcut(.upArrow, modifiers: .option)
                    Button("下一段会话") { model.stepSelection(1) }.keyboardShortcut(.downArrow, modifiers: .option)
                }.disabled(model.restartingForUpdate || model.choosing || model.preferences || model.handoff || model.memoryPresented)
            }
            CommandGroup(replacing: .appSettings) {
                Button("归档设置…") { model.preferences = true }
                    .keyboardShortcut(",").disabled(model.restartingForUpdate || model.choosing || model.handoff || model.preferences || model.memoryPresented)
                Button("AI 记忆互通…") { model.memoryPresented = true }
                    .disabled(model.restartingForUpdate || model.handoff || model.preferences || model.memoryPresented)
            }
        }
    }
}
