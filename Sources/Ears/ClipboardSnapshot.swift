import AppKit

/// Materialize promised data before replacing the pasteboard. NSPasteboardItem
/// does not conform to NSCopying, even though NSObject exposes copy().
@MainActor
struct ClipboardSnapshot {
    private let items: [NSPasteboardItem]

    init(pasteboard: NSPasteboard) {
        items = (pasteboard.pasteboardItems ?? []).map { original in
            let item = NSPasteboardItem()
            for type in original.types {
                if let data = original.data(forType: type) {
                    item.setData(data, forType: type)
                }
            }
            return item
        }
    }

    func restore(to pasteboard: NSPasteboard, ifUnchanged changeCount: Int) {
        guard pasteboard.changeCount == changeCount else { return }
        pasteboard.clearContents()
        if !items.isEmpty { pasteboard.writeObjects(items) }
    }
}
