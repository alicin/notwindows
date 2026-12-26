import AppKit
import SwiftUI

/// Picks out the lines of a Wine log that say something went wrong.
enum LogLines {
    static func isError(_ line: some StringProtocol) -> Bool {
        line.contains("err:") || line.hasPrefix("err ") || line.hasPrefix("err:") || line.contains(":msgbox:")
            || line.contains("Unhandled") || line.contains("[S_API FAIL]")
            || line.range(of: #"\b(error|failed|fatal)\b"#, options: [.regularExpression, .caseInsensitive]) != nil && !line.contains("fixme:")
    }

    static func errors(in log: String) -> String {
        log.split(separator: "\n").filter(isError).joined(separator: "\n")
    }
}

/// Log text with the error lines coloured, and macOS's own find bar, selection and copying.
struct LogTextView: NSViewRepresentable {
    let text: String
    /// Keeps the end in view as lines arrive.
    var follows = true
    /// Changes to open the find bar.
    var findRequest = 0

    func makeCoordinator() -> Coordinator { Coordinator() }

    final class Coordinator {
        var text: String?
        var findRequest = 0
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSTextView.scrollableTextView()
        guard let view = scroll.documentView as? NSTextView else { return scroll }
        view.isEditable = false
        view.usesFindBar = true
        view.isIncrementalSearchingEnabled = true
        view.textContainerInset = NSSize(width: 8, height: 10)
        view.drawsBackground = false
        view.setAccessibilityLabel("Log")
        scroll.drawsBackground = false
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let view = scroll.documentView as? NSTextView else { return }
        if context.coordinator.text != text {
            let old = context.coordinator.text ?? ""
            context.coordinator.text = text
            // Only what's new is added, so a selection or search isn't lost while following.
            if !old.isEmpty, text.hasPrefix(old) {
                view.textStorage?.append(Self.styled(String(text.dropFirst(old.count))))
            } else {
                view.textStorage?.setAttributedString(Self.styled(text))
            }
            if follows { view.scrollToEndOfDocument(nil) }
        }
        if context.coordinator.findRequest != findRequest {
            context.coordinator.findRequest = findRequest
            view.window?.makeFirstResponder(view)
            let item = NSMenuItem()
            item.tag = NSTextFinder.Action.showFindInterface.rawValue
            view.performTextFinderAction(item)
        }
    }

    private static func styled(_ text: String) -> NSAttributedString {
        let font = NSFont.monospacedSystemFont(ofSize: 11, weight: .regular)
        let result = NSMutableAttributedString(string: text, attributes: [.font: font, .foregroundColor: NSColor.textColor])
        text.enumerateSubstrings(in: text.startIndex..., options: .byLines) { line, range, _, _ in
            if let line, LogLines.isError(line) {
                result.addAttribute(.foregroundColor, value: NSColor.systemRed, range: NSRange(range, in: text))
            }
        }
        return result
    }
}
