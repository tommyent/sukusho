import SwiftUI

extension CaptureSearchHit {
    var highlighted: Text {
        var result = AttributedString()
        for run in runs {
            var part = AttributedString(run.text)
            if run.marked {
                part.inlinePresentationIntent = .stronglyEmphasized
                part.underlineStyle = .single
            }
            result.append(part)
        }
        return Text(result)
    }
}

/// AppKit's search field in place of `.searchable`, whose system field always
/// sat at the far right, right of the inspector toggle. Its enclosing pill owns the clear button.
struct LibrarySearchField: NSViewRepresentable {
    @Binding var text: String
    let prompt: String
    let bezel: Bool
    let focusRequest: Int

    func makeNSView(context: Context) -> NSSearchField {
        let field = NSSearchField()
        (field.cell as? NSSearchFieldCell)?.cancelButtonCell = nil
        field.delegate = context.coordinator
        if !bezel {
            (field.cell as? NSSearchFieldCell)?.searchButtonCell = nil
            field.isEditable = true
            field.isSelectable = true
            field.isBezeled = false
            field.isBordered = false
        }
        field.focusRingType = .none
        field.sendsSearchStringImmediately = true
        field.target = context.coordinator
        field.action = #selector(Coordinator.search(_:))
        // ⌘F focuses the field, as with `.searchable`. A monitor rather than
        // a shortcut: a disabled menu item with ⌘F would take the key first.
        context.coordinator.monitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak field] event in
            guard let field, let window = field.window, event.window === window,
                  event.modifierFlags.intersection([.command, .shift, .option, .control]) == .command,
                  !(window.firstResponder is NSText) || window.firstResponder === field.currentEditor(),
                  event.charactersIgnoringModifiers == "f" else { return event }
            window.makeFirstResponder(field)
            return nil
        }
        return field
    }

    func updateNSView(_ field: NSSearchField, context: Context) {
        context.coordinator.text = $text
        if field.stringValue != text { field.stringValue = text }
        field.placeholderString = prompt
        field.setAccessibilityLabel(prompt)
        if context.coordinator.focusRequest != focusRequest {
            context.coordinator.focusRequest = focusRequest
            DispatchQueue.main.async { [weak field] in
                guard let field else { return }
                field.window?.makeFirstResponder(field)
            }
        }
    }

    static func dismantleNSView(_ field: NSSearchField, coordinator: Coordinator) {
        if let monitor = coordinator.monitor { NSEvent.removeMonitor(monitor) }
    }

    func makeCoordinator() -> Coordinator { Coordinator(text: $text, focusRequest: focusRequest) }

    final class Coordinator: NSObject, NSSearchFieldDelegate {
        var text: Binding<String>
        var focusRequest: Int
        var monitor: Any?

        init(text: Binding<String>, focusRequest: Int) {
            self.text = text
            self.focusRequest = focusRequest
        }

        static func clear(_ text: Binding<String>) { text.wrappedValue = "" }

        func control(_ control: NSControl, textView: NSTextView, doCommandBy selector: Selector) -> Bool {
            guard selector == #selector(NSResponder.cancelOperation(_:)), !text.wrappedValue.isEmpty else { return false }
            textView.string = ""
            control.stringValue = ""
            Self.clear(text)
            return true
        }

        func searchFieldDidEndSearching(_ sender: NSSearchField) {
            if sender.stringValue.isEmpty { Self.clear(text) }
        }

        @objc func search(_ field: NSSearchField) { text.wrappedValue = field.stringValue }
    }
}
