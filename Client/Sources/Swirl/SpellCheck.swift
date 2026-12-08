#if canImport(SwiftUI)
import AppKit
import SwiftUI

extension View {
    /// Underlines misspelled words while this text field is being typed in.
    ///
    /// SwiftUI has no setting for it on macOS, and a window's text fields all
    /// share one field editor, so this marks the field and turns the field
    /// editor's spell checking on for marked fields and off for the rest
    /// (addresses, nicks, names).
    func spellChecked() -> some View {
        background { SpellCheckMarker() }
    }
}

private struct SpellCheckMarker: NSViewRepresentable {
    func makeNSView(context: Context) -> SpellCheckMarkerView { SpellCheckMarkerView() }
    func updateNSView(_ view: SpellCheckMarkerView, context: Context) {}
}

/// Sits behind a marked field, the same size as it.
final class SpellCheckMarkerView: NSView {
    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { SpellCheckWatcher.watch(window) }
    }

    /// Never takes a click meant for the field.
    override func hitTest(_ point: NSPoint) -> NSView? { nil }
}

/// Follows which text view has the keyboard in each window that has a marked field.
enum SpellCheckWatcher {
    private static var watched: [ObjectIdentifier: NSKeyValueObservation] = [:]
    private static var closeObservers: [ObjectIdentifier: NSObjectProtocol] = [:]

    static func watch(_ window: NSWindow) {
        let key = ObjectIdentifier(window)
        guard watched[key] == nil else { return }
        watched[key] = window.observe(\.firstResponder, options: [.initial, .new]) { window, _ in
            // After AppKit has finished setting up the field editor.
            DispatchQueue.main.async { update(window) }
        }
        closeObservers[key] = NotificationCenter.default.addObserver(
            forName: NSWindow.willCloseNotification, object: window, queue: .main
        ) { _ in
            watched[key] = nil
            if let observer = closeObservers.removeValue(forKey: key) {
                NotificationCenter.default.removeObserver(observer)
            }
        }
    }

    private static func update(_ window: NSWindow) {
        guard let textView = window.firstResponder as? NSTextView else { return }
        // The field being edited: a field editor's delegate is its text field;
        // a text view of its own (TextEditor) is shown in a scroll view.
        let edited: NSView = textView.isFieldEditor
            ? (textView.delegate as? NSView) ?? textView
            : textView.enclosingScrollView ?? textView
        let marked = markers(in: window.contentView).contains { covers($0, edited) }
        // A TextEditor keeps its own setting unless it's marked.
        if marked || textView.isFieldEditor {
            textView.isContinuousSpellCheckingEnabled = marked
        }
    }

    private static func markers(in view: NSView?) -> [SpellCheckMarkerView] {
        guard let view else { return [] }
        if let marker = view as? SpellCheckMarkerView { return [marker] }
        return view.subviews.flatMap { markers(in: $0) }
    }

    /// Whether the marker sits behind the view: the view's middle is inside it.
    private static func covers(_ marker: NSView, _ view: NSView) -> Bool {
        guard !marker.isHiddenOrHasHiddenAncestor else { return false }
        let area = marker.convert(marker.bounds, to: nil).insetBy(dx: -2, dy: -2)
        let frame = view.convert(view.bounds, to: nil)
        return area.contains(NSPoint(x: frame.midX, y: frame.midY))
    }
}
#endif
