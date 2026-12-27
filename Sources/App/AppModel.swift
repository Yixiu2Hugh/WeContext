import SwiftUI
import SyncCore
import AppKit

let productName = "WeContext"
let smoke = CommandLine.arguments.contains("--smoke-test")

@MainActor
final class AppModel: ObservableObject {
    private let appearanceDefaults: UserDefaults
    private(set) var savedAppearance: AppAppearance
    @Published var appearance: AppAppearance {
        didSet { if oldValue != appearance { appearance.apply() } }
    }

    let memory: MemoryAccess
    @Published var memoryPresented = false
    private var readyDirectory: URL?

    init(appearanceDefaults: UserDefaults = .standard, memory: MemoryAccess? = nil) {
        self.memory = memory ?? MemoryAccess(defaults: appearanceDefaults)
        self.appearanceDefaults = appearanceDefaults
        let initial = AppAppearance.load(from: appearanceDefaults)
        savedAppearance = initial
        appearance = initial
    }

    // This short lock covers the gap between Sparkle accepting the final reply
    // and AppKit receiving the quit event. Normal downloads never pause work.
    @Published private(set) var restartingForUpdate = false

    #if WECONTEXT_SPARKLE
    // Capture only this opening's confirmed identity. Reading the path can
    // disprove it, never create a grant or promote a browsing-only library.
    struct UpdateLibrary: Equatable, Sendable {
        let generation: UUID
        let deviceID: String
        let root: URL?
        let stamp: LibraryStamp?

        enum Status { case current, unavailable, changed }
        var status: Status {
            guard let root else { return stamp == nil ? .current : .changed }
            guard let stamp else { return .changed }
            let local = LocalStateStore(directory: stamp.directory.appendingPathComponent(deviceID))
            guard stamp.belongs(to: root), local.isBound(to: stamp) else { return .changed }
            switch stamp.status {
            case .current: return .current
            case .unavailable: return .unavailable
            case .replaced: return .changed
            }
        }
    }

    var updateLibrary: UpdateLibrary? {
        let path = UserDefaults.standard.string(forKey: "libraryRoot")
        guard root?.path == path else { return nil }
        if let root {
            guard let identity, savedStamp(root) == identity,
                  state?.directory.path == identity.directory.appendingPathComponent(device.id).path else { return nil }
        } else if identity != nil { return nil }
        return UpdateLibrary(generation: liveID, deviceID: device.id, root: root, stamp: identity)
    }

    // A manual quit only needs a stable, recoverable selection. This is
    // never an opening, an import grant or permission to relaunch.
    struct UpdateExitRecord: Equatable {
        fileprivate let selection: UpdateLibrary
        fileprivate let detached: Bool
        fileprivate let status: LibraryStamp.Status?
    }

    var updateExitRecord: UpdateExitRecord? {
        let selection: UpdateLibrary
        if let opening = updateLibrary {
            selection = opening
        } else {
            // A replacement can have closed the opening. Keep the old
            // persisted identity, never adopt whatever now occupies its path.
            guard root == nil, identity == nil,
                  let path = UserDefaults.standard.string(forKey: "libraryRoot") else { return nil }
            let url = URL(fileURLWithPath: path)
            guard let saved = savedStamp(url) else { return nil }
            selection = UpdateLibrary(generation: liveID, deviceID: device.id, root: url, stamp: saved)
        }
        if let stamp = selection.stamp {
            let local = LocalStateStore(directory: stamp.directory.appendingPathComponent(device.id))
            guard local.isBound(to: stamp) else { return nil }
        }
        return UpdateExitRecord(selection: selection, detached: root == nil, status: selection.stamp?.status)
    }

    // Do not discard a draft or revoke a different, newly selected opening.
    // A temporary outage keeps its binding. A replaced library must be
    // confirmed again through the ordinary picker.
    func recoverUpdateLibrary() {
        guard let root, let identity, updateWaitReason == nil,
              !restartingForUpdate, UserDefaults.standard.string(forKey: "libraryRoot") == root.path else { return }
        if savedStamp(root) != identity || updateLibrary?.status == .changed {
            requireConfirmation()
        }
    }
    #endif

    var archiveWorkInProgress: Bool {
        busy || preparingLibrary || maintenance != nil || cancelledMaintenance != nil
    }

    // Returning from a preview leaves the empty picker open. It should
    // delay automatic restart, but there is no draft to block an explicit
    // quit. A live candidate, settings and actual work block both.
    var automaticRestartWaitReason: String? {
        if choosing && root != nil { return "请先完成或取消资料库选择，再继续更新。" }
        return updateWaitReason
    }

    var updateWaitReason: String? {
        if candidate != nil {
            return "请先完成或取消资料库选择，再继续更新。"
        }
        if preferences || memoryPresented || appearance != savedAppearance {
            return "请先保存或取消设置，关闭设置窗口后会自动重启。"
        }
        if handoff { return "正在继续对话，完成后会自动重启。" }
        if busy && progress.phase == .paused { return "请先继续或停止已暂停的归档，完成后会自动重启。" }
        if archiveWorkInProgress || configuring || refreshing || checkingCloud || pendingExplicitRequestVisible {
            return "正在处理资料库，完成后会自动重启。"
        }
        return nil
    }

    func prepareForUpdateRestart(_ ready: @escaping @MainActor () -> Void) {
        guard !restartingForUpdate, updateWaitReason == nil else { return }
        restartingForUpdate = true
        // Drain even an old generation's cancelled work, whose visible flags
        // can have already been cleared after switching libraries.
        let drained = DispatchGroup()
        for worker in [queue, refreshQueue, cloudQueue] { worker.async(group: drained) {} }
        drained.notify(queue: .main) { ready() }
    }

    func releaseUpdateRestart() {
        guard restartingForUpdate else { return }
        restartingForUpdate = false
        #if WECONTEXT_SPARKLE
        guard updateLibrary?.status == .current else { return }
        #endif
        resumeMonitoring()
    }

    func saveAppearance() {
        guard savedAppearance != appearance else { return }
        appearanceDefaults.set(appearance.rawValue, forKey: AppAppearance.key)
        savedAppearance = appearance
    }

    func cancelAppearance() { appearance = savedAppearance }

    @Published var root: URL?
    @Published var device = DeviceIdentityResolver.current()
    @Published var settings = LocalSettings()
    @Published var choices = Destination().choice
    @Published var preview: ImportPreview?
    @Published var candidate: URL?
    @Published var devices = [DeviceRecord]()
    private(set) var deviceListIncomplete = false
    private(set) var cachedDeviceIDs = Set<String>()
    private var rowDeviceNames = [String:String]()
    @Published var summaries = [SessionSummary]() {
        didSet {
            cachedGroups = nil
            counts = [:]
            rowDeviceNames = [:]
            for item in summaries {
                if counts[item.deviceID] == nil { rowDeviceNames[item.deviceID] = item.deviceName }
                counts[item.deviceID, default: 0] += 1
                counts[item.deviceID + item.agent.rawValue, default: 0] += 1
            }
            projects = Set(summaries.compactMap(\.project)).sorted()
        }
    }
    private(set) var counts = [String:Int]()
    private(set) var projects = [String]()
    private var cachedGroups: [(String,[SessionSummary])]?
    var groups: [(String,[SessionSummary])] {
        if let cachedGroups { return cachedGroups }
        let cal = Calendar.current
        let today = cal.startOfDay(for: Date())
        let yesterday = cal.date(byAdding: .day, value: -1, to: today)!
        let week = cal.date(byAdding: .day, value: -6, to: today)!
        let buckets = Dictionary(grouping: filtered) { row -> String in
            guard let date = row.lastMessageAt else { return "日期未知" }
            return date >= today ? "今天" : date >= yesterday ? "昨天" : date >= week ? "近七天" : "更早"
        }
        let result = ["今天","昨天","近七天","更早","日期未知"].compactMap { key in
            buckets[key].map { (key,$0) }
        }
        cachedGroups = result
        return result
    }
    @Published var focusSearch = UUID()
    @Published var sidebarHidden = false
    func stepSelection(_ offset: Int) {
        let rows = groups.flatMap { $0.1 }
        let index = rows.firstIndex { $0.id == selected?.id }
        let next = index.map { $0 + offset } ?? 0
        if rows.indices.contains(next) { select(rows[next]) }
    }
    @Published var searching = false
    @Published var titleOnly = false
    @Published var selected: SessionSummary?
    @Published var loaded: LoadedSession?
    @Published var filter: String = "" { didSet { cachedGroups = nil } }
    @Published var keyword = "" { didSet { cachedGroups = nil } }
    @Published var hits = [SearchHit]() {
        didSet { cachedGroups = nil; byFolder = Dictionary(hits.map { ($0.folderPath, $0) }, uniquingKeysWith: { first, _ in first }) }
    }
    private(set) var byFolder = [String: SearchHit]()
    @Published var opening = false
    @Published var offline = false
    @Published var project = "" { didSet { if oldValue != project { criteriaChanged() } } }
    @Published var days = 0 { didSet { if oldValue != days { criteriaChanged() } } }
    @Published var progress = ImportProgress()
    /// Whether the outcome on the panel is a maintenance pass's own (the pass that runs on
    /// its own in manual mode) and not an archive's. Set with `progress`, before it: the panel
    /// reads the two together. A pass that follows replaces what such a pass left, where it
    /// never replaces what an archive left.
    var shownCleanup = false
    @Published var busy = false
    @Published var hint = ""
    /// The line the last archive or cleanup pass left in `hint`, empty when that pass left
    /// none. It tells the next pass which hint is its own to replace: a reminder from
    /// elsewhere (the library offline, a read that timed out) is still true and stays.
    private var passHint = ""
    /// Writes the hint for the pass that just finished and remembers it as that pass's own.
    private func setPassHint(_ text: String) { hint = text; passHint = text }
    /// The pass that just finished replaces the hint of the pass before it with its own
    /// outcome. `earlier` is the failure line the panel showed for that earlier pass. A hint
    /// that is neither the earlier pass's own line nor its failure is left as it is.
    private func replacePassHint(with text: String, earlier: String?) {
        let owned = hint == passHint || (!hint.isEmpty && hint == earlier)
        if owned { setPassHint(text) }
    }
    @Published var preferences = false
    @Published var choosing = true {
        didSet {
            memory.setDirectory(choosing ? nil : readyDirectory,
                                deferUntilRequested: loadedPreferences == nil && state?.fromLegacyBrowser == true)
        }
    }
    @Published private(set) var handoff = false
    @Published private(set) var needsAccess = false
    #if DEBUG
    var testBoard: NSPasteboard?
    var testClipboard: ((Client.Clipboard) -> Void)?
    var mockCopy: ((String) -> Bool)?
    var mockOpen: ((AgentKind, HandoffComposer.Prompt, Bool, @escaping (Client.Outcome) -> Void) -> Void)?
    #endif
    @Published var targetStatus = ""
    var readingPositions = [String:String]()
    @Published var jump: String?
    @Published var name = ""
    @Published var exclusions = ""
    @Published var indexed = false

    @Published private(set) var cloudReport: CloudReport?
    @Published private(set) var checkingCloud = false
    @Published private(set) var lastCheck: Date?
    @Published private(set) var stopped = false
    @Published private(set) var preparingLibrary = false
    @Published private(set) var libraryCheck: LibraryCheckSummary?
    var browseOnly: Bool { !consent }
    private let watcher = SyncWatcher()
    private var cloudService = CloudSync()
    private let cloudQueue = DispatchQueue(label: "com.wshoto.cloud", qos: .utility)
    private var cloudJob: BlockOperation?
    private var nextCloudCheck: DispatchWorkItem?
    private var nextLibraryCheck: DispatchWorkItem?
    private var sourceJob: DispatchWorkItem?
    private var pendingCloud = false
    private var pendingScan = false
    @Published private(set) var deferredManual = false
    /// True while a one-off archive or ⌘R asked during configuring is still waiting for it, or
    /// while a deferred pass is queued. One flag for the UI, so a click never looks ignored.
    var pendingExplicitRequestVisible: Bool { pendingExplicitPreparation || deferredManual }
    private var liveID = UUID()
    private var scanID = UUID()
    private var lastLibraryCheck = Date.distantPast
    private var lastSourceScan = Date.distantPast
    private var monitoring = false
    private var preparedLibrary: (root: URL, device: String)?
    // A one-off archive asked for while the library was still loading. The check cannot run
    // yet, and start() would import on the previous progress, so it waits for configure.
    // While it is set, configure's completion owns the request: the run and refresh
    // completions leave deferredManual alone, so one request is claimed by one callback only.
    private var pendingExplicitPreparation = false
    // The scan an explicit check made for a deferred pass: the pass that runs when the
    // current one finishes takes it, so the check's scan is not repeated. It is the last
    // check's token only, and only while the request is still queued.
    private var deferredShare: UUID?
    // The deferred pass claims its token here, once; a second start() finds none and scans.
    private func takeDeferredShare() -> UUID? { defer { deferredShare = nil }; return deferredShare }

    /// One source scan, handed from an explicit library check to the import that the same
    /// tap starts right after it on the same serial queue. Written and read on that queue
    /// only, and only while both carry the same token; anything else scans for itself, so
    /// a list never outlives the request that scanned it.
    private let scannedSources = ImportCoordinator.ScannedSources()

    private var maintenance: ImportCoordinator?
    /// A standalone maintenance this Mac asked to stop. Its result, when it comes back, is
    /// this pass's own outcome (it stopped, and what it did before that counts) and is shown
    /// as such; a pass dropped because the library or device was switched is not this one.
    private var cancelledMaintenance: ImportCoordinator?
    private func cancelMaintenance() {
        guard let task = maintenance else { return }
        cancelledMaintenance = task
        task.cancel()
        maintenance = nil
    }

    private func stopMonitoring() {
        authorization?.revoke()
        authorization = nil
        coordinator?.cancel()
        if coordinator != nil { busy = false }
        coordinator = nil
        scanID = UUID()
        searchJob?.cancel()
        searchJob = nil
        searching = false
        cancelMaintenance()
        liveID = UUID()
        // The pass that was stopped belongs to the library being left; its outcome is not shown.
        cancelledMaintenance = nil
        watcher.stop()
        preparingLibrary = false
        preparedLibrary = nil
        // Another device or library: a list scanned for this one is out of date from now on.
        scannedSources.invalidate()
        cloudJob?.cancel()
        cloudService = CloudSync()
        cloudJob = nil
        checkingCloud = false
        nextCloudCheck?.cancel()
        nextCloudCheck = nil
        nextLibraryCheck?.cancel()
        nextLibraryCheck = nil
        sourceJob?.cancel()
        sourceJob = nil
        pendingCloud = false
        pendingScan = false
        deferredManual = false
        deferredShare = nil
        pendingExplicitPreparation = false
    }

    private func listen() {
        guard monitoring, let root, !choosing else { return }
        let id = liveID
        watcher.start(home: home, library: root, onSources: { [weak self] in
            guard let self, self.liveID == id else { return }
            self.sourceChanged()
        }, onLibrary: { [weak self] in
            guard let self, self.liveID == id else { return }
            self.libraryChanged()
        })
    }

    func libraryChanged() {
        guard !choosing, nextLibraryCheck == nil else { return }
        let id = liveID
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.liveID == id else { return }
            self.nextLibraryCheck = nil
            self.pull()
        }
        nextLibraryCheck = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.4, 12 + lastLibraryCheck.timeIntervalSinceNow), execute: work)
    }

    func sourceChanged() {
        // The sources on disk changed. Whatever the settings say about acting on that now, a
        // list scanned for a pass that has not run yet no longer describes them: it is dropped
        // here, and the pass that finds none scans for itself, so nothing new is missed.
        scannedSources.invalidate()
        guard consent, settings.autoScanOnLaunch, !stopped, !choosing else { return }
        pendingScan = true
        guard !busy, !preferences, !handoff, !offline, sourceJob == nil else { return }
        let id = liveID
        let work = DispatchWorkItem { [weak self] in
            guard let self, self.liveID == id else { return }
            self.sourceJob = nil
            guard self.pendingScan, self.settings.autoScanOnLaunch, !self.preferences, !self.handoff, !self.stopped else { return }
            self.start()
        }
        sourceJob = work
        DispatchQueue.main.asyncAfter(deadline: .now() + max(0.5, 8 + lastSourceScan.timeIntervalSinceNow), execute: work)
    }

    func foreground() {
        guard !choosing, !configuring, Date().timeIntervalSince(lastLibraryCheck) > 10 else { return }
        pull()
    }

    func syncNow() {
        guard !restartingForUpdate else { return }
        guard !choosing, root != nil else { return }
        pull()
        guard consent, !preferences, !handoff, !stopped else { return }
        // Still loading: the check has nothing to inspect yet, and the completion of configure
        // is what runs the one explicit request both entry points record here. It is also the one
        // deferred pass, so repeated clicks coalesce and stop withdraws it exactly as when busy.
        if configuring { pendingExplicitPreparation = true; deferredManual = true; return }
        let shared = UUID()
        prepareLibrary(explicit: true, sharing: shared)
        // A pass held back to after the current one does not take this check's list: it runs
        // seconds later, and the sources may have changed without the app being told. It
        // scans for itself, and the list is dropped rather than left to age out.
        if offline || configuring || busy { deferredManual = true; deferredShare = nil }
        else if !busy { start(sharing: shared) }
    }

    private func pull(retry: Int = 0) {
        guard !restartingForUpdate, let root, let identity, !choosing, !configuring, stillOpen() else { return }
        nextLibraryCheck?.cancel()
        nextLibraryCheck = nil
        lastLibraryCheck = Date()
        refresh()
        guard identity.status == .current else { return }
        if checkingCloud { pendingCloud = true; return }
        nextCloudCheck?.cancel()
        nextCloudCheck = nil
        checkingCloud = true
        let id = liveID, service = cloudService, deviceID = device.id
        let job = BlockOperation()
        cloudJob = job
        job.addExecutionBlock { [weak job, weak self] in
            guard let job, !job.isCancelled else { return }
            let report = service.check(root: root, deviceID: deviceID, requestDownloads: true, cancelled: { job.isCancelled })
            DispatchQueue.main.async { [weak self] in
                guard let self, self.liveID == id, !job.isCancelled, self.stillOpen() else { return }
                self.cloudJob = nil
                self.checkingCloud = false
                self.lastCheck = report.checkedAt
                let previous = self.cloudReport
                self.cloudReport = report
                if self.pendingCloud {
                    self.pendingCloud = false
                    self.libraryChanged()
                    return
                }
                if let previous, previous.pendingDownloads > report.pendingDownloads { self.refresh() }
                let delays = [3, 8, 20, 45, 90]
                guard !self.offline, retry < delays.count,
                      report.pendingDownloads > 0 || report.requestedDownloads > 0 else { return }
                let work = DispatchWorkItem { [weak self] in
                    guard let self, self.liveID == id else { return }
                    self.pull(retry: retry + 1)
                }
                self.nextCloudCheck = work
                DispatchQueue.main.asyncAfter(deadline: .now() + .seconds(delays[retry]), execute: work)
            }
        }
        cloudQueue.async { job.start() }
    }

    func resumeMonitoring() {
        guard !restartingForUpdate, !choosing, !preferences, !handoff, !configuring else { return }
        if deferredManual && !busy && !stopped { start(sharing: takeDeferredShare()) } else if pendingScan { sourceChanged() }
        foreground()
    }

    private let queue = DispatchQueue(label: "com.wshoto.archive", qos: .utility)
    private let refreshQueue = DispatchQueue(label: "com.wshoto.catalog", qos: .utility)
    private let queryQueue = DispatchQueue(label: "com.wshoto.query", qos: .userInitiated)
    private let detailQueue = DispatchQueue(label: "com.wshoto.detail", qos: .userInitiated, attributes: .concurrent)
    private var cache: LibraryCache?
    private var coordinator: ImportCoordinator?
    private var index: SearchIndex?
    private var searchJob: BlockOperation?
    private var state: LocalStateStore?
    private var configuring = false
    private var refreshing = false
    private var pendingRefresh = false
    private var lastQuery = ""
    private var refreshID = UUID()
    private let reads: OperationQueue = {
        let q = OperationQueue()
        q.maxConcurrentOperationCount = 2
        q.qualityOfService = .userInitiated
        return q
    }()
    private var deadline: DispatchWorkItem?
    private var failedRow: SessionSummary?
    #if DEBUG
    var testRead: ((SessionSummary) -> Void)?
    var readTimeout = 20.0
    #else
    private let readTimeout = 20.0
    #endif
    private var selectionID = UUID()
    private var temporarySelection: String?
    private var selectionKey: String? {
        (identity?.directory ?? root).map { "sessionChoice." + SHA256Hex.hash(string: $0.standardizedFileURL.path + "\u{0}" + filter) }
    }
    private var filteredView: Bool { !keyword.isEmpty || days != 0 || !project.isEmpty }

    private func reconcileSelection(reset: Bool = false) {
        guard let selectionKey, !choosing else { return }
        let rows = groups.flatMap { $0.1 }
        let saved = appearanceDefaults.string(forKey: selectionKey)
        let preferred = filteredView ? temporarySelection ?? saved : saved
        let choice = rows.first(where: { $0.id == preferred })
            ?? (reset ? nil : rows.first(where: { $0.id == selected?.id }))
            ?? rows.first
        guard let choice else {
            if selected != nil { loadSelection(nil) }
            return
        }
        if selected?.id != choice.id || selected?.version != choice.version || selected?.cacheRevision != choice.cacheRevision ||
           (!opening && failedRow != choice && (loaded == nil || loaded?.fallback == true)) {
            loadSelection(choice)
        } else if selected != choice { selected = choice }
    }

    private func criteriaChanged() {
        cachedGroups = nil
        temporarySelection = nil
        reconcileSelection(reset: true)
    }
    private var identity: LibraryStamp?
    private var authorization: LibraryAuthorization?
    private var candidateStamp: LibraryStamp?
    private var creationParent: LibraryStamp?
    private var previewID = UUID()
    private func importKey(_ url: URL) -> String { "import." + SHA256Hex.hash(string: url.path) }
    private func bindingKey(_ url: URL) -> String { "binding.v1." + SHA256Hex.hash(string: url.standardizedFileURL.path) }
    private func savedStamp(_ url: URL) -> LibraryStamp? {
        guard let data = UserDefaults.standard.data(forKey: bindingKey(url)),
              let value = try? JSONDecoder().decode(LibraryStamp.self, from: data), value.belongs(to: url) else { return nil }
        return value
    }
    private var consent: Bool {
        guard authorization != nil, let root else { return false }
        return UserDefaults.standard.bool(forKey: importKey(root))
    }

    // A missing root or an evicted identity file is an outage. A different
    // folder or ID ends this opening, including all its queued callbacks.
    @discardableResult
    private func stillOpen() -> Bool {
        guard let identity else { return false }
        if identity.status != .replaced { return true }
        requireConfirmation()
        return false
    }

    private func requireConfirmation() {
        if let root { UserDefaults.standard.set(false, forKey: importKey(root)) }
        readyDirectory = nil
        choosing = true
        stopMonitoring()
        refreshID = UUID()
        refreshing = false
        pendingRefresh = false
        configuring = false
        previewID = UUID()
        candidate = nil
        preview = nil
        beforeConfirmation = nil
        identity = nil
        root = nil
        keyword = ""
        project = ""
        filter = ""
        exclusions = ""
        settings = LocalSettings()
        state = nil
        cache = nil
        index = nil
        indexed = false
        preferences = false
        memoryPresented = false
        loadSelection(nil)
        summaries = []
        setDeviceSources([], complete: true)
        hits = []
        readingPositions = [:]
        progress = ImportProgress()
        cloudReport = nil
        libraryCheck = nil
        stopped = true
        hint = "此位置的资料库已更换，已停止归档和记忆服务。请重新选择资料库并确认。"
    }
    private let home = FileManager.default.homeDirectoryForCurrentUser.resolvingSymlinksInPath()
    var cloud: URL { home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs") }
    static func cloudLibrary(in cloud: URL, current: URL?) -> URL {
        let legacy = cloud.appendingPathComponent("微盛·AI对话记录同步管家")
        let fresh = cloud.appendingPathComponent("WeContext")
        if let current, [legacy.path, fresh.path].contains(current.path) { return current }
        return FileManager.default.fileExists(atPath: legacy.path) ? legacy : fresh
    }
    var target: AgentKind { choices ?? (selected?.agent).flatMap { AgentKind.continuationTargets.contains($0) ? $0 : nil } ?? .workbuddy }
    var range: HistoryRange { settings.historyRange }
    var filtered: [SessionSummary] {
        // Use one cutoff for the whole list, even if the pass crosses a second boundary.
        let cutoff = days > 0 ? Calendar.current.date(byAdding: .day, value: -days, to: Date()) : nil
        return summaries.filter { row in
            if !filter.isEmpty && filter != row.deviceID && filter != row.deviceID + row.agent.rawValue { return false }
            if !project.isEmpty && row.project != project { return false }
            if let cutoff, (row.lastMessageAt ?? .distantPast) < cutoff { return false }
            return keyword.isEmpty || row.title.localizedCaseInsensitiveContains(keyword) || byFolder[row.id] != nil
        }
    }

    func restore() {
        guard !restartingForUpdate, !smoke, root == nil, let path = UserDefaults.standard.string(forKey: "libraryRoot") else { return }
        let url = URL(fileURLWithPath: path)
        guard let saved = savedStamp(url) else {
            // A pre-upgrade path alone cannot tell whether the library was
            // exchanged before the first launch of this version.
            hint = "请重新选择并确认原资料库，核对本机设置后再开启归档。"
            return
        }
        let local = LocalStateStore(directory: saved.directory.appendingPathComponent(device.id))
        guard local.isBound(to: saved) else {
            UserDefaults.standard.set(false, forKey: importKey(url))
            hint = "本机资料库记录无法核对，请检查设置后重新选择资料库。"
            return
        }
        configure(url, restoring: true, confirmed: saved)

    }

    func pick() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.prompt = "选择资料库"
        if panel.runModal() == .OK, let url = panel.url { estimate(url) }
    }

    func estimate(_ url: URL) {
        guard !restartingForUpdate else { return }
        let directory = url.resolvingSymlinksInPath().standardizedFileURL
        if url.path.hasPrefix(cloud.path) && !FileManager.default.fileExists(atPath: cloud.path) {
            hint = "iCloud 云盘尚未就绪，请连接后重试或选择本地文件夹。"
            return
        }
        guard directory != home, directory.path != "/" else { hint = "请选择独立文件夹"; return }
        if candidate == nil { beforeConfirmation = settings }
        choosing = true
        saveFailure = ""
        candidate = directory
        preview = nil
        hint = ""
        previewID = UUID()
        candidateSource = nil
        candidateStamp = LibraryLayout.stamp(root: directory)
        creationParent = nil
        if savedStamp(directory)?.status == .unavailable {
            candidateStamp = nil
            hint = "原资料库暂时无法核对，请检查连接和下载状态后重试。"
            return
        }
        if candidateStamp == nil {
            var info = stat()
            guard lstat(directory.path, &info) != 0, errno == ENOENT,
                  savedStamp(directory) == nil,
                  let parent = LibraryLayout.stamp(root: directory.deletingLastPathComponent()) else {
                hint = "资料库暂时无法核对，请检查连接和下载状态后重试。"
                return
            }
            creationParent = parent
        }
        let request = previewID
        let legacy = legacyState(directory)
        let store = LocalStateStore(directory: candidateStamp?.directory.appendingPathComponent(device.id) ?? legacy)
        do {
            let source = try proposal(directory, candidateStamp)
            // Only a committed local policy counts as a save in the new location.
            if candidateStamp != nil && !source.legacy { try store.checkBindingPreferences(source.saved) }
            if source.pending {
                hint = source.conflict ? "两份进度无法核对。可以仅浏览，请恢复同一资料库的完整进度和读取权限后重试。"
                    : "无法核对原资料库或旧排除设置。可以仅浏览，请恢复原资料库和这台 Mac 的旧设置后重选。"
            } else if source.legacy || source.legacyCacheOnly {
                guard candidateStamp != nil else {
                    creationParent = nil
                    hint = "原资料库暂时离线，已保留本机设置和恢复记录，请连接后重试。"
                    return
                }
                hint = source.needsReview
                    ? "发现恢复的旧版设置。请先选“仅浏览资料库”核对两边的排除项，确认归档时才会合并。"
                    : source.legacyCacheOnly
                    ? "仅找到旧版浏览缓存，未找到旧排除设置。如曾设置排除，请先恢复旧设置，或仅浏览并核对排除项后再开启归档。"
                    : "请核对这是原资料库。仅浏览不会迁移旧记录，保存设置或确认归档时才会沿用旧排除项及进度。"
            }
            candidateSource = source
            settings = source.saved?.settings ?? LocalSettings()
        } catch {
            // A source count is still available, but no unverified draft may be saved.
            saveFailure = Self.saveFailureMessage(error)
        }
        let task = ImportCoordinator(libraryRoot: directory, home: home, device: device, settings: settings, state: store) { _ in }
        queue.async {
            let result = task.preview()
            DispatchQueue.main.async { if self.candidate == directory, self.previewID == request { self.preview = result } }
        }
    }

    private var candidateSource: LocalStateStore.PreferenceSource?
    private var loadedPreferences: LibraryPreferences?

    private var displayedSource: LocalStateStore.PreferenceSource?
    private var reviewedSource: LocalStateStore.PreferenceSource?
    var confirmingLegacyPolicy: Bool { candidateSource?.legacy == true && candidateSource?.pending == false }

    private func legacyState(_ url: URL) -> URL {
        LibraryLayout(root: url).legacyDirectory.appendingPathComponent(device.id)
    }

    private func proposal(_ url: URL, _ stamp: LibraryStamp?) throws -> LocalStateStore.PreferenceSource {
        let defaults = UserDefaults.standard
        let unbound = savedStamp(url) == nil
        let selected = defaults.object(forKey: importKey(url)) != nil || defaults.string(forKey: "libraryRoot") == url.path
        return try LocalStateStore.preferenceSource(stamp, device: device.id, legacy: legacyState(url),
            previouslySelected: unbound && selected, previouslyGranted: unbound && defaults.bool(forKey: importKey(url)))
    }

    // Only a deliberate change of selection or a rejected confirmation
    // withdraws an old switch. Preview and cancellation leave it untouched.
    private func withdraw(_ url: URL) {
        let defaults = UserDefaults.standard
        let key = importKey(url)
        guard defaults.object(forKey: key) != nil || defaults.string(forKey: "libraryRoot") == url.path else { return }
        if savedStamp(url) == nil {
            LocalStateStore(directory: legacyState(url)).preserveHistory(granted: defaults.bool(forKey: key))
        }
        defaults.removeObject(forKey: key)
    }

    private var beforeConfirmation: LocalSettings?
    #if DEBUG
    var confirmationWriteError: Error?
    var hasQueuedScanForTest: Bool { pendingScan || sourceJob != nil || pendingExplicitRequestVisible }
    #endif

    func cancelConfirmation() {
        if let beforeConfirmation { settings = beforeConfirmation }
        beforeConfirmation = nil
        candidate = nil
        preview = nil
        saveFailure = ""
        hint = ""
    }

    func confirm(_ importing: Bool) {
        guard !restartingForUpdate, let directory = candidate else { return }
        guard let candidateSource else {
            withdraw(directory)
            clearQueuedScans()
            saveFailure = LocalStateStore.SettingsUnavailable().localizedDescription
            return
        }
        if candidateStamp == nil, importing, let creationParent, creationParent.status == .current {
            do {
                guard !candidateSource.pending, try proposal(directory, nil) == candidateSource else {
                    throw LocalStateStore.SettingsUnavailable()
                }
                try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
                candidateStamp = LibraryLayout.stamp(root: directory)
            } catch { saveFailure = "无法新建资料库或目录已变化，请返回后重新选择。"; return }
        }
        guard let confirmed = candidateStamp, confirmed.status == .current, confirmed.belongs(to: directory) else {
            saveFailure = "资料库已变化或暂时不可用，请返回后重新选择并确认。"
            return
        }
        var committed: LibraryPreferences?
        if importing {
            do {
                guard !candidateSource.pending, !candidateSource.needsReview || reviewedSource == candidateSource,
                      try proposal(directory, confirmed) == candidateSource else { throw LocalStateStore.SettingsUnavailable() }
                let store = try LocalStateStore.commit(confirmed, device: device.id, legacy: legacyState(directory), preview: candidateSource)
                // A failed save may be retried after a completed migration.
                self.candidateSource = try LocalStateStore.preferenceSource(confirmed, device: device.id, legacy: legacyState(directory))
                let saved = try store.savedPreferences()
                guard saved == candidateSource.saved else { throw LocalStateStore.SettingsUnavailable() }
                try store.checkBindingPreferences(saved)
                var prefs = saved ?? LibraryPreferences(deviceNameOverride: nil)
                prefs.settings.autoScanOnLaunch = settings.autoScanOnLaunch
                prefs.settings.historyRange = settings.historyRange
                if saved == nil || saved?.settings.historyRange != settings.historyRange { prefs.settings.rollingRetention = true }
                prefs.settings.includeAutomations = settings.includeAutomations
                prefs.settings.includeSubagents = settings.includeSubagents
                prefs.didResetRange = false
                #if DEBUG
                if let confirmationWriteError { throw confirmationWriteError }
                #endif
                try store.savePreferences(prefs, replacing: saved)
                committed = prefs
            } catch {
                // A previously authorized destination must not restart with its old range.
                withdraw(directory)
                clearQueuedScans()
                saveFailure = Self.saveFailureMessage(error)
                return
            }
        }
        beforeConfirmation = nil
        saveFailure = ""
        guard confirmed.status == .current else { saveFailure = "资料库已变化，请重新选择。"; return }
        configure(directory, committed: committed, confirmed: confirmed, grant: importing)
        if importing, identity == confirmed, !choosing { start() }
    }

    private func configure(_ url: URL, restoring: Bool = false, persist: Bool = true,
                           committed: LibraryPreferences? = nil, confirmed: LibraryStamp? = nil, grant: Bool? = nil) {
        guard let stamp = confirmed ?? LibraryLayout.stamp(root: url), stamp.belongs(to: url),
              stamp.status != .replaced else {
            UserDefaults.standard.set(false, forKey: importKey(url))
            requireConfirmation()
            return
        }
        let store: LocalStateStore
        let loaded: LibraryPreferences?
        do {
            let source = try persist ? proposal(url, stamp)
                : LocalStateStore.preferenceSource(stamp, device: device.id, legacy: legacyState(url))
            if grant == false, source != candidateSource { throw LocalStateStore.SettingsUnavailable() }
            if let committed, committed != source.saved || source.legacy || source.pending { throw LocalStateStore.SettingsUnavailable() }
            store = try LocalStateStore.browse(stamp, device: device.id, source: source)
            loaded = source.saved
            if persist { try store.checkBindingPreferences(try store.savedPreferences()) }
            displayedSource = source
            reviewedSource = grant == false && source.legacy && !source.pending ? source : nil
        } catch {
            if !restoring { withdraw(url) }
            saveFailure = Self.saveFailureMessage(error)
            hint = saveFailure
            return
        }
        let previous = savedStamp(url)
        let verifiedSettings = loaded != nil && !store.awaitingPolicy && displayedSource?.legacy != true
        let requested = grant ?? ((previous == stamp || previous == nil && !restoring)
            && UserDefaults.standard.bool(forKey: importKey(url)))
        let legacyBrowse = !verifiedSettings && store.fromLegacyBrowser
        let allowed = requested && (verifiedSettings || !persist)
        readyDirectory = nil
        memory.setDirectory(nil)
        stopMonitoring()
        identity = stamp
        authorization = allowed ? LibraryAuthorization(stamp, confirmed: loaded) : nil
        let defaults = UserDefaults.standard
        if !restoring {
            if persist { withdraw(url) }
            if !store.awaitingPolicy {
                defaults.set(try? JSONEncoder().encode(stamp), forKey: bindingKey(url))
            }
            defaults.set(allowed, forKey: importKey(url))
        } else if requested && !allowed {
            defaults.set(false, forKey: importKey(url))
        }
        monitoring = persist
        hint = requested && !allowed ? "请核对本机设置后再启用归档。" : ""
        libraryCheck = nil
        readingPositions = [:]
        stopped = false
        lastCheck = nil
        cloudReport = nil
        lastSourceScan = .distantPast
        lastLibraryCheck = .distantPast
        shownCleanup = false
        progress = ImportProgress()
        passHint = ""
        choosing = true
        root = url
        temporarySelection = nil
        candidate = nil
        preview = nil
        filter = ""
        keyword = ""
        project = ""
        days = 0
        sidebarHidden = false
        loadSelection(nil)
        summaries = []
        choosing = false
        state = store
        loadedPreferences = loaded
        candidateSource = nil
        do {
            let prefs = loaded ?? LibraryPreferences(deviceNameOverride: nil)
            settings = prefs.settings
            device.name = prefs.deviceNameOverride ?? DeviceIdentityResolver.current().name
            name = device.name
            exclusions = prefs.excludedProjectPaths.joined(separator: "\n")
            if prefs.didResetRange { hint = "原范围已失效，已恢复为最近 1 个月。" }
        }
        lastSavedSettings = settings
        lastSavedName = name
        lastSavedDeviceName = device.name
        lastSavedExclusions = exclusions
        if persist && !restoring && !store.awaitingPolicy { UserDefaults.standard.set(url.path, forKey: "libraryRoot") }
        let directory = store.directory
        configuring = true
        refreshing = false
        pendingRefresh = false
        cache = nil
        index = nil
        setDeviceSources([], complete: true)
        hits = []
        offline = stamp.status != .current
        indexed = false
        refreshID = UUID()
        let request = refreshID, generation = liveID
        refreshQueue.async {
            let storage = try? LibraryCache(directory: directory)
            let rows = try? storage?.snapshot()
            let database = try? SearchIndex(url: directory.appendingPathComponent("index-visible-102.sqlite"))
            DispatchQueue.main.async {
                guard self.root == url, self.refreshID == request, self.stillOpen() else { return }
                self.configuring = false
                self.cache = storage
                self.index = database
                if storage != nil && database != nil && store.canOfferConnector {
                    self.readyDirectory = directory
                    if !self.choosing { self.memory.setDirectory(directory, deferUntilRequested: legacyBrowse) }
                }
                if let rows, !rows.isEmpty { self.publish(rows) }
                self.search()
                if database == nil { self.hint = "本机索引不可用，可搜索标题。" }
                if self.pendingExplicitPreparation {
                    self.pendingExplicitPreparation = false
                    // This request is being run here; the completion of a running import must
                    // not run it a second time.
                    self.deferredManual = false
                    let shared = UUID()
                    self.prepareLibrary(explicit: true, sharing: shared)
                    if self.consent, !self.offline, !self.stopped {
                        // Still finishing an earlier import: keep the request as the one deferred
                        // pass the run's completion already knows how to start, rather than drop it.
                        if self.busy { self.deferredManual = true; self.deferredShare = nil; self.scannedSources.drop() } else { self.start(sharing: shared) }
                    }
                } else {
                    self.prepareLibrary(explicit: false)
                }
                self.listen()
                self.pull()
            }
            if restoring {
                let connected = stamp.status == .current
                DispatchQueue.main.async {
                    guard self.root == url, self.liveID == generation, self.stillOpen() else { return }
                    self.offline = !connected
                    if !connected { self.hint = "资料库暂时离线，正在显示本机记录。连接后可刷新。" }
                    else if self.consent && self.settings.autoScanOnLaunch { self.start() }
                }
            }
        }
    }

    /// Returns false and leaves every in-memory setting as they were before the draft was applied
    /// when the file could not be written, so nothing downstream acts on settings that are not on
    /// disk. The reason names what the user can act on; anything else reads as one plain line.
    @discardableResult
    func save() -> Bool {
        guard let state, stillOpen() else { return false }
        // The caller has already applied its draft to the model. Keep what the model showed
        // before, from memory: the file is exactly what may be unreadable right now.
        let keptSettings = lastSavedSettings ?? settings
        let keptName = lastSavedName ?? name
        let keptDeviceName = lastSavedDeviceName ?? device.name
        let keptExclusions = lastSavedExclusions ?? exclusions
        var prefs: LibraryPreferences
        let writable: LocalStateStore
        do {
            guard let identity, let root, let source = displayedSource, !source.pending,
                  try proposal(root, identity) == source else { throw LocalStateStore.SettingsUnavailable() }
            if source.legacy || (source.saved == nil && state.fromLegacyBrowser) {
                guard settings != keptSettings || name != keptName || exclusions != keptExclusions else {
                    throw LocalStateStore.SettingsUnavailable()
                }
            }
            writable = try LocalStateStore.commit(identity, device: device.id, legacy: legacyState(root), preview: source)
            let saved = try writable.savedPreferences()
            guard saved == loadedPreferences else { throw LocalStateStore.SettingsUnavailable() }
            try writable.checkPolicy()
            prefs = saved ?? LibraryPreferences(deviceNameOverride: nil)
        }
        catch {
            settings = keptSettings
            name = keptName
            exclusions = keptExclusions
            saveFailure = Self.saveFailureMessage(error)
            return false
        }
        if prefs.settings != settings { shownCleanup = false; progress = ImportProgress() }
        prefs.settings = settings
        let value = name.trimmingCharacters(in: .whitespacesAndNewlines)
        if !value.isEmpty && value != device.name { device.name = value; prefs.deviceNameOverride = value }
        prefs.excludedProjectPaths = exclusions.split(separator: "\n").map(String.init)
        do {
            try writable.savePreferences(prefs, replacing: loadedPreferences)
            self.state = writable
            loadedPreferences = prefs
            if let root { displayedSource = try proposal(root, identity) }
            reviewedSource = nil
        } catch {
            settings = keptSettings
            device.name = keptDeviceName
            name = keptName
            exclusions = keptExclusions
            saveFailure = Self.saveFailureMessage(error)
            return false
        }
        cancelMaintenance()
        if let authorization, let identity {
            authorization.revoke()
            self.authorization = LibraryAuthorization(identity, confirmed: prefs)
        }
        lastSavedSettings = settings
        lastSavedName = name
        lastSavedDeviceName = device.name
        lastSavedExclusions = exclusions
        saveFailure = ""
        return true
    }

    /// The last values this model loaded or successfully saved. A failed save puts these back.
    private var lastSavedSettings: LocalSettings?
    private var lastSavedName: String?
    private var lastSavedDeviceName: String?
    private var lastSavedExclusions: String?
    /// The one line the settings sheet shows when a save failed. Empty after a successful save.
    @Published private(set) var saveFailure = ""

    static func saveFailureMessage(_ error: Error) -> String {
        if error is LocalStateStore.SettingsUnavailable || error is LocalStateStore.JournalUnavailable { return error.localizedDescription }
        let ns = error as NSError
        switch ns.domain {
        case NSCocoaErrorDomain:
            switch ns.code {
            case NSFileWriteNoPermissionError, NSFileWriteVolumeReadOnlyError:
                return "资料库是只读的或没有写入权限，设置未更改。请检查资料库的写入权限后重试。"
            case NSFileWriteOutOfSpaceError:
                return "资料库所在磁盘已满，设置未更改。请腾出空间后重试。"
            case NSFileNoSuchFileError, NSFileWriteInvalidFileNameError, NSFileWriteFileExistsError:
                return "找不到资料库的设置位置，设置未更改。请确认资料库仍可访问后重试。"
            default: break
            }
        default: break
        }
        return "无法写入资料库设置，请检查资料库是否可写后重试，原设置未更改。"
    }

    func scanAction() {
        guard !restartingForUpdate else { return }
        guard let root else { return }
        if consent {
            stopped = false
            guard !configuring else { pendingExplicitPreparation = true; return }
            let shared = UUID()
            prepareLibrary(explicit: true, sharing: shared)
            start(sharing: shared)
        } else { choosing = true; estimate(root) }
    }

    // Checks and repairs this Mac's own records for the open library. It never archives a
    // session; that stays with start(). An explicit run always rechecks, a quiet one runs once.
    // With `sharing`, the scan this check makes is kept for the import that follows it on the
    // same queue; the check then counts that list instead of scanning a second time.
    private func prepareLibrary(explicit: Bool, sharing: UUID? = nil) {
        guard !restartingForUpdate, let root, let state, let identity, !configuring, stillOpen() else { return }
        let grant = stopped ? nil : authorization
        if !explicit, let prepared = preparedLibrary, prepared.root == root, prepared.device == device.id { return }
        let id = liveID, device = self.device, settings = self.settings, consent = self.consent, offline = self.offline
        let scanned = scannedSources
        preparingLibrary = true
        queue.async { [weak self] in
            guard let self else { return }
            // The check counts sources only for a library it can read while online; in any
            // other state it reports none, exactly as a scan of its own would. That state
            // scanned nothing, so nothing is handed to the import either: a list is kept only
            // when it was really scanned, and the import scans for itself whenever none is.
            let epoch = scanned.currentEpoch()
            let usable = identity.status == .current && LibraryRepair.structureValid(root: root, home: self.home)
            // The identity of the library folder as it stands while the scan is made: the list
            // is bound to it, so a library swapped at the same path after this (another folder,
            // or the same folder under another library id) is not handed a list that describes
            // the one it replaced.
            let library = usable ? identity : nil
            let list = sharing != nil && !offline && library != nil
                ? ImportCoordinator.importableSources(home: self.home) : nil
            // Kept with the epoch the scan started in and the library it was scanned for: a
            // change the app learns of while the scan runs, or after it, makes the list stale,
            // and the import will not take it.
            if let sharing, let list, let library { scanned.keep(sharing, list, epoch: epoch, library: library) }
            var report = LibraryRepair.inspect(root: root, home: self.home, device: device, settings: settings,
                                               hasConsent: consent && usable, offline: offline || !usable, state: state,
                                               sourceCount: list?.count ?? ((offline || !usable) ? 0 : nil), rebuildMissing: explicit)
            // apply writes nothing unless inspect saw consent and a connected library.
            var failure: String?
            if let grant, grant.valid {
                do { try LibraryRepair.apply(&report, root: root, home: self.home, device: device, state: state, authorization: grant) }
                catch { failure = error.localizedDescription }
            }
            let result = report, issue = failure
            DispatchQueue.main.async {
                guard self.liveID == id, self.root == root, self.stillOpen() else { return }
                self.preparingLibrary = false
                guard grant === self.authorization else { return }
                self.libraryCheck = result.summary
                if let issue { self.setPassHint(issue); return }
                if result.structureValid { self.preparedLibrary = (root, device.id) }
                if explicit || !result.summary.note.isEmpty { self.setPassHint(result.summary.note) }
            }
        }
    }

    func start(sharing: UUID? = nil) {
        guard !restartingForUpdate, let root, let state, let identity, let authorization, consent, !busy, !choosing, !offline, stillOpen() else {
            // Nothing will import after this tap, so the scan made for it is not kept.
            if sharing != nil { scannedSources.drop() }
            return
        }
        pendingScan = false
        deferredManual = false
        deferredShare = nil
        sourceJob?.cancel()
        sourceJob = nil
        #if DEBUG
        scanCount += 1
        #endif
        lastSourceScan = Date()
        scanID = UUID()
        let generation = scanID
        busy = true
        shownCleanup = false
        progress = ImportProgress(phase: .scanning)
        setPassHint("")
        let device = self.device, settings = self.settings, home = self.home
        let consent = self.consent, offline = self.offline
        let task = ImportCoordinator(libraryRoot: root, home: home, device: device, settings: settings, state: state, authorization: authorization) { [weak self] result in
            Task { @MainActor [weak self] in guard self?.scanID == generation, self?.busy == true, self?.stillOpen() == true else { return }; self?.shownCleanup = false; self?.progress = result }
        }
        coordinator = task
        queue.async {
            // The library is checked again before anything is taken from a list, and before
            // anything is written into it. It must be usable (present, not inside a source
            // folder, writable) and it must still be the folder the check scanned for: the same
            // directory (device and inode), under the same library id. A library moved away
            // since the check, or replaced at the same path by another folder or another id,
            // is not the one the list describes, and a list is never used for it.
            let usable = authorization.valid && LibraryRepair.structureValid(root: root, home: home)
            let library = usable ? identity : nil
            if !usable { self.scannedSources.invalidate() }
            // A list is used only if it is still the one scanned for this pass, it was scanned
            // a moment ago for the pass right behind it, nothing has said the sources changed
            // since, and the library is unchanged; otherwise the run scans for itself, and what
            // was added in the meantime is archived in this pass rather than a later one.
            let scanned = sharing.flatMap { self.scannedSources.take($0, library: library) }
            if sharing == nil { self.scannedSources.drop() }
            // A library that cannot be written to now gets nothing written: no device record,
            // no version, nothing. The folder may be away (a cloud drive unmounted, a folder
            // moved) and coming back later; the request stays queued, and the pass that finds
            // the library again scans for itself, so a source added meanwhile is not lost and
            // nothing is written into a path that is not the library.
            guard usable else {
                DispatchQueue.main.async {
                    guard self.scanID == generation, self.stillOpen() else { return }
                    self.busy = false
                    self.coordinator = nil
                    // The request is kept, not dropped: it stays the one deferred pass, and
                    // the refresh that finds the library again (it sets offline while the
                    // folder is away and starts the deferred pass on reconnect) runs it then,
                    // scanning for itself. Nothing is written while the folder is away.
                    guard !self.stopped, self.authorization === authorization else { return }
                    self.deferredManual = identity.status == .unavailable
                    self.deferredShare = nil
                    if !self.deferredManual { self.hint = "资料库不可写，请检查目录和访问权限。" }
                    self.pull()
                }
                return
            }
            let final = task.run(scanned: scanned)
            // A run that archived nothing still owes the user a reason; the note only knows
            // that after the run, so read it here rather than clearing the hint. It counts the
            // sources this run scanned, not the disk a moment later; a library that could not
            // be checked still reports none, as the check itself does.
            let note = final.failedSessions.first ?? (authorization.valid && final.importedThisRun + final.updatedThisRun == 0
                ? LibraryRepair.inspect(root: root, home: home, device: device, settings: settings,
                                        hasConsent: consent, offline: offline, state: state,
                                        sourceCount: offline || !LibraryRepair.structureValid(root: root, home: home) ? 0 : final.totalSessions, rebuildMissing: false).summary.note : "")
            DispatchQueue.main.async {
                guard self.scanID == generation, self.stillOpen() else { return }
                self.shownCleanup = false
                self.progress = final
                self.busy = false
                self.coordinator = nil
                if identity.status != .current { self.refresh(); return }
                self.setPassHint(note)
                if final.expiredCount + final.removedCopies + final.importedThisRun + final.updatedThisRun > 0 || self.summaries.isEmpty { self.libraryChanged() }
                // A request still owned by configure's completion runs after the explicit
                // library check there, never from here.
                if !self.pendingExplicitPreparation,
                   self.deferredManual, !self.stopped, !self.offline, !self.preferences, !self.handoff { self.start(sharing: self.takeDeferredShare()) }
                else if self.pendingScan { self.sourceChanged() }
            }
        }
    }

    /// The maintenance pass on its own: it brings every session this Mac owns down to the one
    /// version its pointer names, whatever the settings are, and, when the settings ask for
    /// it, expires old sessions and clears archived copies.
    func cleanSavedArchive() {
        guard !restartingForUpdate, let root, let state, let authorization, consent, !busy, !offline, !choosing, !configuring, !handoff, stillOpen(),
              maintenance == nil else { return }
        let task = ImportCoordinator(libraryRoot: root, home: home, device: device,
                                     settings: settings, state: state, authorization: authorization) { _ in }
        maintenance = task
        cancelledMaintenance = nil
        let id = liveID
        queue.async {
            let result = task.maintainOnly()
            DispatchQueue.main.async {
                // The pass is shown when it is the one running, or the one this Mac asked to
                // stop (it stopped, and that is its outcome); not when the library or the
                // device was switched while it ran, which is the same as never having asked.
                guard self.liveID == id, self.maintenance === task || self.cancelledMaintenance === task, self.stillOpen() else { return }
                self.maintenance = nil
                self.cancelledMaintenance = nil
                // The panel shows one pass at a time. A standalone cleanup replaces every
                // outcome field of the pass shown before it, so its counts are never laid over
                // the notes of an earlier archive: not the cleanup counts, and not the archive
                // counts either (what a pass added, what it still has to rescan), which a
                // cleanup has none of. A cleanup that was cancelled, cut short by a settings
                // change, or left sessions alone says so itself: the failures listed are this
                // pass's, not the last archive's.
                // The pass runs on its own every few minutes in manual mode whatever the
                // settings are. One that completed with nothing done and nothing to say leaves
                // the panel as it is, with the result of the last archive on it; what such a
                // pass before it asked the user to look at was true of the folder as that pass
                // found it, so a later pass with nothing to say clears those lines with it.
                let said = result.phase != .completed || result.cleanupInterrupted
                    || !result.cleanupNotes.isEmpty || !result.failedSessions.isEmpty
                if said || self.shownCleanup, !self.busy, result.finishedAt != nil {
                    let earlier = self.progress.failedSessions.first
                    self.shownCleanup = true
                    self.progress = result
                    // The hint is this pass's too: the failure line of the pass before it
                    // (a cancelled, interrupted or skipped pass, or an error) does not stay on
                    // screen after a pass that completed, was stopped or failed, whatever it
                    // cleaned; a reminder that belongs to no pass (that this Mac is offline)
                    // stays.
                    self.replacePassHint(with: result.failedSessions.first ?? "", earlier: earlier)
                }
                if result.expiredCount + result.removedCopies + result.stagedVersions + result.deletedVersions > 0 {
                    self.refresh()
                }
            }
        }
    }

    func tick() {
        cachedGroups = nil
        guard !choosing else { return }
        if days != 0 { reconcileSelection() }
        pull()
        if !busy && !preferences && !handoff && consent && !offline && !stopped {
            if settings.autoScanOnLaunch { start() } else { cleanSavedArchive() }
        }
    }

    func togglePause() { if progress.phase == .paused { coordinator?.resume() } else { coordinator?.pause() } }
    private func clearQueuedScans() {
        pendingScan = false
        deferredManual = false
        deferredShare = nil
        pendingExplicitPreparation = false
        sourceJob?.cancel()
        sourceJob = nil
        // The list a check scanned for a pass that will not run is dropped at once, not left
        // for whichever request comes next, and every list scanned before now is out of date.
        scannedSources.invalidate()
    }

    func cancel() {
        cancelMaintenance()
        stopped = true
        clearQueuedScans()
        if let identity, let authorization {
            authorization.revoke()
            self.authorization = LibraryAuthorization(identity, confirmed: loadedPreferences)
        }
        coordinator?.cancel()
    }

    func archivedAgents(on deviceID: String) -> [AgentKind] {
        AgentKind.allCases.filter { counts[deviceID + $0.rawValue, default: 0] > 0 }
    }

    // Only a successful final snapshot can invalidate a source selection.
    func reconcileSource() {
        guard !filter.isEmpty, counts[filter, default: 0] == 0,
              !devices.contains(where: { $0.id == filter }) else { return }
        let parent = devices.first { device in
            AgentKind.allCases.contains { filter == device.id + $0.rawValue }
        }
        changeFilter(parent?.id ?? "")
    }

    // A missing device record doesn't erase this library's cached conversations.
    // An incomplete listing also can't disprove a previously seen empty device.
    private func setDeviceSources(_ records: [DeviceRecord], complete: Bool) {
        let listed = Set(records.map(\.id))
        var next = records
        if !complete { next += devices.filter { !listed.contains($0.id) } }
        var seen = Set(next.map(\.id))
        for (id, name) in rowDeviceNames where seen.insert(id).inserted {
            next.append(DeviceRecord(id: id, name: name, firstSeenAt: .distantPast,
                                     lastWriteAt: .distantPast, appVersion: ""))
        }
        cachedDeviceIDs = seen.subtracting(listed)
        deviceListIncomplete = !complete
        devices = cachedDeviceIDs.isEmpty ? records : next.sorted { $0.name < $1.name }
    }

    private func publish(_ rows: [SessionSummary]) {
        summaries = rows
        if devices.isEmpty && !rows.isEmpty { setDeviceSources([], complete: false) }
        reconcileSelection()
    }

    func refresh() {
        guard !restartingForUpdate, let root, let identity, stillOpen() else { return }
        if configuring { return }
        if refreshing { pendingRefresh = true; return }
        refreshing = true
        let reader = ArchiveReader(layout: LibraryLayout(root: root))
        let request = UUID()
        refreshID = request
        let database = index, storage = cache
        let previous = storage == nil || database == nil ? summaries : []
        if summaries.isEmpty { indexed = false }
        refreshQueue.async {
            let connected = identity.status == .current
            let listing = connected ? reader.deviceListing() : nil
            let update: ([SessionSummary]) -> Void = { rows in
                DispatchQueue.main.async {
                    guard self.refreshID == request, self.stillOpen() else { return }
                    self.publish(rows)
                    if !self.keyword.isEmpty { self.search() }
                }
            }
            var failure = !connected
            if connected {
                if let storage, let database {
                    do { try storage.refresh(reader: reader, index: database, update: update) }
                    catch { failure = true }
                } else {
                    let rows = reader.summaries()
                    if let listing, !listing.complete && !previous.isEmpty {
                        // Without a working cache/index, retain only missing sources in the UI.
                        // The index still receives only the newly read rows below.
                        let present = Set(listing.records.map(\.id)).union(rows.map(\.deviceID))
                        let kept = previous.filter { !present.contains($0.deviceID) }
                        update((rows + kept).sorted { ($0.lastMessageAt ?? .distantPast) > ($1.lastMessageAt ?? .distantPast) })
                    } else { update(rows) }
                    if let database {
                        for row in rows {
                            guard identity.status == .current, let value = try? reader.load(sessionFolder: row.folder),
                                  identity.status == .current else { continue }
                            try? database.replace(session: value.session, deviceID: row.deviceID, folderPath: row.id)
                        }
                    }
                }
            }
            let failed = failure
            DispatchQueue.main.async {
                guard self.refreshID == request, self.stillOpen() else { return }
                if let listing, !failed || !listing.complete || !listing.records.isEmpty {
                    self.setDeviceSources(listing.records, complete: listing.complete)
                }
                if failed { self.hint = "刷新未完成，已保留本机记录。请检查资料库连接。" }
                else if self.offline { self.hint = "" }
                let reconnected = self.offline && connected
                self.offline = !connected
                if !connected {
                    if self.busy { self.coordinator?.cancel() }
                    self.nextCloudCheck?.cancel()
                } else if !self.pendingExplicitPreparation,
                            (reconnected || self.deferredManual) && !self.stopped && !self.preferences && !self.handoff {
                    if self.deferredManual || self.settings.autoScanOnLaunch { self.start() }
                }
                if !failed && !self.pendingRefresh && !self.deviceListIncomplete { self.reconcileSource() }
                self.indexed = true
                self.refreshing = false
                self.search()
                if self.pendingRefresh {
                    self.pendingRefresh = false
                    self.refresh()
                }
            }
        }
    }

    func search() {
        searchJob?.cancel()
        searchJob = nil
        if keyword != lastQuery {
            lastQuery = keyword
            hits = []
            jump = nil
            criteriaChanged()
        }
        searching = false
        titleOnly = index == nil && !keyword.isEmpty
        guard let index, !keyword.isEmpty else { hits = []; return }
        searching = true
        let text = keyword
        let task = BlockOperation()
        task.addExecutionBlock { [weak self, weak task] in
            guard let task, !task.isCancelled else { return }
            let hits = try? index.search(SearchQuery(text: text), limit: 1000, cancellation: task)
            guard !task.isCancelled else { return }
            DispatchQueue.main.async { [weak self] in
                // A refresh or A → B → A can reuse both the index and the text.
                guard let self, self.searchJob === task, !task.isCancelled,
                      self.index === index, self.keyword == text, self.stillOpen() else { return }
                self.searchJob = nil
                self.searching = false
                self.titleOnly = hits == nil
                self.hits = hits ?? []
                self.reconcileSelection()
                if let id = self.selected?.id, let target = self.byFolder[id]?.messageID { self.jump = target }
            }
        }
        searchJob = task
        queryQueue.asyncAfter(deadline: .now() + 0.2) { [weak task] in task?.start() }
    }

    func changeFilter(_ value: String) {
        filter = value
        criteriaChanged()
    }

    func select(_ row: SessionSummary?, download: Bool = false) {
        if let row, let selectionKey {
            if filteredView { temporarySelection = row.id }
            else { appearanceDefaults.set(row.id, forKey: selectionKey) }
        }
        loadSelection(row, download: download)
    }

    private func loadSelection(_ row: SessionSummary?, download: Bool = false) {
        reads.cancelAllOperations()
        deadline?.cancel()
        deadline = nil
        failedRow = nil
        selectionID = UUID()
        targetStatus = ""
        needsAccess = false
        handoff = false
        let changed = selected?.id != row?.id || selected?.cacheRevision != row?.cacheRevision
        selected = row
        if changed || row == nil { loaded = nil; jump = nil }
        opening = row != nil && root != nil
        guard let row, let root else { return }
        let request = selectionID, storage = cache, stamp = identity
        let reader = ArchiveReader(layout: LibraryLayout(root: root))
        let op = BlockOperation()
        let timeout = DispatchWorkItem { [weak self, weak op] in
            guard let self, self.selectionID == request, self.opening else { return }
            op?.cancel()
            self.selectionID = UUID()
            self.opening = false
            self.failedRow = row
            self.hint = "读取超时，请检查网络后下载并重试。"
            self.deadline = nil
        }
        deadline = timeout
        DispatchQueue.main.asyncAfter(deadline: .now() + readTimeout, execute: timeout)
        #if DEBUG
        let hook = testRead
        #endif
        op.addExecutionBlock { [weak op, weak self] in
            guard let op, !op.isCancelled else { return }
            #if DEBUG
            hook?(row)
            #endif
            guard !op.isCancelled else { return }
            if download && stamp?.status == .current { reader.download(row.folder) }
            guard !op.isCancelled else { return }
            let cached = download ? nil : try? storage?.load(row)
            guard !op.isCancelled else { return }
            // On a cache miss the transcript is read first and shown at once;
            // the reader file table then verifies each optional file in the
            // background, so a 50 MB artifact never holds up the conversation.
            let result = cached ?? (stamp?.status == .unavailable ? nil : try? reader.loadTranscriptFirst(sessionFolder: row.folder))
            guard !op.isCancelled else { return }
            DispatchQueue.main.async { [weak self] in
                guard let self, request == self.selectionID, self.root == root, self.identity == stamp, stamp == nil || self.stillOpen() else { return }
                self.deadline?.cancel()
                self.deadline = nil
                self.opening = false
                if let result {
                    self.jump = self.byFolder[row.id]?.messageID ?? self.readingPositions[row.id]
                    self.loaded = result
                } else {
                    self.failedRow = row
                    self.hint = "此版本尚未就绪，请下载并重试。"
                }
            }
        }
        reads.addOperation(op)
    }

    func approve(_ item: AttachmentRef) {
        guard let state, stillOpen(), !busy, selected?.deviceID == device.id else { return }
        let panel = NSOpenPanel()
        panel.message = "请选择原附件「\(item.name)」。确认内容可以上传后，管家将按原路径和文件内容核对。支持 PNG、JPEG、PDF 和无凭据的纯文本。"
        panel.prompt = "确认归档"
        if panel.runModal() == .OK, let url = panel.url, self.state === state, stillOpen() {
            do {
                guard try state.savedPreferences() == loadedPreferences else { throw LocalStateStore.SettingsUnavailable() }
                try state.checkPolicy()
                try state.approve(item, at: url)
                scanAction()
            }
            catch is LocalStateStore.SettingsUnavailable { hint = LocalStateStore.SettingsUnavailable().localizedDescription }
            catch { hint = "附件不符合归档条件。请检查名称、文件类型和大小。" }
        }
    }

    func chooseTarget(_ agent: AgentKind) {
        guard AgentKind.continuationTargets.contains(agent) else { return }
        guard !handoff else { return }
        needsAccess = false
        Destination().select(agent)
        choices = agent
        targetStatus = ""
    }

    // 有效归档方式：离线优先；未授权即仅浏览；授权后由自动补扫偏好区分手动与自动。
    var archiveMode: String {
        guard consent else { return "仅浏览" }
        if offline { return "资料库离线" }
        return settings.autoScanOnLaunch ? "自动归档" : "手动归档"
    }
    var canArchive: Bool { consent && !progress.settingsUnavailable && identity?.status != .replaced }

    func followSource() {
        guard !handoff else { return }
        needsAccess = false
        UserDefaults.standard.removeObject(forKey: "continuationTarget")
        choices = nil
        targetStatus = ""
    }

    // 可逆地改为仅浏览：只撤本机对当前库的授权，保留记录、监听、手动检查与下载。
    func setBrowseOnly() {
        // A running import has an owner we can synchronously revoke. Do not
        // release another busy operation's UI lock or interrupt a handoff.
        guard let root, !handoff, !busy || coordinator != nil else { return }
        cancelMaintenance()
        authorization?.revoke()
        authorization = nil
        coordinator?.cancel()
        coordinator = nil
        scanID = UUID()
        busy = false
        stopped = true
        clearQueuedScans()
        UserDefaults.standard.set(false, forKey: importKey(root))
    }

    private var continuationID = UUID()

    private func handoffAvailable() -> Bool {
        guard let identity, stillOpen() else { return false }
        guard identity.status == .current else {
            targetStatus = "资料库离线或尚未下载，请连接并刷新后重试。"
            return false
        }
        return true
    }

    func continueDialog(paste: Bool = true, copyOnly: Bool = false) {
        guard !handoff else { return }
        guard !opening, let root, let selected, let loaded else {
            targetStatus = "请先下载完整档案后重试。"; return
        }
        guard handoffAvailable() else { return }
        let token = UUID()
        continuationID = token
        #if DEBUG
        let clipboard = Client.Clipboard(testBoard ?? .general)
        #else
        let clipboard = Client.Clipboard(.general)
        #endif
        let request = selectionID
        let agent = target
        handoff = true
        needsAccess = false
        targetStatus = ""
        detailQueue.async {
            let current = try? ArchiveReader(layout: LibraryLayout(root: root)).load(sessionFolder: selected.folder)
            let ready = HandoffComposer.readiness(for: current, agent: agent, installedAgents: [agent]) == .ready
            DispatchQueue.main.async {
                guard self.selectionID == request, self.continuationID == token else { return }
                let valid = {
                    self.selectionID == request && self.continuationID == token && self.handoff
                        && self.target == agent && self.root == root && self.loaded?.directory == loaded.directory
                        && !self.choosing && !self.preferences && self.handoffAvailable()
                }
                guard valid() else { self.handoff = false; return }
                guard let current, current.directory == loaded.directory, current.session == loaded.session,
                      !paste && !copyOnly || (FileManager.default.isReadableFile(atPath: current.handoffURL.path)
                        && (copyOnly || (ready && current.version >= selected.version && current.session.issues.isEmpty))) else {
                    self.handoff = false
                    self.targetStatus = copyOnly ? "交接说明暂时读不到，请连接资料库后重试。" : "档案已变化、离线或不完整，请下载并重试。"
                    return
                }
                let prompt = HandoffComposer.prompt(for: current, agent: agent)
                let finish: (Client.Outcome) -> Void = { result in
                    guard self.selectionID == request, self.continuationID == token, self.handoff else { return }
                    defer { self.handoff = false }
                    guard valid() else { return }
                    guard !paste || FileManager.default.isReadableFile(atPath: current.handoffURL.path) else {
                        self.targetStatus = "交接说明离线，请先下载完整档案。"; return
                    }
                    var conflict = false
                    let copy = { () -> Bool in
                        guard clipboard.unchanged else { conflict = true; return false }
                        #if DEBUG
                        if self.mockCopy?(prompt.text) == false { return false }
                        #endif
                        let success = clipboard.copy(prompt.text)
                        conflict = !clipboard.unchanged
                        return success
                    }
                    if copyOnly {
                        self.targetStatus = copy() ? "已复制对话交接说明" : "复制失败，请点「复制说明」重试。"
                    } else if !paste {
                        if case .verified(let text) = result { self.targetStatus = text }
                        else { self.targetStatus = "未能确认客户端已打开。" }
                    } else {
                        if case .permission = result { self.needsAccess = true }
                        self.targetStatus = result.message(agent, copy: copy)
                    }
                    if conflict {
                        self.targetStatus = "剪贴板已变化，请点击「复制说明」后手动粘贴。请先检查草稿，仅在空白新任务中粘贴。"
                    }
                }
                if copyOnly { finish(.verified("")); return }
                #if DEBUG
                if let mock = self.mockOpen { self.testClipboard?(clipboard); mock(agent, prompt, paste, finish); return }
                #endif
                Client.open(agent, prompt: prompt, paste: paste, clipboard: clipboard, valid: {
                    valid() && (!paste || FileManager.default.isReadableFile(atPath: current.handoffURL.path))
                }, report: finish)
            }
        }
    }

    #if DEBUG
    func testPublish(_ rows: [SessionSummary]) { publish(rows) }
    private(set) var scanCount = 0
    var idleForTest: Bool { !refreshing && !checkingCloud && !configuring }
    func testHandoff(_ active: Bool) { handoff = active }
    func testNeedsAccess(_ needed: Bool) { needsAccess = needed }
    func showReport(_ report: CloudReport?) {
        cloudReport = report
        lastCheck = report?.checkedAt
        if report == nil { libraryCheck = nil }
    }
    func testOpen(_ folder: URL, delay: DispatchSemaphore?) {
        if let delay {
            busy = true
            queue.async { _ = delay.wait(timeout: .now() + 10) }
        }
        configure(folder, persist: false)
    }
    /// Holds the catalog queue the way a large library does, until the semaphore is signalled,
    /// so configure's completion can be placed after a run's completion deterministically.
    func testHoldCatalog(_ gate: DispatchSemaphore) {
        refreshQueue.async { _ = gate.wait(timeout: .now() + 10) }
    }
    /// Holds the archive queue the same way, so a cleanup asked for after it is still waiting
    /// when the gate opens.
    func testHoldArchive(_ gate: DispatchSemaphore) {
        queue.async { _ = gate.wait(timeout: .now() + 10) }
    }
    #endif
}
