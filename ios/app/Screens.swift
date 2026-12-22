// The two screens, Apple Notes' way: the list of notes (names only) and the editor, one push apart. The app opens on
// the editor with the last note; the list is the system Back, a swipe from the left edge.
import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct RootView: View {
    @Environment(Model.self) private var model

    var body: some View {
        @Bindable var model = model
        NavigationStack(path: $model.path) {
            ListScreen()
                .navigationDestination(for: Route.self) { _ in EditorScreen() }
        }
        .onChange(of: model.path) { old, new in
            if new.isEmpty { model.showListBar() }
            if new.isEmpty, !old.isEmpty { model.leftEditor() }
        }
        .background {
            UndoResponder(trigger: "\(model.path.count) \(model.keyboardUp) \(model.editingEnded)", active: !model.keyboardUp,
                          onList: { [model] in model.path.isEmpty })
        }
    }
}

// MARK: the list

struct ListScreen: View {
    @Environment(Model.self) private var model
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.dynamicTypeSize) private var typeSize
    @State private var renaming: UUID?
    @State private var scrollY: CGFloat = 0
    @State private var newName = ""

    var body: some View {
        @Bindable var model = model
        // The iPad's two columns: no list selection outside Select Notes; the open note is marked (OpenMark) and a
        // tap on a row opens it, as the rows of Notes' and Messages' lists on the iPad.
        List(selection: model.split && !model.selecting ? nil : $model.selection) {
            let shown = model.shownRows
            let pinned = shown.filter(\.pinned), rest = shown.filter { !$0.pinned }
            if !pinned.isEmpty {
                Section { rows(pinned, pinned: true) } header: { Text("Pinned").padding(.leading, model.split ? OpenMark.inset : 0) }   // Notes' own heading
            }
            Section { rows(rest, pinned: false) }
        }
        .environment(\.editMode, .constant(model.selecting ? .active : .inactive))
        .onScrollGeometryChange(for: CGFloat.self) { $0.contentOffset.y + $0.contentInsets.top } action: { _, y in scrollY = y }
        .overlay {
            // Over the list but moved with its scroll and rubber band, as Notes' «No Notes»: nothing re-lays out.
            if model.shownRows.isEmpty {
                Group {
                    if model.rows.isEmpty { ContentUnavailableView("No Notes", systemImage: "note.text") }
                    else { ContentUnavailableView.search(text: model.query) }
                }
                .offset(y: -scrollY)
                .allowsHitTesting(false)
            }
        }
        .animation(.default, value: model.rows)
        .navigationTitle(model.selecting ? selectedTitle : "Notes")
        .navigationSubtitle(model.selecting ? "" : (model.rows.isEmpty ? "No Notes" : model.rows.count == 1 ? "1 Note" : "\(model.rows.count) Notes"))
        .modifier(ListSearch(shown: model.listBarShown, split: model.split, query: $model.query, requests: model.searchRequests))
        .modifier(SidebarGlass(split: model.split))
        .modifier(ListTitleMode(split: model.split, selecting: model.selecting))
        .toolbar { toolbar }
        .alert("Rename", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } })) {
            TextField("Name", text: $newName)
                .writingToolsBehavior(.disabled)
            Button("Cancel", role: .cancel) { renaming = nil }
            Button("Rename") {
                if let id = renaming, let n = model.library.note(id: id) { model.library.rename(n, to: newName) }
                renaming = nil
            }
        }
    }

    /// Notes' row: the name, then the time it was edited and the first text, as much as fits.
    /// `open`: the iPad's open note, white on the accent (OpenMark).
    private func label(_ row: Row, open: Bool = false) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            // At the accessibility sizes a line holds about ten letters: «Twenty-First» and «Twenty-Fifth» read the same.
            Text(row.title).font(.headline).lineLimit(typeSize.isAccessibilitySize ? 2 : 1).foregroundStyle(open ? Color.white : Color.primary)
            Text(NoteDate.text(row.modified) + "  " + (row.preview.isEmpty ? "No additional text" : row.preview))
                .font(.subheadline)
                .foregroundStyle(open ? Color.white.opacity(contrast == .increased ? 1 : 0.85) : Color(uiColor: .secondaryLabel))   // not the button's tint
                .lineLimit(typeSize.isAccessibilitySize ? 3 : 1)
        }
        .padding(.vertical, 2)
        .frame(maxWidth: .infinity, alignment: .leading)
        .contentShape(Rectangle())
    }

    @ViewBuilder private func rows(_ list: [Row], pinned: Bool) -> some View {
        // The iPad: the open note, and the separators that would touch its mark, as Notes draws its selected row.
        let openID = model.split && !model.selecting ? model.current?.id : nil
        let openAt = list.firstIndex { $0.id == openID }
        ForEach(Array(list.enumerated()), id: \.element.id) { i, row in
            let isOpen = openAt == i
            Button { model.open(row.id) } label: { label(row, open: isOpen) }
            // VoiceOver: which note is open beside the list, and which rows stand under «Pinned».
            .accessibilityAddTraits(isOpen ? .isSelected : [])
            .accessibilityValue(row.pinned ? "Pinned" : "")
            .modifier(SplitRow(split: model.split, open: isOpen))
            .listRowSeparator(openAt.map { $0 == i || $0 == i + 1 } == true ? .hidden : .automatic, edges: .bottom)
            .swipeActions(edge: .leading, allowsFullSwipe: true) {
                // Notes' orange pin.
                Button { model.togglePin([row.id]) } label: {
                    Label(row.pinned ? "Unpin" : "Pin", systemImage: row.pinned ? "pin.slash.fill" : "pin.fill")
                }
                .tint(.orange)
            }
            .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                Button(role: .destructive) { model.delete([row.id]) } label: { Label("Delete", systemImage: "trash") }
            }
            .contextMenu {
                ControlGroup {
                    Button { model.copy([row.id]) } label: { Label("Copy", systemImage: "doc.on.doc") }
                    Button(role: .destructive) { model.delete([row.id]) } label: { Label("Delete", systemImage: "trash") }
                }
                Button { model.togglePin([row.id]) } label: {
                    Label(row.pinned ? "Unpin Note" : "Pin Note", systemImage: row.pinned ? "pin.slash" : "pin")
                }
                Button { newName = row.title; renaming = row.id } label: { Label("Rename", systemImage: "pencil") }
            } preview: {
                NotePreview(note: model.library.note(id: row.id))
            }
            .modifier(RowDrag(split: model.split, id: row.id, title: row.title, library: model.library))
        }
        .onMove(perform: model.sort == .manual && model.found == nil ? { model.move(pinned: pinned, from: $0, to: $1) } : nil)
    }

    /// The iPad: a row dragged out of the list (to another app, to Files, into a note) is the note's text, as the Mac's
    /// list gives it (mac/sidebar.swift); read only when the drop asks for it, so a big note costs nothing to lift. The
    /// manual order's own reordering goes on through `onMove`. The iPhone's list stays as released.
    private struct RowDrag: ViewModifier {
        let split: Bool
        let id: UUID
        let title: String
        let library: Library
        func body(content: Content) -> some View {
            if split { content.itemProvider { [id, title, library] in ListScreen.dragProvider(id: id, title: title, library: library) } } else { content }
        }
    }
    /// RowDrag's item: the note's text as UTF-8, made when the drop asks for it (a function of its own for DropTests).
    static func dragProvider(id: UUID, title: String, library: Library) -> NSItemProvider {
        let p = NSItemProvider()
        p.suggestedName = title
        p.registerDataRepresentation(for: .utf8PlainText, visibility: .all) { [library, id] done in
            // The text copied on the main thread (~1 ms for 10 M characters), its UTF-8 made off it: made on the main
            // thread it stopped the screen while a big note was dropped (code review 2026-12-13, M2).
            Task { @MainActor in
                let snap = library.note(id: id)?.textSnapshot
                let data = await Task.detached(priority: .userInitiated) { snap.map(Store.utf8) ?? Data() }.value
                done(data, nil)
            }
            return nil
        }
        return p
    }

    /// The search field comes with the bottom bar, never before it. Without the bar's search item iOS puts the field
    /// in the navigation bar under the large title, and on iOS 26.0 a Back into that list (or the field moving from
    /// there to the bar mid-pop) kept the List and its bars re-laying each other out for ever: the app froze at 100 %
    /// CPU (LaunchTests.testLaunchBackOpen; gone with the title inline or the field in the bar, 2026-12-02).
    private struct ListSearch: ViewModifier {
        let shown: Bool
        /// The iPad's two columns: the field stands at the top of the list, as in the iPad's Notes and Mail (the list
        /// column has no bottom bar there: New Note is over the note).
        let split: Bool
        @Binding var query: String
        /// Model.searchRequests: Note List Search (⌃⌘F) puts the keys in the field.
        let requests: Int
        @FocusState private var focused: Bool
        func body(content: Content) -> some View {
            if split {
                content.searchable(text: $query, placement: .navigationBarDrawer(displayMode: .always))
                    .searchFocused($focused)
                    .onChange(of: requests) { focused = true }
            }
            else if shown { content.searchable(text: $query) } else { content }
        }
    }

    /// The iPhone: a large title, inline while selecting, as Notes. The iPad's list column: Notes' own form there, the
    /// title and the count as one small block at the column's leading edge, the buttons at its trailing edge (the
    /// editor role puts an inline title leading; App Store pictures of Notes on iPadOS 27, 2026-12-13). It replaced
    /// `inlineLarge` (27) and `large` (26), whose bold title stood a size above Notes' and above the rows' names; the
    /// owner's look at round 1 (2026-12-12) asked for the title leading, not centred between the edge and the buttons.
    private struct ListTitleMode: ViewModifier {
        let split: Bool
        let selecting: Bool
        func body(content: Content) -> some View {
            if split { content.navigationBarTitleDisplayMode(.inline).toolbarRole(.editor) }
            else { content.navigationBarTitleDisplayMode(selecting ? .inline : .large) }
        }
    }

    /// The iPad's list column is the system's sidebar: its glass is drawn over what the column holds, so the list's own
    /// opaque background (black in dark) came out a light grey there (101,106,109 against Files' and Reminders' 12-24 on
    /// the A16 simulator, iPadOS 27.2, 2026-12-12 night). Clear, the column is the system's glass, as in Apple's apps.
    private struct SidebarGlass: ViewModifier {
        let split: Bool
        func body(content: Content) -> some View {
            // Plain rows on the glass, as Notes' and Messages' lists on the iPad (the inset cards are the iPhone's).
            if split { content.listStyle(.plain).scrollContentBackground(.hidden).containerBackground(.clear, for: .navigation) }
            else { content }
        }
    }

    /// The open note's row on the iPad: the accent under it, inset from the column's edges, as the selected row of
    /// Notes and Messages on iPadOS 27 (measured on their pictures: 16 pt from each edge, corners about 18 pt on a
    /// 60-pt row in Notes).
    private struct OpenMark: View {
        static let inset: CGFloat = 16
        @Environment(\.colorSchemeContrast) private var contrast
        /// With Increase Contrast the dark appearance's blue turns paler, 2.2:1 under the row's white text; the light
        /// one's (4.6:1) serves both.
        private var fill: Color {
            guard contrast == .increased else { return .accentColor }
            return Color(uiColor: .systemBlue.resolvedColor(with: UITraitCollection { $0.userInterfaceStyle = .light; $0.accessibilityContrast = .high }))
        }
        var body: some View {
            RoundedRectangle(cornerRadius: 18, style: .continuous).fill(fill).padding(.horizontal, Self.inset)
        }
    }

    /// The iPad's row: the mark's inset again inside it, so the text stands clear of the accent's edge and the
    /// separators start under the text; and a clear background, as the glass must show through (iPadOS 26.0 draws plain
    /// rows on a light background of their own, 27 does not: iPad 9 and A16 simulators, 2026-12-13).
    private struct SplitRow: ViewModifier {
        let split: Bool
        let open: Bool
        func body(content: Content) -> some View {
            if split {
                content
                    .listRowInsets(EdgeInsets(top: 6, leading: 2 * OpenMark.inset, bottom: 6, trailing: 2 * OpenMark.inset))
                    .listRowBackground(Group { if open { OpenMark() } else { Color.clear } })
            } else { content }
        }
    }

    private var selectedTitle: String { "\(model.picked.count) selected" }   // Notes' own words: «%@ selected»

    @ToolbarContentBuilder private var toolbar: some ToolbarContent {
        if model.selecting { selectToolbar } else { listToolbar }
    }

    @ToolbarContentBuilder private var listToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarTrailing) {
            Menu {
                Button { model.selecting = true } label: { Label("Select Notes", systemImage: "checkmark.circle") }
                    .disabled(model.rows.isEmpty)
                SortMenu()
            } label: {
                Label("More", systemImage: "ellipsis")
            }
        }
        // At launch straight into the editor SwiftUI drew this bottom bar (Search, New Note) over the editor for
        // ~0.4 s: it joins once the list is first in front or the launch has settled (Model.listBarShown).
        if model.listBarShown, !model.split {
            DefaultToolbarItem(kind: .search, placement: .bottomBar)
            ToolbarSpacer(.flexible, placement: .bottomBar)
            ToolbarItem(placement: .bottomBar) {
                Button { model.compose() } label: { Label("New Note", systemImage: "square.and.pencil") }
            }
        }
    }

    @ToolbarContentBuilder private var selectToolbar: some ToolbarContent {
        ToolbarItem(placement: .topBarLeading) {
            if model.picked.count == model.shownRows.count {
                Button("Deselect All") { model.deselectAll() }
            } else {
                Button("Select All") { model.selectAll() }
            }
        }
        ToolbarItem(placement: .confirmationAction) {
            Button("Done", systemImage: "checkmark", role: .confirm) { model.selecting = false }
        }
        // With nothing ticked the bar acts on every note, as Notes' Delete All (his word: everything deleted or copied
        // without selecting each).
        ToolbarItem(placement: .bottomBar) {
            Button(model.picked.isEmpty ? "Copy All" : "Copy") {
                model.copy(model.picked.isEmpty ? model.shownIDs : model.picked)
                model.selecting = false
            }
        }
        ToolbarSpacer(placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Button(model.allPinned(model.picked) ? "Unpin" : "Pin") {
                model.togglePin(model.picked)
                model.selecting = false
            }
            .disabled(model.picked.isEmpty)
        }
        ToolbarSpacer(placement: .bottomBar)
        ToolbarItem(placement: .bottomBar) {
            Button(model.picked.isEmpty ? "Delete All" : "Delete", role: .destructive) {
                model.delete(model.picked.isEmpty ? model.shownIDs : model.picked)
                if model.rows.isEmpty { model.selecting = false }
            }
        }
    }
}

/// Sort By as in Notes, with Reminders' Manual: the order, then the direction its kind takes (Newest First / Oldest
/// First for dates, Ascending / Descending for titles; the manual order has none). Synced through the core.
struct SortMenu: View {
    @Environment(Model.self) private var model

    var body: some View {
        Menu {
            Picker(selection: Binding(get: { model.sort }, set: { model.setSort($0) })) {
                Text("Manual").tag(Library.Sort.manual)
                Text("Date Edited").tag(Library.Sort.edited)
                Text("Date Created").tag(Library.Sort.created)
                Text("Title").tag(Library.Sort.title)
            } label: { EmptyView() }
            .pickerStyle(.inline)
            if model.sort != .manual {
                Picker(selection: Binding(get: { model.ascending }, set: { model.setAscending($0) })) {
                    if model.sort == .title {
                        Text("Ascending").tag(true)
                        Text("Descending").tag(false)
                    } else {
                        Text("Newest First").tag(false)
                        Text("Oldest First").tag(true)
                    }
                } label: { EmptyView() }
                .pickerStyle(.inline)
            }
        } label: {
            Label("Sort By", systemImage: "arrow.up.arrow.down")
            Text(name)
        }
    }

    private var name: String {
        switch model.sort {
        case .manual: "Manual"
        case .edited: "Date Edited"
        case .created: "Date Created"
        case .title: "Title"
        }
    }
}

/// The long-press preview: the note's first lines, as Notes previews a note.
struct NotePreview: View {
    let note: Note?
    var body: some View {
        let text = note.map { n in n.storage.mutableString.substring(to: min(n.length, 1200)) } ?? ""
        VStack(alignment: .leading, spacing: 8) {
            Text(note?.title ?? "").font(.headline).lineLimit(1)
            Text(text).font(.body).frame(maxWidth: .infinity, alignment: .leading)
            Spacer(minLength: 0)
        }
        .padding(16)
        .frame(width: 320, height: 380, alignment: .topLeading)
        .background(Color(uiColor: .systemBackground))
    }
}

// MARK: the editor

struct EditorScreen: View {
    @Environment(Model.self) private var model

    var body: some View {
        EditorHost(note: model.current?.id, editors: model.editors)
            // The whole screen, the keyboard's part too: the text view keeps its frame and gets room under its text
            // from the keyboard's own notifications, the bar rides on the keyboard (EditorContainer). SwiftUI's keyboard
            // avoidance resized the host in an animation of its own that did not follow the keyboard (the text bobbed).
            .ignoresSafeArea(.all, edges: [.top, .bottom])
            // On the iPad's two columns the bar has room for the name beside its buttons at all times.
            .navigationTitle(Binding(get: { _ = model.titleVersion; return model.keyboardUp && !model.split ? "" : model.current?.title ?? "" },
                                     set: { [note = model.current] in model.rename(note, to: $0) }))
            .navigationBarTitleDisplayMode(.inline)
            .toolbarRole(.editor)
            .toolbar {
                // The iPad's two columns: New Note at the leading edge right after the system's sidebar button, where
                // Notes on iPadOS 26-27 has it next to its column button (his word 2026-12-14); no Done (the keyboard's
                // own key puts it away) and no Back (the sidebar button). The stack (a compact window) keeps the
                // iPhone's New Note over the keyboard, as Notes falls back to its iPhone layout there.
                if model.split {
                    ToolbarItem(placement: .topBarLeading) {
                        Button { model.compose() } label: { Label("New Note", systemImage: "square.and.pencil") }
                    }
                }
                // As Notes on iOS 27: Undo (held: Redo) once there is something to undo, Share and More together,
                // the checkmark while typing. While typing the name steps aside (Notes shows none): beside it the four
                // did not fit, and iOS folded the checkmark into an overflow menu that showed the word «Done».
                if model.canUndo || model.canRedo {
                    ToolbarItem(placement: .topBarTrailing) {
                        // With nothing left to undo a tap opens the menu, so Redo stays in reach: the whole Menu
                        // disabled took its Redo with it, for touch and VoiceOver alike (code review 2026-12-13, M5).
                        if model.canUndo {
                            Menu { redoButton } label: { undoLabel } primaryAction: { model.undo() }
                        } else {
                            Menu { redoButton } label: { undoLabel }
                        }
                    }
                    ToolbarSpacer(.fixed, placement: .topBarTrailing)
                }
                ToolbarItemGroup(placement: .topBarTrailing) {
                    // The share sheet grows out of this button, as in Notes (Editors.share anchors it here).
                    Button { model.editors.share() } label: { Label("Share", systemImage: "square.and.arrow.up") }
                        .disabled(model.facts?.characters == 0)
                    Menu {
                        // Text size as Safari's Page Zoom: small A, the percentage (back to 100 %), big A; the menu
                        // stays open while stepping, the text rewraps under it.
                        ControlGroup {
                            Button { model.editors.stepTextSize(-1) } label: {
                                Label("Smaller", systemImage: "textformat.size.smaller")
                            }
                            .disabled(model.textSize <= Library.textSizes.first!)
                            Button { model.editors.stepTextSize(0) } label: { Text("\(model.textSize)%") }
                                .accessibilityLabel("Text Size \(model.textSize)%, Actual Size")
                            Button { model.editors.stepTextSize(1) } label: {
                                Label("Bigger", systemImage: "textformat.size.larger")
                            }
                            .disabled(model.textSize >= Library.textSizes.last!)
                        }
                        .controlGroupStyle(.compactMenu)
                        .menuActionDismissBehavior(.disabled)
                        Button { model.editors.findInNote() } label: { Label("Find in Note", systemImage: "magnifyingglass") }
                        Button(role: .destructive) { model.deleteOpen() } label: { Label("Delete", systemImage: "trash") }
                    } label: {
                        Label("More", systemImage: "ellipsis")
                    }
                }
                if model.keyboardUp, !model.split {
                    ToolbarItem(placement: .topBarTrailing) {
                        Button("Done", systemImage: "checkmark", role: .confirm) { model.endEditing() }
                    }
                }
            }
    }
}

extension EditorScreen {
    private var redoButton: some View {
        Button { model.redo() } label: { Label("Redo", systemImage: "arrow.uturn.forward") }.disabled(!model.canRedo)
    }
    private var undoLabel: some View { Label("Undo", systemImage: "arrow.uturn.backward") }
}

/// Notes' dates in a row: the time today, «Yesterday», the weekday within a week, else the short date.
enum NoteDate {
    static func text(_ d: Date, now: Date = Date()) -> String {
        let cal = Calendar.current
        if cal.isDateInToday(d) { return d.formatted(date: .omitted, time: .shortened) }
        if cal.isDateInYesterday(d) { return "Yesterday" }
        if let days = cal.dateComponents([.day], from: cal.startOfDay(for: d), to: cal.startOfDay(for: now)).day, days < 7, days > 0 {
            return d.formatted(.dateTime.weekday(.wide))
        }
        return d.formatted(date: .numeric, time: .omitted)
    }
}

struct EditorHost: UIViewRepresentable {
    let note: UUID?
    let editors: Editors

    /// SwiftUI may build a new host before it lets the old one go (a pose change on iPhone Duo, a size-class change):
    /// each host is its own slot, and the slot on screen adopts the one container, so an old host leaving takes
    /// nothing with it.
    final class Slot: UIView {
        weak var editors: Editors?
        override func didMoveToWindow() {
            super.didMoveToWindow()
            if window != nil { editors?.slots.add(self); adopt() }
        }
        /// The note column's slot (NoteController), not the stack's (RootView).
        var inSplitColumn: Bool { sequence(first: self as UIResponder, next: \.next).contains { $0 is NoteController } }
        /// Only the slot of the form in front takes the editor. As the window widens, RootView pushes its editor into the
        /// stack on its way out of the window; taking the editor there left the note column blank (code review
        /// 2026-12-13, M4). Editors.splitChanged hands it to the right slot.
        func adopt() {
            guard let ed = editors, ed.split == inSplitColumn else { return }
            let c = ed.container
            if c.superview !== self {
                c.frame = bounds
                c.autoresizingMask = [.flexibleWidth, .flexibleHeight]
                addSubview(c)
            }
            editors?.showCurrent()
            // The push has reached UIKit: from now on a Back is the person's (Model.editorArrived).
            editors?.model?.editorArrived()
        }
    }

    func makeUIView(context: Context) -> Slot {
        let s = Slot()
        s.editors = editors
        s.preservesSuperviewLayoutMargins = true
        return s
    }

    func updateUIView(_ slot: Slot, context: Context) {
        if slot.window != nil { slot.adopt() } else { editors.showCurrent() }
    }
}

/// Shake to undo and ⌘Z with the keyboard down (the list, a note being read): UIKit asks the first responder for its
/// undo manager and shows nothing when there is none, so an invisible first responder holds whenever no text does;
/// its manager is the window's (the History's).
struct UndoResponder: UIViewRepresentable {
    let trigger: String
    let active: Bool
    /// Read when the delay is over: only the list needs this responder (the editor has its dock). Taken on the editor,
    /// it raced the keyboard of a note opened within the delay of Back.
    let onList: () -> Bool

    final class View: UIView {
        override var canBecomeFirstResponder: Bool { true }
        override var undoManager: UndoManager? { window?.undoManager }
    }

    func makeUIView(context: Context) -> View {
        let v = View()
        v.isUserInteractionEnabled = false
        v.isAccessibilityElement = false
        return v
    }

    func updateUIView(_ v: View, context: Context) {
        guard active else { return }
        // After the push or pop has settled, and only if nothing else (a text field, the search) holds the keyboard.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.5) {
            guard v.window != nil, onList(), !(v.window?.firstResponderIsText ?? false) else { return }
            v.becomeFirstResponder()
        }
    }
}

extension UIWindow {
    /// Whether a text view or field, or the editor's dock, is first responder (found by asking it to report itself).
    var firstResponderIsText: Bool {
        let found = firstResponder
        return found is UITextInput || found is EditorDock
    }
    /// Whether anything in the window holds the input.
    var firstResponderIsSomething: Bool { let f = firstResponder; return f is UIView || f is UIViewController }
    var firstResponder: UIResponder? {
        var found: UIResponder?
        UIApplication.shared.sendAction(#selector(UIResponder.merumReport(_:)), to: nil, from: Box { found = $0 }, for: nil)
        return found
    }
}

final class Box: NSObject {
    let call: (UIResponder) -> Void
    init(_ call: @escaping (UIResponder) -> Void) { self.call = call }
}

extension UIResponder {
    @objc func merumReport(_ sender: Any?) { (sender as? Box)?.call(self) }
}
