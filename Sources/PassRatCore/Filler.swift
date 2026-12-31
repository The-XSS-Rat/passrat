import ApplicationServices
import Foundation

public enum FillOutcome: Equatable {
    case ready, filled, noPage, noField, severalFields, embedded, refusedByPage
}

/// Puts a password straight into the password box of a page, through the Mac's accessibility
/// interface. Nothing is typed or copied, so it can't land in the wrong window.
public struct Filler {
    /// Origins of the browser app's own interface, which may wrap a page without being a website around it.
    let shellOrigins: Set<String>
    let screen: Screen
    /// Whether the app only shows its pages after it is asked to, as Chromium does.
    let wakes: Bool
    public init(shellOrigins: Set<String> = [], wakes: Bool = true) { self.init(shellOrigins: shellOrigins, screen: .real, wakes: wakes) }
    init(shellOrigins: Set<String>, screen: Screen, wakes: Bool = true) { self.shellOrigins = shellOrigins; self.screen = screen; self.wakes = wakes }

    /// The Mac's accessibility interface. Tests put a made-up page in its place.
    struct Screen {
        var value: (AXUIElement, String) -> CFTypeRef?
        var set: (AXUIElement, String, CFTypeRef) -> Bool
        var pause: (useconds_t) -> Void
        static let real = Screen(value: Filler.value, set: Filler.set, pause: { usleep($0) })
    }

    /// The self-test runs inside the browser it reads, where these calls belong on the main thread.
    static var callOnMainThread = false
    private static func call<T>(_ body: () -> T) -> T { callOnMainThread ? DispatchQueue.main.sync(execute: body) : body() }

    private static func set(_ element: AXUIElement, _ name: String, _ value: CFTypeRef) -> Bool {
        call { AXUIElementSetAttributeValue(element, name as CFString, value) } == .success
    }

    private struct Found { var pages = 0; var embedded = 0; var fields: [AXUIElement] = [] }

    /// Looks without changing anything.
    public func check(pid: pid_t, site: String) -> FillOutcome { verdict(search(pid, site)) }

    /// The same for a new password. `mark` is a class that the extension put on the boxes the person chose, because a sign-up
    /// form often has a second box to repeat it, and a form to change a password also asks for the old one.
    public func check(pid: pid_t, site: String, mark: String) -> FillOutcome { verdict(search(pid, site, mark), atMost: 2) }

    public func fill(pid: pid_t, site: String, newPassword: String, mark: String) -> FillOutcome {
        let found = search(pid, site, mark), state = verdict(found, atMost: 2)
        guard state == .ready else { return state }
        for field in found.fields { guard put(newPassword, in: field) else { return .refusedByPage } }
        return .filled
    }

    /// Looks again right before filling, so a page that changed during approval is refused.
    public func fill(pid: pid_t, site: String, password: String) -> FillOutcome {
        let found = search(pid, site)
        let state = verdict(found)
        guard state == .ready, let field = found.fields.first else { return state }
        return put(password, in: field) ? .filled : .refusedByPage
    }

    private func put(_ password: String, in field: AXUIElement) -> Bool {
        guard screen.set(field, kAXValueAttribute, password as CFString) else { return false }
        // The browser reports dots for a password box, so this checks length only.
        for _ in 0..<20 {
            if (screen.value(field, kAXValueAttribute) as? String)?.utf16.count == password.utf16.count { return true }
            screen.pause(50_000)
        }
        return false
    }

    /// Chromium builds its accessibility tree only when asked, and takes a few seconds the first time.
    public static func wake(pid: pid_t) { Filler().wake(AXUIElementCreateApplication(pid)) }

    private func wake(_ app: AXUIElement) {
        if screen.value(app, "AXManualAccessibility") as? Bool == true { return }
        if !screen.set(app, "AXManualAccessibility", kCFBooleanTrue) { _ = screen.set(app, "AXEnhancedUserInterface", kCFBooleanTrue) }
    }

    private func verdict(_ found: Found, atMost most: Int = 1) -> FillOutcome {
        if (1...most).contains(found.fields.count) { return .ready }
        if found.fields.count > most { return .severalFields }
        if found.embedded > 0 { return .embedded }
        return found.pages > 0 ? .noField : .noPage
    }

    private func search(_ pid: pid_t, _ site: String, _ mark: String? = nil) -> Found {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 2)
        if wakes { wake(app) }
        var last = Found()
        for _ in 0..<16 {
            last = Found()
            var budget = 60_000
            let windows = screen.value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
            for window in windows { walk(window, site, mark, chain: [], &budget, &last) }
            if !last.fields.isEmpty || last.embedded > 0 { break }
            screen.pause(400_000)
        }
        return last
    }

    /// `chain` is the origin of every page around this element, outermost first.
    private func walk(_ element: AXUIElement, _ site: String, _ mark: String?, chain: [String], _ budget: inout Int, _ found: inout Found) {
        budget -= 1
        guard budget > 0, chain.count < 12 else { return }
        var chain = chain
        let role = screen.value(element, kAXRoleAttribute) as? String
        if role == "AXWebArea" {
            let url = screen.value(element, kAXURLAttribute)
            let text = (url as? URL)?.absoluteString ?? (url as? String) ?? ""
            let origin = Origin.ofPage(text) ?? "unknown"
            chain.append(origin)
            if origin == site { found.pages += 1 }
        } else if role == kAXTextFieldRole, chain.last == site,
                  screen.value(element, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole,
                  isUsable(element), mark.map({ (screen.value(element, "AXDOMClassList") as? [String])?.contains($0) == true }) ?? true {
            if chain.allSatisfy({ $0 == site || shellOrigins.contains($0) }) { found.fields.append(element) } else { found.embedded += 1 }
        }
        for child in screen.value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            walk(child, site, mark, chain: chain, &budget, &found)
        }
    }

    private func isUsable(_ element: AXUIElement) -> Bool {
        if screen.value(element, kAXEnabledAttribute) as? Bool == false { return false }
        guard let raw = screen.value(element, kAXSizeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() else { return false }
        var size = CGSize.zero
        AXValueGetValue(raw as! AXValue, .cgSize, &size)
        return size.width > 8 && size.height > 8
    }

    private static func value(_ element: AXUIElement, _ name: String) -> CFTypeRef? {
        call {
            var out: CFTypeRef?
            return AXUIElementCopyAttributeValue(element, name as CFString, &out) == .success ? out : nil
        }
    }
}
