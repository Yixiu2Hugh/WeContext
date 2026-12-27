import AppKit
import SwiftUI
import Sparkle
import SyncCore

// Installed only in this offscreen fixture process. An OS sandbox also denies all IP traffic.
final class FixtureProtocol: URLProtocol {
    static var variant = "latest"
    static var requests: [URLRequest] = []
    static var held: FixtureProtocol?
    static var downloads = 0
    static var feeds = 0
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func startLoading() {
        DispatchQueue.main.async {
            let url = self.request.url!
            Self.requests.append(self.request)
            if url.pathExtension == "zip" {
                Self.downloads += 1
                Self.held = self
                return // no bytes ever reach extraction or an installer
            }
            precondition(url.absoluteString == UpdatePolicy.feed)
            Self.feeds += 1
            if Self.variant == "offline" { self.fail(); return }
            let data = try! Data(contentsOf: URL(fileURLWithPath: Self.variant + ".xml"))
            let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: "HTTP/1.1",
                                           headerFields: ["Content-Type": "application/xml"])!
            self.client!.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            self.client!.urlProtocol(self, didLoad: data)
            self.client!.urlProtocolDidFinishLoading(self)
        }
    }
    func fail() { client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet)) }
    override func stopLoading() {}
}

extension URLSessionConfiguration {
    @objc class func fixtureSession() -> URLSessionConfiguration {
        let c = URLSessionConfiguration.ephemeral
        c.protocolClasses = [FixtureProtocol.self]
        c.urlCredentialStorage = nil
        c.httpCookieStorage = nil
        c.urlCache = nil
        return c
    }
}

@main @MainActor enum UpdateChecks {
    static func check(_ truth: Bool, _ label: String) {
        if !truth { print("FAIL", label); exit(1) }
        print("PASS", label)
    }

    // Use the same updater created by launch(), never start a second one.
    static func service(_ client: UpdateClient) -> SPUUpdater {
        Mirror(reflecting: client).children.first { $0.label == "updater" }!.value as! SPUUpdater
    }

    static func spin(_ seconds: Double = 0.15) {
        RunLoop.main.run(until: Date().addingTimeInterval(seconds))
    }

    static func wait(_ label: String, _ condition: () -> Bool) {
        let end = Date().addingTimeInterval(6)
        while !condition() && Date() < end { spin(0.01) }
        check(condition(), label)
    }

    static func snapshot(_ screen: UpdateScreen, _ name: String, dark: Bool = false) throws {
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as! String
        let host = NSHostingView(rootView: UpdateView(current: current, screen: screen, accept: {}, cancel: {})
            .environment(\.colorScheme, dark ? .dark : .light))
        host.appearance = NSAppearance(named: dark ? .darkAqua : .aqua)
        host.frame = CGRect(origin: .zero, size: host.fittingSize)
        host.layoutSubtreeIfNeeded()
        let rep = host.bitmapImageRepForCachingDisplay(in: host.bounds)!
        host.cacheDisplay(in: host.bounds, to: rep)
        let data = rep.representation(using: .png, properties: [:])!
        check(data.count > 3500, "offscreen " + name)
        try data.write(to: URL(fileURLWithPath: name + ".png"))
    }

    static func main() throws {
        setbuf(stdout, nil)
        let home = FileManager.default.homeDirectoryForCurrentUser
        let library = home.appendingPathComponent("Synthetic Library", isDirectory: true)
        let marker = library.appendingPathComponent("evidence.txt")
        guard home.lastPathComponent == "preview-home", FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].path.hasPrefix(home.path + "/"),
              NSHomeDirectory() == home.path, Bundle.main.bundleIdentifier!.hasPrefix("org.example.wecontext-update-fixture."),
              UserDefaults.standard.bool(forKey: "memoryMCPEnabled") == false else { exit(3) }
        NSApplication.shared.setActivationPolicy(.prohibited)
        NSApp.applicationIconImage = NSImage(contentsOf: Bundle.main.url(forResource: "icon", withExtension: "png")!)!
        method_exchangeImplementations(class_getClassMethod(URLSessionConfiguration.self, NSSelectorFromString("defaultSessionConfiguration"))!,
                                       class_getClassMethod(URLSessionConfiguration.self, #selector(URLSessionConfiguration.fixtureSession))!)
        let model = AppModel()
        if CommandLine.arguments.last == "restore" {
            check(UserDefaults.standard.string(forKey: "libraryRoot") == library.path, "process 2 persisted library path")
            model.restore()
            wait("process 2 restores same library") { model.root == library && model.idleForTest && !model.preparingLibrary }
            check(try String(contentsOf: marker) == "synthetic", "library marker unchanged")
            check(!model.memory.running, "no MCP listener")
            return
        }
        if let mode = CommandLine.arguments.last, mode != "checks" {
            let delegate = UpdateAppDelegate()
            let client = delegate.client
            FixtureProtocol.variant = mode == "promote" ? "latest" : mode
            model.restore()
            let notification = Notification(name: NSApplication.didFinishLaunchingNotification)
            delegate.applicationDidFinishLaunching(notification)
            client.attach(model)
            if mode == "promote" {
                client.launch()
                client.checkManually(model)
            }
            wait("automatic " + mode) { FixtureProtocol.feeds == 1 }
            spin(0.35)
            for _ in 0..<5 { client.launch(); client.attach(model); delegate.applicationDidBecomeActive(notification) }
            if mode == "new" {
                check(client.screen?.primary == "立即更新并重启", "one automatic offer, no automatic installation")
                client.checkManually(model)
                client.cancel()
                spin()
            } else if mode == "promote" {
                check(client.screen?.title == "已是最新版本", "promote in-flight launch to manual result")
            } else {
                check(client.screen == nil, "silent launch " + mode)
            }
            check(FixtureProtocol.feeds == 1 && FixtureProtocol.downloads == 0, mode + " no duplicate check or download")
            return
        }
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        try "synthetic".write(to: marker, atomically: true, encoding: .utf8)
        model.estimate(library)
        wait("explicit selection preview") { model.preview != nil }
        model.confirm(true)
        wait("explicit selection, bound writer") { model.root == library && model.updateWaitReason == nil }
        check(!model.memory.running, "no MCP listener")
        let gate = DispatchSemaphore(value: 0)
        let consentKey = "import." + SHA256Hex.hash(string: library.path)
        UserDefaults.standard.set(true, forKey: consentKey)
        model.testHoldArchive(gate)
        model.cleanSavedArchive()
        check(model.updateWaitReason != nil, "real queued maintenance blocks restart")
        gate.signal()
        wait("maintenance resumes safely") { model.updateWaitReason == nil }
        UserDefaults.standard.removeObject(forKey: consentKey)
        model.testHandoff(true)
        check(model.updateWaitReason != nil, "handoff blocks restart")
        model.testHandoff(false)
        let info = Bundle.main.infoDictionary!
        check(UpdatePolicy.configured(info), "strict bundle configuration")
        for key in ["SUPublicEDKey", "SURequireSignedFeed", "SURequireFeedBundleIdentifier",
                    "SUVerifyUpdateBeforeExtraction", "SUAllowsKeyRotationBeforeExtraction",
                    "SUSignedFeedFailureExpirationInterval", "SUFeedURL", "SUAllowsPackageUpdates"] {
            var config = info
            config.removeValue(forKey: key)
            check(!UpdatePolicy.configured(config), "fail closed missing " + key)
        }
        for (code, label) in [(1003, "当前位置无法更新"), (1005, "当前位置无法更新"),
                              (4001, "无法写入应用程序"), (4012, "无法写入应用程序"), (3001, "更新未通过安全验证")] {
            let error = NSError(domain: SUSparkleErrorDomain, code: code, userInfo: [NSLocalizedDescriptionKey: library.path])
            let screen = UpdatePolicy.message(for: error)
            check(screen.title == label && !screen.detail.contains(library.path), "sanitized error \(code)")
            if code == 4012 { try snapshot(screen, "permission") }
        }
        let delegate = UpdateAppDelegate()
        let client = delegate.client
        client.attach(model)
        let notification = Notification(name: NSApplication.didFinishLaunchingNotification)
        delegate.applicationDidFinishLaunching(notification)
        delegate.applicationDidFinishLaunching(notification)
        wait("launch request reached URLProtocol") { FixtureProtocol.feeds > 0 }
        spin()
        for _ in 0..<5 { client.attach(model); client.launch(); delegate.applicationDidBecomeActive(notification) }
        spin()
        check(FixtureProtocol.feeds == 1 && client.screen == nil, "same version, one quiet launch despite reopens")
        for (name, expected) in [("latest", "已是最新版本"), ("old", "当前版本比发布版更新"),
                                 ("incompatible", "暂无兼容的更新"), ("unsigned", "更新未通过安全验证"),
                                 ("badSignature", "更新未通过安全验证"), ("wrongID", "更新未通过安全验证"),
                                 ("badURL", "更新未通过安全验证"), ("offline", "无法连接更新服务")] {
            FixtureProtocol.variant = name
            let count = FixtureProtocol.feeds
            client.checkManually(model)
            client.checkManually(model)
            wait("manual result " + name) { client.screen != nil && client.screen != .checking }
            print("RESULT", name, client.screen!.title)
            check(client.screen?.title == expected && FixtureProtocol.feeds == count + 1, name + " one check")
            if name == "offline" { try snapshot(client.screen!, "network") }
            if name == "badSignature" { try snapshot(client.screen!, "signature") }
            spin()
            if name != "offline" { client.cancel() }
        }
        FixtureProtocol.variant = "new"
        client.accept() // retry from offline
        wait("retry discovers signed release") { client.screen?.primary == "立即更新并重启" }
        let hosts = NSApp.windows.compactMap { $0.contentView as? NSHostingView<UpdateView> }
        check(hosts.count == 1 && hosts.first?.rootView.screen == client.screen,
              "manual checking panel actually changed to offer")
        check(!NSApp.windows.contains(where: { $0.isVisible }), "no visible windows")
        try snapshot(client.screen!, "offer")
        try snapshot(client.screen!, "offer-dark", dark: true)
        check(client.screen!.detail.contains("归档完成") && FixtureProtocol.downloads == 0, "signed notes and no automatic download")
        client.cancel()
        spin()
        check(client.screen == nil && FixtureProtocol.downloads == 0, "later does not download")

        func begin() {
            let count = FixtureProtocol.downloads
            FixtureProtocol.held = nil
            client.checkManually(model)
            wait("new release offered") { client.screen?.primary == "立即更新并重启" }
            client.accept()
            client.accept()
            wait("one install click starts download") { FixtureProtocol.downloads == count + 1 }
            spin()
        }
        begin()
        client.showDownloadDidReceiveExpectedContentLength(100)
        client.showDownloadDidReceiveData(ofLength: 43)
        check(client.screen == .progress("正在下载更新", 43, canCancel: true), "progress callback")
        let progressHosts = NSApp.windows.compactMap { $0.contentView as? NSHostingView<UpdateView> }
        check(progressHosts.count == 1 && progressHosts.first?.rootView.screen == client.screen,
              "exactly one panel shows download progress")
        try snapshot(client.screen!, "download")
        client.cancel()
        spin()
        check(client.screen == nil && !model.restartingForUpdate, "download cancellation")
        begin()
        FixtureProtocol.held!.fail()
        wait("interrupted download gives retry") { client.screen?.primary == "重试" }
        client.cancel()
        spin()
        begin()
        client.showDownloadDidStartExtractingUpdate()
        client.showExtractionReceivedProgress(0.6)
        try snapshot(client.screen!, "validation")
        model.preferences = true
        var choices: [SPUUserUpdateChoice] = []
        client.showReady(toInstallAndRelaunch: { choices.append($0) })
        check(choices.isEmpty && !client.canQuit && client.screen?.detail.contains("保存") == true, "unsaved settings delay restart")
        try snapshot(client.screen!, "waiting")
        client.cancel()
        check(choices == [.skip] && !model.restartingForUpdate, "cancel ready means skip, never install on quit")
        FixtureProtocol.held!.fail()
        spin()
        model.preferences = false
        begin()
        model.busy = true
        client.showDownloadDidStartExtractingUpdate()
        client.showReady(toInstallAndRelaunch: { choices.append($0) })
        check(choices == [.skip] && !client.canQuit, "archive blocks quit")
        let hold = DispatchSemaphore(value: 0)
        model.testHoldArchive(hold)
        model.busy = false
        spin(0.5)
        check(choices == [.skip] && model.restartingForUpdate, "wait for outstanding archive writes")
        hold.signal()
        wait("one prior click authorizes exactly one relaunch reply") { choices == [.skip, .install] }
        let updater = service(client)
        check(!client.canQuit && client.updaterShouldRelaunchApplication(updater), "manual quit still blocked before relaunch")
        client.updaterWillRelaunchApplication(updater)
        check(client.canQuit && model.restartingForUpdate, "safe restart gate")
        try snapshot(client.screen!, "install")
        client.showUpdaterError(NSError(domain: SUSparkleErrorDomain, code: 4012), acknowledgement: {})
        check(!model.restartingForUpdate && client.screen?.primary == "重试", "release lock on installation failure")
        FixtureProtocol.held!.fail()
        spin()
        client.cancel()
        begin()
        UserDefaults.standard.set(library.appendingPathComponent("wrong").path, forKey: "libraryRoot")
        client.showDownloadDidStartExtractingUpdate()
        client.showReady(toInstallAndRelaunch: { choices.append($0) })
        check(choices.last == .skip && client.screen?.title == "无法确认原资料库", "reject wrong library before relaunch")
        UserDefaults.standard.set(library.path, forKey: "libraryRoot")
        FixtureProtocol.held!.fail()
        spin()
        client.cancel()
        begin()
        spin(0.1)
        let saved = home.appendingPathComponent("Moved Synthetic Library")
        try FileManager.default.moveItem(at: library, to: saved)
        try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
        client.showDownloadDidStartExtractingUpdate()
        client.showReady(toInstallAndRelaunch: { choices.append($0) })
        wait("reject replaced directory at same path") { client.screen?.title == "无法确认原资料库" }
        check(choices.last == .skip, "identity change does not authorize relaunch")
        try FileManager.default.removeItem(at: library)
        try FileManager.default.moveItem(at: saved, to: library)
        FixtureProtocol.held!.fail()
        spin()
        client.cancel()
        let choiceCount = choices.count
        client.showReady(toInstallAndRelaunch: { choices.append($0) })
        check(choices.count == choiceCount + 1 && choices.last == .skip, "no authorization cannot install")
        check(FixtureProtocol.requests.allSatisfy {
            $0.url?.query == nil && $0.url?.scheme == "https" && $0.httpBody == nil &&
            $0.value(forHTTPHeaderField: "User-Agent") == "WeContext" &&
            $0.value(forHTTPHeaderField: "Cookie") == nil && $0.value(forHTTPHeaderField: "Authorization") == nil &&
            !$0.description.contains(library.path) && !String(describing: $0.allHTTPHeaderFields).contains(model.device.id)
        }, "no profile, credentials, library, device or business parameters")
        print("feeds", FixtureProtocol.feeds, "downloads", FixtureProtocol.downloads)
    }
}
