#if DEBUG
import AppKit
import SwiftUI

/// `--selftest-fixes --folder <dir>`: one check for each bug that's been fixed, so it stays fixed.
/// It works on copies it makes in the sample folder, uses a clipboard of its own, and puts the debug
/// build's settings back afterwards. Prints ok or FAIL for each and exits 1 if any failed.
@MainActor
enum RegressionTests {
    private static var failures = 0
    private static var made: [URL] = []

    private static func check(_ name: String, _ passed: Bool, _ detail: @autoclosure () -> String = "") {
        if !passed { failures += 1 }
        print("\(passed ? "ok  " : "FAIL") \(name)\(passed || detail().isEmpty ? "" : " (\(detail()))")")
    }

    private static func pause(_ seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    private static func exists(_ url: URL) -> Bool { FileManager.default.fileExists(atPath: url.path) }

    /// A new shot in the sample folder, taken `daysAgo`.
    private static func makeShot(_ name: String, daysAgo: Double = 0) -> Shot {
        let url = ShotScanner.folder.appendingPathComponent("\(name).png")
        try? FileManager.default.removeItem(at: url)
        let image = NSImage(size: NSSize(width: 320, height: 200), flipped: false) { rect in
            NSColor.white.setFill()
            rect.fill()
            (name as NSString).draw(at: NSPoint(x: 20, y: 90), withAttributes: [.font: NSFont.boldSystemFont(ofSize: 28)])
            return true
        }
        try? image.tiffRepresentation.flatMap(NSBitmapImageRep.init(data:))?.representation(using: .png, properties: [:])?.write(to: url)
        let date = Date().addingTimeInterval(-daysAgo * 86400)
        try? FileManager.default.setAttributes([.creationDate: date, .modificationDate: date], ofItemAtPath: url.path)
        ShotScanner.tagAsScreenshot(url)
        made.append(url)
        return Shot(url: url, date: date)
    }

    /// Presses a button in the alert that's about to open. A timer, since an open alert holds up
    /// everything else on the main thread.
    private static func pressInAlert(_ title: String) {
        let timer = Timer(timeInterval: 0.2, repeats: true) { timer in
            MainActor.assumeIsolated {
                func button(in view: NSView?) -> NSButton? {
                    guard let view else { return nil }
                    if let button = view as? NSButton, button.title == title { return button }
                    return view.subviews.lazy.compactMap { button(in: $0) }.first
                }
                guard let found = button(in: NSApp.modalWindow?.contentView) else { return }
                timer.invalidate()
                found.performClick(nil)
            }
        }
        RunLoop.main.add(timer, forMode: .common)
    }

    private struct Element: Sendable {
        let role: String, name: String, actions: [String]
    }

    /// What VoiceOver sees in a window, asked for the way it asks (off the main thread, which answers).
    /// Reading the views' own properties isn't enough: SwiftUI only fills them in for a real client.
    private static func elements(inWindow title: String) async -> [Element] {
        let pid = ProcessInfo.processInfo.processIdentifier
        return await Task.detached {
            func value(_ element: AXUIElement, _ attribute: String) -> AnyObject? {
                var result: CFTypeRef?
                return AXUIElementCopyAttributeValue(element, attribute as CFString, &result) == .success ? result : nil
            }
            func walk(_ element: AXUIElement) -> [Element] {
                var actions: CFArray?
                AXUIElementCopyActionNames(element, &actions)
                let names = [kAXDescriptionAttribute, kAXTitleAttribute].compactMap { value(element, $0) as? String }
                let own = Element(role: value(element, kAXRoleAttribute) as? String ?? "", name: names.first { !$0.isEmpty } ?? "",
                                  actions: actions as? [String] ?? [])
                // The parts of a scroll bar are macOS's own.
                guard own.role != kAXScrollBarRole else { return [own] }
                return [own] + (value(element, kAXChildrenAttribute) as? [AXUIElement] ?? []).flatMap(walk)
            }
            let windows = value(AXUIElementCreateApplication(pid), kAXWindowsAttribute) as? [AXUIElement] ?? []
            return windows.filter { value($0, kAXTitleAttribute) as? String == title }.flatMap(walk)
        }.value
    }

    /// Everything you can press has a name for VoiceOver, and tiles offer the buttons that only show
    /// under the pointer.
    private static func checkNames(_ controller: StatusController) async {
        let store = controller.store
        controller.toggle()
        store.showAll = true
        await pause(1)
        for title in ["ShotShelf", "All screenshots", "Capture bar"] {
            var found = await elements(inWindow: title)
            if found.count < 5 {  // the first question is what makes SwiftUI build its answer
                await pause(0.5)
                found = await elements(inWindow: title)
            }
            let buttons = found.filter { [kAXButtonRole, kAXMenuButtonRole, kAXPopUpButtonRole].contains($0.role) }
            let unnamed = buttons.filter(\.name.isEmpty)
            check("every button in “\(title)” has a name", !buttons.isEmpty && unnamed.isEmpty,
                  "\(unnamed.count) of \(buttons.count) unnamed, \(found.count) elements")
            if title != "Capture bar" {
                let tiles = found.filter { $0.role == kAXButtonRole && $0.actions.contains { $0.contains("Move to the Trash") } }
                check("and its tiles offer their actions", tiles.count >= min(store.shots.count, store.panelSize.slots)
                    && tiles.contains { $0.actions.contains { $0.contains("Copy text") } }, "\(tiles.count) tiles")
            }
            if CommandLine.arguments.contains("--verbose") {
                for e in found { print("     \(e.role) “\(e.name)” \(e.actions.map { $0.split(separator: "\n").first.map(String.init) ?? $0 })") }
            }
        }
        controller.close()
    }

    /// The shelf hangs clear of the menu bar and the capture bar sits 10 pt under it, at every size,
    /// however tall the display's menu bar is.
    private static func checkSpacing(_ controller: StatusController) async {
        let store = controller.store
        let size = store.panelSize
        for option in PanelSize.allCases {
            store.panelSize = option
            await pause(0.2)
            controller.toggle()
            await pause(0.5)
            let layout = controller.layout
            check("the capture bar sits 10 pt under the \(option.rawValue.lowercased()) shelf", layout.barGap == 10, "\(layout.barGap) pt")
            check("which hangs 6 pt under the menu bar", layout.menuBarGap == 6, "\(layout.menuBarGap) pt")
            controller.close()
        }
        // Switching size in Settings moves both while they're open.
        store.panelSize = .small
        await pause(0.2)
        controller.toggle()
        await pause(0.4)
        store.panelSize = .large
        await pause(1)
        check("and they stay apart when the size changes while open", controller.layout == (6, 10), "\(controller.layout)")
        controller.close()
        store.panelSize = size
    }

    static func run(_ controller: StatusController) async {
        setvbuf(stdout, nil, _IONBF, 0)  // so a run that gets stuck still shows how far it came
        let store = controller.store
        let defaults = UserDefaults.standard
        let settings = defaults.persistentDomain(forName: ProcessInfo.processInfo.processName) ?? [:]
        ShelfStore.clipboard = NSPasteboard(name: NSPasteboard.Name("ShotShelfTests"))
        let folder = ShotScanner.folder
        defaults.set(false, forKey: Prefs.smartNames)
        defaults.set(0, forKey: Prefs.autoTidyDays)
        controller.close()
        if CommandLine.arguments.contains("--names") {
            await checkNames(controller)
            exit(failures == 0 ? 0 : 1)
        }
        if CommandLine.arguments.contains("--spacing") {
            await checkSpacing(controller)
            exit(failures == 0 ? 0 : 1)
        }

        // Undo goes back through every Trash, and a toast's button undoes its own.
        let a = makeShot("Test A"), b = makeShot("Test B"), c = makeShot("Test C")
        await store.refresh()
        store.trash([a])
        store.trash([b])
        store.undoTrash()
        store.undoTrash()
        check("undo twice brings back both of two separate trashes", exists(a.url) && exists(b.url))
        store.trash([a])
        let first = store.toast?.undo
        store.trash([b])
        store.undoTrash(first)
        check("a toast's Undo puts back what that toast was about", exists(a.url) && !exists(b.url))
        store.undoTrash()
        check("and the other can still be undone", exists(b.url) && !store.canUndoTrash)
        await store.refresh()

        // Auto-tidy says what it took, offers Undo, and doesn't take it straight back.
        let old = makeShot("Test Old", daysAgo: 400), older = makeShot("Test Older", daysAgo: 500), kept = makeShot("Test Kept", daysAgo: 450)
        await store.refresh()
        store.togglePin(kept)
        defaults.set(365, forKey: Prefs.autoTidyDays)
        store.autoTidy()
        check("auto-tidy trashes old shots and leaves pinned ones", !exists(old.url) && !exists(older.url) && exists(kept.url))
        controller.toggle()
        await pause(0.4)
        check("auto-tidy says so when the shelf opens", store.toast?.text == "Auto-tidy trashed 2 shots" && store.toast?.undo != nil,
              store.toast?.text ?? "no toast")
        store.undoTrash(store.toast?.undo)
        await store.refresh()
        check("undo puts back everything auto-tidy took", exists(old.url) && exists(older.url))
        store.autoTidy()
        check("auto-tidy leaves alone what you put back", exists(old.url) && exists(older.url))
        controller.close()
        controller.toggle()
        await pause(0.2)
        check("and doesn't mention it twice", store.toast?.undo == nil)
        controller.close()
        defaults.set(0, forKey: Prefs.autoTidyDays)

        // A second markup editor leaves the first alone, and closing one with marks asks.
        store.markup(a)
        store.markup(b)
        await pause(0.5)
        check("two markup editors open side by side", store.editors.count == 2 && store.editors.allSatisfy(\.window.isVisible))
        store.markup(a)
        check("opening the same shot again reuses its editor", store.editors.count == 2)
        if store.editors.count == 2 {
            let one = store.editors[0], two = store.editors[1]
            one.markup?.marks = [Mark(tool: .box, start: CGPoint(x: 0.1, y: 0.1), end: CGPoint(x: 0.6, y: 0.6), color: 0)]
            await pause(0.2)
            check("only the one with marks counts as unsaved", store.unsavedEditors.count == 1 && one.window.isDocumentEdited)
            two.window.performClose(nil)
            await pause(0.2)
            check("an untouched editor closes without asking", store.editors.count == 1)
            one.window.performClose(nil)
            await pause(0.6)
            check("closing one with marks asks first", one.window.isVisible && one.window.attachedSheet != nil)
            if let sheet = one.window.attachedSheet { one.window.endSheet(sheet, returnCode: .alertSecondButtonReturn) }
            await pause(0.6)
            check("Cancel keeps it open, marks and all", one.window.isVisible && one.markup?.marks.count == 1)
            pressInAlert("Go Back to It")
            check("quitting asks too, and can be called off", !EditorWindow.confirmQuit(losing: store.unsavedEditors))
            pressInAlert("Quit Anyway")
            check("or gone ahead with", EditorWindow.confirmQuit(losing: store.unsavedEditors))
            one.window.performClose(nil)
            await pause(0.6)
            if let sheet = one.window.attachedSheet { one.window.endSheet(sheet, returnCode: .alertFirstButtonReturn) }
            await pause(0.8)
            let saved = folder.appendingPathComponent("Test A (marked up).png")
            made.append(saved)
            check("Save Copy saves it, then closes", exists(saved) && store.editors.isEmpty)
        }
        check("quitting with nothing unsaved doesn't ask", EditorWindow.confirmQuit(losing: store.unsavedEditors))

        // Nothing says it worked when it didn't.
        ShelfStore.clipboard.clearContents()
        ShelfStore.clipboard.setString("before", forType: .string)
        let missing = Shot(url: folder.appendingPathComponent("Not There.png"), date: Date())
        let copied = store.copy(missing)
        check("copying a missing shot says it couldn't", !copied && store.toast?.text == "Couldn't copy that shot", store.toast?.text ?? "")
        check("and leaves the clipboard as it was", ShelfStore.clipboard.string(forType: .string) == "before")
        store.copy([missing, missing])
        check("the same for several", store.toast?.text == "Couldn't copy those shots")
        store.copy([a, missing])
        check("and it counts the ones it could copy", store.toast?.text == "Copied 1 of 2 images")
        // The first text read in a new build can take half a minute while macOS readies its model, so
        // get that over with before waiting on a message that only shows for a moment.
        let reading = Date()
        _ = await Task.detached { ShotText.recognize(a.url) }.value
        print("     first text read took \(String(format: "%.1f", Date().timeIntervalSince(reading))) s")
        let modes = try? FileManager.default.attributesOfItem(atPath: folder.path)[.posixPermissions]
        try? FileManager.default.setAttributes([.posixPermissions: 0o555], ofItemAtPath: folder.path)
        store.smartRename(a)
        for _ in 0..<120 where store.toast?.text != "Couldn't rename it" && !(store.toast?.text.hasPrefix("Renamed") ?? false) { await pause(0.25) }
        check("a rename macOS refuses says so", store.toast?.text == "Couldn't rename it", store.toast?.text ?? "no toast")
        try? FileManager.default.setAttributes([.posixPermissions: modes ?? 0o755], ofItemAtPath: folder.path)

        // A floating shot still copies after its file is renamed or trashed.
        store.float(c)
        await pause(0.5)
        let renamed = folder.appendingPathComponent("Test C Renamed.png")
        made.append(renamed)
        store.rename(c, to: "Test C Renamed")
        if let floater = store.floatingShots.first {
            ShelfStore.clipboard.clearContents()
            floater.model.copy()
            check("a floating shot copies after a rename", ShelfStore.clipboard.data(forType: .png) != nil && floater.model.copied
                && ShelfStore.clipboard.string(forType: .fileURL)?.contains("Renamed") == true)
            await store.refresh()
            store.trash([floater.shot])
            ShelfStore.clipboard.clearContents()
            floater.model.copy()
            check("and after it's trashed, without the missing file", ShelfStore.clipboard.data(forType: .png) != nil
                && ShelfStore.clipboard.string(forType: .fileURL) == nil)
            store.undoTrash()
            floater.window.close()
        } else {
            check("floating", false)
        }
        await store.refresh()

        // A rename in Finder keeps the pin and the place on the shelf.
        if let last = store.shots.last, let target = store.shots.first(where: { $0.url == b.url }) {
            store.togglePin(target)
            store.move(target.url, onto: last.url)
            await store.refresh()
            let place = store.shots.firstIndex(where: { $0.url == b.url })
            let new = folder.appendingPathComponent("Test B From Finder.png")
            made.append(new)
            try? FileManager.default.moveItem(at: b.url, to: new)
            await store.refresh()
            let now = store.shots.first(where: { $0.url.lastPathComponent == new.lastPathComponent })
            check("a shot renamed in Finder stays pinned", now.map(store.isPinned) == true)
            check("and keeps its place", place != nil && place != 0 && now.flatMap(store.shots.firstIndex(of:)) == place,
                  "\(place ?? -1) then \(now.flatMap(store.shots.firstIndex(of:)) ?? -1)")
            check("with nothing left under its old name", !(defaults.stringArray(forKey: Prefs.pinned) ?? []).contains(b.url.path))
        }

        // The badge counts only shots you haven't seen and didn't make.
        controller.toggle()
        await pause(0.3)
        _ = makeShot("Test While Open")
        await store.refresh()
        let future = makeShot("Test Future", daysAgo: -30)
        await store.refresh()
        try? FileManager.default.removeItem(at: future.url)
        await store.refresh()
        check("a shot that arrives with the shelf open isn't counted", store.newCount == 0)
        controller.close()
        await store.refresh()
        check("nor once it's closed", store.newCount == 0, "\(store.newCount)")
        await pause(1.1)
        let before = Set(store.shots.map(\.url))
        store.combine([a, kept], stacked: false)
        await pause(1.5)
        await store.refresh()
        made += store.shots.map(\.url).filter { !before.contains($0) }
        check("nor is a copy ShotShelf made", store.shots.count == before.count + 1 && store.newCount == 0, "\(store.newCount)")
        _ = makeShot("Test New")
        await store.refresh()
        check("a new screenshot still is", store.newCount == 1, "\(store.newCount)")
        store.dismissPopup()

        // The timer, and an update found before a relaunch.
        let wasOn = store.captureTimer
        store.captureTimer = false
        var start = Date()
        await store.countDownIfOn()
        check("no wait with the timer off", Date().timeIntervalSince(start) < 0.1)
        store.captureTimer = true
        start = Date()
        await store.countDownIfOn()
        let waited = Date().timeIntervalSince(start)
        check("three seconds with it on, message cleared", waited > 3 && waited < 4 && store.toast == nil, "\(waited)")
        store.captureTimer = wasOn
        defaults.set("99.0.0", forKey: Prefs.foundUpdate)
        check("an update found before a relaunch is looked up again", store.availableUpdate != nil || store.shouldFindUpdateAgain)
        defaults.set(Updater.currentVersion, forKey: Prefs.foundUpdate)
        check("but not once it's installed", !store.shouldFindUpdateAgain)

        await checkNames(controller)

        await checkSpacing(controller)

        // Clean up: the files made here, and the debug build's settings.
        for url in made { try? FileManager.default.removeItem(at: url) }
        await store.refresh()
        defaults.setPersistentDomain(settings, forName: ProcessInfo.processInfo.processName)
        ShelfStore.clipboard.releaseGlobally()
        print(failures == 0 ? "all passed" : "\(failures) failed")
        exit(failures == 0 ? 0 : 1)
    }
}
#endif
