import AppKit
import SwiftUI
import XCTest
@testable import PassRat

/// A view in a window that never comes on screen, with its real buttons, boxes and menus. Tests press them by the name
/// the person reads, through the same interface a screen reader uses.
final class Stage {
    let window: NSWindow
    /// Menus don't open. Their item with this title is chosen instead.
    private static var wanted: String?
    private static var chosen = false

    /// Whether the window goes when this does.
    private var isMine = true
    /// A window that PassRat made itself.
    init(_ window: NSWindow) { Self.prepare; self.window = window; isMine = false; settle() }
    init<V: View>(_ view: V, width: CGFloat = 900, height: CGFloat = 900) {
        Self.prepare
        window = QuietWindow(contentRect: NSRect(x: -20000, y: -20000, width: width, height: height), styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.contentView = NSHostingView(rootView: view)
        window.ignoresMouseEvents = true
        // A sheet only comes for a window that is on screen. This one is see-through and far away from it.
        window.orderFrontRegardless()
        settle()
    }
    deinit { guard isMine else { return }; window.contentView = nil; window.close() }

    /// Lets SwiftUI draw, and work on other threads report back.
    func settle(_ seconds: TimeInterval = 0.05) {
        window.contentView?.layoutSubtreeIfNeeded(); RunLoop.main.run(until: Date().addingTimeInterval(seconds)); window.contentView?.layoutSubtreeIfNeeded()
        // An alert has a window of its own for its glass.
        window.sheets.flatMap { $0.childWindows ?? [] }.forEach { $0.alphaValue = 0 }
    }
    @discardableResult
    func wait(_ seconds: TimeInterval = 10, _ done: () -> Bool) -> Bool { let end = Date().addingTimeInterval(seconds); while !done() { guard Date() < end else { return false }; settle(0.02) }; return true }

    // MARK: Looking

    typealias Ask = @convention(c) (NSObject, Selector) -> Bool
    struct Element {
        let node: NSObject
        private func ask(_ name: String) -> Any? { let s = NSSelectorFromString(name); return node.responds(to: s) ? node.perform(s)?.takeUnretainedValue() : nil }
        var role: String { ask("accessibilityRole") as? String ?? "" }
        /// Everything it says: its label, title and value.
        var words: [String] { ["accessibilityLabel", "accessibilityTitle", "accessibilityValue"].compactMap { ask($0) as? String ?? (ask($0) as? NSAttributedString)?.string }.filter { !$0.isEmpty } }
        var isOn: Bool { (ask("accessibilityValue") as? NSNumber)?.boolValue ?? false }
        var isEnabled: Bool { let s = NSSelectorFromString("isAccessibilityEnabled"); return !node.responds(to: s) || unsafeBitCast(node.method(for: s), to: Ask.self)(node, s) }
        var children: [Element] { (ask("accessibilityChildren") as? [NSObject] ?? []).map(Element.init) }
        func press() { let s = NSSelectorFromString("accessibilityPerformPress"); _ = unsafeBitCast(node.method(for: s), to: Ask.self)(node, s) }
    }
    var elements: [Element] {
        var all: [Element] = [], seen = Set<ObjectIdentifier>()
        func walk(_ element: Element) { guard seen.insert(ObjectIdentifier(element.node)).inserted else { return }; all.append(element); element.children.forEach(walk)
            // A list says what its rows are, but not what is in them.
            if let list = element.node as? NSTableView { for row in 0..<list.numberOfRows { for column in 0..<list.numberOfColumns { if let cell = list.view(atColumn: column, row: row, makeIfNecessary: true) { inside(cell).forEach(walk) } } } }
        }
        func inside(_ view: NSView) -> [Element] { [Element(node: view)] + view.subviews.flatMap(inside) }
        for window in [window] + window.sheets { if let view = window.contentView { walk(Element(node: view)) } }
        return all
    }
    /// All that can be read in the window.
    var text: String { elements.flatMap(\.words).joined(separator: "\n") }
    var buttons: [Element] { elements.filter { ["AXButton", "AXCheckBox", "AXRadioButton", "AXPopUpButton", "AXMenuButton", "AXDisclosureTriangle"].contains($0.role) } }
    func has(_ words: String) -> Bool { text.contains(words) }
    func isEnabled(_ name: String) -> Bool { buttons.first { $0.words.contains(name) }?.isEnabled ?? false }

    // MARK: Doing

    /// What slid out of the window after a press.
    func sheet(file: StaticString = #filePath, line: UInt = #line) throws -> Stage {
        wait { !window.sheets.isEmpty }
        return Stage(try XCTUnwrap(window.sheets.first, "no sheet", file: file, line: line))
    }
    /// Presses a button of a sheet that closes it.
    func close(with name: String, file: StaticString = #filePath, line: UInt = #line) {
        press(name, file: file, line: line)
        XCTAssertTrue(wait { window.sheetParent == nil }, "still open after \(name)", file: file, line: line)
    }

    /// Presses the button, box or arrow with this name. `at` picks one when several have it.
    func press(_ name: String, at index: Int = 0, file: StaticString = #filePath, line: UInt = #line) {
        let found = buttons.filter { $0.words.contains(name) }
        guard index < found.count else { return XCTFail("no button \(name) in: \(buttons.map(\.words))", file: file, line: line) }
        guard found[index].isEnabled else { return XCTFail("\(name) is off", file: file, line: line) }
        found[index].press(); settle()
    }

    private func views<T: NSView>(_ type: T.Type) -> [T] {
        func all(_ view: NSView) -> [T] { ((view as? T).map { [$0] } ?? []) + view.subviews.flatMap(all) }
        return ([window] + window.sheets).compactMap(\.contentView).flatMap(all)
    }
    /// The boxes to type in, from top to bottom.
    var fields: [NSTextField] { views(NSTextField.self).filter(\.isEditable) }
    /// Replaces what is in a box, as if it was typed.
    func type(_ text: String, in index: Int, file: StaticString = #filePath, line: UInt = #line) {
        guard index < fields.count else { return XCTFail("no box \(index), there are \(fields.count)", file: file, line: line) }
        let field = fields[index]
        field.window?.makeFirstResponder(field)
        guard let editor = field.currentEditor() as? NSTextView else { return XCTFail("can't type in box \(index)", file: file, line: line) }
        editor.selectAll(nil); editor.insertText(text, replacementRange: editor.selectedRange()); settle()
    }
    /// The large box for more lines.
    func write(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        guard let editor = views(NSTextView.self).first(where: { $0.isEditable && !$0.isFieldEditor }) else { return XCTFail("no large box", file: file, line: line) }
        editor.window?.makeFirstResponder(editor); editor.insertText(text, replacementRange: NSRange(location: 0, length: (editor.string as NSString).length)); settle()
    }

    /// Opens the menu with this name and picks an item.
    func pick(_ item: String, from name: String, at index: Int = 0, file: StaticString = #filePath, line: UInt = #line) {
        Self.wanted = item; Self.chosen = false
        press(name, at: index, file: file, line: line); wait(2) { Self.chosen }
        if !Self.chosen { XCTFail("no item \(item) in \(name)", file: file, line: line) }
        Self.wanted = nil; settle()
    }

    private static let prepare: Void = {
        _ = NSApplication.shared
        // SwiftUI only builds the tree of elements once something like a screen reader is there.
        for name in ["AXEnhancedUserInterface", "AXManualAccessibility"] { (NSApp as NSObject).perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"), with: true as NSNumber, with: name) }
        // A real menu would open on the screen and wait for the mouse.
        let name = NSSelectorFromString("popUpMenu:atLocation:width:view:selectedItemIndexProvider:font:positioningRect:flags:options:")
        guard let type: AnyClass = NSClassFromString("NSCocoaMenuImpl"), let method = class_getInstanceMethod(type, name) else { fatalError("menus work differently on this macOS") }
        let instead: @convention(block) (NSObject, NSMenu) -> Void = { _, menu in choose(from: menu) }
        method_setImplementation(method, imp_implementationWithBlock(instead))
    }()
    private static func choose(from menu: NSMenu) {
        menu.delegate?.menuNeedsUpdate?(menu)
        func find(_ menu: NSMenu) -> NSMenuItem? { menu.items.first { $0.title == wanted } ?? menu.items.compactMap { $0.submenu.flatMap(find) }.first }
        guard let item = find(menu), let owner = item.menu else { return print("MENU has \(menu.items.map(\.title))") }
        chosen = true
        owner.performActionForItem(at: owner.index(of: item))
    }
}

/// Never comes on screen. Sheets and alerts still work, and stay out of sight too.
private final class QuietWindow: NSWindow {
    /// macOS shows the window itself for a sheet, so both are see-through.
    override func beginSheet(_ sheet: NSWindow, completionHandler handler: ((NSApplication.ModalResponse) -> Void)? = nil) { sheet.alphaValue = 0; super.beginSheet(sheet, completionHandler: handler) }
    override func addChildWindow(_ child: NSWindow, ordered place: NSWindow.OrderingMode) { child.alphaValue = 0; super.addChildWindow(child, ordered: place) }
    override func makeKeyAndOrderFront(_ sender: Any?) {}
    override func orderFront(_ sender: Any?) {}
    override var isKeyWindow: Bool { true }
    override func constrainFrameRect(_ frame: NSRect, to screen: NSScreen?) -> NSRect { frame }
}
