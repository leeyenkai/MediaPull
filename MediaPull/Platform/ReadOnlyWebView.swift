import AppKit
import SwiftUI
import WebKit

/// A web view that refuses drags and pastes carrying files or pictures, so no file on this Mac can reach a web page (SPEC
/// R-508, D-136). Text and links can still be dropped to navigate, and text can be pasted.
final class ReadOnlyWebView: WKWebView {
    private static let fileTypes: Set<NSPasteboard.PasteboardType> = {
        var types: Set<NSPasteboard.PasteboardType> = [.fileURL, .fileContents, NSPasteboard.PasteboardType("NSFilenamesPboardType")]
        for identifier in NSFilePromiseReceiver.readableDraggedTypes {
            types.insert(NSPasteboard.PasteboardType(identifier))
        }
        types.insert(DragTypes.items)
        // Picture data is a file's content too (D-136).
        types.formUnion([.tiff, .png, .pdf, .rtfd, NSPasteboard.PasteboardType("public.jpeg"), NSPasteboard.PasteboardType("public.heic")])
        return types
    }()

    /// The page's typing has an undo list of its own: the window's is for file changes, so ⌘Z never erases typing in a page
    /// the person is not in (SPEC 21, audit 17, B17-M3). While the page has focus, Undo and Redo are its own: nothing else in
    /// it answers them, and the window would undo a file change instead (audit 18, B18-M1).
    private let pageUndo = UndoManager()
    override var undoManager: UndoManager? { pageUndo }

    @objc func undo(_: Any?) { pageUndo.undo() }
    @objc func redo(_: Any?) { pageUndo.redo() }

    override func validateUserInterfaceItem(_ item: NSValidatedUserInterfaceItem) -> Bool {
        switch item.action {
        case #selector(undo(_:)): pageUndo.canUndo
        case #selector(redo(_:)): pageUndo.canRedo
        case let action? where Self.pasteActions.contains(action) && Self.refusesPaste(pasteboard): false
        default: super.validateUserInterfaceItem(item)
        }
    }

    // MARK: Paste (D-136)

    /// The pasteboard a paste reads: the general one, or a private one in the self-test.
    var pasteboard: NSPasteboard = .general

    private static let pasteActions: Set<Selector> = [
        NSSelectorFromString("paste:"), NSSelectorFromString("pasteAsPlainText:"), NSSelectorFromString("pasteAsRichText:"),
    ]

    /// Whether a paste would hand the page a file or a picture from this Mac. Checked here, natively, because a page can take
    /// the injected guard's listeners away (`document.open()` erases them), and image data is a file's content too.
    static func refusesPaste(_ board: NSPasteboard) -> Bool {
        let types = Set(board.types ?? [])
        if !types.isDisjoint(with: fileTypes) || types.contains(.init("com.apple.flat-rtfd")) { return true }
        return board.canReadObject(forClasses: [NSImage.self], options: nil)
    }

    @objc func paste(_ sender: Any?) {
        forwardPaste(#selector(paste(_:)), sender)
    }

    @objc func pasteAsPlainText(_ sender: Any?) {
        forwardPaste(#selector(pasteAsPlainText(_:)), sender)
    }

    @objc func pasteAsRichText(_ sender: Any?) {
        forwardPaste(#selector(pasteAsRichText(_:)), sender)
    }

    /// Hands an allowed paste to WebKit's own implementation (these actions are not in its public interface, so `super`
    /// cannot name them).
    private func forwardPaste(_ action: Selector, _ sender: Any?) {
        guard !Self.refusesPaste(pasteboard) else {
            NSSound.beep()
            return
        }
        typealias Action = @convention(c) (AnyObject, Selector, Any?) -> Void
        // Only what WebKit implements: another action's implementation would be the forwarding stub, which raises.
        guard class_getInstanceMethod(WKWebView.self, action) != nil,
              let implementation = class_getMethodImplementation(WKWebView.self, action) else { return }
        unsafeBitCast(implementation, to: Action.self)(self, action, sender)
    }

    /// The page's own context menu pastes inside WebKit, past the responder chain: its Paste items go while a paste would be
    /// refused.
    override func willOpenMenu(_ menu: NSMenu, with event: NSEvent) {
        super.willOpenMenu(menu, with: event)
        guard Self.refusesPaste(pasteboard) else { return }
        for item in menu.items where item.action.map(Self.pasteActions.contains) ?? false
            || (item.identifier?.rawValue.localizedCaseInsensitiveContains("paste") ?? false)
        {
            menu.removeItem(item)
        }
    }

    private func carriesFiles(_ info: NSDraggingInfo) -> Bool {
        let types = Set(info.draggingPasteboard.types ?? [])
        return !types.isDisjoint(with: Self.fileTypes)
    }

    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        carriesFiles(sender) ? [] : super.draggingEntered(sender)
    }

    override func draggingUpdated(_ sender: NSDraggingInfo) -> NSDragOperation {
        carriesFiles(sender) ? [] : super.draggingUpdated(sender)
    }

    override func prepareForDragOperation(_ sender: NSDraggingInfo) -> Bool {
        carriesFiles(sender) ? false : super.prepareForDragOperation(sender)
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        carriesFiles(sender) ? false : super.performDragOperation(sender)
    }
}

/// Hosts an existing web view inside SwiftUI without ever recreating it.
struct WebViewHost: NSViewRepresentable {
    let webView: WKWebView

    func makeNSView(context _: Context) -> NSView {
        let container = NSView()
        attach(to: container)
        return container
    }

    func updateNSView(_ view: NSView, context _: Context) {
        if webView.superview !== view { attach(to: view) }
    }

    private func attach(to container: NSView) {
        // Switching tabs swaps the web view; only the selected tab's view stays in the container.
        for view in container.subviews where view !== webView { view.removeFromSuperview() }
        webView.removeFromSuperview()
        webView.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(webView)
        NSLayoutConstraint.activate([
            webView.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            webView.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            webView.topAnchor.constraint(equalTo: container.topAnchor),
            webView.bottomAnchor.constraint(equalTo: container.bottomAnchor),
        ])
    }
}

extension ReadOnlyWebView {
    /// Whether keyboard input is going to a web page (the responder is a web view or inside one).
    @MainActor
    static func isTyping(in window: NSWindow?) -> Bool {
        var view = window?.firstResponder as? NSView
        while let current = view {
            if current is ReadOnlyWebView { return true }
            view = current.superview
        }
        return false
    }
}

extension ReadOnlyWebView {
    /// For the self-test (R-508, D-136): files and pictures are refused and text is not, and a page that took the injected
    /// guard's listeners away with `document.open()` still never receives a pasted file. Uses a private pasteboard.
    @MainActor
    static func checkPasteGuard() async -> (pass: Bool, detail: String) {
        let board = NSPasteboard(name: NSPasteboard.Name("MediaPull.selftest.\(UUID().uuidString)"))
        defer { board.releaseGlobally() }
        board.clearContents()
        board.writeObjects([URL(fileURLWithPath: "/etc/hosts") as NSURL])
        let file = refusesPaste(board)
        board.clearContents()
        let bitmap = NSBitmapImageRep(bitmapDataPlanes: nil, pixelsWide: 4, pixelsHigh: 4, bitsPerSample: 8, samplesPerPixel: 4,
                                      hasAlpha: true, isPlanar: false, colorSpaceName: .deviceRGB, bytesPerRow: 0, bitsPerPixel: 0)
        board.setData(bitmap?.tiffRepresentation, forType: .tiff)
        let picture = refusesPaste(board)
        board.clearContents()
        board.setString("plain words", forType: .string)
        let text = !refusesPaste(board)

        board.clearContents()
        board.writeObjects([URL(fileURLWithPath: "/etc/hosts") as NSURL])
        // Without the injected guard, so only the web view's own refusal can keep the paste out (the guard has a test of
        // its own); the page records any paste that reaches it.
        let configuration = WKWebViewConfiguration()
        configuration.websiteDataStore = .nonPersistent()
        let web = ReadOnlyWebView(frame: NSRect(x: 0, y: 0, width: 300, height: 200), configuration: configuration)
        web.pasteboard = board
        // Port 9 on the loopback address refuses at once: nothing leaves the Mac.
        web.loadHTMLString("<html><body contenteditable>x</body></html>", baseURL: URL(string: "http://127.0.0.1:9/"))
        for _ in 0 ..< 100 where web.isLoading {
            try? await Task.sleep(for: .milliseconds(100))
        }
        _ = try? await web.evaluateJavaScript("""
            document.open(); document.write('<html><body contenteditable>pasted here</body></html>'); document.close();
            window.__pasted = 0; window.addEventListener('paste', () => { window.__pasted += 1; }); document.body.focus(); true
            """)
        web.paste(nil)
        try? await Task.sleep(for: .milliseconds(300))
        let reached = (try? await web.evaluateJavaScript("window.__pasted")) as? Int ?? -1
        let pass = file && picture && text && reached == 0
        return (pass, "file refused \(file), picture refused \(picture), text allowed \(text), pastes that reached the page \(reached)")
    }
}
