import AppKit
import Combine
import SwiftUI

/// The window of a markup or recording editor. Closing one with marks you haven't saved or copied
/// asks first, and until then its close button shows the dot macOS uses for unsaved changes.
@MainActor
final class EditorWindow: NSObject, NSWindowDelegate {
    let window: NSWindow
    /// What's being marked up, or nil in the recording editor.
    let markup: MarkupModel?
    private let save: (() -> Void)?
    private let onClose: (EditorWindow) -> Void
    private var changes: AnyCancellable?

    var hasUnsavedMarks: Bool { markup?.hasUnsavedMarks ?? false }

    init(view: some View, title: String, size: NSSize, cascade: Int, markup: MarkupModel?,
         save: (() -> Void)?, onClose: @escaping (EditorWindow) -> Void) {
        self.markup = markup
        self.save = save
        self.onClose = onClose
        let hosting = NSHostingController(rootView: view)
        hosting.sizingOptions = []
        window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                          styleMask: [.titled, .closable, .resizable, .fullSizeContentView], backing: .buffered, defer: false)
        window.title = title
        window.titlebarAppearsTransparent = true
        window.isReleasedWhenClosed = false
        window.contentViewController = hosting
        window.setContentSize(size)
        window.center()
        let step = CGFloat(cascade % 8) * 24
        window.setFrameOrigin(NSPoint(x: window.frame.minX + step, y: window.frame.minY - step))
        super.init()
        window.delegate = self
        // Sent just before each change, so look once it's gone through.
        changes = markup?.objectWillChange.receive(on: DispatchQueue.main).sink { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self else { return }
                self.window.isDocumentEdited = self.hasUnsavedMarks
            }
        }
    }

    func show() {
        NSApp.activate()
        window.makeKeyAndOrderFront(nil)
    }

    /// The close button and ⌘W come through here; saving and copying close the window directly.
    func windowShouldClose(_ sender: NSWindow) -> Bool {
        guard hasUnsavedMarks else { return true }
        guard window.attachedSheet == nil else { return false }
        let alert = NSAlert()
        alert.messageText = "Save your markup?"
        alert.informativeText = "It hasn't been saved or copied. Closing now loses it. The original screenshot isn't changed either way."
        alert.addButton(withTitle: "Save Copy")
        alert.addButton(withTitle: "Cancel")
        let discard = alert.addButton(withTitle: "Don't Save")
        discard.hasDestructiveAction = true
        discard.keyEquivalent = "d"
        discard.keyEquivalentModifierMask = .command
        alert.beginSheetModal(for: window) { [weak self] response in
            // Once the sheet has gone, or it would be closed from under itself.
            DispatchQueue.main.async {
                switch response {
                case .alertFirstButtonReturn: self?.save?()
                case .alertThirdButtonReturn: self?.window.close()
                default: break
                }
            }
        }
        return false
    }

    func windowWillClose(_ notification: Notification) {
        onClose(self)
    }

    /// Asks before quitting loses markup in any of `editors`. True to go ahead and quit.
    static func confirmQuit(losing editors: [EditorWindow]) -> Bool {
        guard !editors.isEmpty else { return true }
        let alert = NSAlert()
        alert.messageText = editors.count == 1 ? "Quit without saving your markup?" : "Quit without saving \(editors.count) markups?"
        alert.informativeText = "Marks you haven't saved or copied will be lost. Your original screenshots aren't changed."
        alert.addButton(withTitle: editors.count == 1 ? "Go Back to It" : "Go Back to Them")
        alert.addButton(withTitle: "Quit Anyway").hasDestructiveAction = true
        NSApp.activate()
        guard alert.runModal() == .alertFirstButtonReturn else { return true }
        editors.forEach { $0.show() }
        return false
    }
}
