// The notes on disk, in one removable folder:
//   notes.json      the list (titles, dates, order), the sort, the text size, the note last open
//   Notes/<id>.txt  each note's text, UTF-8, readable by any editor
//   sync.json       CloudKit's state (Sync)
//   Base/<id>.txt   for a note with edits not yet in iCloud, its text as last synced: the base of the three-way merge
//                   if another device changed it meanwhile, kept across a quit (deleted once the upload lands)
// Nothing else is written anywhere.
//
// Writes are debounced (one second after the first change of a burst, so a long run of typing is saved every second),
// atomic (a whole new file renamed over the old one) and done on a background queue from immutable copies of the texts
// taken on the main thread (~1 ms per 10 M characters). flush() writes what is pending and waits: on hide, background
// and quit. Order inside a write, so a crash at any point loses nothing: the bases of new edits first (a base beside
// a different text is the proof of an edit not yet in iCloud: Sync.start; a name, pin or place changed in that very
// moment has no such proof and goes up with its note's next change), then the texts, then notes.json (which names
// the notes being removed), then the removed notes' files, then sync.json, then the bases no longer needed. A write
// that fails (a full disk, one file locked) keeps no other file back: what failed is marked and tried again, and
// sync.json, which would call it saved, waits for it. On load a text file the list does not name is a note whose list entry never got written and
// is kept; one the list names as removed is deleted. A file that is there but cannot be read is never written over:
// it is set aside under another name first.
import Foundation
#if os(macOS)
import AppKit
#else
import UIKit
#endif

/// What Sync keeps through the store.
@MainActor protocol SyncPersisting: AnyObject {
    func syncStateData() -> Data
    func base(for id: UUID) -> NSString?
}

@MainActor final class Store {
    let dir: URL
    weak var library: Library?
    weak var syncSource: SyncPersisting?
    /// Seconds from the first change to the write.
    var delay: TimeInterval = 1

    struct Loaded {
        var notes: [Note] = []
        var sort: Library.Sort = .manual
        var ascending = true
        var textSize = 100
        var settingsModified: Double = 0
        var lastOpen: UUID?
        /// Notes the list names whose text file is missing: Sync fetches their text again from iCloud.
        var missingText: [UUID] = []
        /// Notes whose list entry was lost: their names here are only stand-ins, never worth sending to iCloud.
        var unnamed: [UUID] = []
        /// The list on disk was broken, incomplete or named notes being removed: it is written again.
        var repaired = false
    }

    private var texts: Set<UUID> = []
    private var removals: Set<UUID> = []
    private var bases: Set<UUID> = []
    private var meta = false
    private var syncState = false
    private var timer: DispatchWorkItem?
    private let queue = DispatchQueue(label: "merum.store", qos: .utility)
    private(set) var missingText: [UUID] = []
    private(set) var unnamed: [UUID] = []
    /// Files that were there at launch and could not be read: set aside before anything is written in their place.
    private var unreadable: Set<URL> = []
    /// The folder's files cannot be read at all yet: an iPhone started by a silent push before its first unlock since a
    /// restart. Nothing is loaded, written or synced then (ios/app/MerumApp.swift starts again once they can be read).
    private(set) var locked = false

    /// A test copy («Merum Test.app», TEST=1 ./build) has a folder of its own: opened beside the real one, both would
    /// write one list, and the last to write would win.
    nonisolated static var defaultDirectory: URL {
        return testCopy ? personsDirectory.deletingLastPathComponent().appendingPathComponent("Merum Test") : personsDirectory
    }
    /// Set at the start by the Mac app, whose command line may run through a link that Bundle.main does not follow.
    nonisolated(unsafe) static var testCopy = Bundle.main.bundleIdentifier?.hasSuffix(".test") == true
    /// The person's own notes, whatever build asks.
    nonisolated static var personsDirectory: URL {
        FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("Merum")
    }

    init(dir: URL = Store.defaultDirectory) {
        self.dir = dir
    }

    private var notesDir: URL { dir.appendingPathComponent("Notes") }
    private var baseDir: URL { dir.appendingPathComponent("Base") }
    private var metaURL: URL { dir.appendingPathComponent("notes.json") }
    private var syncURL: URL { dir.appendingPathComponent("sync.json") }
    private func textURL(_ id: UUID) -> URL { notesDir.appendingPathComponent(id.uuidString + ".txt") }
    private func baseURL(_ id: UUID) -> URL { baseDir.appendingPathComponent(id.uuidString + ".txt") }

    // MARK: marking

    func noteChanged(_ id: UUID) { texts.insert(id); removals.remove(id); meta = true; schedule() }
    func noteMetaChanged(_ id: UUID) { meta = true; schedule() }
    /// Not while the library is still taking in what was loaded (no library yet).
    func metaChanged() { guard library != nil else { return }; meta = true; schedule() }
    /// Back by undo: its file is still on disk if the removal has not been written yet, and is then left as it is
    /// (⌘Z right after ⌘A ⌘⌫ rewrites nothing); else it is written again.
    func noteRestored(_ id: UUID) {
        let waitedToBeWritten = unwritten.remove(id) != nil
        if removals.remove(id) == nil || waitedToBeWritten { texts.insert(id) }
        meta = true; schedule()
    }
    func noteRemoved(_ id: UUID) {
        if texts.remove(id) != nil { unwritten.insert(id) }   // its last edit was not on disk yet
        removals.insert(id); meta = true; schedule()
    }
    private var unwritten: Set<UUID> = []
    func syncChanged() { syncState = true; schedule() }
    /// sync.json was read and makes no sense: kept beside, as any file that cannot be read.
    func syncUnreadable() { unreadable.insert(syncURL); lastSync = nil }
    /// Whether this folder has been synced by some build (App: a build without iCloud then keeps the marks for it).
    var wasSynced: Bool { FileManager.default.fileExists(atPath: syncURL.path) }
    /// sync.json as last written: a pass that changed nothing writes nothing (every 15 s while the window is shown).
    private var lastSync: Data?
    func baseChanged(_ id: UUID) { bases.insert(id); schedule() }

    private func schedule(after delay: TimeInterval? = nil) {
        guard timer == nil else { return }
        let delay = delay ?? self.delay
        let t = DispatchWorkItem { [weak self] in MainActor.assumeIsolated { self?.write(wait: false) } }
        timer = t
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: t)
    }

    /// Writes everything pending and returns when it is on disk.
    func flush() { write(wait: true) }

    // MARK: writing

    /// Immutable copies only, handed to the write queue.
    private struct Job: @unchecked Sendable {
        var texts: [(UUID, NSString)] = []
        var bases: [(UUID, NSString?)] = []
        var meta: Data?
        var removals: [UUID] = []
        var sync: Data?
        /// Files to set aside before they are written over (`unreadable`).
        var aside: Set<URL> = []
        var isEmpty: Bool { texts.isEmpty && bases.isEmpty && meta == nil && removals.isEmpty && sync == nil }
    }

    /// Jobs that failed, from the write queue to the main thread. While one waits here no later job writes sync.json.
    private final class Failures: @unchecked Sendable {   // both under `lock`
        private let lock = NSLock()
        private var jobs: [Job] = [], full = false
        func add(_ j: Job, _ e: Error?) {
            let posix = ((e as NSError?)?.userInfo[NSUnderlyingErrorKey] as? NSError).map { $0.domain == NSPOSIXErrorDomain ? Int32($0.code) : 0 }
            lock.lock(); jobs.append(j); if e != nil { full = (e as? CocoaError)?.code == .fileWriteOutOfSpace || posix == ENOSPC || posix == EDQUOT }; lock.unlock()
        }
        func take() -> (jobs: [Job], full: Bool) { lock.lock(); defer { lock.unlock() }; let j = jobs; jobs = []; return (j, full) }
        var any: Bool { lock.lock(); defer { lock.unlock() }; return !jobs.isEmpty }
    }
    private let failures = Failures()
    /// Seconds until a failed write is tried again.
    var retryDelay: TimeInterval = 10

    /// What a failed job held is marked again; the texts are taken anew when it is written.
    private(set) var trouble: String? { didSet { if trouble != oldValue { library?.post(.trouble) } } }

    private func absorbFailures() -> Bool {
        let (jobs, full) = failures.take()
        if !jobs.isEmpty { trouble = full ? "Not saved: the disk is full" : "Not saved" }
        for j in jobs {
            texts.formUnion(j.texts.map(\.0)); bases.formUnion(j.bases.map(\.0))
            if j.meta != nil { meta = true }
            for id in j.removals where library?.note(id: id) == nil { removals.insert(id); unwritten.insert(id) }
            syncState = true; lastSync = nil
            unreadable.formUnion(j.aside)
        }
        return !jobs.isEmpty
    }

    private func retryFailed() { if absorbFailures() { schedule(after: retryDelay) } else { trouble = nil } }

    private func write(wait: Bool) {
        timer?.cancel(); timer = nil
        guard !locked else { return }
        if wait { queue.sync {} }   // a write under way may still fail: known before the last one is put together
        _ = absorbFailures()
        var job = Job()
        if let library {
            job.texts = texts.compactMap { id in library.note(id: id).map { (id, $0.textSnapshot) } }
            if meta || !removals.isEmpty { job.meta = metaData(library, removing: removals) }
        }
        job.removals = Array(removals)
        job.bases = bases.map { ($0, syncSource?.base(for: $0)) }
        if syncState, let d = syncSource?.syncStateData(), d != lastSync { job.sync = d; lastSync = d }
        unwritten.subtract(removals)
        texts = []; removals = []; bases = []; meta = false; syncState = false
        job.aside = unreadable.intersection(job.texts.map { textURL($0.0) } + [metaURL, syncURL])
        unreadable.subtract(job.aside)
        let run: @Sendable () -> Void = { [dir, notesDir, baseDir, metaURL, syncURL, job, failures] in
            let fm = FileManager.default
            // Each file on its own: one that cannot be written keeps none of the others off the disk. What failed is kept.
            var failed = Job(), aside = job.aside, why: Error?
            func put(_ d: Data, _ url: URL, _ note: () -> Void) {
                do {
                    if aside.contains(url) {
                        let kept = url.deletingPathExtension().appendingPathExtension("unreadable-\(Int(Date().timeIntervalSince1970))")
                        if fm.fileExists(atPath: url.path) { try fm.moveItem(at: url, to: kept) }
                        aside.remove(url)
                    }
                    try d.write(to: url, options: .atomic)
                } catch { why = error; note() }
            }
            func text(_ dir: URL, _ id: UUID) -> URL { dir.appendingPathComponent(id.uuidString + ".txt") }
            for d in [dir, notesDir] { try? fm.createDirectory(at: d, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700]) }
            if job.bases.contains(where: { $0.1 != nil }) { try? fm.createDirectory(at: baseDir, withIntermediateDirectories: true) }
            for case (let id, let s?) in job.bases { put(Store.utf8(s), text(baseDir, id)) { failed.bases.append((id, s)) } }
            for (id, s) in job.texts { put(Store.utf8(s), text(notesDir, id)) { failed.texts.append((id, s)) } }
            if let m = job.meta { put(m, metaURL) { failed.meta = m } }
            // Only once the list says they are going: a listed note with no file would come back empty.
            if job.meta == nil || failed.meta != nil { failed.removals = job.removals }
            else { for id in job.removals { try? fm.removeItem(at: text(notesDir, id)) } }
            // sync.json last, and only over what is all on disk: it would call the rest saved.
            if failed.isEmpty && !failures.any {
                if let s = job.sync { put(s, syncURL) { failed.sync = s } }
                for (id, s) in job.bases where s == nil { try? fm.removeItem(at: text(baseDir, id)) }
            } else {
                failed.sync = job.sync ?? Data()
                failed.bases += job.bases.filter { $0.1 == nil }
            }
            if !failed.isEmpty { failed.aside = aside; failures.add(failed, why) }
        }
        if wait { queue.sync(execute: run) } else { queue.async(execute: run) }
        if wait { retryFailed() } else {
            queue.async { [failures, had = trouble != nil] in
                if failures.any || had { DispatchQueue.main.async { MainActor.assumeIsolated { self.retryFailed() } } }
            }
        }
    }

    nonisolated static func utf8(_ s: NSString) -> Data {
        s.data(using: String.Encoding.utf8.rawValue) ?? Data((s as String).utf8)
    }

    private func metaData(_ library: Library, removing: Set<UUID>) -> Data? {
        // JSONSerialization stops the process on a non-finite number (an Objective-C exception, which try? does not
        // catch): every number is made finite before it gets there.
        func f(_ x: Double) -> Double { x.isFinite ? x : 0 }
        let list: [[String: Any]] = library.notes.map { n in
            ["id": n.id.uuidString, "title": n.title, "created": f(n.created.timeIntervalSince1970),
             "modified": f(n.modified.timeIntervalSince1970), "position": f(n.position), "renamed": n.renamed, "pinned": n.pinned]
        }
        var root: [String: Any] = ["version": 1, "sort": library.sort.rawValue, "ascending": library.ascending,
                                   "textSize": library.textSize, "settingsModified": f(library.settingsModified), "notes": list,
                                   "removing": removing.map(\.uuidString)]
        if let open = library.lastOpen { root["lastOpen"] = open.uuidString }
        return try? JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
    }

    // MARK: loading

    /// Reads everything. A broken notes.json or a broken entry costs only titles and order: every text file still
    /// becomes a note. A text that is not valid UTF-8 is read with U+FFFD in place of the bad bytes.
    func load() -> Loaded {
        var out = Loaded()
        let fm = FileManager.default
        let list = Self.read(metaURL)
        if case .denied = list { locked = true; return out }
        locked = false
        var root: [String: Any] = [:]
        if case .data(let d) = list, let r = try? JSONSerialization.jsonObject(with: d) as? [String: Any] { root = r }
        else if case .absent = list {} else { unreadable.insert(metaURL) }
        if let s = root["sort"] as? String, let sort = Library.Sort(rawValue: s) { out.sort = sort }
        if let a = root["ascending"] as? Bool { out.ascending = a }
        if let t = root["textSize"] as? Int { out.textSize = Library.closestTextSize(t) }
        if let t = root["settingsModified"] as? Double, t.isFinite { out.settingsModified = t }
        out.lastOpen = (root["lastOpen"] as? String).flatMap(UUID.init(uuidString:))
        let removing = Set(((root["removing"] as? [String]) ?? []).compactMap(UUID.init(uuidString:)))
        out.repaired = !removing.isEmpty || (root.isEmpty && fm.fileExists(atPath: metaURL.path))

        struct Entry { var id: UUID; var title: String?; var created: Date?; var modified: Date?; var position: Double?; var renamed: Bool; var pinned = false }
        var entries: [Entry] = []
        var listed = Set<UUID>()
        for e in (root["notes"] as? [Any]) ?? [] {
            guard let d = e as? [String: Any], let id = (d["id"] as? String).flatMap(UUID.init(uuidString:)),
                  !listed.contains(id), !removing.contains(id) else { continue }
            listed.insert(id)
            func date(_ k: String) -> Date? { (d[k] as? Double).flatMap { $0.isFinite ? Sync.sane(Date(timeIntervalSince1970: $0)) : nil } }
            entries.append(Entry(id: id, title: (d["title"] as? String).flatMap { $0.isEmpty ? nil : $0 },
                                 created: date("created"), modified: date("modified"),
                                 position: (d["position"] as? Double).flatMap(Sync.sane),
                                 renamed: d["renamed"] as? Bool ?? false, pinned: d["pinned"] as? Bool ?? false))
        }
        // Files the list does not name.
        let files = (try? fm.contentsOfDirectory(at: notesDir, includingPropertiesForKeys: [.creationDateKey, .contentModificationDateKey])) ?? []
        for f in files where f.pathExtension == "txt" {
            guard let id = UUID(uuidString: f.deletingPathExtension().lastPathComponent) else { continue }
            if removing.contains(id) { try? fm.removeItem(at: f); continue }
            guard !listed.contains(id) else { continue }
            let v = try? f.resourceValues(forKeys: [.creationDateKey, .contentModificationDateKey])
            entries.append(Entry(id: id, title: nil, created: v?.creationDate, modified: v?.contentModificationDate, position: nil, renamed: false))
            listed.insert(id)
            out.repaired = true
        }
        // Texts are decoded in parallel: ~37 ms for 10 M characters each, on as many cores as there are notes.
        let urls = entries.map { textURL($0.id) }
        let slots = Slots(urls.count)
        DispatchQueue.concurrentPerform(iterations: urls.count) { i in
            // Each iteration writes only its own slot in raw buffers (no Swift Array CoW mutation).
            switch Self.read(urls[i]) {
            case .data(let d): slots.texts[i] = Store.decode(d)
            case .absent: slots.missing[i] = true
            case .denied, .failed: slots.missing[i] = true; slots.bad[i] = true
            }
        }
        var maxPosition = entries.compactMap(\.position).max() ?? 0
        let now = Date()
        for (i, e) in entries.enumerated() {
            if slots.missing[i] { out.missingText.append(e.id) }
            if slots.bad[i] { unreadable.insert(urls[i]) }
            if e.title == nil { out.unnamed.append(e.id) }
            let storage = NSTextStorage(string: (slots.texts[i] ?? "") as String)
            let position: Double
            if let p = e.position { position = p } else { maxPosition += 1; position = maxPosition }
            out.notes.append(Note(id: e.id, title: e.title ?? "", created: e.created ?? e.modified ?? now,
                                  modified: e.modified ?? e.created ?? now, position: position,
                                  renamed: e.title != nil && e.renamed, pinned: e.pinned, storage: storage))
        }
        // Default names for notes whose list entry was lost, the lowest free ones, oldest first.
        var taken = Set(out.notes.map(\.title))
        var k = 1
        for n in out.notes.sorted(by: { $0.created < $1.created }) where n.title.isEmpty {
            while taken.contains(Ordinal.noteName(k)) { k += 1 }
            n.title = Ordinal.noteName(k); taken.insert(n.title)
        }
        missingText = out.missingText; unnamed = out.unnamed
        return out
    }

    private enum Read { case data(Data), absent, denied, failed }
    /// «Not there» told apart from «there and not readable»; `denied` is iOS's data protection before the first unlock.
    nonisolated private static func read(_ url: URL) -> Read {
        do { return .data(try Data(contentsOf: url)) }
        catch let e as CocoaError where e.code == .fileReadNoSuchFile || e.code == .fileNoSuchFile { return .absent }
        catch {
            #if os(iOS)
            if !FileManager.default.fileExists(atPath: url.path) { return .absent }
            let posix = (error as NSError).userInfo[NSUnderlyingErrorKey] as? NSError
            if posix?.domain == NSPOSIXErrorDomain, posix?.code == Int(EPERM) || posix?.code == Int(EACCES) { return .denied }
            #endif
            return .failed
        }
    }

    /// Fixed raw buffers so concurrentPerform can write disjoint slots without Swift Array CoW races.
    private final class Slots: @unchecked Sendable { // disjoint raw buffer indices written per concurrentPerform iteration
        let count: Int
        let texts: UnsafeMutablePointer<NSString?>
        let missing: UnsafeMutablePointer<Bool>
        let bad: UnsafeMutablePointer<Bool>
        init(_ n: Int) {
            count = n
            texts = .allocate(capacity: n)
            texts.initialize(repeating: nil, count: n)
            missing = .allocate(capacity: n)
            missing.initialize(repeating: false, count: n)
            bad = .allocate(capacity: n)
            bad.initialize(repeating: false, count: n)
        }
        deinit {
            texts.deinitialize(count: count)
            texts.deallocate()
            missing.deinitialize(count: count)
            missing.deallocate()
            bad.deinitialize(count: count)
            bad.deallocate()
        }
    }

    nonisolated static func decode(_ data: Data) -> NSString {
        // NSString straight from UTF-8: a text storage made from it takes 2 ms for 10 M characters, against 57 ms
        // from a Swift String, which must first be converted to UTF-16 (measured).
        if let s = NSString(data: data, encoding: String.Encoding.utf8.rawValue) { return s }
        return String(decoding: data, as: UTF8.self) as NSString
    }

    /// What Sync stored, and the bases of notes with unsynced edits.
    func loadSync() -> (state: Data?, bases: [UUID: NSString]) {
        var state: Data?
        switch Self.read(syncURL) {
        case .data(let d): state = d
        case .absent: break
        case .denied, .failed: unreadable.insert(syncURL)
        }
        var bases: [UUID: NSString] = [:]
        for f in (try? FileManager.default.contentsOfDirectory(at: baseDir, includingPropertiesForKeys: nil)) ?? [] {
            guard let id = UUID(uuidString: f.deletingPathExtension().lastPathComponent), let d = try? Data(contentsOf: f) else { continue }
            bases[id] = Store.decode(d)
        }
        lastSync = state
        return (state, bases)
    }
}
