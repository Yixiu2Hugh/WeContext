import Foundation
import ImporterKit

/// How a session folder is named, and what that name can vouch for.
///
/// A release before the current one filed a session under `S<sequence>-<24 upper hex>`, the
/// hash of the client's session id alone; that name cannot be derived again from what an
/// archive carries today, so such a folder is held to the identity chain only. The current
/// release files it under `S-<32 lower hex>`, the start of the key hashed from the device,
/// the source and the client's session id, all three of which the manifest names: a folder of
/// that shape under any other name is an archive filed where it does not belong, unless the
/// redactor changed the client's session id before the archive was written (see
/// `ArchiveOwnership.readable`).
enum SessionFolderShape: Equatable {
    case modern
    case legacy
    case unknown

    init(_ name: String) {
        if name.range(of: #"^S-[a-f0-9]{32}$"#, options: .regularExpression) != nil { self = .modern; return }
        if name.range(of: #"^S[0-9]{3,}-[A-F0-9]{24}$"#, options: .regularExpression) != nil { self = .legacy; return }
        self = .unknown
    }
}

/// How a session's id and its progress key are hashed, the one place the rule is written.
/// Both are hashed from the client's own session id as the scan read it; the archive keeps
/// that id only after the redactor has been over it, which is why an archive whose id was
/// changed by the redactor cannot reproduce either (see `ArchiveOwnership`).
///
/// Internal to the module. The app's debug fixtures file sessions by the same rule; for
/// them the same two functions are exposed in debug builds only, so a release adds no
/// public interface.
enum ArchiveIdentity {
    /// The session's id: the device, the source and the hash of the client's session id.
    static func sessionID(device: String, agent: AgentKind, clientSessionID: String) -> String {
        device + "/" + agent.rawValue + "/" + SHA256Hex.hash(string: clientSessionID)
    }
    /// The progress key: the hash of the device, the importer's own name for the source and
    /// the client's session id.
    static func progressKey(device: String, agent: AgentKind, clientSessionID: String) -> String {
        let keys = AgentSource.names(archivedAs: agent).map { SHA256Hex.hash(string: device + "|" + $0 + "|" + clientSessionID) }
        // One name per archive kind today; were there more, a session would file under one
        // of several keys, which no caller could tell apart.
        precondition(keys.allSatisfy { $0 == keys[0] }, "an archive kind must hash to one key")
        return keys[0]
    }
    /// The progress key, hashed with the importer's own name for the source the scan named.
    /// `source` is one of the names `progressKey` hashes with for that archive kind.
    static func progressKey(device: String, source: AgentSource, clientSessionID: String) -> String {
        SHA256Hex.hash(string: device + "|" + source.rawValue + "|" + clientSessionID)
    }
    /// The folder the importer files a session under: the start of its key.
    static func folderName(device: String, agent: AgentKind, clientSessionID: String) -> String {
        "S-" + progressKey(device: device, agent: agent, clientSessionID: clientSessionID).prefix(32)
    }
}

#if DEBUG
/// Debug builds only: the app's fixture archives, filed by the rule the importer files by.
public enum FixtureArchiveIdentity {
    public static func sessionID(device: String, agent: AgentKind, clientSessionID: String) -> String {
        ArchiveIdentity.sessionID(device: device, agent: agent, clientSessionID: clientSessionID)
    }
    public static func folderName(device: String, agent: AgentKind, clientSessionID: String) -> String {
        ArchiveIdentity.folderName(device: device, agent: agent, clientSessionID: clientSessionID)
    }
}
#endif

/// Whether an archive folder is the session it says it is.
///
/// Two questions are asked of one folder, and they are not the same question:
///
/// - **Is it readable?** (`readable`) The pointer, the manifest and the body agree, down to the
///   client's session id, and the folder sits under the device and source folders the manifest
///   names, under a name a release gave. That is the identity chain every archive carries,
///   and it is what reading, searching, handing off and offering a file as a link are held to.
/// - **May it be deleted?** (`establish`, `examine`) Everything above, and one thing more: the
///   folder's name can be taken again from the identity, so the folder is provably where the
///   importer filed this very session. A legacy name cannot be, and neither can a modern name
///   once the redactor has changed the client's session id; both read as ever and authorise no
///   deletion.
///
/// Every place that acts on a folder in its own right asks here first, so the run-time
/// cleanup, the standalone cleanup and the reader cannot reach three different answers about
/// one folder.
enum ArchiveOwnership {
    struct Owner {
        let pointer: Pointer
        let manifest: Manifest
        let session: ArchivedSession
        /// The progress key this archive's identity hashes to.
        let key: String
        let directory: URL
    }

    /// Whether a session folder's name is one a release of this app gives, and, for the
    /// current naming, the one this session's key files it under. `key` is the progress key
    /// the session's identity hashes to. A name of any other shape, a word, a prefix that
    /// only looks like one, 32 upper-case hex digits, is never a name the importer gave.
    static func filedName(_ name: String, key: String) -> Bool {
        switch SessionFolderShape(name) {
        case .modern: return name == "S-" + key.prefix(32)
        case .legacy: return true
        case .unknown: return false
        }
    }

    /// What one archived version shows about the folder it sits in, for reading.
    enum Readable {
        /// The whole chain was taken again and holds: the body is the session the manifest
        /// names, the session's id is the hash of the origin, and (for the current naming) the
        /// folder is where that key files it. The key is the progress key the identity hashes to.
        case derived(session: ArchivedSession, key: String)
        /// The chain of pointer, manifest and body holds, but the client's session id was
        /// changed by the redactor before the archive was written. The archive keeps the
        /// redactor's mark (its placeholder, stable under the redactor) as its origin, and from
        /// that neither the session's id nor its key can be taken again, so the folder's name
        /// cannot be proven to be its own. Nothing of the client's id is recovered or guessed
        /// here. Such a folder reads; it does not authorise a deletion.
        case redactedOrigin(session: ArchivedSession)

        var session: ArchivedSession {
            switch self {
            case .derived(let session, _): return session
            case .redactedOrigin(let session): return session
            }
        }

        /// The progress key, when the identity gives one.
        var key: String? {
            switch self {
            case .derived(_, let key): return key
            case .redactedOrigin: return nil
            }
        }
    }

    /// Whether the version directory holds the session its manifest says it does, read off
    /// the folder as it is now: `folder` is the session folder, `directory` the version
    /// directory (its `versions/NNNNNNNN` child), `manifest` the manifest decoded from there.
    ///
    /// What must agree:
    /// - the version directory is the versions folder's own child, directly under the folder;
    /// - the manifest is of this schema, and the folder sits directly under this device's
    ///   folder for this source (the device folder is hashed from the device the manifest
    ///   names);
    /// - `events/session.json` is a regular file inside the version directory, hashes to what
    ///   the manifest says, and decodes to the session the manifest names: same id, same
    ///   source, and the same client's session id (`originSessionID`). A manifest whose origin
    ///   was edited, with the pointer, the key and the stamps edited to match, still disagrees
    ///   with the body it describes;
    /// - the folder's name is one a release of this app gave sessions, never a word, a
    ///   look-alike prefix or upper-case digits;
    /// - in the current naming, the session's id is this device's, this source's and 64 lower
    ///   hex digits, the shape the importer gives it.
    ///
    /// Then the origin. When the redactor left it alone, the id is the hash of it and the
    /// folder's name is the start of the key hashed from the device, the source and it, and
    /// the whole chain is taken again: `.derived`. When the redactor changed it, the archive
    /// holds the redaction mark; the mark is what the redactor makes of what is stored (it
    /// is stable, not a string that happens to contain a credential), the id still has the
    /// shape the importer gives, and the chain above is all the evidence there is:
    /// `.redactedOrigin`. That is the same evidence a legacy-named archive is held to, and
    /// no less: the pointer, the manifest and the body must still agree down to the origin,
    /// and a manifest from another session is still refused (see `matches`).
    ///
    /// nil when any of that fails. The caller keeps the folder and its files as they are.
    static func readable(folder: URL, directory: URL, manifest: Manifest) -> Readable? {
        let device = manifest.deviceID
        let agent = manifest.source
        // <library>/Mac-<device hash>/<Source>/<session folder>/versions/NNNNNNNN: the device
        // and source folders are the ones this device and source are filed under, and the
        // version directory is the versions folder's own child.
        let versionsFolder = directory.deletingLastPathComponent()
        let agentFolder = folder.deletingLastPathComponent()
        let deviceFolder = agentFolder.deletingLastPathComponent()
        guard manifest.schema == 1, versionsFolder.deletingLastPathComponent().path == folder.path,
              versionsFolder.lastPathComponent == "versions",
              agentFolder.lastPathComponent == agent.rawValue,
              deviceFolder.lastPathComponent == "Mac-" + SHA256Hex.hash(string: device).prefix(24),
              let bodyURL = try? checked(directory.appendingPathComponent("events/session.json"), under: directory),
              let body = ArchiveReader.readIfPresent(bodyURL),
              SHA256Hex.hash(data: body) == manifest.files["events/session.json"],
              let session = try? TranscriptVisibility.decodeSession(body),
              session.id == manifest.sessionID, session.source == manifest.source,
              session.originSessionID == manifest.originSessionID else { return nil }
        let origin = manifest.originSessionID
        let shape = SessionFolderShape(folder.lastPathComponent)
        // Only a name a release gave is a session folder at all. Anything else, a word, a
        // look-alike prefix or upper-case digits, is not vouched for whatever it holds.
        guard shape != .unknown else { return nil }
        if shape == .legacy {
            // A legacy folder was named by an earlier release, by a rule that hashed the
            // client's id alone, and its body was written by that release too, in whatever
            // shape ids had then; none of it can be derived again. What is checked is the chain
            // an archive of any release carries: the body is the session the manifest names,
            // with the same client's session id. The key, hashed from the device, the source
            // and that id as the importer hashes it today, is what a cursor may be held to; an
            // archive whose id was redacted gives one that matches no cursor.
            return .derived(session: session, key: ArchiveIdentity.progressKey(device: device, agent: agent, clientSessionID: origin))
        }
        // The current naming. The importer builds the session's id from the device, the source
        // and the hash of the client's session id, so the id is this device's, this source's
        // and 64 lower hex digits, whatever became of the origin.
        guard modernID(session.id, device: device, agent: agent) else { return nil }
        // `origin` is the archive's stored origin, which the importer writes after the redactor.
        // It stands for the client's id, unchanged, when the id is the hash of it and the
        // folder's name is the start of the key hashed from the device, the source and it: then
        // the whole chain is taken again. That is the only test for "the redactor left this id
        // alone"; a redaction mark is stable under the redactor too, so stability alone would
        // prove nothing.
        if session.id == ArchiveIdentity.sessionID(device: device, agent: agent, clientSessionID: origin) {
            let key = ArchiveIdentity.progressKey(device: device, agent: agent, clientSessionID: origin)
            guard filedName(folder.lastPathComponent, key: key) else { return nil }
            return .derived(session: session, key: key)
        }
        // The id is not the hash of the stored origin. That is the case when the redactor
        // changed the client's id before the archive was written: the importer hashed the id as
        // the scan read it (ImporterAdapter, through this module's own Redactor), and the
        // archive keeps only the redactor's mark. What is stored is then the redactor's own
        // output: it carries the redactor's replacement text, and is stable under the redactor
        // (a mark, not a credential the archive still carries). An origin edited to any other
        // text carries no replacement and is refused. From the mark neither
        // the id nor the key can be taken again, so the folder's name cannot be proven; nothing
        // is recovered or guessed. The chain above is what vouches for the folder, exactly as
        // for a legacy name.
        guard origin.contains(Redactor.replacement), Redactor.redact(origin).text == origin else { return nil }
        return .redactedOrigin(session: session)
    }

    /// `readable`, for a caller that needs the key: nil when the identity gives none.
    static func vouched(folder: URL, directory: URL, manifest: Manifest) -> (session: ArchivedSession, key: String)? {
        guard case .derived(let session, let key) = readable(folder: folder, directory: directory, manifest: manifest) else { return nil }
        return (session, key)
    }

    /// Whether the session's id has the shape the importer gives it: this device's, this
    /// source's, and 64 lower hex digits. An id of any other shape was written by an earlier
    /// release, before the importer gave ids a shape (a bare word, as the old fixtures carry).
    static func modernID(_ id: String, device: String, agent: AgentKind) -> Bool {
        let prefix = device + "/" + agent.rawValue + "/"
        guard id.hasPrefix(prefix) else { return false }
        let digest = id.dropFirst(prefix.count)
        return digest.count == 64 && digest.allSatisfy { $0.isHexDigit && $0.isASCII && !$0.isUppercase }
    }

    /// Whether an archive that reads may be built on by the very session this source is.
    /// Asked before any of its body, attachments or changes is reused, and for every folder
    /// naming alike: the sixth round asked it of the current naming only, so an archive of
    /// another session filed under an older release's name was built on as if it were the
    /// session's own.
    ///
    /// `identifier` and `origin` are what this source derives: the session's id from the
    /// device, the source and the client's session id as the scan read it, and the client's
    /// id after the redactor, exactly as `ImporterAdapter` derives both for the write. The
    /// archive must name the same source and carry the same origin. That alone is not enough
    /// when the redactor touched the id: its mark is the same for every session it changed,
    /// so two redacted sessions carry the same origin and are told apart only by their ids.
    /// So, then:
    /// - an id in the shape the importer gives must be the very id this source derives. A
    ///   modern archive under an older release's name is held to it as under its own name, so
    ///   an archive of another session moved into the folder is refused here too, whether the
    ///   redactor changed either id or neither (the id is hashed from the client's id as the
    ///   scan read it, before the redactor, so two redacted archives still carry two ids);
    /// - an id of any other shape cannot be derived again, so the origin and the source are
    ///   all the evidence there is, the same chain that lets the archive read at all. That
    ///   evidence holds only for an origin the redactor left alone: a redacted origin is one
    ///   mark shared by every session the redactor changed, and tells no two of them apart,
    ///   so a short-id archive that carries it cannot be confirmed and is refused.
    ///
    /// false means the write is refused: nothing of the archive is built on, the folder keeps
    /// its bytes, the cursor keeps the version it really published and says the session is to
    /// be read again, and the run reports the conflict.
    static func sameSession(_ archived: ArchivedSession, identifier: String, device: String, agent: AgentKind, origin: String) -> Bool {
        guard archived.source == agent, archived.originSessionID == origin else { return false }
        if modernID(archived.id, device: device, agent: agent) { return archived.id == identifier }
        return !origin.contains(Redactor.replacement)
    }

    /// What a run with no cursor for a session is to do about the folders already filed
    /// under this device and source for it.
    enum PriorFiling {
        /// One folder already holds this very session (vouched for by `sameSession`), and
        /// every file of its current version checked against the manifest: the run continues
        /// it there, under its name and from its version, instead of opening a second folder
        /// for the same session.
        case found(LoadedSession, folderName: String)
        /// One folder holds this very session (its body and identity read and vouch for it),
        /// but its current version is not complete: an attachment or a synced file is gone or
        /// does not hash to what the manifest says. The folder is where the session lives, so
        /// no second one is opened beside it; but nothing is written into it until it reads
        /// whole again, and the run says so and records the retry. The version read is the
        /// transcript alone (`loadTranscriptFirst`), for the identity only: its files are
        /// not verified and nothing of it is built on.
        case incomplete(LoadedSession, folderName: String)
        /// No folder under this device and source holds this session: a new one may be filed.
        case none
        /// A folder under the older naming holds a short-id archive whose origin is this
        /// source's client id without the source prefix an earlier release did not write (the
        /// old fixtures carry a bare word). That is what this session would look like had that
        /// release written it, but nothing proves it: a same-named file, or the prefix struck
        /// off, is no evidence (the seventh round's rule). So the folder is not written into,
        /// and no second folder is opened beside it either: the run refuses and says it
        /// cannot confirm the session. Named apart from `none` for exactly that.
        case unconfirmed(folderName: String)
        /// More than one folder vouches for this session. Nothing can be chosen between them
        /// safely, so nothing is written.
        case ambiguous
    }

    /// What one folder under the older naming shows of itself, read by the transcript alone:
    /// the pointer, the manifest and the body agree down to the client's session id, and the
    /// body is the session the manifest names. The optional files (attachments/, files/) are
    /// not read for it, so it says which session the folder holds and nothing about whether
    /// the folder is whole.
    struct PriorFolder {
        let folder: URL
        let loaded: LoadedSession
    }

    /// Every folder under this device and source that is filed under the older naming and
    /// reads by its transcript, with the session it holds. Read once for a whole run and
    /// asked for each source in turn, so the cost of reading the older folders is paid once
    /// per device and source and not once per source (`PriorFilings`).
    ///
    /// A folder that does not read even by its transcript is not vouched for by anything, so
    /// it is left out (it stays where it is, as ever). It does not stop the others from being
    /// read: one damaged folder is no reason to pass over the rest.
    static func priorFolders(agent: AgentKind, device: String, reader: ArchiveReader) -> [PriorFolder] {
        let parent = reader.layout.agentDirectory(deviceID: device, deviceName: "", agent: agent)
        guard (try? checked(parent, under: reader.layout.root)) != nil else { return [] }
        let folders = ((try? files.contentsOfDirectory(at: parent, includingPropertiesForKeys: nil)) ?? [])
            .filter { SessionFolderShape($0.lastPathComponent) == .legacy }.sorted { $0.lastPathComponent < $1.lastPathComponent }
        var out = [PriorFolder]()
        for folder in folders {
            // The transcript alone: enough to tell which session the folder holds, without
            // hashing every attachment of every older folder once per source.
            guard let loaded = try? reader.loadTranscriptFirst(sessionFolder: folder) else { continue }
            out.append(PriorFolder(folder: folder, loaded: loaded))
        }
        return out
    }

    /// The folders under the older naming of one device and source, as `priorFolders` reads
    /// them, for the whole of one run. Built at most once per device and source while the run
    /// needs it and dropped at the end of the run: the library may change under a long run
    /// (another Mac's archive arriving, a folder moved), so nothing here outlives the run.
    struct PriorFilings {
        private var byAgent: [AgentKind: [PriorFolder]] = [:]
        let device: String
        let reader: ArchiveReader

        init(device: String, reader: ArchiveReader) {
            self.device = device
            self.reader = reader
        }

        /// The answer for one source. `cancelled` is asked before each folder is read, and
        /// again before each is verified in full, so a cancelled run stops here at once and
        /// reports nothing it did not finish checking.
        mutating func filing(agent: AgentKind, identifier: String, origin: String, cancelled: () -> Bool = { false }) -> PriorFiling {
            let folders: [PriorFolder]
            if let read = byAgent[agent] {
                folders = read
            } else {
                folders = priorFolders(agent: agent, device: device, reader: reader)
                byAgent[agent] = folders
            }
            var found: (LoadedSession, String)?
            var incomplete: (LoadedSession, String)?
            var unconfirmed: String?
            for entry in folders {
                if cancelled() { return .none }
                let archived = entry.loaded.session
                if sameSession(archived, identifier: identifier, device: device, agent: agent, origin: origin) {
                    // The identity is vouched for. Before the folder is written into, the
                    // version is verified in full, attachments and synced files included,
                    // exactly as the cursor's own folder is verified before any write. A
                    // version that does not verify is this session's folder still, so it
                    // blocks a second folder from being opened; it is just not written into
                    // until it is whole. Two folders that both vouch for the session, whole
                    // or not, cannot be chosen between, and the answer is `ambiguous`.
                    if found != nil || incomplete != nil { return .ambiguous }
                    if cancelled() { return .none }
                    if let whole = try? reader.loadOriginal(sessionFolder: entry.folder) {
                        found = (whole, entry.folder.lastPathComponent)
                    } else {
                        incomplete = (entry.loaded, entry.folder.lastPathComponent)
                    }
                    continue
                }
                // Not vouched for. A short id of this source whose stored origin is this
                // source's client id less the prefix the importer writes today is what this
                // very session would have looked like under that release; it is a reason to
                // write nothing, not a reason to write there.
                let prefix = agent.rawValue.lowercased() + ":"
                if archived.source == agent, !modernID(archived.id, device: device, agent: agent), !origin.contains(Redactor.replacement),
                   origin.lowercased().hasPrefix(prefix), archived.originSessionID == String(origin.dropFirst(prefix.count)) {
                    unconfirmed = unconfirmed ?? entry.folder.lastPathComponent
                }
            }
            if let found { return .found(found.0, folderName: found.1) }
            if let incomplete { return .incomplete(incomplete.0, folderName: incomplete.1) }
            if let unconfirmed { return .unconfirmed(folderName: unconfirmed) }
            return .none
        }
    }

    /// The folder an earlier release filed this very session under, when the cursor that
    /// would name it is gone. The eighth round's review shows the split: without a cursor a
    /// run filed the session under the current naming while the earlier release's folder
    /// (the older naming, a short id) stayed beside it, so one session read as two.
    ///
    /// Only the older naming is looked at: a folder under the current naming is where this
    /// source's key files the session, so the caller has already asked for it by name and
    /// would have found it. Every folder under the older naming is read by its transcript and
    /// asked `sameSession`, exactly as the cursor's own folder is asked before any write;
    /// nothing is matched by name, by a prefix, or by a word alone. A folder whose identity
    /// is vouched for is then verified in full before it is `found`; one whose current version
    /// does not verify whole is `incomplete` (its identity stands, so no second folder is
    /// opened, but nothing is written into it). Two folders that both vouch for the session,
    /// whole or not, make the answer `ambiguous`: the run then refuses and says so, rather
    /// than pick one.
    ///
    /// One folder is neither vouched for nor passed over: a short-id archive of this source
    /// whose origin is this source's client id without the source prefix. It reads, and it
    /// is not confirmed, so the answer is `unconfirmed` and the run writes nothing, anywhere.
    ///
    /// Reads the older folders itself; a run that asks for more than one source asks
    /// `PriorFilings.filing` instead, which reads them once.
    static func priorFiling(agent: AgentKind, device: String, reader: ArchiveReader, identifier: String, origin: String) -> PriorFiling {
        var filings = PriorFilings(device: device, reader: reader)
        return filings.filing(agent: agent, identifier: identifier, origin: origin)
    }

    /// Whether a snapshot a caller already holds is still the session the manifest on disk
    /// names: the same version, session id, source, device and client's session id, and the
    /// snapshot's own version folder the one the manifest is read from. The manifest is
    /// checked against the disk on its own first (`readable`); this is the second half,
    /// against the caller.
    ///
    /// A snapshot taken before the folder was replaced whole (another session under the same
    /// device, source, version and attachment paths), or before the manifest's version was
    /// edited while the version folder and the pointer were left alone, does not match, and
    /// none of its files is offered from the manifest on disk now.
    static func matches(_ snapshot: LoadedSession, manifest: Manifest) -> Bool {
        let session = snapshot.session
        guard snapshot.version == manifest.version, manifest.version > 0,
              session.id == manifest.sessionID, session.source == manifest.source,
              session.originSessionID == manifest.originSessionID,
              snapshot.directory.lastPathComponent == String(format: "%08d", manifest.version) else { return false }
        // The modern id shape is held to a modern folder only. An earlier release filed a
        // session under its own name and wrote its body's id in whatever shape ids had then
        // (a bare word, as the old fixtures do); that archive is judged by the chain above,
        // which every release carries: version, session id, source, device and the client's
        // session id, all taken against the snapshot. Requiring the modern prefix of it
        // refused every such archive its files (the fifth review, blocking item 2). The
        // folder's own shape says which rule applies; it is read from the snapshot's version
        // directory, the folder the caller loaded.
        let shape = SessionFolderShape(snapshot.directory.deletingLastPathComponent().deletingLastPathComponent().lastPathComponent)
        guard shape == .modern else { return shape == .legacy }
        return session.id.hasPrefix(manifest.deviceID + "/" + manifest.source.rawValue + "/")
    }

    /// What a session folder is for the cleanup, which is the only caller: whether it may be
    /// cleaned and expired, and on what evidence.
    enum Finding {
        /// Filed by this release under the start of its own key, with a pointer, a manifest
        /// and a body that agree: the one folder shape whose name can be proven again.
        case owned(Owner)
        /// Filed under the name an earlier release used. It reads as ever, but its name
        /// cannot be proven again, so it authorises no deletion. Kept for good: nothing a
        /// later archive does makes the name provable.
        case legacyNaming
        /// Filed under the current naming, but the redactor changed the client's session id
        /// before the archive was written, so the name cannot be proven again. It reads as
        /// ever; it authorises no deletion, now or later. Kept for good.
        case redactedOrigin
        /// Not the session it says it is, or not where it belongs, or not readable as one.
        /// Left alone this time; a later archive that reads it completely may settle it.
        case unowned
    }

    static func examine(folder: URL, agent: AgentKind, device: String, reader: ArchiveReader) -> Finding {
        let expected = reader.layout.agentDirectory(deviceID: device, deviceName: "", agent: agent)
        let parent = folder.deletingLastPathComponent()
        if parent.path != expected.path {
            // Foundation can enumerate /var/... as /private/var/... . Accept only
            // this system alias, on the exact checked path, for the same directory.
            var left = stat(), right = stat()
            guard (parent.path.hasPrefix("/private/var/") && expected.path.hasPrefix("/var/"))
                    || (expected.path.hasPrefix("/private/var/") && parent.path.hasPrefix("/var/")),
                  let canonical = try? checked(parent, under: reader.layout.root),
                  canonical.path == expected.standardizedFileURL.path,
                  lstat(parent.path, &left) == 0, lstat(expected.path, &right) == 0,
                  left.st_mode & S_IFMT == S_IFDIR, right.st_mode & S_IFMT == S_IFDIR,
                  left.st_dev == right.st_dev, left.st_ino == right.st_ino else { return .unowned }
        }
        guard SessionFolderShape(folder.lastPathComponent) != .unknown else { return .unowned }
        guard let pointer = try? decode(Pointer.self, reader.read(folder.appendingPathComponent("current.json"))),
              pointer.retiredVersion == nil, (1...99999998).contains(pointer.version) else { return .unowned }
        let directory = folder.appendingPathComponent(String(format: "versions/%08d", pointer.version))
        guard let payload = try? reader.read(directory.appendingPathComponent("manifest.json")),
              SHA256Hex.hash(data: payload) == pointer.digest,
              let manifest = try? decode(Manifest.self, payload), manifest.version == pointer.version,
              manifest.deviceID == device, manifest.source == agent,
              let readable = readable(folder: folder, directory: directory, manifest: manifest)
        else { return .unowned }
        switch readable {
        case .derived(let session, let key):
            // In the current naming, the whole chain was taken again and the folder is where
            // this very session's key files it: the one folder shape that authorises a cleanup.
            guard SessionFolderShape(folder.lastPathComponent) == .modern else { return .legacyNaming }
            return .owned(Owner(pointer: pointer, manifest: manifest, session: session, key: key, directory: directory))
        case .redactedOrigin:
            // The current naming, but the client's id the name was hashed from was redacted
            // away before the archive was written. The folder reads; the name authorises no
            // deletion, and nothing a later pass does can make it provable.
            return .redactedOrigin
        }
    }

    /// nil when the folder is not owned for the cleanup: then the caller keeps it as it is.
    /// No error is reported for a folder that simply is not an archive; the caller says what
    /// it kept and why.
    static func establish(folder: URL, agent: AgentKind, device: String, reader: ArchiveReader) -> Owner? {
        if case .owned(let owner) = examine(folder: folder, agent: agent, device: device, reader: reader) { return owner }
        return nil
    }
}
