import Foundation
import ImporterKit


extension AgentSource {
    var archiveKind: AgentKind {
        switch self {
        case .workbuddy: return .workbuddy
        case .codex: return .codex
        case .doubao: return .doubao
        case .doubaoWork: return .doubaoWork
        }
    }

    /// The importer sources whose archive kind is `agent`, by their own names. A progress
    /// key is hashed with one of these, and the archive kinds are fewer than the sources.
    static func names(archivedAs agent: AgentKind) -> [String] {
        switch agent {
        case .workbuddy: return [AgentSource.workbuddy.rawValue]
        case .codex: return [AgentSource.codex.rawValue]
        case .doubao: return [AgentSource.doubao.rawValue]
        case .doubaoWork: return [AgentSource.doubaoWork.rawValue]
        }
    }
}

struct Conversion {
    var session: ArchivedSession
    var readableChanges: Set<String>
    var latestEligibleTime: Double?
    var hasFutureEvents = false
    var unknown = 0
    var outside = 0
}

enum ImporterAdapter {
    /// The session a conversion builds on, when the archive already holds this very session.
    ///
    /// The identity is taken from the source as the scan read it, never from the archive: the
    /// importer hashed the client's session id as it read it, and an archive is the session it
    /// says it is only when its source and origin are the ones this source derives and, when
    /// its id has the shape the importer gives, that id is the very one this source derives.
    /// An archive under this folder that is not that session (a folder filed by another
    /// source, moved here whole) is not built on: nothing of its body, attachments or changes
    /// is carried into the new version.
    ///
    /// An archive of this very session whose id was written by an earlier release, in a shape
    /// the importer no longer gives (a bare word), is built on all the same: that is the
    /// eighth round's blocking item. The seventh round made the write's identity check
    /// (`ArchiveOwnership.sameSession`) accept such an archive on its source and origin alone,
    /// but this filter still asked for id equality, so a short-id archive that had just been
    /// confirmed as the very session was started over from nothing: the events the scan
    /// skipped (outside the range, or rotated out of the source) had nothing to be retained
    /// from, and the new version, set as current, had lost them and their attachments. The
    /// two questions are now separate: whether the folder may be written is the coordinator's
    /// (it asks `sameSession` first, and this filter is asked only of an archive that
    /// passed), and whether its body is carried on is asked here by the same evidence.
    ///
    /// This filter is what the conversion builds on, and nothing more. It does not decide
    /// whether the folder may be written at all: nil here only says the body is not carried
    /// on, and a new version written into a folder that holds another session is still a
    /// cross-session write. That decision is the coordinator's, which asks
    /// `ArchiveOwnership.sameSession` of the archive before any conversion, and refuses the
    /// write there.
    static func continuable(_ previous: ArchivedSession?, identifier: String, device: String, agent: AgentKind, origin: String) -> ArchivedSession? {
        guard let previous, previous.source == agent, previous.originSessionID == origin else { return nil }
        // An id in the shape the importer gives must be the very id this source derives; one
        // of any other shape was written by an earlier release and cannot be derived again,
        // so the source and the origin are all the evidence there is (the same rule
        // `ArchiveOwnership.sameSession` applies for the write).
        if ArchiveOwnership.modernID(previous.id, device: device, agent: agent), previous.id != identifier { return nil }
        return previous
    }

    /// What tells two entries of one session apart when their ids cannot be trusted: the
    /// kind, the event time, the text and the phase the record was archived with. Hashable,
    /// so the entries an archive already holds are indexed by it once.
    struct RecordKey: Hashable {
        let role: MessageRole
        let sentAt: Date?
        let text: String
        let phase: String?
    }

    /// Whether an entry the archive already holds and an entry this scan just parsed are one
    /// record, told apart only by their ids. Ids are stable under one release, but an archive
    /// written by an earlier release, or a hand-built one, may carry an id the current rule
    /// does not give the same record (the eighth round's review shows a base library that
    /// repeats the first message when the scan re-derives its id).
    ///
    /// The phase is part of the comparison. The parser keeps a compaction summary, an interim
    /// update and a final answer apart however alike their wording (`SessionBuilder`), and
    /// merging them here again made the archived answer change from one rescan to the next
    /// (the eighth round's review). Attachments are not part of the comparison: the archived
    /// copy may hold a file the source no longer offers, and that is the copy the new version
    /// must keep; attachment ownership is resolved within the matched message.
    static func sameRecord(_ archived: Message, role: MessageRole, sentAt: Date?, text: String, phase: String?) -> Bool {
        archived.role == role && archived.sentAt == sentAt && archived.text == text && archived.phase == phase
    }

    /// The entries an archive already holds, indexed by what tells records apart when their
    /// ids cannot be trusted. Built once from the archive's own body, before this scan adds
    /// anything: a match is only ever an entry that was there before this scan, so two
    /// records this scan just parsed never stand in for one another, however alike.
    ///
    /// Each archived entry is offered once. When two parsed records both match one archived
    /// entry, the first takes it and the second is kept as a record of its own: an entry is
    /// never the same record as two others. An entry a parsed record found under its own id
    /// is taken out of the index as well (`claim`), so that a second parsed record with the
    /// same role, time, text and phase is not matched to the first one's own record.
    ///
    /// Only an entry whose id is not in the shape this release derives is indexed at all. The
    /// derived shape is the hash of the record's own id, so two entries of that shape with
    /// different ids are two records, whatever else they share: a record the source rotated
    /// out and a new one of the same role, time and text are both kept (the tenth round's
    /// review). An id of any other shape was written by an earlier release and cannot be
    /// derived again, which is the one evidence there is that the same record may be found
    /// under another id, so that is the only kind of entry a match across ids is offered for.
    struct CarriedRecords {
        /// Per record key, the ids of the entries filed under it, each at the position it was
        /// indexed at. An entry taken or claimed is cleared in place, never shifted out, so
        /// that a key many entries share (one wording at one time, recorded many times) costs
        /// no more than a key one entry has. The queue is a reference so that clearing one
        /// slot changes the queue in place: a value copy would be made of the whole queue
        /// on every take, which is the square of the size again for a key with many entries.
        private final class Queue {
            var ids: [String?] = []
            var head = 0
        }
        private var byRecord: [RecordKey: Queue] = [:]
        /// Per indexed id, where it sits: its key and position.
        private var slotOf: [String: (queue: Queue, position: Int)] = [:]
        private var remaining = 0

        init(_ messages: [Message]) {
            for message in messages {
                guard !ImporterAdapter.isDerivedID(message.id) else { continue }
                let key = RecordKey(role: message.role, sentAt: message.sentAt, text: message.text, phase: message.phase)
                let queue: Queue
                if let existing = byRecord[key] { queue = existing } else { queue = Queue(); byRecord[key] = queue }
                slotOf[message.id] = (queue, queue.ids.count)
                queue.ids.append(message.id)
                remaining += 1
            }
        }

        /// The archived entry this parsed record is the same record as, taken out of the
        /// index so no other parsed record can be matched to it: its id. nil when none is left.
        mutating func take(role: MessageRole, sentAt: Date?, text: String, phase: String?) -> String? {
            // An archive written wholly under derived ids offers nothing across ids, so the
            // key is not even built for it; nor when every entry has been taken already.
            guard remaining > 0 else { return nil }
            let key = RecordKey(role: role, sentAt: sentAt, text: text, phase: phase)
            guard let queue = byRecord[key], queue.head < queue.ids.count else { return nil }
            while queue.head < queue.ids.count, queue.ids[queue.head] == nil { queue.head += 1 }
            guard queue.head < queue.ids.count, let id = queue.ids[queue.head] else { return nil }
            queue.ids[queue.head] = nil
            slotOf[id] = nil
            remaining -= 1
            return id
        }

        /// Takes the archived entry under `id` out of the index: a parsed record found it
        /// under that very id, so it is that record and can be no other. Nothing happens when
        /// no entry under that id is left. The entry's key and position are looked up by id,
        /// so a claim costs the same whatever the archive holds (the ninth round's review
        /// found a scan over every record key on each claim, which made a rescan of a large
        /// session grow with the square of its size).
        mutating func claim(_ id: String) {
            guard remaining > 0, let slot = slotOf[id] else { return }
            slot.queue.ids[slot.position] = nil
            slotOf[id] = nil
            remaining -= 1
        }
    }

    /// Whether an id has the shape this release derives for every record it writes: the
    /// 64 lowercase hex digits of a SHA-256. An id of any other shape was written by an
    /// earlier release.
    static func isDerivedID(_ id: String) -> Bool {
        id.count == 64 && id.allSatisfy { $0.isHexDigit && $0.isASCII && !$0.isUppercase }
    }

    /// The bytes an archived attachment is stored under, as its stored name vouches for them:
    /// the archive files a copy under the hash of its own bytes (`ArchiveWriter`), so the
    /// name is a byte identity when it has that shape, and nothing when it does not.
    static func storedDigest(_ archived: AttachmentRef) -> String? {
        guard let path = archived.archivedRelativePath else { return nil }
        let name = (path as NSString).lastPathComponent
        let parts = name.split(separator: ".", maxSplits: 1, omittingEmptySubsequences: false)
        guard parts.count == 2, parts[0].count == 64, parts[0].allSatisfy({ $0.isHexDigit && $0.isASCII && !$0.isUppercase }) else { return nil }
        return String(parts[0])
    }

    /// A historical version belongs to one reference, even when several share a file.
    static func keptID(_ attachmentID: String, digest: String) -> String {
        SHA256Hex.hash(string: attachmentID + "/kept/" + digest)
    }

    private struct Slot {
        let id: String
        let name: String
        let offered: String?
    }

    /// Preserve the reader's local approval action without opening a file
    /// whose digest was refused. No source path is serialized.
    private static func pendingAvailability(_ ref: AttachmentRef, access: AttachmentAccess) -> AttachmentRef.AttachmentAvailability {
        guard !ref.needsConfirmation, !Redactor.isSensitiveAttachmentName(ref.name) else { return .sensitivePending }
        guard let path = ref.sourcePath else { return ref.availability == .tooLarge ? .tooLarge : .missing }
        guard path.hasPrefix("/"), !path.contains("\0"), !Redactor.isSensitivePath(path) else { return .sensitivePending }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        guard [".workbuddy/blobs", ".workbuddy/clipboard-images", ".codex/attachments"].contains(where: {
            url.path.hasPrefix(access.home.appendingPathComponent($0).path + "/")
        }), url.resolvingSymlinksInPath().path == url.path else { return .sensitivePending }
        if let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > 50 * 1024 * 1024 { return .tooLarge }
        return .missing
    }

    /// Only the first scan may register missing positions. A name change,
    /// disappearance or collision revokes eligibility, never confers it.
    private static func resolve(_ refs: inout [AttachmentRef], slots: [Slot],
                                pending: inout [String: String]?) {
        let first = pending == nil && !refs.contains { isDerivedID($0.id) }
        guard first || pending?.isEmpty == false else { return }
        let legacy = refs.filter { !isDerivedID($0.id) }
        let copies = Dictionary(grouping: legacy, by: storedDigest)
        let offers = Dictionary(grouping: slots, by: { $0.offered })
        let oldNames = Dictionary(grouping: legacy, by: { $0.name })
        let names = Dictionary(grouping: slots, by: { $0.name })
        var eligible = [String: String]()
        for slot in slots where names[slot.name]?.count == 1 {
            guard first || pending?[slot.id] == slot.name else { continue }
            guard let digest = slot.offered, offers[digest]?.count == 1,
                  let group = copies[digest], group.count == 1, let old = group.first,
                  oldNames[old.name]?.count == 1 else {
                if slot.offered == nil || !first { eligible[slot.id] = slot.name }
                continue
            }
            // If different bytes came back first, archived() must still
            // rotate that current version. Reuse its normal kept-ID path.
            guard let i = refs.firstIndex(where: { $0.id == old.id }) else { continue }
            let returning = keptID(slot.id, digest: digest)
            guard !refs.contains(where: { $0.id == returning }) else { continue }
            refs[i].name = slot.name
            refs[i].id = refs.contains(where: { $0.id == slot.id }) ? returning : slot.id
        }
        pending = refs.contains(where: { !isDerivedID($0.id) }) ? eligible : nil
    }

    /// Consume only this slot's current reference and its own returning version.
    private static func archived(slot: Slot, inherited: inout [AttachmentRef]) -> AttachmentRef? {
        let index = inherited.firstIndex { $0.id == slot.id }
        let current = index.map { inherited.remove(at: $0) }
        guard current?.archivedRelativePath != nil || !inherited.isEmpty,
              let digest = slot.offered else { return current }
        if var old = current, old.archivedRelativePath != nil {
            guard let previous = storedDigest(old), previous != digest else { return old }
            old.id = keptID(slot.id, digest: previous)
            if !inherited.contains(where: { $0.id == old.id }) { inherited.append(old) }
        }
        let returning = keptID(slot.id, digest: digest)
        if let i = inherited.firstIndex(where: { $0.id == returning && storedDigest($0) == digest }) {
            var copy = inherited.remove(at: i)
            copy.id = slot.id
            return copy
        }
        return current?.archivedRelativePath == nil ? current : nil
    }

    /// What the writer is allowed to read an attachment's bytes from: the home the permitted
    /// source folders are under, and the byte digests the user approved. The same two things
    /// `ArchiveWriter` holds, so that a record is matched to a stored copy by bytes the
    /// writer would in fact have stored, and by no others.
    struct AttachmentAccess {
        let enabled: Bool
        let home: URL
        let approvals: Set<String>
    }

    /// The bytes a parsed attachment offers right now, hashed: inline bytes when the record
    /// carries them, else the file it names when the writer would be allowed to read it.
    /// The conditions are the writer's own (`ArchiveWriter.materialize`), asked before any
    /// byte is read: the attachment switch, the record's own safety flag, the sensitive-name
    /// rule, the permitted source folders, a plain regular file of a permitted size under
    /// the approved path, and for any other path the user's approval of these very bytes.
    /// nil when the bytes cannot be had or may not be read: the record is then matched by
    /// nothing. A file outside the permitted folders is opened only under the path approval
    /// the writer would also require, so no file is read that the writer would not have read.
    static func offeredDigest(_ item: Attachment, attachmentID: String, access: AttachmentAccess) -> String? {
        if let embedded = item.embeddedData { return SHA256Hex.hash(data: embedded) }
        guard access.enabled, item.availability != .unsafe, !Redactor.isSensitiveAttachmentName(item.name),
              let path = item.sourcePath else { return nil }
        guard path.hasPrefix("/"), !path.contains("\0"),
              URL(fileURLWithPath: path).standardizedFileURL.pathComponents.contains("..") == false,
              Redactor.isSensitivePath(path) == false else { return nil }
        let url = URL(fileURLWithPath: path).standardizedFileURL
        let permitted = [".workbuddy/blobs", ".workbuddy/clipboard-images", ".codex/attachments"].contains {
            url.path.hasPrefix(access.home.appendingPathComponent($0).path + "/")
        }
        let userSelected = access.approvals.contains(SHA256Hex.hash(string: attachmentID + url.path))
        // Asked before any byte is read, as the writer asks it (`ArchiveWriter.materialize`):
        // a file outside the permitted folders that the user did not select is not opened at
        // all. The tenth round's review found the bytes read first and refused after, so a
        // file the writer would never have read was read here.
        // External files require both grants before opening. Revalidate the
        // actual bytes below because the selected file may have changed.
        if !permitted {
            guard userSelected, access.approvals.contains(where: {
                $0.hasSuffix(attachmentID) && isDerivedID(String($0.dropLast(attachmentID.count)))
            }) else { return nil }
        }
        guard url.resolvingSymlinksInPath().path == url.path,
              let props = try? url.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey]),
              props.isRegularFile == true, (props.fileSize ?? Int.max) <= 50 * 1024 * 1024,
              let bytes = try? Data(contentsOf: url) else { return nil }
        let digest = SHA256Hex.hash(data: bytes)
        guard permitted || access.approvals.contains(digest + attachmentID) else { return nil }
        return digest
    }

    static func convert(_ parsed: ParsedSession, snapshot: SourceSnapshot, previous: ArchivedSession?,
                        device: DeviceIdentity, range: HistoryRange, now: Date, attachments: Bool,
                        fileSync: FileSyncOptions = .none, rolling: Bool = false,
                        attachmentHome: URL? = nil, approvals: Set<String> = []) -> Conversion {
        let earliest = range.earliestDate(at: now)
        let agent: AgentKind = parsed.source.archiveKind
        let identifier = ArchiveIdentity.sessionID(device: device.id, agent: agent, clientSessionID: snapshot.sessionID)
        let origin = Redactor.redact(snapshot.sessionID).text
        let access = AttachmentAccess(enabled: attachments, home: attachmentHome ?? URL(fileURLWithPath: "/"), approvals: approvals)
        // The new session is this source's own, from its identity up. `previous` is now either
        // an archive of this very session or nil (`continuable`), never an archive that names
        // another session, so what is built on below can only be the one this source derives.
        let previous = continuable(previous, identifier: identifier, device: device.id, agent: agent, origin: origin)
        var session = previous ?? ArchivedSession(id: identifier, source: agent, originSessionID: origin, title: "")
        // The identity is always the one this source derives now. An archive written by an
        // earlier release under a short id keeps its body, attachments and changes; its id is
        // upgraded to the derived one, so the new version reads back under the identity the
        // reader, the cleanup and the cursor all derive from this source.
        session.id = identifier
        session.originSessionID = origin
        // Source references are transient, never inherited from a snapshot.
        var messages = Dictionary(session.messages.map { message in
            var retained = message
            for index in retained.attachments.indices {
                retained.attachments[index].sourcePath = nil
                retained.attachments[index].embeddedData = nil
            }
            return (message.id, retained)
        }, uniquingKeysWith: { _, next in next })
        var tools = Dictionary(session.toolCalls.map { ($0.id, $0) }, uniquingKeysWith: { _, next in next })
        var changes = Dictionary(session.fileChanges.map { ($0.id, $0) }, uniquingKeysWith: { _, next in next })
        // The entries the archive already held, by what tells records apart when their ids
        // cannot be trusted. Only these are ever matched across ids: an entry this scan adds
        // is not in the index, so two records this scan parsed never stand in for one another,
        // however alike their role, time, text and phase. With no archive to carry on there is
        // nothing to match against, and nothing is indexed or looked up at all.
        var carried = CarriedRecords(previous?.messages ?? [])
        // Reserve every archived entry this scan finds again under its own stable id, for the
        // whole batch at once, before any record is matched across ids. The tenth round's
        // review found the order mattering: with m1 archived and a second record m2 of the
        // same role, time and text parsed ahead of it (a record inserted before it in the
        // source), m2 took m1's entry across ids on the way to finding m1 under its own id
        // later in the batch, and m1, matched as it was, was still retired as superseded.
        // An entry that the scan derives the id of is that record and no other, so it is
        // taken out of the index first; what is left to match across ids is only what the
        // stable ids did not account for, which is what a migration may vouch for.
        // The reservation is by id only, so it is made for every parsed message whatever its
        // range: an entry outside the range is not written this scan, and keeps its place.
        // The key each message is reserved under is the one the loop below derives for it, so
        // it is kept in the order the messages are parsed in and used again there, and no
        // message is hashed twice. With no archive to carry on nothing is indexed, so nothing
        // is reserved and nothing is hashed ahead.
        var reservedKeys = [String]()
        if previous != nil {
            for event in parsed.events {
                guard case .message = event else { continue }
                let key = SHA256Hex.hash(string: event.id)
                carried.claim(key)
                reservedKeys.append(key)
            }
        }
        var reservedIndex = 0
        var readableChanges = Set<String>()
        // Markers persist as plain strings, so keep their event time alongside the id for ordering.
        var markerTimes = [String: Date]()
        var order = [String]()
        var seen = Set<String>()
        // Entries the archive held that this scan found again under another id: dropped from
        // the carried-on body so the record appears once, under the id this scan derives.
        var superseded = Set<String>()
        var unknown = 0
        var outside = 0
        var latestEligibleTime: Double?
        var hasFutureEvents = false
        var count = 0
        var model: String?
        func clean(_ raw: String) -> String {
            let result = Redactor.redact(raw)
            count += result.redactionCount
            return result.text
        }
        func remember(_ key: String) {
            if seen.insert(key).inserted { order.append(key) }
        }
        for event in parsed.events {
            let key: String
            if case .message = event, reservedIndex < reservedKeys.count {
                key = reservedKeys[reservedIndex]
                reservedIndex += 1
            } else {
                key = SHA256Hex.hash(string: event.id)
            }
            guard let date = event.eventDate else { unknown += 1; continue }
            if date > now { hasFutureEvents = true; outside += 1; continue }
            guard date >= earliest else { outside += 1; continue }
            switch event {
            case .message(let message):
                let raw = message.role == .user ? TranscriptVisibility.userText(message.text) : message.text
                if raw.isEmpty && message.attachments.isEmpty { continue }
                // Reserve stable messages before migration. A legacy record can
                // supply attachments to just one message in the current batch.
                let role: MessageRole = message.role == .user ? .user : .assistant
                let text = clean(raw)
                var pending: [String: String]?
                var inherited = [AttachmentRef]()
                if let own = messages[key] {
                    carried.claim(key)
                    inherited = own.attachments
                    pending = own.pendingLegacySlots
                } else if let oldID = carried.take(role: role, sentAt: date, text: text, phase: message.phase?.rawValue), let old = messages[oldID] {
                    superseded.insert(oldID)
                    inherited = old.attachments
                    pending = old.pendingLegacySlots
                }
                var occurrences = [String: Int]()
                let slots = message.attachments.map { item in
                    // Extra images and content may both start at index zero.
                    let occurrence = occurrences[item.id, default: 0]
                    occurrences[item.id] = occurrence + 1
                    let suffix = occurrence == 0 ? "" : "/occurrence/\(occurrence)"
                    let id = SHA256Hex.hash(string: key + item.id + suffix)
                    // Use one authorized observation for adoption and version selection.
                    let offered = inherited.isEmpty ? nil : offeredDigest(item, attachmentID: id, access: access)
                    return Slot(id: id, name: clean(LibraryLayout.safeFileName(item.name)), offered: offered)
                }
                if !inherited.isEmpty { resolve(&inherited, slots: slots, pending: &pending) }
                var refs = [AttachmentRef]()
                for (item, slot) in zip(message.attachments, slots) {
                    let attachmentID = slot.id
                    let resolved = category(for: item, fileSync: fileSync)
                    let safeName = slot.name
                    var previous = archived(slot: slot, inherited: &inherited)
                    previous?.name = safeName
                    if rolling, resolved == nil, previous?.category != nil,
                       let kind = category(for: item, fileSync: FileSyncOptions(input: true, output: true)) {
                        if var old = previous, old.archivedRelativePath != nil {
                            old.category = kind
                            refs.append(old) // Keep history unless cleanup is separately authorized.
                            continue
                        }
                        // A copy that cleanup already discarded keeps its record as written:
                        // rebuilding it here drops the stored mime and size, so the next rescan
                        // would publish a new version for a session whose source did not change.
                        if let previous, previous.syncStatus == "disabled" { refs.append(previous); continue }
                        refs.append(AttachmentRef(id: attachmentID, name: safeName,
                                                  kind: item.kind.rawValue, availability: .missing, category: kind, syncStatus: "disabled"))
                        continue
                    }
                    let unsafe = !attachments || item.availability == .unsafe
                    // Classification describes the stored copy. It grants no read access.
                    if var existing = previous, existing.archivedRelativePath != nil {
                        existing.category = resolved ?? existing.category
                        existing.syncStatus = existing.category == nil ? nil : "synced"
                        refs.append(existing)
                        continue
                    }
                    // Do not retry a pending classified file via the legacy reader.
                    if let previous, previous.category != nil, resolved == nil {
                        refs.append(previous)
                        continue
                    }
                    // An unsafe or disabled attachment keeps its category so the reader can say
                    // "input file, pending" instead of a nameless unconfirmed item. It is still
                    // never copied: needsConfirmation stays true and no source path is kept.
                    refs.append(AttachmentRef(id: attachmentID, name: safeName,
                                              kind: item.kind.rawValue, mime: item.mime.map(clean), size: item.size,
                                              sourcePath: unsafe ? nil : item.sourcePath, embeddedData: unsafe ? nil : item.embeddedData,
                                              availability: unsafe ? .sensitivePending : availability(from: item.availability),
                                              needsConfirmation: unsafe,
                                              category: resolved, syncStatus: unsafe && resolved != nil ? "pending" : nil))
                }
                // A file the archive holds that this scan did not see again (its reference is
                // gone from the source, or the source was rotated) keeps its verified copy
                // under the record it belonged to.
                // Multiple slots retain positional placeholders. For a single
                // unresolved slot, persist only display metadata outside the
                // archive link collection. Never serialize source bytes or paths.
                var pendingSource: AttachmentRef?
                if refs.count == 1, let slot = slots.first, slot.offered == nil,
                   pending?[slot.id] != nil, refs[0].archivedRelativePath == nil,
                   refs[0].category == nil, refs[0].embeddedData == nil {
                    var missing = refs.removeFirst()
                    missing.availability = pendingAvailability(missing, access: access)
                    missing.sourcePath = nil
                    pendingSource = missing
                }
                refs += inherited
                count += message.redactionCount
                var converted = Message(id: key, role: message.role == .user ? .user : .assistant, sentAt: date,
                                        text: text, attachments: refs, phase: message.phase?.rawValue)
                converted.pendingLegacySlots = pending
                converted.pendingSource = pendingSource
                messages[key] = converted
                remember(key)
            case .toolCall(let call):
                let finished = call.completedAt.map { $0 >= earliest && $0 <= now } ?? false
                let started = call.startedAt.map { $0 >= earliest && $0 <= now } ?? false
                let name = clean(call.name)
                if name.lowercased().contains("reasoning") { continue }
                count += call.redactionCount
                tools[key] = ToolCall(id: key, callID: SHA256Hex.hash(string: call.callID ?? call.id), name: name,
                                      arguments: started ? call.arguments.map(clean) : nil,
                                      output: finished ? (call.outputText ?? call.output).map(clean) : nil,
                                      status: finished ? status(from: call.status) : .pending, startedAt: started ? date : nil,
                                      completedAt: finished ? call.completedAt : nil)
                remember(key)
            case .fileChange(let change):
                let sensitive = Redactor.isSensitivePath(change.path)
                let eligible = !sensitive && ["add", "update"].contains(change.kind.rawValue)
                let old = changes[key]
                readableChanges.remove(key)
                if eligible && fileSync.output { readableChanges.insert(key) }
                changes[key] = FileChange(id: key, path: sensitive ? "[敏感文件]" : clean(change.path),
                                          kind: change.kind.rawValue, diff: sensitive ? nil : change.diff.map(clean),
                                          content: sensitive ? nil : change.content.map(clean), changedAt: date,
                                          // Only add/update can be a readable artifact. move/delete never get a path.
                                          artifactStatus: fileSync.output && eligible ? "pending" : nil)
                if eligible && !fileSync.output, var old,
                   old.artifactStatus == "synced" || old.artifactStatus == nil {
                    let path = old.artifactPath
                    old.artifactPath = nil
                    old.artifactStatus = nil
                    // Match the complete event before carrying a prior copy into this scan.
                    if old == changes[key] { changes[key]?.artifactPath = path }
                }
                remember(key)
            case .modelChanged(let value, _): model = clean(value)
            case .usage(let usage):
                if outside == 0 && unknown == 0 { session.usage = SessionUsage(usage) }
            case .turnMarker(let kind, _):
                let marker = clean(kind)
                let token = SHA256Hex.hash(string: marker + String(date.timeIntervalSince1970))
                session.markers[token] = marker
                markerTimes[token] = date
                remember(token)
            case .titleChanged: break
            }
            switch event {
            case .message, .toolCall, .fileChange:
                latestEligibleTime = max(latestEligibleTime ?? date.timeIntervalSince1970, date.timeIntervalSince1970)
            default: break
            }
        }
        // An entry the archive held that this scan found again under another id gave up its
        // place to the re-derived one (`superseded`); it is not retained beside it.
        for id in superseded {
            messages.removeValue(forKey: id)
        }
        let retained = session.order.filter { !seen.contains($0) && !superseded.contains($0) }
        // Retained entries come from an earlier archive, which may have been written under a
        // different range. Appending them ahead of this run's events scrambles the timeline
        // whenever the range is widened or narrowed, and the fallback title follows whichever
        // message ends up first. Order by event time instead. A retained entry that this run did
        // not see again has no time to compare, so it keeps its place relative to its neighbours.
        let eventTime: (String) -> Date? = { key in
            if let message = messages[key] { return message.sentAt }
            if let tool = tools[key] { return tool.startedAt ?? tool.completedAt }
            if let change = changes[key] { return change.changedAt }
            return markerTimes[key]
        }
        session.order = (retained + order).sorted { left, right in
            guard let first = eventTime(left), let second = eventTime(right) else { return false }
            return first < second
        }
        session.messages = session.order.compactMap { messages[$0] }
        session.toolCalls = session.order.compactMap { tools[$0] }
        session.fileChanges = session.order.compactMap { changes[$0] }
        // A later move/delete ends the earlier event's authority over that path, even
        // when a different regular file has since appeared there.
        var retiredPaths = Set<String>()
        for index in session.fileChanges.indices.reversed() {
            let change = session.fileChanges[index]
            if change.kind == "move" || change.kind == "delete" {
                retiredPaths.insert(change.path)
            } else if retiredPaths.contains(change.path), readableChanges.remove(change.id) != nil {
                let old = previous?.fileChanges.first { $0.id == change.id && $0.path == change.path && $0.kind == change.kind }
                session.fileChanges[index].artifactPath = old?.artifactPath
                session.fileChanges[index].artifactStatus = old?.artifactStatus
            }
        }
        let dates = session.messages.compactMap(\.sentAt) + session.toolCalls.compactMap { $0.startedAt ?? $0.completedAt } + session.fileChanges.compactMap(\.changedAt)
        session.createdAt = dates.min()
        session.updatedAt = dates.max()
        session.lastMessageAt = session.messages.compactMap(\.sentAt).max() ?? session.updatedAt
        let contextSafe = outside == 0 && unknown == 0 && (parsed.createdAt ?? snapshot.createdAt).map { $0 >= earliest && $0 <= now } == true
        let fallback = session.messages.first(where: { $0.role == .user })?.text ?? session.messages.first?.text ?? "工具记录"
        session.title = String((contextSafe ? parsed.title.map(clean) ?? fallback : fallback).replacingOccurrences(of: "\n", with: " ").prefix(100))
        if contextSafe {
            session.projectName = parsed.projectName.map(clean)
            session.originProjectPath = parsed.projectPath.map(clean)
            session.parentSessionID = parsed.parentSessionID.map(clean)
            session.model = parsed.model.map(clean)
        } else { session.usage = nil }
        if let model { session.model = model }
        session.completeness = parsed.completeness == .complete ? .complete : .partial
        session.redactionCount = max(count, previous?.redactionCount ?? 0)
        session.issues = parsed.warnings.prefix(100).map { ImportIssue(line: $0.line, reason: "原始记录异常，已跳过") }
        return Conversion(session: session, readableChanges: readableChanges, latestEligibleTime: latestEligibleTime, hasFutureEvents: hasFutureEvents,
                          unknown: unknown, outside: outside)
    }

    private static func availability(from value: AttachmentAvailability) -> AttachmentRef.AttachmentAvailability {
        switch value {
        case .present: return .archived
        case .missing: return .missing
        case .tooLarge: return .tooLarge
        case .unsafe: return .sensitivePending
        case .embedded: return .embedded
        }
    }

    /// Classifies an attachment for opt-in file sync. Returns nil whenever the category was
    /// not opted in or the source did not record a reliable origin, so the item keeps the
    /// plain-attachment behaviour instead of being guessed.
    private static func category(for item: Attachment, fileSync: FileSyncOptions) -> String? {
        guard fileSync.isEnabled, let origin = item.origin else { return nil }
        switch origin {
        case .userMessage: return fileSync.input ? "input" : nil
        case .presented: return fileSync.output ? "output" : nil
        case .assistantMessage: return nil
        }
    }

    private static func status(from value: ToolCallStatus) -> SyncCore.ToolCall.ToolStatus {
        switch value {
        case .pending: return .pending
        case .success: return .success
        case .error: return .error
        case .unknown: return .unknown
        }
    }
}

extension SessionUsage {
    init(_ usage: Usage) {
        self.init(
            inputTokens: usage.inputTokens,
            outputTokens: usage.outputTokens,
            cachedTokens: usage.cachedTokens,
            reasoningTokens: usage.reasoningTokens,
            totalTokens: usage.totalTokens,
            contextWindow: usage.contextWindow
        )
    }
}
