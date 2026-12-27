#if WECONTEXT_SPARKLE
import AppKit
import Sparkle
import SyncCore

@MainActor
final class UpdateAppDelegate: NSObject, NSApplicationDelegate {
    let client = UpdateClient()

    func applicationDidFinishLaunching(_ notification: Notification) {
        DispatchQueue.main.async { self.client.launch() }
    }

    func applicationDidBecomeActive(_ notification: Notification) { client.showPendingOffer() }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if client.authorizeQuit() { return .terminateNow }
        client.explainBlockedQuit()
        return .terminateCancel
    }
}

@MainActor
final class UpdateClient: NSObject, SPUUserDriver, SPUUpdaterDelegate {
    private typealias Reply = (SPUUserUpdateChoice) -> Void
    private struct Approval {
        let id = UUID()
        let library: AppModel.UpdateLibrary
    }

    // A quit before the framework requests relaunch is not permission to
    // finish installation. In particular, ready may never be delivered if
    // the host exits while the installer is preparing the application.
    private enum Restart {
        case idle, preparing, committing, relaunch, cancelling
        case interrupted, drainingExit, userExit, findingInstaller, skippingInstaller

        var handedOff: Bool { self == .committing || self == .relaunch }
        var recovering: Bool {
            switch self {
            case .interrupted, .drainingExit, .userExit, .findingInstaller, .skippingInstaller: return true
            default: return false
            }
        }
    }
    private var restart = Restart.idle
    private var exitIntent: (id: UUID, record: AppModel.UpdateExitRecord)?
    private var target: (version: String, file: URL?)?
    private var awaitingDismissalResult = false
    private var offeredLibrary: AppModel.UpdateLibrary?
    private weak var model: AppModel?
    private var updater: SPUUpdater?
    private let info = Bundle.main.infoDictionary ?? [:]
    private var build: String { info["CFBundleVersion"] as? String ?? "" }
    private var current: String { info["CFBundleShortVersionString"] as? String ?? build }
    private var launched = false
    private var manual = false
    private var cancelled = false
    private var recheck = false
    private var offer: (installing: Bool, screen: UpdateScreen, reply: Reply)?
    private var approval: Approval?
    private var ready: Reply?
    private var cancelWork: (() -> Void)?
    private var retryTermination: (() -> Void)?
    private var waitTask: Task<Void, Never>?
    private var total: UInt64 = 0
    private var received: UInt64 = 0
    private var panel: UpdatePanel?
    private var presentationID: UUID?
    private(set) var screen: UpdateScreen?

    func attach(_ model: AppModel) {
        self.model = model
        showPendingOffer()
    }

    func launch() {
        guard !launched else { return }
        launched = true
        check(manual: false)
    }

    func checkManually(_ model: AppModel) {
        self.model = model
        if restart.recovering {
            if let screen { display(screen, focus: true) }
            else { explainBlockedQuit() }
            return
        }
        // A menu-bar launch may precede construction of the library window.
        if model.root == nil && model.candidate == nil && !model.preferences { model.restore() }
        launched = true
        if offer != nil { captureOpening() }
        if let screen {
            manual = true
            display(screen, focus: true)
        } else if updater?.sessionInProgress == true {
            if cancelled { recheck = true } else { manual = true; display(.checking) }
        } else {
            check(manual: true)
        }
    }

    private func check(manual: Bool) {
        if updater?.sessionInProgress == true {
            recheck = manual
            return
        }
        self.manual = manual
        cancelled = false
        guard Bundle.main.bundleURL.pathExtension == "app", UpdatePolicy.configured(info) else {
            if manual { display(.message("更新不可用", "此版本未配置安全更新，请使用正式发行版。", retry: false)) }
            return
        }
        do {
            if updater == nil {
                let service = SPUUpdater(hostBundle: .main, applicationBundle: .main, userDriver: self, delegate: self)
                service.userAgentString = "WeContext"
                try service.start()
                updater = service
            }
            // One explicit, cancellable check. The custom driver keeps startup silent
            // and can promote the same request if the user opens the menu mid-flight.
            updater?.checkForUpdates()
        } catch {
            if manual { display(UpdatePolicy.message(for: error)) }
        }
    }

    func updater(_ updater: SPUUpdater, didFinishUpdateCycleFor updateCheck: SPUUpdateCheck, error: Error?) {
        if restart.recovering {
            // A new, explicit skip of the resumed installer is distinct from
            // a vetoed driver's nil-error completion. Never infer cancellation
            // merely from disappearance of a session or a failed probe.
            if restart == .interrupted && awaitingDismissalResult {
                awaitingDismissalResult = false
                if let error, isDefinitiveFailure(error) {
                    clearSession()
                    display(UpdatePolicy.message(for: error))
                }
                return
            }
            guard !updater.sessionInProgress else { return }
            if restart == .skippingInstaller && error == nil {
                clearSession()
                display(.message("已取消更新", "可以继续使用，稍后从菜单再次检查更新。", retry: false))
            } else if restart == .findingInstaller || restart == .skippingInstaller {
                interrupt("未能确认取消。可以继续使用，也可以核对本机记录后退出。退出后仍可能完成更新。")
            }
            return
        }
        if restart.handedOff {
            if let error, isDefinitiveFailure(error) {
                clearSession()
                display(UpdatePolicy.message(for: error))
            } else {
                interrupt()
            }
            return
        }
        // A skip is delivered asynchronously. Until this callback there
        // may still be an installer observing the host's termination.
        if restart != .idle {
            clearSession()
            if screen == libraryMessage { model?.recoverUpdateLibrary() }
            if case .message = screen {} else { hide() }
        }
        if recheck {
            recheck = false
            check(manual: true)
        } else if !cancelled, let error, screen == nil,
                  (error as NSError).domain == SUSparkleErrorDomain, [4007, 4008].contains((error as NSError).code) {
            // Sparkle dismisses these authorization outcomes without showUpdaterError.
            display(UpdatePolicy.message(for: error))
        }
    }

    func feedURLString(for updater: SPUUpdater) -> String? { UpdatePolicy.feed }
    func allowedSystemProfileKeys(for updater: SPUUpdater) -> [String]? { [] }
    func updater(_ updater: SPUUpdater, shouldDownloadReleaseNotesForUpdate updateItem: SUAppcastItem) -> Bool { false }

    func updater(_ updater: SPUUpdater, mayPerform updateCheck: SPUUpdateCheck) throws {
        guard updateCheck == .updates, !updater.sendsSystemProfile else {
            throw NSError(domain: SUSparkleErrorDomain, code: 5)
        }
    }

    func updater(_ updater: SPUUpdater, shouldProceedWithUpdate item: SUAppcastItem, updateCheck: SPUUpdateCheck) throws {
        guard UpdatePolicy.allows(item, current: build) else {
            throw NSError(domain: SUSparkleErrorDomain, code: 4009)
        }
    }

    func show(_ request: SPUUpdatePermissionRequest, reply: @escaping (SUUpdatePermissionResponse) -> Void) {
        reply(SUUpdatePermissionResponse(automaticUpdateChecks: false, sendSystemProfile: false))
    }

    func showUserInitiatedUpdateCheck(cancellation: @escaping () -> Void) {
        if cancelled || restart.recovering || restart.handedOff { cancellation(); return }
        cancelWork = cancellation
        if manual { display(.checking) }
    }

    func showUpdateFound(with item: SUAppcastItem, state: SPUUserUpdateState,
                         reply: @escaping (SPUUserUpdateChoice) -> Void) {
        cancelWork = nil
        let installing = state.stage == .installing
        if restart.recovering || restart.handedOff {
            if restart == .findingInstaller, installing, item.versionString == target?.version, item.fileURL == target?.file,
               UpdatePolicy.allows(item, current: build) {
                restart = .skippingInstaller
                display(.progress("正在取消更新", nil, canCancel: false))
                reply(.skip)
            } else {
                reply(.dismiss)
            }
            return
        }
        if installing { restart = .preparing }
        // Sparkle bypasses shouldProceedWithUpdate for a resumed session.
        guard !cancelled, UpdatePolicy.allows(item, current: build) else {
            if manual && !cancelled { display(UpdatePolicy.message(for: NSError(domain: SUSparkleErrorDomain, code: 4009))) }
            if installing { restart = .cancelling }
            reply(installing ? .skip : .dismiss)
            return
        }
        let version = item.displayVersionString == current ? "\(current) (\(item.versionString))" : item.displayVersionString
        let next = UpdateScreen.offer(version: version, notes: UpdatePolicy.notes(item.itemDescription))
        target = (item.versionString, item.fileURL)
        offer = (installing, next, reply)
        captureOpening()
    }

    // The menu-bar check may finish before SwiftUI attaches the window's
    // model. Pin the first opening, not a later activation or acceptance.
    private func captureOpening() {
        guard offeredLibrary == nil, let model, let offer else { return }
        guard let library = model.updateLibrary else { rejectChangedLibrary(); return }
        offeredLibrary = library
        waitTask = Task { [weak self] in
            let status = await Task.detached(priority: .userInitiated) { library.status }.value
            guard let self, !Task.isCancelled, self.offer != nil else { return }
            guard self.model?.updateLibrary == library, status == .current else {
                self.rejectChangedLibrary(status)
                return
            }
            self.presentWhenActive(offer.screen)
        }
    }

    private func presentWhenActive(_ next: UpdateScreen) {
        if manual || panel != nil || (NSApp.isActive && NSApp.mainWindow?.isVisible == true) {
            display(next)
        } else {
            screen = next
        }
    }

    func showPendingOffer() {
        guard model != nil else { return }
        captureOpening()
        if let screen, panel == nil { presentWhenActive(screen) }
    }

    func showUpdateInFocus() {
        if let screen { display(screen, focus: true) }
    }

    private func display(_ next: UpdateScreen, focus: Bool = false) {
        if next == screen, let panel {
            if focus { panel.focus() }
            return
        }
        screen = next
        let target = panel ?? UpdatePanel()
        panel = target
        // A delayed click on an earlier offer or retry must not stand in
        // for choosing to quit on the recovery screen.
        let id = UUID()
        presentationID = id
        func action(_ run: @escaping (UpdateClient) -> Void) -> () -> Void {
            { [weak self] in
                guard let self, self.presentationID == id else { return }
                run(self)
            }
        }
        target.present(UpdateView(current: current, screen: next,
                                  accept: action { $0.accept() },
                                  cancel: action { $0.cancel() },
                                  discardInstallation: action { $0.discardInstallation() }))
    }

    private func hide() {
        presentationID = nil
        panel?.hide()
        panel = nil
        screen = nil
    }

    func accept() {
        switch screen {
        case .offer:
            guard let library = offeredLibrary, offer != nil, approval == nil else { return }
            restart = .preparing
            let approval = Approval(library: library)
            self.approval = approval
            display(.progress("正在核对资料库", nil, canCancel: true))
            preflight(approval)
        case .message(_, _, let retry):
            hide()
            if retry { check(manual: true) }
        case .interrupted:
            requestSafeExit()
        case .retryQuit, .restoreLibrary:
            guard restart == .relaunch, let retryTermination else { return }
            guard safeToRestart else {
                interrupt()
                return
            }
            // This closure only resends the termination request. Sparkle
            // does not promise another showInstallingUpdate on retry.
            armQuitRetry()
            retryTermination()
        default: break
        }
    }

    private func preflight(_ approval: Approval) {
        waitTask = Task { [weak self] in
            let status = await Task.detached(priority: .userInitiated) { approval.library.status }.value
            guard let self, !Task.isCancelled, self.approval?.id == approval.id, let offer = self.offer else { return }
            guard status == .current, let model = self.model, model.updateLibrary == approval.library else {
                self.rejectChangedLibrary(status)
                return
            }
            if let reason = model.automaticRestartWaitReason {
                self.display(.preparing(reason))
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                self.preflight(approval)
                return
            }
            self.offer = nil
            if offer.installing {
                self.waitForRestart(offer.reply)
            } else {
                self.display(.progress("正在准备更新", nil, canCancel: false))
                offer.reply(.install)
            }
        }
    }

    func cancel() {
        guard screen?.canClose == true else { return }
        if restart == .relaunch, screen == .restoreLibrary {
            // A failed quit after willRelaunch need not produce another callback.
            // Give back the UI, not the exit permit. Never send a second install.
            interrupt()
            hide()
            return
        }
        if restart == .drainingExit || restart == .findingInstaller {
            interrupt()
            return
        }
        if restart.recovering { hide(); return }
        if case .message = screen { hide(); return }
        hide()
        abortPending()
    }

    private func abortPending() {
        let offer = offer, ready = ready, stop = cancelWork
        let skip = offer?.installing == true || ready != nil
        cancelled = true
        clearSession(awaitingSkip: skip)
        if let offer { offer.reply(offer.installing ? .skip : .dismiss) }
        // Dismiss at the ready stage would still install on quit. Skip aborts it.
        ready?(.skip)
        stop?()
    }

    func showDownloadInitiated(cancellation: @escaping () -> Void) {
        guard restart == .preparing, approval != nil, !cancelled else { cancellation(); return }
        cancelWork = cancellation
        received = 0
        total = 0
        display(.progress("正在下载更新", nil, canCancel: true))
    }

    func showDownloadDidReceiveExpectedContentLength(_ length: UInt64) { total = length }

    func showDownloadDidReceiveData(ofLength length: UInt64) {
        guard approval != nil, cancelWork != nil else { return }
        received += min(length, .max - received)
        let percent = total > 0 ? Int(min(100, 100 * Double(received) / Double(total))) : nil
        display(.progress("正在下载更新", percent, canCancel: true))
    }

    func showDownloadDidStartExtractingUpdate() {
        guard restart == .preparing, approval != nil, ready == nil else { return }
        cancelWork = nil
        display(.progress("正在验证更新签名并解压", nil, canCancel: false))
    }

    func showExtractionReceivedProgress(_ progress: Double) {
        guard approval != nil, progress.isFinite, ready == nil, restart == .preparing else { return }
        display(.progress("正在验证并解压更新", Int(min(1, max(0, progress)) * 100), canCancel: false))
    }

    func showReady(toInstallAndRelaunch reply: @escaping (SPUUserUpdateChoice) -> Void) {
        guard approval != nil, !cancelled, restart == .preparing, ready == nil else { reply(.skip); return }
        waitForRestart(reply)
    }

    private func waitForRestart(_ reply: @escaping Reply) {
        ready = reply
        attemptRestart()
    }

    private var sameLibrary: Bool {
        guard let approval else { return false }
        return model?.updateLibrary == approval.library
    }

    private func attemptRestart() {
        guard let ready, let approval, let model, sameLibrary else { rejectChangedLibrary(); return }
        if let reason = model.automaticRestartWaitReason {
            display(.waiting(reason))
            waitTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(350)) } catch { return }
                self?.attemptRestart()
            }
            return
        }
        display(.progress("正在完成资料库操作", nil, canCancel: true))
        model.prepareForUpdateRestart { [weak self] in
            guard let self, self.approval?.id == approval.id else { return }
            self.waitTask = Task { [weak self] in
                // Check off the main actor once all three writer queues have drained.
                let status = await Task.detached(priority: .userInitiated) { approval.library.status }.value
                guard let self, !Task.isCancelled, self.approval?.id == approval.id else { return }
                guard status == .current, self.sameLibrary else { self.rejectChangedLibrary(status); return }
                guard model.automaticRestartWaitReason == nil else {
                    model.releaseUpdateRestart()
                    self.attemptRestart()
                    return
                }
                // Last synchronous check while we can still send skip, not install.
                guard self.safeToRestart else { self.rejectChangedLibrary(); return }
                self.ready = nil
                self.restart = .committing
                self.display(.installing)
                ready(.install)
            }
        }
    }

    private var libraryMessage: UpdateScreen {
        .message("无法确认原资料库",
                 "请检查原资料库是否可用，重新选择并确认，可选「仅浏览资料库」。然后从 WeContext 菜单再次检查更新。",
                 retry: false)
    }

    private func rejectChangedLibrary(_ status: AppModel.UpdateLibrary.Status = .changed) {
        abortPending()
        if status == .unavailable {
            presentWhenActive(.message("资料库暂时不可用", "请检查云盘或外置磁盘的连接，原资料库恢复后再重试。", retry: true))
        } else {
            model?.recoverUpdateLibrary()
            presentWhenActive(libraryMessage)
        }
    }

    // AppKit exposes no trusted quit-event sender. After a handoff we
    // require either Sparkle's relaunch phase or a fresh explicit exit,
    // always under the same queue barrier and final identity checks.
    private var safeToRestart: Bool {
        model?.restartingForUpdate == true && model?.automaticRestartWaitReason == nil &&
            sameLibrary && approval?.library.status == .current
    }

    // Read-only preflight. Only the delegate consumes an explicit intent.
    var canQuit: Bool { permitsQuit(using: exitIntent?.record) }

    func authorizeQuit() -> Bool {
        let record = exitIntent?.record
        // A refusal consumes this attempt too. Take it before any checks
        // that could re-enter the delegate, retaining the write barrier.
        if restart == .userExit { exitIntent = nil }
        return permitsQuit(using: record)
    }

    private func permitsQuit(using record: AppModel.UpdateExitRecord?) -> Bool {
        switch restart {
        case .idle: return model?.archiveWorkInProgress != true
        case .relaunch: return safeToRestart
        case .userExit:
            guard let record, let model else { return false }
            return model.restartingForUpdate && model.updateWaitReason == nil &&
                model.updateExitRecord == record
        default: return false
        }
    }

    func updaterShouldRelaunchApplication(_ updater: SPUUpdater) -> Bool {
        guard restart == .committing || restart == .relaunch else { return false }
        guard safeToRestart else {
            interrupt()
            return false
        }
        return true
    }

    // SPUInstallerDriver.abortInstall disconnects. Unlike cancelUpdate,
    // it does not tell an already-staged helper to stop watching for exit.
    // Keep the approved identity, discard the dead driver's closures, and
    // let the user keep working without admitting an arbitrary late quit.
    private func interrupt(_ detail: String = "退出后仍可能完成更新。可以继续使用，或核对本机记录后退出。原资料库离线时也可以退出。") {
        restart = .interrupted
        exitIntent = nil
        awaitingDismissalResult = false
        waitTask?.cancel()
        waitTask = nil
        retryTermination = nil
        cancelWork = nil
        recheck = false
        model?.releaseUpdateRestart()
        model?.recoverUpdateLibrary()
        display(.interrupted(detail))
    }

    func explainBlockedQuit() {
        if restart == .relaunch {
            // A refused quit ends the automatic handoff, even if Sparkle
            // supplied a retry closure. A returning disk cannot revive it.
            interrupt()
        } else if restart == .interrupted {
            if let screen { display(screen, focus: true) } else { interrupt() }
        } else if restart == .idle && screen == nil {
            display(.message("正在处理资料库", "请等归档或维护完成后再退出。", retry: false))
        }
    }

    // Only a new user request can reattach to a staged update. The
    // recovery check never accepts a download or sends another install.
    func discardInstallation() {
        guard restart == .interrupted, let updater else { return }
        guard !updater.sessionInProgress, updater.canCheckForUpdates else {
            display(.interrupted("尚未确认取消。请稍后再试，或核对本机记录后退出。退出后仍可能完成更新。"))
            return
        }
        restart = .findingInstaller
        display(.progress("正在查找待取消的更新", nil, canCancel: true))
        updater.checkForUpdates()
    }

    // The user's new choice authorizes one local quit, not another
    // install. Keep the original update approval entirely separate.
    private func requestSafeExit() {
        guard restart == .interrupted, let model else { return }
        guard model.updateWaitReason == nil else {
            display(.interrupted("请先保存设置并完成资料库操作，再重新核对。退出后仍可能完成更新。"))
            return
        }
        model.recoverUpdateLibrary()
        guard let record = model.updateExitRecord else {
            display(.interrupted("无法核对本机记录。请重新选择并确认资料库，再试一次。退出后仍可能完成更新。"))
            return
        }
        let id = UUID()
        exitIntent = (id, record)
        restart = .drainingExit
        display(.progress("正在完成资料库操作", nil, canCancel: true))
        model.prepareForUpdateRestart { [weak self] in
            guard let self, self.restart == .drainingExit, self.exitIntent?.id == id else { return }
            self.restart = .userExit
            guard self.canQuit else { self.interrupt(); return }
            self.requestTermination()
            // terminate can return if AppKit or another participant vetoes
            // this request. Do not leave a reusable quit permit behind.
            if self.restart == .userExit { self.interrupt() }
        }
    }

    #if DEBUG
    var requestTermination: () -> Void = { NSApp.terminate(nil) }
    #else
    private func requestTermination() { NSApp.terminate(nil) }
    #endif

    // Generic installation errors include XPC invalidation (4005).
    // A disconnected installer is not a definitive installation failure.
    private func isDefinitiveFailure(_ error: Error) -> Bool {
        let e = error as NSError
        return e.domain == SUSparkleErrorDomain && [4000, 4001, 4007, 4008, 4012].contains(e.code)
    }

    func updaterWillRelaunchApplication(_ updater: SPUUpdater) {
        guard restart == .committing else { return }
        restart = .relaunch
    }

    func showInstallingUpdate(withApplicationTerminated terminated: Bool, retryTerminatingApplication: @escaping () -> Void) {
        guard restart == .committing || restart == .relaunch else { return }
        restart = .relaunch
        retryTermination = terminated ? nil : retryTerminatingApplication
        armQuitRetry()
    }

    private func armQuitRetry() {
        display(.installing)
        waitTask?.cancel()
        guard let id = approval?.id, retryTermination != nil else { return }
        waitTask = Task { [weak self] in
            do { try await Task.sleep(for: .seconds(8)) } catch { return }
            guard let self, self.approval?.id == id, self.restart == .relaunch else { return }
            self.display(self.safeToRestart ? .retryQuit : .restoreLibrary)
        }
    }

    func showUpdateInstalledAndRelaunched(_ relaunched: Bool, acknowledgement: @escaping () -> Void) {
        if restart.handedOff {
            clearSession()
            hide()
        }
        acknowledgement()
    }

    func showUpdateNotFoundWithError(_ error: Error, acknowledgement: @escaping () -> Void) {
        showUpdaterError(error, acknowledgement: acknowledgement)
    }

    func showUpdaterError(_ error: Error, acknowledgement: @escaping () -> Void) {
        if restart.recovering {
            if restart == .findingInstaller || restart == .skippingInstaller {
                // A later nil cycle cannot turn a failed probe/skip into success.
                interrupt("未能确认取消。可以继续使用，也可以核对本机记录后退出。退出后仍可能完成更新。")
            } else if restart == .interrupted && awaitingDismissalResult && isDefinitiveFailure(error) {
                clearSession()
                display(UpdatePolicy.message(for: error))
            }
            acknowledgement()
            return
        }
        if restart.handedOff && !isDefinitiveFailure(error) {
            interrupt()
            acknowledgement()
            return
        }
        let shouldShow = !cancelled && (manual || approval != nil)
        if restart != .cancelling { clearSession() }
        if shouldShow { display(UpdatePolicy.message(for: error)) }
        acknowledgement()
    }

    func dismissUpdateInstallation() {
        if restart.recovering { return }
        if restart.handedOff {
            interrupt()
            // Sparkle reports authorization cancellation via dismiss + cycle.
            // This path is never entered for an explicit relaunch veto.
            awaitingDismissalResult = true
            return
        }
        if restart != .cancelling { clearSession() }
        if case .message = screen { return }
        hide()
    }

    private func clearSession(awaitingSkip: Bool = false) {
        waitTask?.cancel()
        waitTask = nil
        offer = nil
        target = nil
        awaitingDismissalResult = false
        offeredLibrary = nil
        approval = nil
        exitIntent = nil
        restart = awaitingSkip ? .cancelling : .idle
        ready = nil
        cancelWork = nil
        retryTermination = nil
        if !awaitingSkip { model?.releaseUpdateRestart() }
    }

    func showUpdateReleaseNotes(with downloadData: SPUDownloadData) {}
    func showUpdateReleaseNotesFailedToDownloadWithError(_ error: Error) {}
}
#endif
