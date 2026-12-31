import ApplicationServices
import XCTest
@testable import PassRatCore

/// A made-up browser window. Every element is the handle of an app that doesn't exist, and its attributes come from here.
private final class Page {
    private var facts: [AXUIElement: [String: CFTypeRef]] = [:]
    private var last: pid_t = 900_000
    var refused: Set<String> = [], calls: [String] = [], paused = 0
    /// What a box reports after something was put in it. A browser shows as many dots as there are characters.
    var dots: (String) -> String? = { String(repeating: "•", count: $0.utf16.count) }
    /// Runs at every pause, such as a page that finishes loading.
    var later: () -> Void = {}
    let app = AXUIElementCreateApplication(42)

    var screen: Filler.Screen {
        .init(value: { self.facts[$0]?[$1] }, set: { element, name, value in
            self.calls.append(name)
            guard !self.refused.contains(name) else { return false }
            self.facts[element, default: [:]][name] = name == kAXValueAttribute ? self.dots(value as! String) as CFString? : value
            return true
        }, pause: { _ in self.paused += 1; self.later() })
    }
    func make(_ facts: [String: Any], _ inside: [AXUIElement] = []) -> AXUIElement {
        last += 1
        let element = AXUIElementCreateApplication(last)
        self.facts[element] = facts.mapValues { $0 as CFTypeRef }
        self.facts[element]![kAXChildrenAttribute] = inside as CFArray
        return element
    }
    func page(_ address: Any?, _ inside: AXUIElement...) -> AXUIElement {
        var facts: [String: Any] = [kAXRoleAttribute: "AXWebArea"]
        facts[kAXURLAttribute] = address
        return make(facts, inside)
    }
    func box(_ width: CGFloat = 200, classes: [String] = [], _ more: [String: Any] = [:]) -> AXUIElement {
        var size = CGSize(width: width, height: 30)
        return make([kAXRoleAttribute: kAXTextFieldRole, kAXSubroleAttribute: kAXSecureTextFieldSubrole, kAXSizeAttribute: AXValueCreate(.cgSize, &size)!, "AXDOMClassList": classes].merging(more) { $1 })
    }
    func show(_ windows: AXUIElement...) { facts[app, default: [:]][kAXWindowsAttribute] = windows as CFArray }
    func value(_ element: AXUIElement) -> String? { facts[element]?[kAXValueAttribute] as? String }
    subscript(_ name: String) -> Bool? { get { facts[app]?[name] as? Bool } set { facts[app, default: [:]][name] = newValue as CFBoolean? } }
}

final class FillerTests: XCTestCase {
    private let site = "https://shop.example", page = Page()
    private func filler(_ shell: Set<String> = []) -> Filler { Filler(shellOrigins: shell, screen: page.screen) }

    func testFillsTheOnlyPasswordBox() {
        let box = page.box(), name = page.make([kAXRoleAttribute: kAXTextFieldRole])
        page.show(page.make([:], [page.page(URL(string: "https://shop.example/login"), name, page.make([:], [box]))]))
        XCTAssertEqual(filler().check(pid: 42, site: site), .ready); XCTAssertNil(page.value(box), "looking changes nothing")
        XCTAssertEqual(filler().fill(pid: 42, site: site, password: "made-up é🐀"), .filled)
        XCTAssertEqual(page.value(box)?.utf16.count, "made-up é🐀".utf16.count); XCTAssertNil(page.value(name)); XCTAssertEqual(page.paused, 0)
    }

    func testOnlyOnThatSite() {
        XCTAssertEqual(filler().fill(pid: 42, site: site, password: "p"), .noPage); XCTAssertEqual(page.paused, 16, "it waits for a page that is loading")
        page.show(page.page("https://shop.example.evil.test", page.box()), page.page(nil, page.box()), page.box())
        XCTAssertEqual(filler().check(pid: 42, site: site), .noPage)
        page.show(page.page("https://shop.example", page.make([kAXRoleAttribute: kAXTextFieldRole])))
        XCTAssertEqual(filler().check(pid: 42, site: site), .noField)
        // The box comes a moment later.
        page.paused = 0; page.later = { self.page.show(self.page.page("https://shop.example", self.page.box())) }
        XCTAssertEqual(filler().check(pid: 42, site: site), .ready); XCTAssertEqual(page.paused, 1)
    }

    func testNotInsideAnotherSite() {
        let box = page.box()
        page.show(page.page("https://other.example", page.page("https://shop.example", box)))
        XCTAssertEqual(filler().fill(pid: 42, site: site, password: "p"), .embedded); XCTAssertNil(page.value(box))
        XCTAssertEqual(filler(["https://other.example"]).fill(pid: 42, site: site, password: "p"), .filled, "the browser's own interface may be around it")
        // Another site inside the page doesn't count as the page.
        page.show(page.page("https://shop.example", page.page("https://other.example", page.box())))
        XCTAssertEqual(filler().check(pid: 42, site: site), .noField)
    }

    func testSeveralBoxes() {
        let old = page.box(), new = page.box(classes: ["wide", "mark-1"]), again = page.box(classes: ["mark-1"])
        page.show(page.page("https://shop.example", old, new, again))
        XCTAssertEqual(filler().fill(pid: 42, site: site, password: "p"), .severalFields)
        XCTAssertEqual(filler().check(pid: 42, site: site, mark: "mark-1"), .ready); XCTAssertEqual(filler().check(pid: 42, site: site, mark: "mark"), .noField)
        XCTAssertEqual(filler().fill(pid: 42, site: site, newPassword: "made-up", mark: "mark"), .noField)
        XCTAssertEqual(filler().fill(pid: 42, site: site, newPassword: "made-up", mark: "mark-1"), .filled)
        XCTAssertNil(page.value(old)); XCTAssertEqual(page.value(new), "•••••••"); XCTAssertEqual(page.value(again), "•••••••")
        page.refused = [kAXValueAttribute]
        XCTAssertEqual(filler().fill(pid: 42, site: site, newPassword: "made-up", mark: "mark-1"), .refusedByPage)
    }

    func testSkipsBoxesNobodyCanSee() {
        page.show(page.page("https://shop.example", page.box(1), page.box(200, [kAXEnabledAttribute: false]), page.box(200, [kAXSizeAttribute: "big"])))
        XCTAssertEqual(filler().check(pid: 42, site: site), .noField)
    }

    func testThePageHasToTakeIt() {
        let box = page.box()
        page.show(page.page("https://shop.example", box)); page.refused = [kAXValueAttribute]
        XCTAssertEqual(filler().fill(pid: 42, site: site, password: "p"), .refusedByPage)
        // A page that shortens it would leave half a password.
        page.refused = []; page.dots = { _ in "•••" }
        XCTAssertEqual(filler().fill(pid: 42, site: site, password: "made-up"), .refusedByPage); XCTAssertEqual(page.paused, 20)
    }

    func testAPageWithoutEnd() {
        var deep = page.page("https://shop.example", page.box())
        for _ in 0..<11 { deep = page.page("https://shop.example", deep) }
        page.show(deep)
        XCTAssertEqual(filler().check(pid: 42, site: site), .noField, "it looks at most 12 pages deep")
    }

    func testAsksTheBrowserForItsPage() {
        let manual = "AXManualAccessibility", old = "AXEnhancedUserInterface"
        page.show(page.page("https://shop.example", page.box()))
        _ = filler().check(pid: 42, site: site); XCTAssertEqual(page.calls, [manual])
        _ = filler().check(pid: 42, site: site); XCTAssertEqual(page.calls, [manual], "it was on already")
        page[manual] = nil; page.calls = []; page.refused = [manual]
        _ = filler().check(pid: 42, site: site); XCTAssertEqual(page.calls, [manual, old]); XCTAssertEqual(page[old], true)
        page.calls = []; page[old] = nil
        XCTAssertEqual(Filler(shellOrigins: [], screen: filler().screen, wakes: false).check(pid: 42, site: site), .ready); XCTAssertEqual(page.calls, [], "WebKit needs no asking")
    }

    /// The Mac's own interface, asked about an app that doesn't exist.
    func testRealInterface() {
        let nobody = pid_t(999_999)
        Filler.wake(pid: nobody)
        XCTAssertNil(Filler.Screen.real.value(AXUIElementCreateApplication(nobody), kAXRoleAttribute))
        XCTAssertFalse(Filler.Screen.real.set(AXUIElementCreateApplication(nobody), kAXValueAttribute, "x" as CFString))
        let start = Date(); Filler.Screen.real.pause(20_000); XCTAssertGreaterThanOrEqual(Date().timeIntervalSince(start), 0.02)
        XCTAssertTrue(Filler().shellOrigins.isEmpty)
        // The self-test asks from another thread, and has the answer come from the main one.
        Filler.callOnMainThread = true
        defer { Filler.callOnMainThread = false }
        let done = expectation(description: "answered")
        DispatchQueue.global().async { XCTAssertNil(Filler.Screen.real.value(AXUIElementCreateApplication(nobody), kAXRoleAttribute)); done.fulfill() }
        wait(for: [done], timeout: 10)
    }
}
