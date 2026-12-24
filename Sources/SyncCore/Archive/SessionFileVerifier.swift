import Foundation

/// One terminal outcome of a `verify` request, delivered after the last per-file callback.
public enum FileVerificationOutcome: String, Sendable {
    /// Every optional file in the snapshot was checked.
    case completed
    /// `cancel()` was called, before this request was superseded. Files not yet checked
    /// stay `unverified` in the last snapshot that was published.
    case cancelled
}

/// Checks a session's optional files off the main thread so the transcript can be shown
/// before the bytes of a large attachment have been hashed.
///
/// - Concurrency: one serial queue, so one file is in memory at a time however many large
///   files a session carries. Requests from different sessions run in submission order.
/// - Publication: every finished file is published once, on the main queue, as a new
///   immutable `LoadedSession` value. The caller replaces its stored value with it; nothing
///   is shared mutably across threads.
/// - Generation: a callback is delivered only while the request it belongs to is still the
///   running one. `cancel()` always delivers exactly one `.cancelled` outcome, so a caller
///   that shows a "verifying" state always gets the message that clears it.
/// - Retry: nothing is cached here. A `failed` or `evicted` result lives only in the snapshot
///   it was published in; a later `verify` or `LoadedSession.reverifyFile(_:)` reads the disk
///   again. The caller decides when to retry; this class never retries on its own.
/// - Scope: a callback concerns one session only. Replacing the caller's stored value for
///   that session is all it asks for; it never implies a library-wide refresh.
/// - Read-only and safe: the verifier only reads and hashes. It never writes, renames or
///   deletes an archive file, and it never executes one; opening a file stays with the UI.
public final class SessionFileVerifier: @unchecked Sendable {
    /// Token of the request being served. Every `verify` and every `cancel` moves it on.
    private let lock = NSLock()
    private let queue: DispatchQueue
    private var nextToken = 0
    private var runningToken: Int?
    private var runningCallback: (@Sendable (LoadedSession, Int, FileVerificationOutcome?) -> Void)?
    private var runningGeneration = 0
    private var runningSnapshot: LoadedSession?

    public init(queue: DispatchQueue = DispatchQueue(label: "ws.session-file-verifier", qos: .utility)) {
        self.queue = queue
    }

    /// Ends the running request, if any. Its `.cancelled` outcome is delivered on the main
    /// queue, behind any per-file callback already queued for it, so the cancel message is
    /// the last word on that request.
    public func cancel() {
        lock.lock()
        guard runningToken != nil, let callback = runningCallback, let snapshot = runningSnapshot else {
            lock.unlock()
            return
        }
        let generation = runningGeneration
        runningToken = nil
        runningCallback = nil
        runningSnapshot = nil
        lock.unlock()
        // Delivered regardless of what is running now: it closes the request it names.
        DispatchQueue.main.async { callback(snapshot, generation, .cancelled) }
    }

    /// Verifies every linkable optional file of `loaded`, one at a time.
    /// - Parameters:
    ///   - generation: the caller's own counter (a selection id works). It is handed back
    ///     unchanged in every callback, so the caller can drop a late callback for a session
    ///     it has already left.
    ///   - onProgress: called on the main queue once per finished file with an updated
    ///     snapshot, then once more with `outcome` set when the whole request is done.
    public func verify(_ loaded: LoadedSession, generation callerGeneration: Int,
                       onProgress: @escaping @Sendable (LoadedSession, Int, FileVerificationOutcome?) -> Void) {
        lock.lock()
        nextToken += 1
        let token = nextToken
        runningToken = token
        runningCallback = onProgress
        runningGeneration = callerGeneration
        runningSnapshot = loaded
        lock.unlock()
        let paths = loaded.verifiableFiles
        queue.async { [weak self] in
            guard let self else { return }
            var snapshot = loaded
            // One manifest read for the whole request, whichever way the snapshot was loaded:
            // it is read once here and checked to be the snapshot's own (identity, folder,
            // and the pointer's digest for the current version) instead of once per file. A
            // manifest that is not the snapshot's own gives no hashes, so every file of the
            // request fails and none is offered as a link. The hashes are this snapshot's
            // own when it carries them (checked against the manifest on disk first), and the
            // manifest's otherwise. They are used for this request only: each file is still
            // read and hashed right now, and the snapshots published below carry no hashes,
            // so a later click reads the disk again.
            var hashes: [String: String]? = nil
            if !paths.isEmpty {
                // The manifest on disk must be the snapshot's own whatever supplies the hashes.
                // Only the manifest as it is now. The hashes a snapshot was loaded with are
                // not used here: a file struck from the manifest since is not offered, even
                // though the snapshot remembers its hash.
                hashes = snapshot.pointerCheckedManifest()?.files ?? [:]
            }
            for path in paths {
                guard self.isRunning(token) else { return }
                let state = snapshot.reverifyFile(path, hashes: hashes)
                snapshot = snapshot.applying(FileVerification(path: path, state: state))
                self.remember(snapshot, token: token)
                self.publish(snapshot, token: token, outcome: nil)
            }
            guard self.isRunning(token) else { return }
            self.publish(snapshot, token: token, outcome: .completed)
        }
    }

    private func isRunning(_ token: Int) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return token == runningToken
    }

    /// Keeps the newest snapshot of the running request so `cancel()` can hand back the
    /// files that were already checked.
    private func remember(_ snapshot: LoadedSession, token: Int) {
        lock.lock()
        if token == runningToken { runningSnapshot = snapshot }
        lock.unlock()
    }

    /// Publishes on the main queue, and only if the request is still the running one when
    /// the main queue gets to it. A message queued before a cancel is dropped there.
    private func publish(_ snapshot: LoadedSession, token: Int, outcome: FileVerificationOutcome?) {
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.lock.lock()
            let callback: (@Sendable (LoadedSession, Int, FileVerificationOutcome?) -> Void, Int)? =
                token == self.runningToken ? self.runningCallback.map { ($0, self.runningGeneration) } : nil
            // Claim the terminal outcome before invoking client code (which can reenter).
            if callback != nil && outcome != nil {
                self.runningToken = nil
                self.runningCallback = nil
                self.runningSnapshot = nil
            }
            self.lock.unlock()
            if let callback { callback.0(snapshot, callback.1, outcome) }
        }
    }

}
