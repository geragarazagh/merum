// Notes through iCloud: CloudKit's private database, zone «Notes», one record «Note» per note (recordName = the note's
// id). Plain CloudKit operations, not CKSyncEngine, which needs macOS 14.
//
// - Local first: every edit is on disk here before it goes anywhere; with no account or no network nothing changes for
//   the person, and the queue (which notes changed, which were deleted) waits in sync.json until it can go.
// - Up: a note's text and fields go a moment after an edit (1.5 s, and so on while typing goes on; a text over half a
//   megabyte, which travels as a file each time, 5 s after the last key, once a minute at the most rarely), deletes
//   likewise. Down: a silent push on the zone, and a fetch at launch and whenever the
//   window is shown or the app comes forward (`fetchNow`), with the zone's change token kept between runs.
// - Applying: a change from another device replaces only what differs (common start and end kept), so the caret and
//   scroll of the open note stay; that note's text steps leave the undo history.
// - Conflicts never lose text: a note changed here and elsewhere since the last sync is merged three ways against the
//   text as last synced (Base/<id>.txt while it matters). Fields other than the text, each on its own (a rename there
//   and a pin here both stay): the side that did not change one takes the other's. A note deleted on one device and edited on the other stays, with the edits.
// - Errors: an expired token fetches everything again; a missing zone (deleted from iCloud settings) is made again and
//   every note goes up again; rate limits wait the time CloudKit names, whatever happens meanwhile; no network is
//   tried again after 10 s and then up to 5 minutes apart; with iCloud full only deletes go for ten minutes; a batch too large is halved; another iCloud account signed in starts over against that account, the notes here
//   staying and going up to it.
//
// Everything CloudKit-specific sits behind `CloudDatabase`, so the logic runs in tests against an in-memory server.
import CloudKit
import Foundation
#if os(macOS)
import AppKit
import Security
#else
import UIKit
#endif

// MARK: the seam

/// A note as a record: fields, text and CloudKit's own system fields (opaque `meta`, with `tag` its change tag).
struct CloudNote {
    var id: UUID
    var title: String
    var created: Date
    var modified: Date
    var position: Double
    var renamed: Bool
    /// Records made before pinning existed have no field: unpinned.
    var pinned = false
    /// Going up: nil leaves the text on the server as it is (only fields changed). Coming down: nil when the text's
    /// file did not come with the record (then the record is fetched again on its own).
    var text: NSString?
    var meta: Data?
    var tag: String?
}

enum CloudError: Error, Equatable {
    case tokenExpired
    case zoneNotFound
    case notAuthenticated
    case quotaExceeded
    case limitExceeded
    /// Try again after so many seconds (rate limits, busy zone, unavailable service, network).
    case retryAfter(Double)
    /// No network, or the answer was lost, and CloudKit names no time.
    case network
    case other(String)
}

enum CloudAccount: Equatable {
    case available(userID: String)
    case none
    /// Restricted, temporarily unavailable or not determined: wait for the account to change.
    case unavailable
}

struct ZoneChanges {
    var changed: [CloudNote] = []
    var deleted: [UUID] = []
    /// Changed records that did not come (an error of their own): fetched again by themselves.
    var unread: [UUID] = []
    var token: Data?
    var more = false
}

enum SaveOutcome {
    case saved(meta: Data?, tag: String?)
    /// The server has a newer version (serverRecordChanged).
    case conflict(server: CloudNote)
    /// The record is gone from the server (unknownItem) though this device had its system fields.
    case gone
    case failed(CloudError)
}

protocol CloudDatabase: AnyObject {
    func account() async -> CloudAccount
    func ensureZone() async throws
    func ensureSubscription() async throws
    func fetchChanges(since token: Data?) async throws -> ZoneChanges
    /// The current records for these ids; an id with no record is absent from `notes`, one whose record could not be
    /// read just now is in `unread`: that is not «gone».
    func fetch(_ ids: [UUID]) async throws -> (notes: [UUID: CloudNote], unread: Set<UUID>)
    /// Only their change tags: a big note's text does not travel for a comparison.
    func fetchTags(_ ids: [UUID]) async throws -> (tags: [UUID: String?], unread: Set<UUID>)
    func modify(save: [CloudNote], delete: [UUID]) async throws -> (saved: [UUID: SaveOutcome], deleted: [UUID: CloudError?])
}

enum PushOutcome: Equatable {
    case newData
    case noData
    case failed
}

// MARK: the engine

/// The fields of a note beside its text (the name with «renamed»).
struct Fields: OptionSet {
    let rawValue: Int
    static let title = Fields(rawValue: 1), pinned = Fields(rawValue: 2), position = Fields(rawValue: 4)
    static let all: Fields = [.title, .pinned, .position]
}

@MainActor final class Sync: SyncPersisting {
    let library: Library
    let db: CloudDatabase

    /// Seconds from an edit to its upload: a small text goes almost at once; a big one (a file each time) waits for
    /// a pause in typing.
    var delay: Double = 1.5
    var bigDelay: Double = 5
    /// Bytes of UTF-8 under which a text travels inside the record (a record holds at most 1 MB); above, as a file.
    nonisolated static let inlineLimit = 500_000

    // Kept in sync.json.
    private var token: Data?
    private var metas: [UUID: Data] = [:]
    private var tags: [UUID: String] = [:]
    private var dirtyText: Set<UUID> = []
    /// Which fields wait to go up, a mark for each: a pin here must not send an old name over a rename made elsewhere.
    private var dirtyFields: [UUID: Fields] = [:]
    private var deletes: Set<UUID> = []
    private var zoneReady = false
    private var subscribed = false
    private var userID: String?
    /// The text as last synced, for notes with edits not yet up (Base/<id>.txt).
    private var bases: [UUID: NSString] = [:]

    /// Records whose text has not come down yet. In sync.json too: the token past them is.
    private var missing: Set<UUID> = []
    /// Notes here that iCloud says are deleted, whose record could not be asked for: they go if it is truly gone.
    private var unsure: Set<UUID> = []
    /// Ids that went up as new records with no answer yet (it may have been lost): iCloud may hold them.
    private var sentNew: Set<UUID> = []

    // In memory only.
    private var edits: [UUID: Int] = [:]
    private var fieldEdits: [UUID: Int] = [:]
    /// The same for deletes; an undo ends with the app, and so does the need to know.
    private var sentDeletes: Set<UUID> = []
    /// Big notes being typed in: the first and the last key since their text last went.
    private var typing: [UUID: (first: Date, last: Date)] = [:]
    /// The longest a big note waits for a pause in typing.
    var bigDelayMost: Double = 60
    /// No pass before this: CloudKit named the time.
    private var holdUntil: Date?
    /// iCloud is full: only deletes go up before this (they make room).
    private var fullUntil: Date?
    /// Said until something has gone up again (Library.trouble).
    private(set) var trouble: String? { didSet { if trouble != oldValue { library.post(.trouble) } } }
    private var accountNotices = 0
    private var running = false
    private var again = false
    private var fetchWanted = true
    private var remoteChanges = 0
    private var waiters: [Int: CheckedContinuation<CloudError?, Never>] = [:]
    private var lastWaiter = 0
    private var timer: Task<Void, Never>?
    private var timerDue: Date?
    private var backoff: Double = 0
    private var paused = false   // no account: waits for one
    private var observer: NSObjectProtocol?

    /// Fired after each run, for tests and for the UI if it ever wants it: nil when everything went, else the error
    /// that stopped the run.
    var onRunEnded: ((CloudError?) -> Void)?

    init(library: Library, database: CloudDatabase) {
        self.library = library
        db = database
    }

    /// Starts syncing: loads the state, hooks into the library and runs once (fetch, then upload what waits).
    /// Sync talks to iCloud only for the real notes folder (Store.defaultDirectory). A copy started on another folder
    /// (a test run on a scratch folder) would fetch the person's notes into it and send its test deletions back to
    /// every device; it syncs only when this is set on purpose.
    var anyFolder = false

    /// Whether `start` found a folder it may sync.
    private(set) var started = false

    func start() {
        if let dir = library.store?.dir, !anyFolder,
           dir.standardizedFileURL.resolvingSymlinksInPath() != Store.defaultDirectory.standardizedFileURL.resolvingSymlinksInPath() {
            return
        }
        started = true
        library.sync = self
        library.store?.syncSource = self
        if let store = library.store {
            let (state, bases) = store.loadSync()
            if let state { restore(state) }
            self.bases = bases
            missing.formUnion(store.missingText)
            // A text that is not here is not one the person emptied: nothing of it goes up, it is fetched.
            for id in store.missingText where metas[id] != nil { dirtyText.remove(id); dropBase(id) }
            // A list that had to be made anew has stand-in names: the real ones are fetched, never overwritten.
            let unnamed = Set(store.unnamed)
            if unnamed.contains(where: { metas[$0] != nil }) { token = nil }
            for id in unnamed { dirtyFields[id] = nil }
            for n in library.notes where unnamed.contains(n.id) && metas[n.id] == nil { dirtyText.insert(n.id) }
        }
        for n in library.notes {
            // A base beside another text is an edit that never went, even if the app was killed before sync.json said so.
            guard let b = bases[n.id] else { continue }
            if !n.textSnapshot.isEqual(to: b as String) { dirtyText.insert(n.id) } else if !dirtyText.contains(n.id) { dropBase(n.id) }
        }
        // Nothing waits for a note that is gone here, unless its delete still has to go.
        for id in Set(bases.keys).union(dirtyText).union(dirtyFields.keys) where library.note(id: id) == nil && !deletes.contains(id) { forgetPending(id) }
        // A note in the list that never reached iCloud (first launch with sync, or made before an account existed).
        for n in library.notes where metas[n.id] == nil && !(library.store?.unnamed.contains(n.id) ?? false) { dirtyText.insert(n.id); dirtyFields[n.id] = .all }
        observer = NotificationCenter.default.addObserver(forName: .CKAccountChanged, object: nil, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.accountChanged() }
        }
        kick(fetch: true)
    }

    /// The window was shown or the app came forward.
    func fetchNow() { guard started else { return }; kick(fetch: true) }

    /// The app is in front (the Mac window shown, the iPhone app active) or not. In front it fetches at once and then
    /// every 15 s, since silent pushes are throttled by the system and once took over 90 s to come; behind, pushes and
    /// the next time in front bring changes.
    func setForeground(_ on: Bool) {
        poll?.cancel(); poll = nil
        guard on, started else { return }
        fullUntil = nil   // the person may have made room meanwhile: asked once at each show
        fetchNow()
        poll = Task { @MainActor [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: UInt64((self?.pollInterval ?? 15) * 1e9))
                guard !Task.isCancelled, let self else { return }
                self.fetchNow()
            }
        }
    }
    /// Seconds between fetches while in front.
    var pollInterval: Double = 15
    private var poll: Task<Void, Never>?

    private func isOurPush(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let n = CKNotification(fromRemoteNotificationDictionary: userInfo) else { return false }
        return n.subscriptionID == CloudKitDatabase.subscriptionID
    }

    /// A remote notification; true when it was this zone's and a fetch started.
    @discardableResult func handlePush(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard isOurPush(userInfo) else { return false }
        kick(fetch: true)
        return true
    }

    /// A remote notification that must finish before the caller returns (iOS background fetch): runs the fetch,
    /// flushes the new state to disk, and reports whether any note changed.
    func handlePushAndWait(_ userInfo: [AnyHashable: Any]) async -> PushOutcome {
        guard isOurPush(userInfo) else { return .noData }
        return await fetchForPush()
    }

    /// Runs a fetch and flushes disk; if a run is already in flight, queues a fresh fetch and waits for it. Never waits
    /// longer than `most` seconds: iOS gives a push about 30, a big upload may take more, and the pass goes on without.
    func fetchForPush(most: Double = 25) async -> PushOutcome {
        guard started else { return .noData }
        let before = remoteChanges
        fetchWanted = true
        let failure = await finish(most: most, held: false)   // a push is one try, even inside a named wait
        library.flush()
        if failure != nil && remoteChanges == before { return .failed }
        return remoteChanges > before ? .newData : .noData
    }

    /// The app is leaving the front for good or for long (an iPhone suspends it within seconds): what waits goes now,
    /// a big note still being typed in too. True when nothing is left waiting.
    @discardableResult func sendNow(most: Double = 25) async -> Bool {
        guard started, !paused, waiting else { return true }
        typing = [:]
        _ = await finish(most: most)
        library.flush()
        return !waiting
    }

    /// Something has to go up.
    var waiting: Bool { !dirtyText.isEmpty || !dirtyFields.isEmpty || !deletes.isEmpty }

    /// Runs a pass, or lets the one under way run once more, and waits for its end, `most` seconds at the longest.
    private func finish(most: Double, held: Bool = true) async -> CloudError? {
        if running { again = true } else {
            if held, let h = holdUntil, h > Date() { return .retryAfter(h.timeIntervalSinceNow) }
            timer?.cancel(); timer = nil; timerDue = nil
            Task { @MainActor in await self.run() }
        }
        lastWaiter += 1
        let id = lastWaiter
        return await withCheckedContinuation { c in
            waiters[id] = c
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: UInt64(most * 1e9))
                self?.waiters.removeValue(forKey: id)?.resume(returning: .network)
            }
        }
    }

    private func accountChanged() {
        accountNotices += 1; paused = false; holdUntil = nil; fullUntil = nil; trouble = nil
        kick(fetch: true)
    }

    /// Waiting work, for tests: nothing to send and nothing running.
    var idle: Bool { !running && dirtyText.isEmpty && dirtyFields.isEmpty && deletes.isEmpty && timer == nil }
    /// iCloud has every change and this device every text: not said with no account, which leaves nothing running either.
    var caughtUp: Bool { idle && !paused && missing.isEmpty }
    /// Whether a delayed pass (debounce or retry) is scheduled, for tests.
    var retryScheduled: Bool { timer != nil }

    // MARK: from the library

    func localTextWillChange(_ note: Note) {
        // The text as last synced is the text now, before the first edit since the last upload.
        guard bases[note.id] == nil, !dirtyText.contains(note.id), metas[note.id] != nil else { return }
        bases[note.id] = note.textSnapshot
        library.store?.baseChanged(note.id)
    }

    func localTextChanged(_ note: Note) {
        dirtyText.insert(note.id)
        edits[note.id, default: 0] += 1
        let big = note.length > Sync.inlineLimit / 3
        if big { let now = Date(); typing[note.id] = (typing[note.id]?.first ?? now, now) }
        changed(big: big)
    }

    /// A picture's text landed in a note while it was deleted, and undo has brought it back: `was` is its text before.
    func localRestoredChanged(_ note: Note, was: NSString) {
        if bases[note.id] == nil, !dirtyText.contains(note.id), metas[note.id] != nil {
            bases[note.id] = was; library.store?.baseChanged(note.id)
        }
        localTextChanged(note)
    }

    func localFieldsChanged(_ note: Note, _ fields: Fields) {
        dirtyFields[note.id, default: []].formUnion(fields)
        fieldEdits[note.id, default: 0] += 1
        edits[note.id, default: 0] += 1
        changed(big: false)
    }

    func localCreated(_ note: Note) {
        dirtyText.insert(note.id); dirtyFields[note.id] = .all
        changed(big: false)
    }

    func localDeleted(_ notes: [Note]) {
        // Its unsynced edits stay marked (upload skips notes not in the library): an undo before the delete has gone
        // leaves the record as it was and sends only what was waiting before.
        for n in notes {
            // Never in iCloud: nothing to send. On its way there as a new record: the delete follows it.
            if metas[n.id] != nil || sentNew.contains(n.id) { deletes.insert(n.id) } else { forgetPending(n.id) }
        }
        changed(big: false)
    }

    /// Back by undo: if its delete has not gone yet nothing needs to go (⌘Z right after ⌘A ⌘⌫ sends nothing, not
    /// even a 10 M-character text again); if it has, the note goes up as a new record. A delete that went and has no
    /// answer yet, or whose answer was lost, may or may not have taken the record: the note goes up, as a change if the
    /// record is still there and as a new one if not (`upload`).
    func localRestored(_ notes: [Note]) {
        for n in notes {
            if deletes.remove(n.id) == nil {
                metas[n.id] = nil; tags[n.id] = nil
            } else if !sentDeletes.contains(n.id) {
                continue
            } else if bases[n.id] == nil, !dirtyText.contains(n.id) {
                bases[n.id] = n.textSnapshot; library.store?.baseChanged(n.id)
            }
            dirtyText.insert(n.id); dirtyFields[n.id] = .all
        }
        changed(big: false)
    }

    private func changed(big: Bool) {
        library.store?.syncChanged()
        schedule(after: big ? bigDelay : delay)
    }

    // MARK: running

    private func kick(fetch: Bool) {
        if fetch { fetchWanted = true }
        schedule(after: 0)
    }

    /// Off in tests, which call `run()` themselves.
    var autorun = true

    /// One timer: an earlier due time replaces a later one, a later one waits for the earlier run. A due time that is
    /// long past means the device slept through it (a sleeping task's clock stands still then): replaced as well.
    private func schedule(after seconds: Double) {
        guard autorun else { return }
        let now = Date()
        let seconds = max(seconds, holdUntil?.timeIntervalSince(now) ?? 0)
        let due = now.addingTimeInterval(seconds)
        if let d = timerDue, d <= due, d > now.addingTimeInterval(-1), timer != nil { return }
        timer?.cancel()
        timerDue = due
        timer = Task { @MainActor [weak self] in
            if seconds > 0 { try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9)) }
            guard !Task.isCancelled, let self else { return }
            self.timer = nil; self.timerDue = nil
            await self.run()
        }
    }

    func run() async {
        _ = await runPass()
    }

    private func runPass() async -> CloudError? {
        guard !running else { again = true; return nil }
        running = true
        var failure: CloudError?
        repeat {
            again = false
            do {
                holdUntil = nil
                try await pass()
                if missing.isEmpty { backoff = 0 }
            } catch let e as CloudError {
                failure = e
                handle(e)
            } catch {
                failure = .other("\(error)")
                handle(.other("\(error)"))
            }
        } while again && failure == nil
        if failure == nil && !missing.isEmpty {
            // A record's asset still failed to come down after fetchMissing: retry with backoff rather than stranding.
            backoff = min(max(backoff * 2, 5), 300)
            schedule(after: backoff)
        }
        running = false
        if failure == nil && waiting {
            // What was held back in this pass: with iCloud full, or a big note still being typed in.
            if let f = fullUntil, f > Date() { schedule(after: f.timeIntervalSinceNow) }
            else if let next = typing.keys.compactMap({ typingEnds($0) }).min() { schedule(after: max(next.timeIntervalSinceNow, 0)) }
        }
        library.store?.syncChanged()
        onRunEnded?(failure)
        let all = waiters
        waiters = [:]
        for w in all.values { w.resume(returning: failure) }
        return failure
    }

    private func pass() async throws {
        guard started else { return }
        guard !paused else { throw CloudError.notAuthenticated }
        // Asked again when the account changed while the question was under way: the old answer is no answer.
        var state: CloudAccount, notices: Int
        repeat { notices = accountNotices; state = await db.account() } while notices != accountNotices
        switch state {
        case .available(let id):
            if let userID, userID != id { startOver() }
            userID = id
        case .none:
            paused = true
            throw CloudError.notAuthenticated
        case .unavailable:
            // Not known yet (a launch with no network, iCloud down for a moment): no account change is announced when it
            // comes back, so it is asked again (handle). Paused here, sync stood still until a restart.
            throw CloudError.notAuthenticated
        }
        if !zoneReady { try await db.ensureZone(); zoneReady = true }
        if !subscribed {
            // No push only means changes come at the next fetch; it is tried again next time.
            do { try await db.ensureSubscription(); subscribed = true } catch {}
        }
        if fetchWanted {
            fetchWanted = false
            do { try await fetchChanges() } catch { fetchWanted = true; throw error }
        }
        var triedMissing: Set<UUID> = []
        while true {
            let toFetch = missing.subtracting(triedMissing)
            if !toFetch.isEmpty {
                triedMissing.formUnion(toFetch)
                try await fetchMissing(toFetch)
            }
            try await upload()
            // A conflict on a big note (CKError.serverRecordChanged omits CKAsset) puts its id into `missing`:
            // fetch that asset and upload the merged result in this pass instead of stranding it.
            if missing.subtracting(triedMissing).isEmpty { break }
        }
    }

    private func handle(_ e: CloudError) {
        switch e {
        case .tokenExpired:
            token = nil; fetchWanted = true; schedule(after: 0)
        case .zoneNotFound:
            startOver(); schedule(after: 0)
        case .notAuthenticated:
            guard !paused else { break }   // no account: CKAccountChanged starts it again
            backoff = min(max(backoff * 2, 5), 300)
            schedule(after: backoff)
        case .retryAfter(let s):
            holdUntil = Date().addingTimeInterval(max(s, 1))
            timer?.cancel(); timer = nil   // an edit or the poll may have set an earlier one during the pass
            schedule(after: max(s, 1))
        case .network:
            backoff = min(max(backoff * 2, 10), 300)
            schedule(after: backoff)
        case .quotaExceeded:
            fullUntil = Date().addingTimeInterval(600)
            trouble = "Not in iCloud: its storage is full"
            schedule(after: 600)
        case .limitExceeded, .other:
            backoff = min(max(backoff * 2, 5), 300)
            schedule(after: backoff)
        }
    }

    /// The zone or the account is new: nothing on the server is known, and every note here goes up.
    private func startOver() {
        token = nil; metas = [:]; tags = [:]; zoneReady = false; subscribed = false; deletes = []
        sentNew = []; sentDeletes = []; missing = []; unsure = []; dirtyText = []; dirtyFields = [:]
        for id in bases.keys { library.store?.baseChanged(id) }
        bases = [:]
        for n in library.notes { dirtyText.insert(n.id); dirtyFields[n.id] = .all }
        fetchWanted = true
    }

    // MARK: down

    private func fetchChanges() async throws {
        repeat {
            let page: ZoneChanges
            do { page = try await db.fetchChanges(since: token) }
            catch CloudError.tokenExpired { token = nil; continue }
            for r in page.changed { await receive(r) }
            missing.formUnion(page.unread)
            try await receiveDeletions(page.deleted.filter { id in !page.changed.contains { $0.id == id } })
            token = page.token
            library.store?.syncChanged()
            if !page.more { break }
        } while true
    }

    private func fetchMissing(_ batch: Set<UUID>) async throws {
        let ids = Array(batch)
        let (found, unread) = try await fetchAll(ids)
        // An id with no record is dropped; a record whose text still does not come stays in `missing` for a retry.
        for id in ids {
            if let r = found[id] {
                if r.text != nil {
                    missing.remove(id)
                    await receive(r)
                }
            } else if !unread.contains(id) {
                missing.remove(id)
                if unsure.contains(id) { receiveDeletion(id) }
            }
            if !missing.contains(id) { unsure.remove(id) }
        }
    }

    /// `fetch` in pieces: CloudKit refuses a request for more than 400 records (limitExceeded).
    private func fetchAll(_ ids: [UUID]) async throws -> (notes: [UUID: CloudNote], unread: Set<UUID>) {
        var out: [UUID: CloudNote] = [:], unread: Set<UUID> = []
        for at in stride(from: 0, to: ids.count, by: 200) {
            let r = try await db.fetch(Array(ids[at..<min(at + 200, ids.count)]))
            out.merge(r.notes) { a, _ in a }; unread.formUnion(r.unread)
        }
        return (out, unread)
    }

    /// A record from the server: a new note, a change to one, or this device's own upload coming back.
    func receive(_ r: CloudNote) async {
        let knownTag = tags[r.id]
        guard let remote = r.text else {
            // Never applied without its text: an empty text here would read as «everything deleted». Nor is its
            // version taken: with the newer change tag an upload or a delete from here would pass CloudKit's check and
            // overwrite or remove a text this device never merged. The record is fetched again on its own.
            missing.insert(r.id)
            return
        }
        // Not under a character being composed (an accent, Pinyin): the marked range would be left on other text. Fetched
        // again a little later, as a text that did not come.
        if composing(r.id) { missing.insert(r.id); return }
        let position = Sync.sane(r.position), created = Sync.sane(r.created), modified = Sync.sane(r.modified)
        if let n = library.note(id: r.id) {
            let local = n.textSnapshot
            let mergedText: NSString?
            if local.isEqual(to: remote as String) {
                mergedText = nil
            } else if dirtyText.contains(r.id) {
                guard let merged = await merge(n, base: bases[r.id], local: local, remote: remote) else { return }
                if composing(r.id) { missing.insert(r.id); return }
                mergedText = merged
            } else {
                mergedText = remote
            }
            // Advance metas/tags only once any async merge succeeded and the note is still in the library: updating
            // tags before an off-thread merge let a delete mid-merge pass upload()'s tag check and erase remote edits.
            metas[r.id] = r.meta; tags[r.id] = r.tag
            let mine = dirtyFields[r.id] ?? []
            if mine != .all {
                let named = !mine.contains(.title)
                if library.updateRemote(n, title: named ? r.title : nil, renamed: named ? r.renamed : nil, created: created, modified: nil,
                                        position: mine.contains(.position) ? nil : position, pinned: mine.contains(.pinned) ? nil : r.pinned) {
                    remoteChanges += 1
                }
            }
            if let merged = mergedText {
                let wasDirty = dirtyText.contains(r.id)
                if library.applyRemote(n, text: merged, modified: nil) { remoteChanges += 1 }
                if wasDirty {
                    if merged.isEqual(to: remote as String) { clearText(r.id) }
                    else { bases[r.id] = remote; library.store?.baseChanged(r.id) }
                }
            } else {
                // The same text (this device's own upload coming back, or the same edit made on both).
                clearText(r.id)
            }
            if mine.isEmpty && !dirtyText.contains(r.id) {
                if library.updateRemote(n, title: nil, renamed: nil, created: nil, modified: modified, position: nil) {
                    remoteChanges += 1
                }
            }
        } else if deletes.contains(r.id) {
            metas[r.id] = r.meta; tags[r.id] = r.tag
            // Deleted here and not yet sent. If another device changed it since this one last saw it, the change
            // wins over the delete: the note comes back with that text.
            guard knownTag != nil, knownTag != r.tag else { return }
            deletes.remove(r.id)
            library.insertRemote(note(from: r, text: remote))
            remoteChanges += 1
        } else {
            metas[r.id] = r.meta; tags[r.id] = r.tag
            library.insertRemote(note(from: r, text: remote))
            remoteChanges += 1
        }
    }

    /// The three-way merge, off the main thread for anything but small texts (10 M characters: ~40 ms, a big rewrite
    /// on both sides: ~0.7 s), so typing never waits for it. Typed into meanwhile: merged again from the new text, so
    /// the result applied always contains every key. nil: the note went meanwhile.
    private func merge(_ n: Note, base: NSString?, local start: NSString, remote: NSString) async -> NSString? {
        var local = start
        while true {
            if local.length + remote.length < 200_000 { return Merge.threeWay(base: base, local: local, remote: remote) }
            let before = edits[n.id, default: 0]
            let job = MergeJob(base: base, local: local, remote: remote)
            let merged = await Task.detached(priority: .userInitiated) { MergeResult(text: job.run()) }.value.text
            guard library.contains(n) else { return nil }
            if edits[n.id, default: 0] == before { return merged }
            local = n.textSnapshot
        }
    }

    private func composing(_ id: UUID) -> Bool { library.note(id: id).map(library.composing) == true }

    /// A note gone for good: nothing of it waits to go up.
    private func forgetPending(_ id: UUID) {
        clearText(id); dirtyFields[id] = nil
    }

    private func clearText(_ id: UUID) {
        dirtyText.remove(id); typing[id] = nil
        dropBase(id)
    }

    private func dropBase(_ id: UUID) {
        if bases.removeValue(forKey: id) != nil { library.store?.baseChanged(id) }
    }

    /// Deletions from a fetch. One whose id also came as a record in the same fetch is not a deletion (the record was
    /// made again, by an undo on some device): the record stands. Before a note held here goes, its record is asked
    /// for: if it is there after all, it is taken as a change; only a record truly gone takes the note with it.
    private func receiveDeletions(_ ids: [UUID]) async throws {
        let held = ids.filter { library.note(id: $0) != nil }
        let (current, unread) = try await fetchAll(held)
        missing.formUnion(unread); unsure.formUnion(unread)
        for id in ids where !unread.contains(id) {
            if let r = current[id] {
                if r.text != nil { await receive(r) } else { missing.insert(id) }
            } else {
                receiveDeletion(id)
            }
        }
    }

    func receiveDeletion(_ id: UUID) {
        deletes.remove(id)
        metas[id] = nil; tags[id] = nil
        guard let n = library.note(id: id) else { forgetPending(id); return }
        if dirtyText.contains(id) || dirtyFields[id] != nil {
            // Changed here meanwhile: kept, and goes up again as a new record.
            dirtyText.insert(id); dirtyFields[id] = .all
            dropBase(id)
            schedule(after: delay)
        } else {
            library.removeRemote(n)
            remoteChanges += 1
        }
    }

    private func note(from r: CloudNote, text: NSString) -> Note {
        let now = Date()
        let created = Sync.sane(r.created) ?? now
        return Note(id: r.id, title: r.title.isEmpty ? library.freeName() : r.title, created: created,
                    modified: Sync.sane(r.modified) ?? created,
                    position: Sync.sane(r.position) ?? (library.notes.map(\.position).max() ?? 0) + 1,
                    renamed: r.renamed, pinned: r.pinned, storage: NSTextStorage(string: text as String))
    }

    /// Numbers from the server are checked before use: a record written by any build, or broken, must not reach the
    /// list or notes.json (a non-finite number there stops the process at every write, on every device). A position
    /// must be finite and within ±10¹²; a date between 2001 and a year from now. nil: keep what is here.
    nonisolated static func sane(_ p: Double) -> Double? { p.isFinite && abs(p) <= 1e12 ? p : nil }
    nonisolated static func sane(_ d: Date) -> Date? {
        let t = d.timeIntervalSinceReferenceDate
        return t.isFinite && t >= 0 && d < Date().addingTimeInterval(366 * 86400) ? d : nil
    }

    // MARK: up

    /// When a big note being typed in may go up; nil: at once.
    private func typingEnds(_ id: UUID) -> Date? {
        guard autorun, let t = typing[id] else { return nil }
        let end = min(t.last.addingTimeInterval(bigDelay), t.first.addingTimeInterval(bigDelayMost))
        return end > Date() ? end : nil
    }

    /// The bytes of a text as UTF-8. `lengthOfBytes` answers 0 for a text with half a surrogate pair.
    nonisolated static func bytes(_ t: NSString) -> Int {
        let n = t.lengthOfBytes(using: String.Encoding.utf8.rawValue)
        return n > 0 || t.length == 0 ? n : Store.utf8(t).count
    }

    private func upload() async throws {
        var batchLimit = 200
        while true {
            // A note whose newer server text has not come down yet waits: sending now could overwrite it unmerged.
            let full = fullUntil.map { $0 > Date() } ?? false
            let ids = full ? [] : Array(dirtyText.union(dirtyFields.keys)).filter { library.note(id: $0) != nil && !missing.contains($0) && typingEnds($0) == nil }
            let dels = deletes.filter { !missing.contains($0) }
            if ids.isEmpty && dels.isEmpty { return }
            // Batches by count and by the bytes of the texts inside the records.
            var batch: [CloudNote] = [], sent: [UUID: (edits: Int, fields: Int, text: NSString?)] = [:], bytes = 0
            for id in ids {
                guard let n = library.note(id: id) else { continue }
                // The text goes when it changed or the record is new; a rename alone sends only the fields.
                let text = dirtyText.contains(id) || metas[id] == nil ? n.textSnapshot : nil
                let size = text.map { $0.length * 3 <= Sync.inlineLimit ? $0.length * 3 : Sync.bytes($0) } ?? 0
                let inline = size <= Sync.inlineLimit ? size : 0
                if !batch.isEmpty && (batch.count >= batchLimit || bytes + inline > 1_500_000) { break }
                bytes += inline
                batch.append(CloudNote(id: id, title: n.title, created: n.created, modified: n.modified, position: n.position,
                                       renamed: n.renamed, pinned: n.pinned, text: text, meta: metas[id], tag: tags[id]))
                sent[id] = (edits[id, default: 0], fieldEdits[id, default: 0], text)
                if metas[id] == nil, sentNew.insert(id).inserted { library.store?.syncChanged() }
            }
            var unknown = false
            var delBatch = Array(dels.prefix(max(0, batchLimit - batch.count)))
            if !delBatch.isEmpty {
                // CloudKit deletes whatever version the server has. A record changed on another device since this one
                // last saw it is not deleted: the change wins and the note comes back here with it (receive). One
                // gone already needs no delete.
                let (current, unread) = try await db.fetchTags(delBatch)
                var keep: [UUID] = [], changed: [UUID] = []
                for id in delBatch where deletes.contains(id) {
                    if unread.contains(id) { unknown = true; continue }   // asked again at the next pass
                    guard let tag = current[id] else { deletes.remove(id); metas[id] = nil; tags[id] = nil; forgetPending(id); continue }
                    // No tag here: this device's own first upload, whose answer was lost.
                    if tags[id] == nil || tag == tags[id] { keep.append(id) } else { changed.append(id) }
                }
                if !changed.isEmpty {
                    let (records, _) = try await db.fetch(changed)
                    for id in changed where deletes.contains(id) {
                        // Changed elsewhere: comes back; not yet, and not deleted either, while its text is missing.
                        if let r = records[id], r.text != nil { await receive(r) } else { missing.insert(id) }
                    }
                }
                delBatch = keep.filter { deletes.contains($0) }   // an undo may have come during the questions
                sentDeletes.formUnion(delBatch)
            }
            if batch.isEmpty && delBatch.isEmpty {
                // Every delete asked about was gone already, came back, or waits for its record.
                if unknown { throw CloudError.network }
                continue
            }
            let result: (saved: [UUID: SaveOutcome], deleted: [UUID: CloudError?])
            do {
                result = try await db.modify(save: batch, delete: delBatch)
            } catch CloudError.limitExceeded where batch.count + delBatch.count > 1 {
                batchLimit = max(1, (batch.count + delBatch.count) / 2)
                continue
            }
            var firstError: CloudError?
            var progress = false
            for (id, outcome) in result.saved {
                switch outcome {
                case .saved(let meta, let tag):
                    progress = true
                    metas[id] = meta; tags[id] = tag
                    trouble = nil
                    sentNew.remove(id)
                    // Deleted, or left empty, while its first upload travelled: its delete goes next.
                    if library.note(id: id) == nil { deletes.insert(id) }
                    guard let s = sent[id] else { continue }
                    // The fields that went are up, whatever was typed meanwhile: marked still, they would win over a rename
                    // made elsewhere later.
                    if fieldEdits[id, default: 0] == s.fields { dirtyFields[id] = nil }
                    if edits[id, default: 0] == s.edits {
                        forgetPending(id)
                    } else if let t = s.text {
                        // Edited while it travelled: what went is now the base, the rest goes next.
                        bases[id] = t; library.store?.baseChanged(id)
                        if let k = typing[id] { typing[id] = (Date(), k.last) }   // the longest wait begins anew
                    }
                case .conflict(let server):
                    progress = true
                    sentNew.remove(id)
                    // Its own text and fields that wait stay marked; what the server has newer is taken. With the text
                    // missing nothing is taken yet, so nothing may be marked either.
                    await receive(server)
                    if !dirtyText.contains(id), let n = library.note(id: id), let t = server.text, !n.textSnapshot.isEqual(to: t as String) { dirtyText.insert(id) }
                case .gone:
                    progress = true
                    metas[id] = nil; tags[id] = nil
                    dropBase(id)
                    if library.note(id: id) != nil { dirtyText.insert(id); dirtyFields[id] = .all }
                case .failed(let e):
                    if e == .zoneNotFound { throw e }
                    firstError = firstError ?? e
                }
            }
            for (id, error) in result.deleted {
                if let error {
                    if error == .zoneNotFound { throw error }
                    firstError = firstError ?? error
                } else {
                    progress = true
                    sentDeletes.remove(id); sentNew.remove(id)
                    metas[id] = nil; tags[id] = nil
                    fullUntil = nil   // there is room again
                    if deletes.remove(id) == nil, library.note(id: id) != nil {
                        // Undone while the delete travelled: the record is gone, the note goes up as a new one.
                        dropBase(id)
                        dirtyText.insert(id); dirtyFields[id] = .all
                    } else {
                        forgetPending(id)
                    }
                }
            }
            library.store?.syncChanged()
            if let firstError { throw firstError }
            if unknown { throw CloudError.network }
            if !progress { return }
        }
    }

    // MARK: kept in sync.json

    private struct State: Codable {
        var token: Data?
        var metas: [String: Data]
        var tags: [String: String]
        var dirtyText: [String]
        var dirtyFields: [String]
        var deletes: [String]
        var zoneReady: Bool
        var subscribed: Bool
        var userID: String?
        // Since 0.10; a state written before has neither (then every field of a marked note is marked).
        var fields: [String: Int]?
        var missing: [String]?
        var unsure: [String]?
        var sentNew: [String]?
    }

    /// The same bytes for the same state (sorted), so the store can tell that nothing changed.
    func syncStateData() -> Data {
        func ids(_ a: some Sequence<UUID>) -> [String] { a.map(\.uuidString).sorted() }
        let s = State(token: token, metas: Dictionary(uniqueKeysWithValues: metas.map { ($0.key.uuidString, $0.value) }),
                      tags: Dictionary(uniqueKeysWithValues: tags.map { ($0.key.uuidString, $0.value) }),
                      dirtyText: ids(dirtyText), dirtyFields: ids(dirtyFields.keys),
                      deletes: ids(deletes), zoneReady: zoneReady, subscribed: subscribed, userID: userID,
                      fields: Dictionary(uniqueKeysWithValues: dirtyFields.map { ($0.key.uuidString, $0.value.rawValue) }), missing: ids(missing),
                      unsure: ids(unsure), sentNew: ids(sentNew))
        let e = JSONEncoder()
        e.outputFormatting = .sortedKeys
        return (try? e.encode(s)) ?? Data()
    }

    private func restore(_ data: Data) {
        // Unreadable state costs a full fetch and a full upload, never a note.
        guard let s = try? JSONDecoder().decode(State.self, from: data) else { library.store?.syncUnreadable(); return }
        func ids(_ a: [String]) -> Set<UUID> { Set(a.compactMap(UUID.init(uuidString:))) }
        token = s.token
        metas = Dictionary(s.metas.compactMap { k, v in UUID(uuidString: k).map { ($0, v) } }, uniquingKeysWith: { a, _ in a })
        tags = Dictionary(s.tags.compactMap { k, v in UUID(uuidString: k).map { ($0, v) } }, uniquingKeysWith: { a, _ in a })
        dirtyText = ids(s.dirtyText); deletes = ids(s.deletes); missing = ids(s.missing ?? [])
        unsure = ids(s.unsure ?? []); sentNew = ids(s.sentNew ?? [])
        for id in ids(s.dirtyFields) { dirtyFields[id] = s.fields?[id.uuidString].map(Fields.init(rawValue:)) ?? .all }
        zoneReady = s.zoneReady; subscribed = s.subscribed; userID = s.userID
    }

    func base(for id: UUID) -> NSString? { bases[id] }

    // MARK: whether this build may use iCloud

    /// CloudKit needs its entitlement, which only a build signed by the team with its provisioning profile carries;
    /// without it CKContainer stops the process. A build from source by anyone else, or the test binary, has no sync.
    static var available: Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil),
              let v = SecTaskCopyValueForEntitlement(task, "com.apple.developer.icloud-services" as CFString, nil) else { return false }
        return (v as? [String])?.contains("CloudKit") ?? false
        #else
        return true
        #endif
    }
}

/// The merged text coming back: made on the merge's thread, read only on the main thread after.
private struct MergeResult: @unchecked Sendable { let text: NSString }

/// Immutable texts handed to the merge's thread.
private struct MergeJob: @unchecked Sendable {
    let base: NSString?, local: NSString, remote: NSString
    func run() -> NSString { Merge.threeWay(base: base, local: local, remote: remote) }
}

// MARK: CloudKit

final class CloudKitDatabase: CloudDatabase, @unchecked Sendable {
    static let containerID = "iCloud.com.geragaraza.merum"
    static let subscriptionID = "notes"
    static let recordType = "Note"
    let container = CKContainer(identifier: CloudKitDatabase.containerID)
    var database: CKDatabase { container.privateCloudDatabase }
    let zoneID = CKRecordZone.ID(zoneName: "Notes", ownerName: CKCurrentUserDefaultName)

    func account() async -> CloudAccount {
        guard let status = try? await container.accountStatus() else { return .unavailable }
        switch status {
        case .available:
            guard let id = try? await container.userRecordID() else { return .unavailable }
            return .available(userID: id.recordName)
        case .noAccount, .restricted: return .none
        default: return .unavailable
        }
    }

    func ensureZone() async throws {
        do { _ = try await database.modifyRecordZones(saving: [CKRecordZone(zoneID: zoneID)], deleting: []) }
        catch { throw Self.map(error) }
    }

    func ensureSubscription() async throws {
        let sub = CKRecordZoneSubscription(zoneID: zoneID, subscriptionID: Self.subscriptionID)
        let info = CKSubscription.NotificationInfo()
        info.shouldSendContentAvailable = true   // silent: wakes the app to fetch, shows nothing
        sub.notificationInfo = info
        do { _ = try await database.modifySubscriptions(saving: [sub], deleting: []) }
        catch { throw Self.map(error) }
    }

    func fetchChanges(since token: Data?) async throws -> ZoneChanges {
        let t = token.flatMap { try? NSKeyedUnarchiver.unarchivedObject(ofClass: CKServerChangeToken.self, from: $0) }
        do {
            let r = try await database.recordZoneChanges(inZoneWith: zoneID, since: t)
            var out = ZoneChanges()
            for (rid, result) in r.modificationResultsByID {
                switch result {
                case .success(let m): if let n = Self.note(m.record) { out.changed.append(n) }
                case .failure: if let id = UUID(uuidString: rid.recordName) { out.unread.append(id) }
                }
            }
            out.deleted = r.deletions.compactMap { UUID(uuidString: $0.recordID.recordName) }
            out.token = try? NSKeyedArchiver.archivedData(withRootObject: r.changeToken, requiringSecureCoding: true)   // nosemgrep (CloudKit's server change token, not a secret)
            out.more = r.moreComing
            return out
        } catch {
            throw Self.map(error)
        }
    }

    func fetch(_ ids: [UUID]) async throws -> (notes: [UUID: CloudNote], unread: Set<UUID>) {
        let (records, unread) = try await records(ids, keys: nil)
        return (records.compactMapValues(Self.note), unread)
    }

    func fetchTags(_ ids: [UUID]) async throws -> (tags: [UUID: String?], unread: Set<UUID>) {
        let (records, unread) = try await records(ids, keys: [])
        return (records.mapValues { $0.recordChangeTag }, unread)
    }

    private func records(_ ids: [UUID], keys: [CKRecord.FieldKey]?) async throws -> ([UUID: CKRecord], Set<UUID>) {
        do {
            let r = try await database.records(for: ids.map { CKRecord.ID(recordName: $0.uuidString, zoneID: zoneID) }, desiredKeys: keys)
            var out: [UUID: CKRecord] = [:], unread: Set<UUID> = []
            for (rid, result) in r {
                guard let id = UUID(uuidString: rid.recordName) else { continue }
                switch result {
                case .success(let rec): out[id] = rec
                case .failure(let e):
                    let code = (e as? CKError)?.code
                    if code == .zoneNotFound || code == .userDeletedZone { throw e }
                    if code != .unknownItem { unread.insert(id) }   // only «no such record» means gone
                }
            }
            return (out, unread)
        } catch {
            throw Self.map(error)
        }
    }

    func modify(save: [CloudNote], delete: [UUID]) async throws -> (saved: [UUID: SaveOutcome], deleted: [UUID: CloudError?]) {
        var files: [URL] = [], unsent: [UUID] = []
        defer { for f in files { try? FileManager.default.removeItem(at: f) } }
        var records: [CKRecord] = []
        for n in save {
            guard let (rec, file) = record(n) else { unsent.append(n.id); continue }
            records.append(rec)
            if let file { files.append(file) }
        }
        do {
            let r = try await database.modifyRecords(saving: records, deleting: delete.map { CKRecord.ID(recordName: $0.uuidString, zoneID: zoneID) },
                                                     savePolicy: .ifServerRecordUnchanged, atomically: false)
            var saved: [UUID: SaveOutcome] = [:], deleted: [UUID: CloudError?] = [:]
            for id in unsent { saved[id] = .failed(.other("no room for the upload's file")) }
            for (rid, result) in r.saveResults {
                guard let id = UUID(uuidString: rid.recordName) else { continue }
                switch result {
                case .success(let rec): saved[id] = .saved(meta: Self.meta(rec), tag: rec.recordChangeTag)
                case .failure(let e):
                    let ck = e as? CKError
                    if ck?.code == .serverRecordChanged, let server = ck?.serverRecord, let n = Self.conflictNote(server) { saved[id] = .conflict(server: n) }
                    else if ck?.code == .unknownItem { saved[id] = .gone }
                    else { saved[id] = .failed(Self.map(e)) }
                }
            }
            for (rid, result) in r.deleteResults {
                guard let id = UUID(uuidString: rid.recordName) else { continue }
                switch result {
                case .success: deleted[id] = .some(nil)
                case .failure(let e): deleted[id] = (e as? CKError)?.code == .unknownItem ? .some(nil) : Self.map(e)
                }
            }
            return (saved, deleted)
        } catch {
            throw Self.map(error)
        }
    }

    /// Upload files a run that was killed left behind: the text of a note, perhaps of one deleted since.
    static func removeLeftFiles() {
        let fm = FileManager.default, dir = fm.temporaryDirectory
        for f in (try? fm.contentsOfDirectory(atPath: dir.path)) ?? [] {
            // merum-<UUID>-<UUID>.txt, nothing else.
            let name = (f as NSString).deletingPathExtension
            guard f.hasSuffix(".txt"), name.hasPrefix("merum-"), name.count == 6 + 36 + 1 + 36,
                  UUID(uuidString: String(name.dropFirst(6).prefix(36))) != nil, UUID(uuidString: String(name.suffix(36))) != nil else { continue }
            try? fm.removeItem(at: dir.appendingPathComponent(f))
        }
    }

    /// nil: a big text's file could not be written. Its old file must not stay in the record beside a newer text
    /// (readers take the file), so nothing of it goes this time.
    private func record(_ n: CloudNote) -> (CKRecord, URL?)? {
        let rec: CKRecord
        if let meta = n.meta, let coder = try? NSKeyedUnarchiver(forReadingFrom: meta), let r = CKRecord(coder: coder) {
            coder.finishDecoding()
            rec = r
        } else {
            rec = CKRecord(recordType: Self.recordType, recordID: CKRecord.ID(recordName: n.id.uuidString, zoneID: zoneID))
        }
        rec["title"] = n.title as NSString
        rec["created"] = n.created as NSDate
        rec["modified"] = n.modified as NSDate
        rec["position"] = n.position as NSNumber
        rec["renamed"] = (n.renamed ? 1 : 0) as NSNumber
        rec["pinned"] = (n.pinned ? 1 : 0) as NSNumber
        var file: URL?
        guard let text = n.text else { return (rec, nil) }
        let small = text.length * 3 <= Sync.inlineLimit || Sync.bytes(text) <= Sync.inlineLimit
        if small {
            rec["text"] = text
            rec["textAsset"] = nil
        } else {
            // The asset's file lives only until the upload ends (removed in modify).
            let url = FileManager.default.temporaryDirectory.appendingPathComponent("merum-\(n.id.uuidString)-\(UUID().uuidString).txt")
            guard (try? Store.utf8(text).write(to: url)) != nil else { try? FileManager.default.removeItem(at: url); return nil }
            rec["text"] = "" as NSString
            rec["textAsset"] = CKAsset(fileURL: url)
            file = url
        }
        return (rec, file)
    }

    static func note(_ r: CKRecord) -> CloudNote? {
        guard let id = UUID(uuidString: r.recordID.recordName) else { return nil }
        var text: NSString? = (r["text"] as? String).map { $0 as NSString } ?? ""
        if let asset = r["textAsset"] as? CKAsset {
            text = asset.fileURL.flatMap { try? Data(contentsOf: $0) }.map(Store.decode)
        }
        return CloudNote(id: id, title: r["title"] as? String ?? "", created: r["created"] as? Date ?? r.creationDate ?? Date(),
                         modified: r["modified"] as? Date ?? r.modificationDate ?? Date(),
                         position: (r["position"] as? NSNumber)?.doubleValue ?? 0,
                         renamed: ((r["renamed"] as? NSNumber)?.intValue ?? 0) != 0,
                         pinned: ((r["pinned"] as? NSNumber)?.intValue ?? 0) != 0, text: text, meta: meta(r), tag: r.recordChangeTag)
    }

    /// The server's record that comes with a conflict (CKError.serverRecordChanged). CloudKit does not download assets
    /// into it: a big note's asset comes without its file and `note` reads no text (fetched whole, then merged). Should
    /// the record come without the textAsset key at all, its empty `text` (a big note keeps it empty) would read as the
    /// whole text deleted, and the merge would keep only this device's edits (security pass 2026-12-14, N1; Apple does
    /// not document which, and a report of 2016 shows the key there without a file). So an empty text with no asset
    /// beside it is missing here too: a note really emptied elsewhere costs one fetch, which reads it as empty (`note`).
    static func conflictNote(_ r: CKRecord) -> CloudNote? {
        guard var n = note(r) else { return nil }
        if r["textAsset"] == nil, n.text?.length == 0 { n.text = nil }
        return n
    }

    static func meta(_ r: CKRecord) -> Data {
        let coder = NSKeyedArchiver(requiringSecureCoding: true)
        r.encodeSystemFields(with: coder)
        coder.finishEncoding()
        return coder.encodedData
    }

    static func map(_ error: Error) -> CloudError {
        guard let e = error as? CKError else { return .other("\(error)") }
        switch e.code {
        case .changeTokenExpired: return .tokenExpired
        case .zoneNotFound, .userDeletedZone: return .zoneNotFound
        case .notAuthenticated: return .notAuthenticated
        case .quotaExceeded: return .quotaExceeded
        case .limitExceeded: return .limitExceeded
        case .networkFailure, .networkUnavailable, .serverResponseLost:
            return e.retryAfterSeconds.map { .retryAfter($0) } ?? .network
        case .requestRateLimited, .zoneBusy, .serviceUnavailable:
            return .retryAfter(e.retryAfterSeconds ?? 10)
        case .partialFailure:
            // A whole-zone error inside: the zone is gone.
            if let parts = e.partialErrorsByItemID?.values, parts.contains(where: { ($0 as? CKError)?.code == .zoneNotFound || ($0 as? CKError)?.code == .userDeletedZone }) { return .zoneNotFound }
            return .retryAfter(e.retryAfterSeconds ?? 10)
        default: return .other("\(e.code.rawValue)")
        }
    }
}

/// A build without the iCloud entitlement on a folder another build syncs (./build beside the released app): no
/// account, ever, so nothing goes anywhere, but every edit and delete is marked in sync.json with its base, and the
/// build that does sync sends and merges them. Without it such edits looked synced and were later replaced.
final class NoCloud: CloudDatabase {
    func account() async -> CloudAccount { .none }
    func ensureZone() async throws {}
    func ensureSubscription() async throws {}
    func fetchChanges(since token: Data?) async throws -> ZoneChanges { ZoneChanges() }
    func fetch(_ ids: [UUID]) async throws -> (notes: [UUID: CloudNote], unread: Set<UUID>) { ([:], Set(ids)) }
    func fetchTags(_ ids: [UUID]) async throws -> (tags: [UUID: String?], unread: Set<UUID>) { ([:], Set(ids)) }
    func modify(save: [CloudNote], delete: [UUID]) async throws -> (saved: [UUID: SaveOutcome], deleted: [UUID: CloudError?]) { ([:], [:]) }
}

// MARK: settings

/// Sort and direction, the same on every device of one iCloud account through the key-value store: one key holding
/// both and the time of the edit; the later edit wins. Without the entitlement nothing is sent. Text size is not here:
/// it is each device's own (Library.textSize); a «textSize» an older build wrote into the record is ignored.
@MainActor final class SettingsSync {
    let library: Library
    private var store: NSUbiquitousKeyValueStore?
    static let key = "settings"   // nosemgrep (the name of a settings key, not a secret)

    init(library: Library) { self.library = library }

    func start() {
        guard store == nil, SettingsSync.available else { return }
        library.settingsSync = self
        let s = NSUbiquitousKeyValueStore.default
        store = s
        NotificationCenter.default.addObserver(forName: NSUbiquitousKeyValueStore.didChangeExternallyNotification, object: s, queue: .main) { [weak self] _ in
            MainActor.assumeIsolated { self?.take() }
        }
        s.synchronize()
        take()
    }

    func localChanged() {
        library.settingsModified = Date().timeIntervalSince1970
        send()
    }

    private func send() {
        guard let store else { return }
        store.set(record(), forKey: SettingsSync.key)
        store.synchronize()
    }

    /// What goes into the key-value store.
    func record() -> [String: Any] {
        ["t": library.settingsModified, "sort": library.sort.rawValue, "ascending": library.ascending]
    }

    private func take() {
        guard let store else { return }
        if apply(store.dictionary(forKey: SettingsSync.key)) { send() }
    }

    /// Takes a record from the store if it is newer than this device's settings; true when this device's are newer
    /// (or the store has none) and should be sent.
    func apply(_ d: [String: Any]?) -> Bool {
        guard let d, let t = d["t"] as? Double, t.isFinite, t < Date().timeIntervalSince1970 + 86400 else {
            return library.settingsModified > 0   // the first device to have them
        }
        if library.settingsModified > t { return true }
        if library.settingsModified == t { return false }
        library.updateSettingsRemote(sort: (d["sort"] as? String).flatMap(Library.Sort.init(rawValue:)), ascending: d["ascending"] as? Bool)
        library.settingsModified = t
        return false
    }

    static var available: Bool {
        #if os(macOS)
        guard let task = SecTaskCreateFromSelf(nil) else { return false }
        return SecTaskCopyValueForEntitlement(task, "com.apple.developer.ubiquity-kvstore-identifier" as CFString, nil) != nil
        #else
        return true
        #endif
    }
}
