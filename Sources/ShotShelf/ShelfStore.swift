import ServiceManagement
import SwiftUI
import UniformTypeIdentifiers

enum UpdateStatus: Equatable {
    case idle, checking, upToDate, downloading, installing
    case failed(String)
}

/// The global shortcuts you can set: opening the shelf, jumping to search, and three that act on
/// the newest screenshot without opening anything.
enum ShortcutSlot: CaseIterable {
    case open, search, copyNewest, copyNewestText, floatNewest

    var title: String {
        switch self {
        case .open: return "Open shelf"
        case .search: return "Search screenshots"
        case .copyNewest: return "Copy newest shot"
        case .copyNewestText: return "Copy newest text"
        case .floatNewest: return "Float newest shot"
        }
    }

    /// Its name in Settings, under its group's heading.
    var label: String {
        switch self {
        case .open: return "Open"
        case .search: return "Search"
        case .copyNewest: return "Copy"
        case .copyNewestText: return "Copy text"
        case .floatNewest: return "Float on screen"
        }
    }

    /// One of the three that act on the newest screenshot.
    var actsOnNewest: Bool { ![.open, .search].contains(self) }

    var prefsKey: String {
        switch self {
        case .open: return Prefs.openShortcut
        case .search: return Prefs.searchShortcut
        case .copyNewest: return Prefs.copyNewestShortcut
        case .copyNewestText: return Prefs.copyNewestTextShortcut
        case .floatNewest: return Prefs.floatNewestShortcut
        }
    }
}

/// The settings popover's tabs.
enum SettingsTab: String, CaseIterable, Identifiable {
    case general = "General", shortcuts = "Shortcuts", updates = "Updates"
    var id: String { rawValue }
}

struct Toast: Equatable {
    let text: String
    let symbol: String
    /// The move to the Trash its Undo button puts back. No button when nil.
    var undo: UUID?
    let id = UUID()
}

/// Shots just moved to the Trash, so Undo can put them back where they were.
private struct Trashed {
    let original: URL
    let inTrash: URL
    let wasPinned: Bool
}

/// One Trash, Tidy or auto-tidy, which Undo puts back as a whole.
private struct TrashEntry {
    let id = UUID()
    var items: [Trashed]
}

@MainActor
final class ShelfStore: ObservableObject {
    /// In display order: the first one gets the big slot.
    @Published private(set) var shots: [Shot] = []
    @Published private(set) var thumbnails: [URL: NSImage] = [:]
    /// Smaller thumbnails for the Show All grid, loaded as its cells appear.
    @Published private(set) var minis: [URL: NSImage] = [:]
    @Published private(set) var pinned: Set<String>
    /// Folders shown as chips under the grid; dropping a shot on one moves it there.
    @Published private(set) var folders: [URL]
    /// The text read from each shot, by path. Powers Copy Text, search and smart names.
    @Published private(set) var texts: [String: String] {
        didSet { linkCache = [:] }
    }
    /// What the QR codes in each shot say, by path.
    @Published private(set) var codes: [String: [String]] {
        didSet { linkCache = [:] }
    }
    /// How many shots are still waiting to have their text read.
    @Published private(set) var indexing = 0
    @Published private(set) var folderReadable = true
    /// Shots taken since the panel was last opened: the menu bar badge.
    @Published private(set) var newCount = 0
    /// Shots newer than this get a dot while the panel is open.
    @Published private(set) var freshSince = Date()
    @Published private(set) var toast: Toast?
    @Published private(set) var launchAtLogin = SMAppService.mainApp.status == .enabled
    /// The hovered shot, which arrow keys also move, so it doubles as the keyboard selection.
    @Published var hovered: URL?
    /// The shelf is on screen, so its orb can move (it holds still while the shelf is closed).
    @Published var panelVisible = false
    /// Shots picked with ⌘-click or ⇧-click (or ⌘A), which the footer's actions and keys then act on
    /// together. Shared by the shelf and search.
    @Published var selection: Set<URL> = []
    /// The shot being dragged and what it's over, while rearranging or filing.
    @Published var dragging: URL?
    /// True while the whole selection is being dragged, from the footer's stack.
    @Published var draggingSelection = false
    @Published var dropTarget: URL?
    @Published var dropFolder: URL?
    @Published var confirmingTidy = false
    @Published var showSettings = false {
        didSet { if !showSettings { cancelRecording() } }
    }
    @Published var settingsTab = SettingsTab.general {
        didSet { if settingsTab != .shortcuts { cancelRecording() } }
    }
    /// Small, medium or large: bigger panels show bigger tiles and more of them.
    @Published var panelSize: PanelSize {
        didSet {
            UserDefaults.standard.set(panelSize.rawValue, forKey: Prefs.panelSize)
            Task { await loadThumbnails() }
        }
    }
    @Published private(set) var shortcuts: [ShortcutSlot: Shortcut] = [:]
    /// Which shortcut is waiting for you to press keys, if any.
    @Published private(set) var recording: ShortcutSlot?
    /// A newer signed release on GitHub, once a check has found one.
    @Published private(set) var availableUpdate: AvailableUpdate?
    @Published private(set) var updateStatus: UpdateStatus = .idle
    @Published var showUpdate = false
    @Published var showAll = false {
        didSet { if showAll && !oldValue { searchFocused = true } }
    }
    @Published var query = ""
    /// The selected shot in search, moved by the arrow keys and the pointer.
    @Published var searchSelection: URL?
    /// Whether typing goes to the search field (true) or the arrow keys drive the results (false).
    @Published var searchFocused = true
    /// Up to 20 capture sizes, shown in the capture bar under the shelf.
    @Published private(set) var presets: [CapturePreset]
    /// The add/edit form for a preset, while it's open.
    @Published var presetEditor: PresetDraft?
    @Published var hoveredPreset: UUID?
    /// The first-launch card. Nothing is read from the screenshot folder until it's dismissed, so
    /// macOS asks for access only after the card has said why.
    @Published private(set) var showWelcome = false
    /// The shot just taken, in the pop-up under the menu bar icon while the shelf is closed.
    @Published private(set) var popup: Shot?
    @Published private(set) var popupImage: NSImage?
    /// The pointer is over the pop-up, which keeps it open.
    @Published var popupHovered = false
    /// Unpinned shots that are near-copies of a newer one; Tidy offers them along with older shots.
    @Published private(set) var duplicates: [Shot] = []
    /// How long each screen recording runs, in seconds.
    @Published private(set) var durations: [URL: Double] = [:]
    /// The text in the system's translation popover over the shelf, while it's open.
    @Published var translation = ""
    @Published var showTranslation = false
    /// Where the last capture size (or Again) captured, for Again.
    @Published private(set) var lastCaptureArea: CGRect?
    /// Captures wait three seconds first, to open a menu or hover over something.
    @Published var captureTimer = UserDefaults.standard.bool(forKey: Prefs.captureTimer) {
        didSet { UserDefaults.standard.set(captureTimer, forKey: Prefs.captureTimer) }
    }

    /// Where copies go. Self-tests swap in a clipboard of their own, so yours is left alone.
    static var clipboard = NSPasteboard.general

    let folder = ShotScanner.folder
    let iconAnimator = IconAnimator()
    /// True for the static store `--render` draws; it never touches files or the menu bar.
    let isPreview: Bool
    /// The panel's window, so keyboard shortcuts only act while it's the one in front.
    weak var panelWindow: NSWindow?
    /// The search panel beside it, which gets its own keys.
    weak var searchWindow: NSWindow?
    /// Set by the status item, which owns the panel.
    var togglePanel: (() -> Void)?
    var closePanel: (() -> Void)?

    private var watcher: FolderWatcher?
    private var captureOverlay: CaptureOverlay?
    private var hotKeys: [ShortcutSlot: HotKey] = [:]
    /// The open markup and recording editors.
    private(set) var editors: [EditorWindow] = []
    private var popupTask: Task<Void, Never>?
    /// How each shot looks, by path, for finding near-identical ones.
    private var fingerprints: [String: ShotTools.Fingerprint]
    private var floaters: [FloatingShot] = []
    /// What each Trash, Tidy and auto-tidy moved, oldest first, until it's undone.
    private var trashHistory: [TrashEntry] = []
    /// What auto-tidy moved while the shelf was closed, to tell you about when it next opens.
    private var untoldTidy: UUID?
    /// Paths of old shots you put back from the Trash, which auto-tidy then leaves alone.
    private var spared = ShelfStore.loadPaths(Prefs.spared)
    /// Paths of copies ShotShelf made (marked up, combined, GIFs), which aren't news to you.
    private var ownCopies = ShelfStore.loadPaths(Prefs.ownCopies)
    /// Which file sits at each path, to recognise a shot that's been renamed.
    private var fileIDs = UserDefaults.standard.dictionary(forKey: Prefs.fileIDs) as? [String: String] ?? [:]
    /// Counts folder scans, so one that finishes late never overwrites a newer one.
    private var scansStarted = 0
    private var lastScanUsed = 0
    /// Where the last ⌘- or ⇧-click landed, so the next ⇧-click selects the range from it.
    private var selectionAnchor: URL?
    private var linkCache: [String: [ShotLink]] = [:]
    private var knownPaths: Set<String>?
    /// Paths already treated as new arrivals, including the names they were renamed to.
    private var handled: Set<String> = []
    /// Paths whose text is being read right now, so indexing doesn't read them twice.
    private var reading: Set<String> = []
    private var loadingMinis: Set<URL> = []
    private var isIndexing = false

    /// A static store for rendering the panel without a menu bar (see `--render`).
    init(preview shots: [Shot]) {
        isPreview = true
        panelSize = Self.loadPanelSize()
        pinned = Self.loadPinned()
        folders = Self.loadFolders()
        texts = Self.loadTexts()
        codes = Self.loadCodes()
        fingerprints = Self.loadFingerprints()
        presets = Self.loadPresets()
        self.shots = Self.arranged(shots)
        freshSince = Date(timeIntervalSince1970: UserDefaults.standard.double(forKey: Prefs.lastSeen))
        for shot in self.shots.prefix(panelSize.slots) { thumbnails[shot.url] = ShotScanner.thumbnail(shot.url) }
    }

    init() {
        isPreview = false
        let defaults = UserDefaults.standard
        defaults.register(defaults: [
            Prefs.smartNames: true,
            Prefs.iconAnimation: true,
            Prefs.autoUpdates: true,
            Prefs.searchEyes: true,
            Prefs.capturePopup: true,
        ])
        panelSize = Self.loadPanelSize()
        let legacy = Shortcut.legacy(defaults.string(forKey: Prefs.hotKey)) ?? .openDefault
        shortcuts = Dictionary(uniqueKeysWithValues: ShortcutSlot.allCases.compactMap { slot in
            Self.loadShortcut(slot.prefsKey, fallback: slot == .open ? legacy : nil).map { (slot, $0) }
        })
        pinned = Self.loadPinned()
        folders = Self.loadFolders()
        texts = Self.loadTexts()
        codes = Self.loadCodes()
        fingerprints = Self.loadFingerprints()
        presets = Self.loadPresets()
        // People updating from before the welcome card have used the app already, so skip it for them.
        if defaults.object(forKey: Prefs.welcomed) == nil {
            defaults.set(defaults.double(forKey: Prefs.lastSeen) != 0, forKey: Prefs.welcomed)
        }
        showWelcome = !defaults.bool(forKey: Prefs.welcomed) && ShotScanner.testFolder == nil
        applyHotKeys()
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
            let consumed = MainActor.assumeIsolated {
                guard let self else { return false }
                if let slot = self.recording {
                    self.record(event, for: slot)
                    return true
                }
                // Leave typing in text fields (like search) alone.
                if event.window === self.searchWindow { return self.handleSearchKey(event) }
                guard event.window === self.panelWindow, !(event.window?.firstResponder is NSText) else { return false }
                return self.handleKey(event)
            }
            return consumed ? nil : event
        }
        // Save right away, so text carried over from an older version's plain files is kept sealed
        // rather than only in memory until the next screenshot.
        saveTexts()
        if !showWelcome { start() }
    }

    /// Starts watching and reading the screenshot folder, which is when macOS asks for access to it.
    private func start() {
        let defaults = UserDefaults.standard
        // On first launch, count only shots taken from now on as new.
        if defaults.double(forKey: Prefs.lastSeen) == 0 { defaults.set(Date().timeIntervalSince1970, forKey: Prefs.lastSeen) }
        watcher = FolderWatcher(folder) { [weak self] in
            MainActor.assumeIsolated { self?.folderChanged() }
        }
        Task {
            while !Task.isCancelled {
                await refresh()
                autoTidy()
                await checkForUpdatesIfDue()
                // The watcher catches new shots instantly; this just picks up auto-tidy and missed events.
                try? await Task.sleep(for: .seconds(600))
            }
        }
    }

    func finishWelcome() {
        guard showWelcome else { return }
        showWelcome = false
        UserDefaults.standard.set(true, forKey: Prefs.welcomed)
        start()
    }

    var visible: ArraySlice<Shot> { shots.prefix(panelSize.slots) }
    var todayCount: Int { shots.filter { Calendar.current.isDateInToday($0.date) }.count }

    /// Shots whose name or text matches the search, in shelf order.
    var searchResults: [Shot] {
        let q = query.trimmingCharacters(in: .whitespaces)
        guard !q.isEmpty else { return shots }
        return shots.filter {
            $0.url.deletingPathExtension().lastPathComponent.localizedStandardContains(q)
                || texts[$0.url.path]?.localizedStandardContains(q) == true
        }
    }

    func isPinned(_ shot: Shot) -> Bool { pinned.contains(shot.url.path) }

    // MARK: - Loading

    func refresh() async {
        let folder = folder
        scansStarted += 1
        let scan = scansStarted
        let (scanned, ids) = await Task.detached { () -> ([Shot]?, [String: String]) in
            let shots = ShotScanner.scan(folder)
            let ids = (shots ?? []).compactMap { shot in ShotScanner.fileID(shot.url).map { (shot.url.path, $0) } }
            return (shots, Dictionary(ids, uniquingKeysWith: { first, _ in first }))
        }.value
        guard scan > lastScanUsed else { return }
        lastScanUsed = scan
        folderReadable = scanned != nil
        if scanned != nil { followRenames(ids) }
        shots = Self.arranged(scanned ?? [])
        updateNewCount()
        let live = Set(shots.map(\.url))
        minis = minis.filter { live.contains($0.key) }
        selection = selection.filter(live.contains)
        detectArrivals()
        indexText()
        updateDuplicates()
        await loadThumbnails()
    }

    /// Counts the shots you haven't seen for the menu bar badge. With the shelf open you're looking at
    /// them, so they count as seen. Copies ShotShelf made itself never count.
    private func updateNewCount() {
        let defaults = UserDefaults.standard
        let lastSeen = defaults.double(forKey: Prefs.lastSeen)
        guard !panelVisible else {
            // Never past now, or a file dated in the future would hide every real one until then.
            let newest = min(shots.map(\.date.timeIntervalSince1970).max() ?? 0, Date().timeIntervalSince1970)
            if newest > lastSeen { defaults.set(newest, forKey: Prefs.lastSeen) }
            newCount = 0
            return
        }
        newCount = shots.filter { $0.date.timeIntervalSince1970 > lastSeen && !ownCopies.contains($0.url.path) }.count
    }

    /// New since the shelf was last open, for the dot on its tile.
    func isFresh(_ shot: Shot) -> Bool { shot.date > freshSince && !ownCopies.contains(shot.url.path) }

    /// Notes a copy ShotShelf is about to save, so it's neither announced nor counted as a new shot.
    private func expectOwnCopy(_ url: URL) {
        handled.insert(url.path)
        ownCopies.insert(url.path)
        Self.savePaths(ownCopies, Prefs.ownCopies)
    }

    /// A shot renamed in Finder is the same file under a new path, so its pin, text and spot go with
    /// it. That also works for one renamed while ShotShelf wasn't running.
    private func followRenames(_ ids: [String: String]) {
        let appeared = Dictionary(ids.filter { fileIDs[$0.key] != $0.value }.map { ($0.value, $0.key) },
                                  uniquingKeysWith: { first, _ in first })
        for (old, id) in fileIDs where ids[old] == nil {
            guard let new = appeared[id] else { continue }
            carryOver(from: URL(fileURLWithPath: old), to: URL(fileURLWithPath: new))
        }
        guard ids != fileIDs else { return }
        fileIDs = ids
        UserDefaults.standard.set(ids, forKey: Prefs.fileIDs)
    }

    /// Moves everything remembered about a shot to its new path.
    private func carryOver(from old: URL, to new: URL) {
        handled.insert(new.path)  // the same shot, not a new one to announce or name
        if pinned.remove(old.path) != nil {
            pinned.insert(new.path)
            savePinned()
        }
        if spared.remove(old.path) != nil {
            spared.insert(new.path)
            Self.savePaths(spared, Prefs.spared)
        }
        if ownCopies.remove(old.path) != nil {
            ownCopies.insert(new.path)
            Self.savePaths(ownCopies, Prefs.ownCopies)
        }
        if let id = fileIDs.removeValue(forKey: old.path) { fileIDs[new.path] = id }
        if let text = texts.removeValue(forKey: old.path) { texts[new.path] = text }
        if let found = codes.removeValue(forKey: old.path) { codes[new.path] = found }
        if let print = fingerprints.removeValue(forKey: old.path) { fingerprints[new.path] = print }
        saveTexts()
        if let image = thumbnails.removeValue(forKey: old) { thumbnails[new] = image }
        if let image = minis.removeValue(forKey: old) { minis[new] = image }
        if let length = durations.removeValue(forKey: old) { durations[new] = length }
        var order = UserDefaults.standard.stringArray(forKey: Prefs.order) ?? []
        if let i = order.firstIndex(of: old.path) {
            order[i] = new.path
            UserDefaults.standard.set(order, forKey: Prefs.order)
        }
        if hovered == old { hovered = new }
        if searchSelection == old { searchSelection = new }
        if selection.remove(old) != nil { selection.insert(new) }
        if let popup, popup.url == old { self.popup = Shot(url: new, date: popup.date) }
        for floater in floaters where floater.shot.url == old { floater.shot = Shot(url: new, date: floater.shot.date) }
        for editor in editors {
            if let markup = editor.markup, markup.shot.url == old { markup.shot = Shot(url: new, date: markup.shot.date) }
        }
    }

    private func folderChanged() {
        Task {
            await refresh()
            // The screenshot tag can land a moment after the file appears, so look again shortly.
            try? await Task.sleep(for: .seconds(1.5))
            await refresh()
        }
    }

    private func loadThumbnails() async {
        let wanted = Set(visible.map(\.url))
        thumbnails = thumbnails.filter { wanted.contains($0.key) }
        for url in wanted where thumbnails[url] == nil {
            thumbnails[url] = await Task.detached { ShotScanner.thumbnail(url) }.value
        }
        for shot in visible where shot.isVideo && durations[shot.url] == nil {
            durations[shot.url] = await Recording.duration(shot.url)
        }
    }

    func requestMini(_ url: URL) {
        guard minis[url] == nil, !loadingMinis.contains(url) else { return }
        loadingMinis.insert(url)
        Task {
            minis[url] = await Task.detached(priority: .utility) { ShotScanner.thumbnail(url, maxPixels: 300) }.value
            loadingMinis.remove(url)
        }
    }

    /// Puts shots in the order you arranged them. Ones you haven't placed yet (new screenshots) go
    /// first, newest first, so the latest shot always lands in the big slot.
    private static func arranged(_ scanned: [Shot]) -> [Shot] {
        let order = UserDefaults.standard.stringArray(forKey: Prefs.order) ?? []
        let rank = Dictionary(order.enumerated().map { ($1, $0) }, uniquingKeysWith: { first, _ in first })
        let unplaced = scanned.filter { rank[$0.url.path] == nil }
        let placed = scanned.compactMap { s in rank[s.url.path].map { (s, $0) } }.sorted { $0.1 < $1.1 }.map(\.0)
        return unplaced + placed
    }

    /// Drops `url` into `target`'s spot; the shots in between shift over by one.
    func move(_ url: URL, onto target: URL) {
        guard url != target,
              let from = shots.firstIndex(where: { $0.url == url }),
              let to = shots.firstIndex(where: { $0.url == target }) else { return }
        shots.insert(shots.remove(at: from), at: to)
        UserDefaults.standard.set(shots.map(\.url.path), forKey: Prefs.order)
    }

    func panelOpened() {
        let defaults = UserDefaults.standard
        freshSince = Date(timeIntervalSince1970: defaults.double(forKey: Prefs.lastSeen))
        defaults.set(Date().timeIntervalSince1970, forKey: Prefs.lastSeen)
        newCount = 0
        confirmingTidy = false
        dragging = nil
        dismissPopup()
        if let untoldTidy { tellAutoTidy(untoldTidy) }
    }

    // MARK: - New arrivals

    /// Shots that just appeared: the menu bar icon plays its animation, and each one's text is read and
    /// (if smart names are on) used to rename it.
    private func detectArrivals() {
        let paths = Set(shots.map(\.url.path))
        defer { knownPaths = paths }
        guard let known = knownPaths else { return }
        let arrived = shots.filter {
            !known.contains($0.url.path) && !handled.contains($0.url.path) && Date().timeIntervalSince($0.date) < 120
        }
        guard !arrived.isEmpty else { return }
        handled.formUnion(arrived.map(\.url.path))
        if UserDefaults.standard.bool(forKey: Prefs.iconAnimation) { iconAnimator.play() }
        if UserDefaults.standard.bool(forKey: Prefs.capturePopup), panelWindow?.isVisible != true,
           let newest = arrived.max(by: { $0.date < $1.date }) {
            showPopup(newest)
        }
        let app = Self.frontmostAppName()
        for shot in arrived {
            Task { await read(shot, namingAfter: app) }
        }
    }

    /// The app you were in when you took the shot, for its smart name.
    private static func frontmostAppName() -> String? {
        guard let app = NSWorkspace.shared.frontmostApplication,
              app.bundleIdentifier != Bundle.main.bundleIdentifier,
              app.bundleIdentifier?.hasPrefix("com.apple.screencapture") != true else { return nil }
        return app.localizedName
    }

    private func read(_ shot: Shot, namingAfter app: String?) async {
        let url = shot.url
        // Recordings have no text to read or name them by.
        guard !shot.isVideo else {
            texts[url.path] = ""
            codes[url.path] = []
            return
        }
        reading.insert(url.path)
        let (lines, found) = await Task.detached { (ShotText.recognize(url), ShotText.codes(url)) }.value
        reading.remove(url.path)
        texts[url.path] = lines.map(\.text).joined(separator: "\n")
        codes[url.path] = found
        saveTexts()
        guard UserDefaults.standard.bool(forKey: Prefs.smartNames),
              let name = ShotText.smartName(lines, app: app, date: shot.date) else { return }
        rename(shot, to: name)
    }

    /// Reads the text, codes and look (for spotting duplicates) of any shot that doesn't have them
    /// yet, one at a time in the background. Each is only worked out when it's missing.
    private func indexText() {
        guard !isIndexing, !isPreview else { return }
        let missing = shots.filter {
            let path = $0.url.path
            let needs = texts[path] == nil || codes[path] == nil || (!$0.isVideo && fingerprints[path] == nil)
            return needs && !reading.contains(path)
        }
        guard !missing.isEmpty else { return }
        isIndexing = true
        indexing = missing.count
        Task {
            for shot in missing {
                let url = shot.url, path = url.path
                if shot.isVideo {
                    texts[path] = ""
                    codes[path] = []
                    indexing -= 1
                    continue
                }
                let needsText = texts[path] == nil, needsCodes = codes[path] == nil, needsPrint = fingerprints[path] == nil
                let (text, found, print) = await Task.detached(priority: .utility) {
                    (needsText ? ShotText.recognize(url).map(\.text).joined(separator: "\n") : nil,
                     needsCodes ? ShotText.codes(url) : nil,
                     needsPrint ? ShotTools.fingerprint(url) : nil)
                }.value
                if FileManager.default.fileExists(atPath: path) {
                    if let text { texts[path] = text }
                    if let found { codes[path] = found }
                    if let print { fingerprints[path] = print }
                }
                indexing -= 1
            }
            let live = Set(shots.map(\.url.path))
            texts = texts.filter { live.contains($0.key) }
            codes = codes.filter { live.contains($0.key) }
            fingerprints = fingerprints.filter { live.contains($0.key) }
            saveTexts()
            isIndexing = false
            indexing = 0
            updateDuplicates()
        }
    }

    /// Works out which shots are near-copies of others, off the main thread.
    private func updateDuplicates() {
        let entries = shots.compactMap { shot in
            fingerprints[shot.url.path].map { (path: shot.url.path, date: shot.date, pinned: isPinned(shot), print: $0) }
        }
        Task {
            let paths = Set(await Task.detached(priority: .utility) { ShotTools.duplicates(entries) }.value)
            duplicates = shots.filter { paths.contains($0.url.path) }
        }
    }

    // MARK: - Actions

    /// Copies the image, or the file itself for a recording. `saved` stands in for a file that's gone,
    /// like that of a floating shot since moved to the Trash. False if there was nothing to copy.
    @discardableResult
    func copy(_ shot: Shot, saved: Data? = nil) -> Bool {
        let there = FileManager.default.fileExists(atPath: shot.url.path)
        let item = NSPasteboardItem()
        var ready = there && shot.isVideo
        // The image itself so it pastes anywhere, plus the file for apps that prefer attachments.
        if !shot.isVideo, let data = (try? Data(contentsOf: shot.url)) ?? saved {
            if UTType(filenameExtension: shot.url.pathExtension)?.conforms(to: .png) == true {
                ready = item.setData(data, forType: .png)
            } else if let tiff = NSImage(data: data)?.tiffRepresentation {
                ready = item.setData(tiff, forType: .tiff)
            }
        }
        guard ready else {
            showToast(shot.isVideo ? "Couldn't copy that recording" : "Couldn't copy that shot", symbol: "exclamationmark.triangle")
            return false
        }
        if there { item.setString(shot.url.absoluteString, forType: .fileURL) }
        Self.clipboard.clearContents()
        Self.clipboard.writeObjects([item])
        showToast(shot.isVideo ? "Copied recording" : "Copied image", symbol: "checkmark.circle.fill")
        return true
    }

    /// Several shots go on the clipboard as files: attachments in chat and mail, copies in Finder.
    func copy(_ shots: [Shot]) {
        guard shots.count > 1 else {
            if let shot = shots.first { copy(shot) }
            return
        }
        let there = shots.filter { FileManager.default.fileExists(atPath: $0.url.path) }
        guard !there.isEmpty else {
            showToast("Couldn't copy those shots", symbol: "exclamationmark.triangle")
            return
        }
        Self.clipboard.clearContents()
        Self.clipboard.writeObjects(there.map { $0.url as NSURL })
        showToast(there.count == shots.count ? "Copied \(shots.count) images" : "Copied \(there.count) of \(shots.count) images",
                  symbol: "checkmark.circle.fill")
    }

    /// The macOS share menu (AirDrop, Messages, Mail and so on) for `shots`, at the pointer.
    func share(_ shots: [Shot]) {
        guard !shots.isEmpty, let window = NSApp.keyWindow ?? panelWindow, let view = window.contentView else { return }
        let point = view.convert(window.mouseLocationOutsideOfEventStream, from: nil)
        NSSharingServicePicker(items: shots.map(\.url))
            .show(relativeTo: NSRect(x: point.x - 1, y: point.y - 1, width: 2, height: 2), of: view, preferredEdge: .minY)
    }

    /// Links, email addresses and QR codes found in a shot, for its quick actions.
    func links(for shot: Shot) -> [ShotLink] {
        let path = shot.url.path
        if let cached = linkCache[path] { return cached }
        let found = ShotText.links(text: texts[path] ?? "", codes: codes[path] ?? [])
        linkCache[path] = found
        return found
    }

    /// Opens the shot's text in the system's translation popover over the shelf, which translates on
    /// your Mac (macOS may first offer to download the languages).
    func translate(_ shot: Shot) {
        Task {
            let text = await text(of: shot)
            guard !text.isEmpty else {
                showToast("No text to translate", symbol: "text.badge.xmark")
                return
            }
            if panelWindow?.isVisible != true {
                togglePanel?()
                // The popover needs the shelf on screen to hang from.
                try? await Task.sleep(for: .milliseconds(400))
            }
            translation = text
            showTranslation = true
        }
    }

    /// Copies the main subject of the shot (a person, pet or object in a photo) cut out of its background.
    func copySubject(_ shot: Shot) {
        Task {
            let url = shot.url
            guard let data = await Task.detached(operation: { ShotTools.subject(url) }).value else {
                showToast("No subject to lift out", symbol: "exclamationmark.triangle")
                return
            }
            Self.clipboard.clearContents()
            Self.clipboard.setData(data, forType: .png)
            showToast("Copied the subject", symbol: "person.and.background.dotted")
        }
    }

    /// Copies the shot framed on the background last picked in markup (Sunset the first time).
    func copyWithBackdrop(_ shot: Shot) {
        let backdrop = Backdrop(rawValue: UserDefaults.standard.string(forKey: Prefs.markupBackdrop) ?? "") ?? .sunset
        Task {
            let url = shot.url
            guard let data = await Task.detached(operation: {
                ShotTools.cgImage(url).flatMap(backdrop.frame).flatMap(ShotTools.png)
            }).value else {
                showToast("Couldn't frame that shot", symbol: "exclamationmark.triangle")
                return
            }
            Self.clipboard.clearContents()
            Self.clipboard.setData(data, forType: .png)
            showToast("Copied on a \(backdrop.name) background", symbol: "photo.artframe")
        }
    }

    /// Joins the selected screenshots into one new one, side by side or stacked.
    func combine(_ shots: [Shot], stacked: Bool) {
        let urls = shots.filter { !$0.isVideo }.map(\.url)
        guard urls.count > 1 else {
            showToast("Pick two or more screenshots to combine", symbol: "exclamationmark.triangle")
            return
        }
        Task {
            guard let data = await Task.detached(operation: { ShotTools.combine(urls, stacked: stacked) }).value else {
                showToast("Couldn't combine them", symbol: "exclamationmark.triangle")
                return
            }
            let dest = ShotScanner.uniqueURL(in: folder, name: "Combined \(urls.count) shots \(Self.timestamp())", ext: "png")
            expectOwnCopy(dest)
            do {
                try data.write(to: dest)
                ShotScanner.tagAsScreenshot(dest)
                showToast("Combined \(urls.count) shots", symbol: stacked ? "rectangle.split.1x2" : "rectangle.split.3x1")
            } catch {
                showToast("Couldn't save the combined shot", symbol: "exclamationmark.triangle")
            }
            await refresh()
        }
    }

    /// Opens a web link (from the text or a QR code), or copies an email address or a code's text.
    func use(_ link: ShotLink) {
        if let url = link.url {
            closePanel?()
            NSWorkspace.shared.open(url)
        } else {
            Self.clipboard.clearContents()
            Self.clipboard.setString(link.value, forType: .string)
            showToast(link.kind == .email ? "Copied email address" : "Copied the code's text", symbol: link.symbol)
        }
    }

    /// A shot's text, read now if it hasn't been yet.
    private func text(of shot: Shot) async -> String {
        let url = shot.url
        if let text = texts[url.path] { return text }
        guard !shot.isVideo else { return "" }
        let text = await Task.detached { ShotText.recognize(url).map(\.text).joined(separator: "\n") }.value
        texts[url.path] = text
        saveTexts()
        return text
    }

    func copyText(_ shot: Shot) {
        Task {
            let text = await text(of: shot)
            guard !text.isEmpty else {
                showToast(shot.isVideo ? "Recordings have no text to copy" : "No text found", symbol: "text.badge.xmark")
                return
            }
            Self.clipboard.clearContents()
            Self.clipboard.setString(text, forType: .string)
            let lines = text.split(separator: "\n").count
            showToast("Copied \(lines) line\(lines == 1 ? "" : "s") of text", symbol: "text.viewfinder")
        }
    }

    /// Previews `shot`. The arrow keys in Quick Look then step through `list` (the whole shelf by
    /// default), and `follow` moves the highlight along with them (the shelf's, by default).
    func quickLook(_ shot: Shot, among list: [Shot]? = nil, follow: ((URL) -> Void)? = nil) {
        let list = list ?? shots
        AppDelegate.toggleQuickLook(list.map(\.url), at: list.firstIndex(of: shot) ?? 0,
                                    follow: follow ?? { [weak self] in self?.hovered = $0 })
    }

    func reveal(_ shot: Shot) {
        NSWorkspace.shared.activateFileViewerSelecting([shot.url])
    }

    func open(_ shot: Shot) {
        NSWorkspace.shared.open(shot.url)
    }

    func togglePin(_ shot: Shot) {
        if pinned.remove(shot.url.path) == nil { pinned.insert(shot.url.path) }
        savePinned()
    }

    /// Pins them all, or unpins them all if they're all pinned already.
    func togglePin(_ shots: [Shot]) {
        let pin = !shots.allSatisfy(isPinned)
        for shot in shots {
            if pin { pinned.insert(shot.url.path) } else { pinned.remove(shot.url.path) }
        }
        savePinned()
    }

    func trash(_ shot: Shot) {
        trash([shot])
    }

    /// Moves shots to the Trash, with Undo in the toast (and ⌘Z) to put them back.
    func trash(_ shots: [Shot]) {
        let moved = moveToTrash(shots)
        guard !moved.isEmpty else {
            if !shots.isEmpty { showToast("Couldn't move \(shots.count == 1 ? "it" : "them") to the Trash", symbol: "exclamationmark.triangle") }
            return
        }
        let entry = remember(moved)
        selection.subtract(moved.map(\.original))
        showToast(moved.count == 1 ? "Moved to the Trash" : "Moved \(moved.count) to the Trash", symbol: "trash", undo: entry)
    }

    /// Keeps what was just trashed for Undo, dropping the oldest once there are plenty.
    private func remember(_ moved: [Trashed]) -> UUID {
        let entry = TrashEntry(items: moved)
        trashHistory.append(entry)
        if trashHistory.count > 50 { trashHistory.removeFirst() }
        return entry.id
    }

    var canUndoTrash: Bool { !trashHistory.isEmpty }

    /// Puts back what one Trash or Tidy moved, with pins and spots on the shelf: the one `id` names
    /// (a toast's Undo button), or the latest (⌘Z, again and again to go further back).
    func undoTrash(_ id: UUID? = nil) {
        guard let index = id == nil ? trashHistory.indices.last : trashHistory.firstIndex(where: { $0.id == id }) else { return }
        let entry = trashHistory.remove(at: index)
        var restored = 0
        var stuck: [Trashed] = []
        for item in entry.items where FileManager.default.fileExists(atPath: item.inTrash.path) {
            // If its old name has been taken since, it comes back as "name 2".
            let original = item.original
            let dest = FileManager.default.fileExists(atPath: original.path)
                ? ShotScanner.uniqueURL(in: original.deletingLastPathComponent(),
                                        name: original.deletingPathExtension().lastPathComponent, ext: original.pathExtension)
                : original
            guard (try? FileManager.default.moveItem(at: item.inTrash, to: dest)) != nil else {
                stuck.append(item)
                continue
            }
            handled.insert(dest.path)  // so it doesn't count as a new screenshot
            spared.insert(dest.path)   // or auto-tidy would take an old one straight back
            if item.wasPinned { pinned.insert(dest.path) }
            restored += 1
        }
        // Anything macOS wouldn't move is still in the Trash, so Undo can have another go at it.
        if !stuck.isEmpty { trashHistory.append(TrashEntry(items: stuck)) }
        savePinned()
        Self.savePaths(spared, Prefs.spared)
        switch restored {
        case 0 where !stuck.isEmpty: showToast("Couldn't put \(stuck.count == 1 ? "it" : "them") back", symbol: "exclamationmark.triangle")
        case 0: showToast("Nothing left to put back", symbol: "exclamationmark.triangle")
        case 1: showToast("Put back from the Trash", symbol: "arrow.uturn.backward")
        default: showToast("Put back \(restored) from the Trash", symbol: "arrow.uturn.backward")
        }
        Task { await refresh() }
    }

    func smartRename(_ shot: Shot) {
        Task {
            let url = shot.url
            let lines = await Task.detached { ShotText.recognize(url) }.value
            guard let name = ShotText.smartName(lines, app: nil, date: shot.date) else {
                showToast("No text to name it from", symbol: "text.badge.xmark")
                return
            }
            guard rename(shot, to: name) else {
                showToast("Couldn't rename it", symbol: "exclamationmark.triangle")
                return
            }
            showToast("Renamed to “\(name)”", symbol: "character.cursor.ibeam")
        }
    }

    /// Renames the file in place, carrying its pin, text and spot on the shelf over to the new name.
    /// False if macOS wouldn't rename it.
    @discardableResult
    func rename(_ shot: Shot, to name: String) -> Bool {
        let dest = ShotScanner.uniqueURL(in: shot.url.deletingLastPathComponent(), name: name, ext: shot.url.pathExtension)
        guard (try? FileManager.default.moveItem(at: shot.url, to: dest)) != nil else { return false }
        lastScanUsed = scansStarted  // a scan already under way still has the old name
        carryOver(from: shot.url, to: dest)
        Task { await refresh() }
        return true
    }

    // MARK: - Markup

    /// Opens the markup editor: arrows, boxes, highlights, text and blacked-out redactions, saved as a
    /// copy, optionally framed on a background. With `redactPrivate`, it starts by finding and
    /// redacting private details. Recordings open their own editor instead.
    func markup(_ shot: Shot, redactPrivate: Bool = false) {
        if shot.isVideo {
            editRecording(shot)
            return
        }
        // Already open: bring it back rather than start over beside it.
        if let editor = editors.first(where: { $0.markup?.shot.url == shot.url }) {
            closePanel?()
            dismissPopup()
            if redactPrivate { editor.markup?.redactPrivateInfo() }
            editor.show()
            return
        }
        guard let model = MarkupModel(shot: shot) else {
            showToast("Couldn't open that shot", symbol: "exclamationmark.triangle")
            return
        }
        if redactPrivate { model.redactPrivateInfo() }
        closePanel?()
        dismissPopup()
        var editor: EditorWindow?
        let save = { [weak self] (data: Data) in
            // Stay open if it couldn't be saved, or the marks would go with the window.
            if self?.saveMarkedUp(data, from: model.shot, redactedOnly: model.redactsOnly) == true { editor?.window.close() }
        }
        let view = MarkupView(
            model: model,
            onCopy: { [weak self] data in
                self?.copyImageData(data, redactedOnly: model.redactsOnly)
                editor?.window.close()
            },
            onSave: save)

        // Fit the shot in at most 960×640, plus room for the padding and toolbar.
        let width = min(960, 640 * model.aspect)
        let size = NSSize(width: max(720, width + 32), height: max(420, width / model.aspect + 32 + 56))
        editor = openEditor(view, title: "Markup – \(shot.url.deletingPathExtension().lastPathComponent)", size: size, markup: model,
                            save: {
                                model.commitText()
                                model.render().map(save)
                            },
                            onClose: { editor = nil })
    }

    /// Opens an editor in a window of its own, a step down from the last one, so several can be open.
    private func openEditor(_ view: some View, title: String, size: NSSize, markup: MarkupModel? = nil,
                            save: (() -> Void)? = nil, onClose: @escaping () -> Void) -> EditorWindow {
        let editor = EditorWindow(view: view, title: title, size: size, cascade: editors.count, markup: markup, save: save) { [weak self] closed in
            self?.editors.removeAll { $0 === closed }
            onClose()
        }
        editors.append(editor)
        editor.show()
        return editor
    }

    /// Markup nobody has saved or copied yet, which quitting would lose.
    var unsavedEditors: [EditorWindow] { editors.filter(\.hasUnsavedMarks) }

    private func copyImageData(_ data: Data, redactedOnly: Bool) {
        Self.clipboard.clearContents()
        Self.clipboard.setData(data, forType: .png)
        showToast(redactedOnly ? "Copied redacted image" : "Copied marked-up image",
                  symbol: redactedOnly ? "eye.slash" : "pencil.tip.crop.circle")
    }

    /// Saves next to the original as "… (marked up).png", or "… (redacted).png" when all it has is
    /// redactions, tagged as a screenshot so it lands on the shelf. False if it couldn't be saved.
    private func saveMarkedUp(_ data: Data, from shot: Shot, redactedOnly: Bool) -> Bool {
        let name = shot.url.deletingPathExtension().lastPathComponent + (redactedOnly ? " (redacted)" : " (marked up)")
        let dest = ShotScanner.uniqueURL(in: shot.url.deletingLastPathComponent(), name: name, ext: "png")
        do {
            try data.write(to: dest)
            expectOwnCopy(dest)
            ShotScanner.tagAsScreenshot(dest)
            showToast(redactedOnly ? "Saved a redacted copy" : "Saved a marked-up copy",
                      symbol: redactedOnly ? "eye.slash" : "pencil.tip.crop.circle")
        } catch {
            showToast("Couldn't save the copy", symbol: "exclamationmark.triangle")
            return false
        }
        Task { await refresh() }
        return true
    }

    // MARK: - Recordings

    /// Opens the recording editor: trim it, then save a GIF or a trimmed copy.
    func editRecording(_ shot: Shot) {
        let model = RecordingModel(shot: shot)
        closePanel?()
        dismissPopup()
        var editor: EditorWindow?
        let close = { editor?.window.close() ?? () }
        let view = RecordingView(model: model,
                                 onSaveGIF: { [weak self] in self?.saveGIF(model, then: close) },
                                 onSaveVideo: { [weak self] in self?.saveTrimmed(model, then: close) })
        editor = openEditor(view, title: "Recording – \(shot.url.deletingPathExtension().lastPathComponent)",
                            size: NSSize(width: 820, height: 560), onClose: {
                                model.player.pause()
                                editor = nil
                            })
    }

    /// Saves the (trimmed) recording as a GIF beside it, tagged so it lands on the shelf.
    private func saveGIF(_ model: RecordingModel, then close: @escaping () -> Void) {
        let shot = model.shot, range = model.range, width = model.gifWidth
        let dest = ShotScanner.uniqueURL(in: shot.url.deletingLastPathComponent(),
                                         name: shot.url.deletingPathExtension().lastPathComponent, ext: "gif")
        expectOwnCopy(dest)
        model.busy = "Making the GIF…"
        Task {
            do {
                try await Recording.gif(from: shot.url, range: range, width: width, fps: 15, to: dest) { done in
                    Task { @MainActor in model.busy = "Making the GIF… \(Int(done * 100))%" }
                }
                ShotScanner.tagAsScreenshot(dest)
                close()
                showToast("Saved a GIF", symbol: "photo.stack")
                await refresh()
            } catch {
                model.busy = nil
                showToast("Couldn't make the GIF", symbol: "exclamationmark.triangle")
            }
        }
    }

    /// Saves the trimmed part as "… (trimmed).mov" beside the recording.
    private func saveTrimmed(_ model: RecordingModel, then close: @escaping () -> Void) {
        let shot = model.shot, range = model.range
        let dest = ShotScanner.uniqueURL(in: shot.url.deletingLastPathComponent(),
                                         name: shot.url.deletingPathExtension().lastPathComponent + " (trimmed)", ext: "mov")
        expectOwnCopy(dest)
        model.busy = "Saving the trimmed video…"
        Task {
            do {
                try await Recording.trimmed(from: shot.url, range: range, to: dest)
                ShotScanner.tagAsScreenshot(dest)
                close()
                showToast("Saved the trimmed video", symbol: "timeline.selection")
                await refresh()
            } catch {
                model.busy = nil
                showToast("Couldn't save the trimmed video", symbol: "exclamationmark.triangle")
            }
        }
    }

    // MARK: - Pop-up

    /// Shows a shot just taken under the menu bar icon for about six seconds, longer while the
    /// pointer is over it.
    private func showPopup(_ shot: Shot) {
        popup = shot
        popupImage = nil
        popupTask?.cancel()
        popupTask = Task {
            let url = shot.url
            popupImage = await Task.detached(operation: { ShotScanner.thumbnail(url, maxPixels: 700) }).value
            var remaining = 6.0
            while remaining > 0 {
                try? await Task.sleep(for: .seconds(0.25))
                if Task.isCancelled { return }
                // Hovering holds it, and it waits a couple of seconds after the pointer leaves.
                remaining = popupHovered ? max(remaining, 2) : remaining - 0.25
            }
            popup = nil
        }
    }

    func dismissPopup() {
        popupTask?.cancel()
        popup = nil
        popupHovered = false
    }

    // MARK: - Folders

    func addFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = true
        panel.prompt = "Add"
        panel.message = "Choose folders to file screenshots into"
        NSApp.activate()
        guard panel.runModal() == .OK else { return }
        folders.append(contentsOf: panel.urls.filter { !folders.contains($0) })
        saveFolders()
    }

    func removeFolder(_ url: URL) {
        folders.removeAll { $0 == url }
        saveFolders()
    }

    func file(_ shot: Shot, into folder: URL) {
        file([shot], into: folder)
    }

    /// Moves shots into one of the folders, which takes them off the shelf.
    func file(_ shots: [Shot], into folder: URL) {
        var moved = 0
        for shot in shots {
            let name = shot.url.deletingPathExtension().lastPathComponent
            let dest = ShotScanner.uniqueURL(in: folder, name: name, ext: shot.url.pathExtension)
            guard (try? FileManager.default.moveItem(at: shot.url, to: dest)) != nil else { continue }
            pinned.remove(shot.url.path)
            forgetText(of: shot.url)
            selection.remove(shot.url)
            moved += 1
        }
        savePinned()
        saveTexts()
        if let popup, shots.contains(popup) { dismissPopup() }
        switch moved {
        case 0: showToast("Couldn't move \(shots.count == 1 ? "it" : "them") to \(folder.lastPathComponent)", symbol: "exclamationmark.triangle")
        case 1: showToast("Moved to \(folder.lastPathComponent)", symbol: "folder.fill")
        default: showToast("Moved \(moved) to \(folder.lastPathComponent)", symbol: "folder.fill")
        }
        Task { await refresh() }
    }

    // MARK: - Tidy

    /// Unpinned shots from before today, plus near-copies of newer shots: what the Tidy button
    /// sends to the Trash.
    var tidyCandidates: [Shot] {
        let today = Calendar.current.startOfDay(for: Date())
        let copies = Set(duplicates.map(\.url))
        return shots.filter { !isPinned($0) && ($0.date < today || copies.contains($0.url)) }
    }

    /// How many of the Tidy candidates are there only for being duplicates (from today).
    var tidyDuplicateCount: Int {
        let today = Calendar.current.startOfDay(for: Date())
        return tidyCandidates.filter { $0.date >= today }.count
    }

    func tidy() {
        trash(tidyCandidates)
        confirmingTidy = false
    }

    /// Trashes shots past the age you set. It runs in the background, so what it took is on show, with
    /// Undo, now or when the shelf next opens.
    func autoTidy() {
        let days = UserDefaults.standard.integer(forKey: Prefs.autoTidyDays)
        guard days > 0 else { return }
        let cutoff = Date().addingTimeInterval(-Double(days) * 86400)
        let moved = moveToTrash(shots.filter { $0.date < cutoff && !isPinned($0) && !spared.contains($0.url.path) })
        guard !moved.isEmpty else { return }
        // Add to what it took earlier if you haven't been told about that yet, so one Undo covers it all.
        if let i = trashHistory.firstIndex(where: { $0.id == untoldTidy }) {
            trashHistory[i].items += moved
        } else {
            untoldTidy = remember(moved)
        }
        if panelVisible, let untoldTidy { tellAutoTidy(untoldTidy) }
    }

    private func tellAutoTidy(_ id: UUID) {
        untoldTidy = nil
        // Nothing to say if it's been undone already.
        guard let entry = trashHistory.first(where: { $0.id == id }) else { return }
        showToast("Auto-tidy trashed \(entry.items.count) shot\(entry.items.count == 1 ? "" : "s")", symbol: "sparkles", undo: id)
    }

    /// Moves files to the Trash (never deletes them outright), so anything tidied can be put back,
    /// and returns where each one went.
    private func moveToTrash(_ victims: [Shot]) -> [Trashed] {
        guard !victims.isEmpty else { return [] }
        var moved: [Trashed] = []
        for shot in victims {
            var inTrash: NSURL?
            guard (try? FileManager.default.trashItem(at: shot.url, resultingItemURL: &inTrash)) != nil,
                  let inTrash else { continue }
            let wasPinned = pinned.remove(shot.url.path) != nil
            // Its text leaves the cache with it; Undo reads it again.
            forgetText(of: shot.url)
            moved.append(Trashed(original: shot.url, inTrash: inTrash as URL, wasPinned: wasPinned))
        }
        savePinned()
        saveTexts()
        if let popup, moved.contains(where: { $0.original == popup.url }) { dismissPopup() }
        Task { await refresh() }
        return moved
    }

    /// Drops what was read from a shot (text, codes, fingerprint) once it leaves the shelf.
    private func forgetText(of url: URL) {
        texts[url.path] = nil
        codes[url.path] = nil
        fingerprints[url.path] = nil
    }

    // MARK: - Selection

    /// The selected shots, in shelf order.
    var selectedShots: [Shot] { shots.filter { selection.contains($0.url) } }

    /// What a menu opened on `shot` acts on: the whole selection when `shot` is part of it.
    func group(for shot: Shot) -> [Shot] {
        selection.count > 1 && selection.contains(shot.url) ? selectedShots : [shot]
    }

    /// A click on a shot in `list`: ⌘ adds or removes it, ⇧ adds the run from the last one clicked,
    /// and a plain click clears the selection.
    func click(_ shot: Shot, in list: [Shot]) {
        let mods = NSEvent.modifierFlags
        if mods.contains(.shift), let anchor = selectionAnchor,
           let a = list.firstIndex(where: { $0.url == anchor }), let b = list.firstIndex(of: shot) {
            selection.formUnion(list[min(a, b)...max(a, b)].map(\.url))
        } else if mods.contains(.command) || mods.contains(.shift) {
            if selection.remove(shot.url) == nil { selection.insert(shot.url) }
            selectionAnchor = shot.url
        } else {
            if !selection.isEmpty { selection = [] }
            selectionAnchor = shot.url
        }
    }

    func selectAll(_ list: [Shot]) {
        selection = Set(list.map(\.url))
    }

    /// Keys for the whole selection: Space previews it, Delete trashes it, ⌘C copies it, P pins it.
    private func actOnSelection(_ event: NSEvent) -> Bool {
        let group = selectedShots
        guard !group.isEmpty else { return false }
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        switch (event.keyCode, mods, key) {
        case (49, [], _): AppDelegate.toggleQuickLook(group.map(\.url), at: 0)
        case (51, [], _), (51, .command, _), (117, [], _): trash(group)
        case (_, .command, "c"): copy(group)
        case (_, [], "p"): togglePin(group)
        default: return false
        }
        return true
    }

    // MARK: - Floating

    /// Keeps a shot on screen above other windows, to refer to while you work.
    func float(_ shot: Shot) {
        guard !shot.isVideo else {
            showToast("Recordings can't float yet", symbol: "exclamationmark.triangle")
            return
        }
        guard let floater = FloatingShot(shot: shot, cascade: floaters.count,
                                         onCopy: { [weak self] shot, saved in self?.copy(shot, saved: saved) ?? false },
                                         onClose: { [weak self] closed in self?.floaters.removeAll { $0 === closed } })
        else {
            showToast("Couldn't open that shot", symbol: "exclamationmark.triangle")
            return
        }
        floaters.append(floater)
        closePanel?()
        dismissPopup()
        floater.show()
    }

    /// For `--selftest-actions`: the floating shots' windows.
    var floaterWindows: [NSWindow] { floaters.map(\.window) }
    var floatingShots: [FloatingShot] { floaters }

    /// For `--selftest-actions`: whether a shortcut got through to the system.
    func isRegistered(_ slot: ShortcutSlot) -> Bool { hotKeys[slot] != nil }

    // MARK: - Keyboard

    private func handleKey(_ event: NSEvent) -> Bool {
        let shots = Array(visible)
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        if event.keyCode == 53 {  // Escape: clear the selection first, then close
            if !selection.isEmpty { selection = [] } else { closePanel?() }
            return true
        }
        if key == "f", mods == .command {
            showAll = true
            return true
        }
        if key == "z", mods == .command, canUndoTrash {
            undoTrash()
            return true
        }
        if key == "a", mods == .command {
            selectAll(shots)
            return true
        }
        guard !shots.isEmpty else { return false }
        if actOnSelection(event) { return true }
        let index = hovered.flatMap { url in shots.firstIndex { $0.url == url } }
        if let next = Self.neighbour(of: index, keyCode: event.keyCode, count: shots.count, columns: panelSize.columns) {
            hovered = shots[next].url
            return true
        }
        // Space with nothing selected previews the newest shot.
        guard let shot = index.map({ shots[$0] }) ?? (event.keyCode == 49 ? shots.first : nil) else { return false }
        return act(on: shot, in: self.shots, event: event) { self.hovered = $0 }
    }

    /// Keys for the search panel. In the search field everything is typing, except Down or Return,
    /// which move into the results. There, arrows move, Up from the top row goes back to the
    /// field, the shot keys work as on the shelf, and typing a letter carries on the search.
    private func handleSearchKey(_ event: NSEvent) -> Bool {
        let results = searchResults
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let index = searchSelection.flatMap { url in results.firstIndex { $0.url == url } }
        let inField = event.window?.firstResponder is NSText

        if event.keyCode == 53 {  // Escape: clear the search first, then the selection, then close
            if inField, !query.isEmpty { query = "" } else if !selection.isEmpty { selection = [] } else { showAll = false }
            return true
        }
        if event.charactersIgnoringModifiers?.lowercased() == "f", mods == .command {
            searchFocused = true
            return true
        }
        if inField {
            guard [125, 36].contains(event.keyCode), !results.isEmpty else { return false }
            searchSelection = results[index ?? 0].url
            searchFocused = false
            return true
        }
        // ⌘Z and ⌘A stay with the text while typing in the field.
        if event.charactersIgnoringModifiers?.lowercased() == "z", mods == .command, canUndoTrash {
            undoTrash()
            return true
        }
        if event.charactersIgnoringModifiers?.lowercased() == "a", mods == .command {
            selectAll(results)
            return true
        }
        guard !results.isEmpty else { return false }
        let columns = 3
        switch event.keyCode {
        case 123, 124, 125, 126:
            guard let i = index else {
                searchSelection = results[0].url
                return true
            }
            let last = results.count - 1
            switch event.keyCode {
            case 123: searchSelection = results[max(i - 1, 0)].url
            case 124: searchSelection = results[min(i + 1, last)].url
            case 125 where i / columns < last / columns: searchSelection = results[min(i + columns, last)].url
            case 126 where i < columns: searchFocused = true
            case 126: searchSelection = results[i - columns].url
            default: break
            }
            return true
        default:
            if actOnSelection(event) { return true }
            if let shot = index.map({ results[$0] }) ?? (event.keyCode == 49 ? results.first : nil),
               act(on: shot, in: results, event: event, select: { self.searchSelection = $0 }) {
                return true
            }
            // Anything else typed goes back into the search.
            if mods.isDisjoint(with: [.command, .control]), let typed = event.characters,
               !typed.isEmpty, !typed.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
                query += typed
                searchFocused = true
                return true
            }
            return false
        }
    }

    /// The keys that act on one shot, shared by the shelf and search: Space previews (stepping
    /// through `list`), Return opens, Delete trashes, ⌘C copies, T copies text, P pins, R marks up
    /// and F floats it on screen.
    private func act(on shot: Shot, in list: [Shot], event: NSEvent, select: @escaping (URL?) -> Void) -> Bool {
        let mods = event.modifierFlags.intersection([.command, .shift, .option, .control])
        let key = event.charactersIgnoringModifiers?.lowercased()
        switch (event.keyCode, mods, key) {
        case (49, [], _): quickLook(shot, among: list, follow: { select($0) })  // Space
        case (36, [], _): open(shot)                                       // Return
        case (51, [], _), (51, .command, _), (117, [], _):                 // Delete
            // Keep a selection so you can tap through and trash several in a row.
            let rest = list.filter { $0 != shot }
            let i = list.firstIndex(of: shot) ?? 0
            select(rest.indices.contains(i) ? rest[i].url : rest.last?.url)
            trash(shot)
        case (_, .command, "c"): copy(shot)
        case (_, [.command, .shift], "c"), (_, [], "t"): copyText(shot)
        case (_, [], "p"): togglePin(shot)
        case (_, [], "r"): markup(shot)
        case (_, [], "f"): float(shot)
        default: return false
        }
        return true
    }

    /// Arrow-key moves around the shelf: the big slot on top, then rows of `columns` tiles.
    private static func neighbour(of index: Int?, keyCode: UInt16, count: Int, columns: Int) -> Int? {
        guard [123, 124, 125, 126].contains(keyCode) else { return nil }
        guard let i = index else { return 0 }
        let target: Int
        switch keyCode {
        case 123: target = i - 1                                  // left
        case 124: target = i + 1                                  // right
        case 125: target = i == 0 ? 1 : i + columns               // down
        default: target = i <= columns ? 0 : i - columns          // up
        }
        return (0..<count).contains(target) ? target : i
    }

    // MARK: - Settings

    var hotKeyRegistered: Bool { hotKeys[.open] != nil }

    func shortcut(for slot: ShortcutSlot) -> Shortcut? {
        shortcuts[slot]
    }

    private func applyHotKeys() {
        hotKeys = [:]  // unregisters the old ones before registering again
        for (slot, shortcut) in shortcuts {
            hotKeys[slot] = HotKey(shortcut) { [weak self] in MainActor.assumeIsolated { self?.perform(slot) } }
        }
    }

    /// What a global shortcut does. The newest-shot ones go by date, wherever you've arranged it.
    func perform(_ slot: ShortcutSlot) {
        let newest = shots.filter { !$0.isVideo }.max { $0.date < $1.date }
        switch slot {
        case .open: togglePanel?()
        case .search: openSearch()
        case .copyNewest, .copyNewestText, .floatNewest:
            guard let newest else {
                showToast("No screenshots yet", symbol: "photo")
                return
            }
            if slot == .copyNewest { copy(newest) } else if slot == .copyNewestText { copyText(newest) } else { float(newest) }
        }
    }

    /// Opens the shelf straight into search with the field ready; pressing it again closes both.
    func openSearch() {
        if panelWindow?.isVisible == true, showAll {
            closePanel?()
        } else {
            showAll = true
        }
    }

    func startRecording(_ slot: ShortcutSlot) {
        recording = slot
        // Let the current shortcuts through as ordinary key presses so they can be re-recorded.
        hotKeys = [:]
    }

    func cancelRecording() {
        guard recording != nil else { return }
        recording = nil
        applyHotKeys()
    }

    /// Esc cancels, Delete clears, and anything with ⌘, ⌥ or ⌃ becomes the new shortcut.
    private func record(_ event: NSEvent, for slot: ShortcutSlot) {
        switch Int(event.keyCode) {
        case 53:
            cancelRecording()
        case 51, 117:
            recording = nil
            setShortcut(nil, for: slot)
        default:
            guard let shortcut = Shortcut(event: event) else {
                NSSound.beep()  // needs ⌘, ⌥ or ⌃; keep listening
                return
            }
            recording = nil
            if let clash = ShortcutSlot.allCases.first(where: { $0 != slot && shortcuts[$0] == shortcut }) {
                showToast("\(shortcut.display) is already set for \(clash.title)", symbol: "exclamationmark.triangle")
                applyHotKeys()
                return
            }
            setShortcut(shortcut, for: slot)
        }
    }

    func setShortcut(_ shortcut: Shortcut?, for slot: ShortcutSlot) {
        shortcuts[slot] = shortcut
        UserDefaults.standard.set(try? JSONEncoder().encode(shortcut), forKey: slot.prefsKey)
        applyHotKeys()
        if let shortcut, hotKeys[slot] == nil {
            showToast("\(shortcut.display) is taken by another app", symbol: "exclamationmark.triangle")
        }
    }

    /// For `--render-bar`: `count` sample capture sizes, saving nothing.
    func setPreviewPresets(_ count: Int) {
        guard isPreview else { return }
        let sizes = [(1280, 720), (1920, 1080), (1080, 1080), (800, 600), (1200, 630), (1080, 1350)]
        presets = (0..<count).map { i in CapturePreset(width: sizes[i % sizes.count].0, height: sizes[i % sizes.count].1) }
    }

    /// For `--render --welcome`: shows the first-launch card.
    func showPreviewWelcome() {
        guard isPreview else { return }
        showWelcome = true
    }

    /// For `--render --extras`: shows the update pill and sample presets, saving nothing.
    func addPreviewExtras() {
        guard isPreview, let page = URL(string: "https://github.com/alimicious/shotshelf/releases") else { return }
        availableUpdate = AvailableUpdate(version: "9.9.9", pageURL: page, zipURL: page, signatureURL: page)
        if presets.isEmpty { presets = [CapturePreset(width: 1280, height: 720), CapturePreset(width: 1080, height: 1080, name: "Square")] }
    }

    // MARK: - Capture presets

    func newPreset() {
        presetEditor = PresetDraft()
    }

    func editPreset(_ preset: CapturePreset) {
        presetEditor = PresetDraft(preset)
    }

    func savePreset(_ preset: CapturePreset) {
        if let i = presets.firstIndex(where: { $0.id == preset.id }) {
            presets[i] = preset
        } else if presets.count < CapturePreset.limit {
            presets.append(preset)
        }
        savePresets()
        presetEditor = nil
    }

    func deletePreset(_ id: UUID) {
        presets.removeAll { $0.id == id }
        savePresets()
        presetEditor = nil
    }

    /// Shows a frame of the preset's size to drag into place, then captures exactly that area.
    func capture(_ preset: CapturePreset) {
        // screencapture runs on ShotShelf's behalf, so it needs ShotShelf's Screen Recording permission;
        // without it the image would only show the desktop.
        guard CGPreflightScreenCaptureAccess() else {
            askForScreenRecording()
            return
        }
        closePanel?()
        let overlay = CaptureOverlay(preset: preset) { [weak self] rect in self?.takeScreenshot(of: rect) }
        captureOverlay = overlay
        overlay.show()
    }

    /// Explains what to do, since the switch can look on when it isn't: macOS may still have it set
    /// for an older copy of the app, which only removing and re-adding it fixes.
    private func askForScreenRecording() {
        CGRequestScreenCaptureAccess()  // adds ShotShelf to the list the first time
        closePanel?()
        let alert = NSAlert()
        alert.messageText = "ShotShelf needs Screen Recording to capture a set size"
        alert.informativeText = """
            In System Settings › Privacy & Security › Screen Recording, turn ShotShelf on.

            If it already looks on, macOS may still have it set for an older copy: select ShotShelf, \
            remove it with the − button, then add it again with + (or try a capture size once more).

            Then quit ShotShelf (right-click its menu bar icon) and open it again.
            """
        alert.addButton(withTitle: "Open System Settings")
        alert.addButton(withTitle: "Cancel")
        NSApp.activate()
        if alert.runModal() == .alertFirstButtonReturn,
           let settings = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_ScreenCapture") {
            NSWorkspace.shared.open(settings)
        }
    }

    /// Click a window to capture just it, with its shadow, like ⌘⇧4 then Space. Esc cancels.
    func captureWindow() {
        guard CGPreflightScreenCaptureAccess() else {
            askForScreenRecording()
            return
        }
        closePanel?()
        Task {
            await countDownIfOn()
            let dest = newScreenshotURL()
            // Pressing Esc leaves no file, which isn't worth a message.
            guard await Self.screencapture(["-i", "-w", dest.path], saving: dest) else { return }
            ShotScanner.tagAsScreenshot(dest)
            await refresh()
        }
    }

    /// Captures the same area as the last capture size (or Again) did, straight away.
    func captureAgain() {
        guard let area = lastCaptureArea else { return }
        guard CGPreflightScreenCaptureAccess() else {
            askForScreenRecording()
            return
        }
        closePanel?()
        takeScreenshot(of: area)
    }

    private func newScreenshotURL() -> URL {
        ShotScanner.uniqueURL(in: folder, name: "Screenshot \(Self.timestamp())", ext: "png")
    }

    /// "2026-10-22 at 14.05.09", like macOS names its screenshots.
    private static func timestamp() -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        return formatter.string(from: Date())
    }

    /// Runs screencapture and reports whether it saved `dest`.
    private static func screencapture(_ arguments: [String], saving dest: URL) async -> Bool {
        await Task.detached { () -> Bool in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/sbin/screencapture")
            process.arguments = arguments
            guard (try? process.run()) != nil else { return false }
            process.waitUntilExit()
            return process.terminationStatus == 0 && FileManager.default.fileExists(atPath: dest.path)
        }.value
    }

    /// Captures `rect` (global, top-left origin) into the screenshot folder, named and tagged
    /// like a macOS screenshot so it lands on the shelf like any other. With the timer on, it
    /// counts down from three under the menu bar icon first.
    private func takeScreenshot(of rect: CGRect) {
        captureOverlay = nil
        lastCaptureArea = rect
        let dest = newScreenshotURL()
        let area = "\(Int(rect.minX)),\(Int(rect.minY)),\(Int(rect.width)),\(Int(rect.height))"
        Task {
            await countDownIfOn()
            // Give the overlay a moment to leave the screen so it isn't in the shot.
            try? await Task.sleep(for: .milliseconds(150))
            guard await Self.screencapture(["-R", area, dest.path], saving: dest) else {
                showToast("Couldn't take the screenshot", symbol: "exclamationmark.triangle")
                return
            }
            ShotScanner.tagAsScreenshot(dest)
            await refresh()
        }
    }

    /// With the timer on, counts down from three under the menu bar icon, then clears it away so it
    /// isn't in the shot.
    func countDownIfOn() async {
        guard captureTimer else { return }
        for second in [3, 2, 1] {
            showToast("Capturing in \(second)…", symbol: "timer")
            try? await Task.sleep(for: .seconds(1))
        }
        toast = nil
        try? await Task.sleep(for: .milliseconds(250))
    }

    // MARK: - Updates

    /// At most once a day, and only if automatic checks are on. One found before a relaunch is looked
    /// up again straight away, so its Update pill comes back.
    private func checkForUpdatesIfDue() async {
        let defaults = UserDefaults.standard
        let last = Date(timeIntervalSince1970: defaults.double(forKey: Prefs.lastUpdateCheck))
        guard defaults.bool(forKey: Prefs.autoUpdates), shouldFindUpdateAgain || Date().timeIntervalSince(last) > 86400 else { return }
        await checkForUpdates()
    }

    /// An update was found before, isn't installed yet, and has been forgotten since (by a relaunch).
    var shouldFindUpdateAgain: Bool {
        guard availableUpdate == nil, let found = UserDefaults.standard.string(forKey: Prefs.foundUpdate) else { return false }
        return Updater.isNewer(found, than: Updater.currentVersion)
    }

    func checkForUpdates(userInitiated: Bool = false) async {
        guard updateStatus != .checking, updateStatus != .downloading, updateStatus != .installing else { return }
        updateStatus = .checking
        do {
            availableUpdate = try await Updater.check()
            updateStatus = availableUpdate == nil ? .upToDate : .idle
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: Prefs.lastUpdateCheck)
            UserDefaults.standard.set(availableUpdate?.version, forKey: Prefs.foundUpdate)
        } catch {
            // A failed background check stays quiet; it'll try again tomorrow.
            updateStatus = userInitiated ? .failed("Couldn't reach GitHub. Check your connection and try again.") : .idle
        }
    }

    /// Downloads, verifies and installs the update, then relaunches into it.
    func installUpdate() {
        guard let update = availableUpdate, updateStatus != .downloading, updateStatus != .installing else { return }
        guard unsavedEditors.isEmpty else {
            updateStatus = .failed("Save or close your markup first, then try again.")
            return
        }
        Task {
            updateStatus = .downloading
            do {
                let appURL = Bundle.main.bundleURL
                let newApp = try await Updater.prepare(update, nextTo: appURL)
                updateStatus = .installing
                try await Task.detached { try Updater.install(newApp, replacing: appURL) }.value
                Updater.relaunch(appURL)
            } catch {
                updateStatus = .failed(error.localizedDescription)
            }
        }
    }

    func setLaunchAtLogin(_ on: Bool) {
        try? on ? SMAppService.mainApp.register() : SMAppService.mainApp.unregister()
        launchAtLogin = SMAppService.mainApp.status == .enabled
    }

    func showToast(_ text: String, symbol: String, undo: UUID? = nil) {
        let toast = Toast(text: text, symbol: symbol, undo: undo)
        self.toast = toast
        NSAccessibility.post(element: NSApp as Any, notification: .announcementRequested,
                             userInfo: [.announcement: text, .priority: NSAccessibilityPriorityLevel.high.rawValue])
        Task {
            // One with Undo stays long enough to reach for it.
            try? await Task.sleep(for: .seconds(undo == nil ? 1.8 : 6))
            if self.toast == toast { self.toast = nil }
        }
    }

    // MARK: - Persistence

    private static func loadPresets() -> [CapturePreset] {
        guard let data = UserDefaults.standard.data(forKey: Prefs.capturePresets) else { return [] }
        return (try? JSONDecoder().decode([CapturePreset].self, from: data)) ?? []
    }

    private func savePresets() {
        UserDefaults.standard.set(try? JSONEncoder().encode(presets), forKey: Prefs.capturePresets)
    }

    private static func loadPanelSize() -> PanelSize {
        PanelSize(rawValue: UserDefaults.standard.string(forKey: Prefs.panelSize) ?? "") ?? .medium
    }

    /// A saved shortcut; saved as JSON `null` once you've cleared it, so it doesn't fall back to the default.
    private static func loadShortcut(_ key: String, fallback: Shortcut?) -> Shortcut? {
        guard let data = UserDefaults.standard.data(forKey: key) else { return fallback }
        return try? JSONDecoder().decode(Shortcut.self, from: data)
    }

    private static func loadPinned() -> Set<String> {
        Set(UserDefaults.standard.stringArray(forKey: Prefs.pinned) ?? [])
    }

    private func savePinned() {
        UserDefaults.standard.set(Array(pinned), forKey: Prefs.pinned)
    }

    private static func loadPaths(_ key: String) -> Set<String> {
        // Only shots that are still there; the rest were renamed elsewhere, filed or trashed.
        Set((UserDefaults.standard.stringArray(forKey: key) ?? []).filter { FileManager.default.fileExists(atPath: $0) })
    }

    private static func savePaths(_ paths: Set<String>, _ key: String) {
        UserDefaults.standard.set(paths.sorted(), forKey: key)
    }

    private static func loadFolders() -> [URL] {
        (UserDefaults.standard.stringArray(forKey: Prefs.folders) ?? []).map { URL(fileURLWithPath: $0, isDirectory: true) }
    }

    private func saveFolders() {
        UserDefaults.standard.set(folders.map(\.path), forKey: Prefs.folders)
    }

    /// Recognised text and codes live in Application Support so search and quick actions work
    /// straight away after a relaunch, sealed with a Keychain key (see `CacheVault`). Tests on
    /// sample shots keep theirs as plain JSON beside the samples.
    private static let supportFolder: URL = {
        let dir = ShotScanner.testFolder?.appendingPathComponent(".ShotShelf", isDirectory: true)
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
                .appendingPathComponent("ShotShelf", isDirectory: true)
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }()
    private static var sealsCache: Bool { ShotScanner.testFolder == nil }

    private static func cacheURL(_ name: String) -> URL {
        supportFolder.appendingPathComponent(name + (sealsCache ? ".sealed" : ".json"))
    }

    private static func loadTexts() -> [String: String] { loadCache("text") ?? [:] }
    private static func loadCodes() -> [String: [String]] { loadCache("codes") ?? [:] }
    private static func loadFingerprints() -> [String: ShotTools.Fingerprint] { loadCache("fingerprints") ?? [:] }

    /// One cached file, opened. A plain one left by an older version is read once and deleted, so
    /// the text is only ever kept on disk sealed.
    private static func loadCache<T: Decodable>(_ name: String) -> T? {
        let plain = supportFolder.appendingPathComponent(name + ".json")
        if sealsCache, let legacy = try? Data(contentsOf: plain) {
            try? FileManager.default.removeItem(at: plain)
            return try? JSONDecoder().decode(T.self, from: legacy)
        }
        guard let stored = try? Data(contentsOf: cacheURL(name)),
              let data = sealsCache ? CacheVault.open(stored) : stored else { return nil }
        return try? JSONDecoder().decode(T.self, from: data)
    }

    /// Saves the text, codes and fingerprints worked out so far: sealed, or not at all.
    private func saveTexts() {
        guard !isPreview else { return }
        Self.saveCache(texts, "text")
        Self.saveCache(codes, "codes")
        Self.saveCache(fingerprints, "fingerprints")
    }

    private static func saveCache<T: Encodable>(_ value: T, _ name: String) {
        guard let json = try? JSONEncoder().encode(value),
              let data = sealsCache ? CacheVault.seal(json) : json else { return }
        try? data.write(to: cacheURL(name), options: .atomic)
    }
}
