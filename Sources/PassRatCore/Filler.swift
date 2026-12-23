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
    public init(shellOrigins: Set<String> = []) { self.shellOrigins = shellOrigins }

    /// The self-test runs inside the browser it reads, where these calls belong on the main thread.
    static var callOnMainThread = false
    private static func call<T>(_ body: () -> T) -> T { callOnMainThread ? DispatchQueue.main.sync(execute: body) : body() }

    private static func set(_ element: AXUIElement, _ name: String, _ value: CFTypeRef) -> Bool {
        call { AXUIElementSetAttributeValue(element, name as CFString, value) } == .success
    }

    private struct Found { var pages = 0; var embedded = 0; var fields: [AXUIElement] = [] }

    /// Looks without changing anything.
    public func check(pid: pid_t, site: String) -> FillOutcome { verdict(search(pid, site)) }

    /// Looks again right before filling, so a page that changed during approval is refused.
    public func fill(pid: pid_t, site: String, password: String) -> FillOutcome {
        let found = search(pid, site)
        let state = verdict(found)
        guard state == .ready, let field = found.fields.first else { return state }
        guard Self.set(field, kAXValueAttribute, password as CFString)
        else { return .refusedByPage }
        // The browser reports dots for a password box, so this checks length only.
        for _ in 0..<20 {
            if (Self.value(field, kAXValueAttribute) as? String)?.utf16.count == password.utf16.count { return .filled }
            usleep(50_000)
        }
        return .refusedByPage
    }

    /// Chromium builds its accessibility tree only when asked, and takes a few seconds the first time.
    public static func wake(pid: pid_t) { wake(AXUIElementCreateApplication(pid)) }

    private static func wake(_ app: AXUIElement) {
        if value(app, "AXManualAccessibility") as? Bool == true { return }
        if !set(app, "AXManualAccessibility", kCFBooleanTrue) { _ = set(app, "AXEnhancedUserInterface", kCFBooleanTrue) }
    }

    private func verdict(_ found: Found) -> FillOutcome {
        if found.fields.count == 1 { return .ready }
        if found.fields.count > 1 { return .severalFields }
        if found.embedded > 0 { return .embedded }
        return found.pages > 0 ? .noField : .noPage
    }

    private func search(_ pid: pid_t, _ site: String) -> Found {
        let app = AXUIElementCreateApplication(pid)
        AXUIElementSetMessagingTimeout(app, 2)
        Self.wake(app)
        var last = Found()
        for _ in 0..<16 {
            last = Found()
            var budget = 60_000
            let windows = Self.value(app, kAXWindowsAttribute) as? [AXUIElement] ?? []
            for window in windows { walk(window, site, chain: [], &budget, &last) }
            if !last.fields.isEmpty || last.embedded > 0 { break }
            usleep(400_000)
        }
        return last
    }

    /// `chain` is the origin of every page around this element, outermost first.
    private func walk(_ element: AXUIElement, _ site: String, chain: [String], _ budget: inout Int, _ found: inout Found) {
        budget -= 1
        guard budget > 0, chain.count < 12 else { return }
        var chain = chain
        let role = Self.value(element, kAXRoleAttribute) as? String
        if role == "AXWebArea" {
            let url = Self.value(element, kAXURLAttribute)
            let text = (url as? URL)?.absoluteString ?? (url as? String) ?? ""
            let origin = Origin.ofPage(text) ?? "unknown"
            chain.append(origin)
            if origin == site { found.pages += 1 }
        } else if role == kAXTextFieldRole, chain.last == site,
                  Self.value(element, kAXSubroleAttribute) as? String == kAXSecureTextFieldSubrole,
                  Self.isUsable(element) {
            if chain.allSatisfy({ $0 == site || shellOrigins.contains($0) }) { found.fields.append(element) } else { found.embedded += 1 }
        }
        for child in Self.value(element, kAXChildrenAttribute) as? [AXUIElement] ?? [] {
            walk(child, site, chain: chain, &budget, &found)
        }
    }

    private static func isUsable(_ element: AXUIElement) -> Bool {
        if value(element, kAXEnabledAttribute) as? Bool == false { return false }
        guard let raw = value(element, kAXSizeAttribute), CFGetTypeID(raw) == AXValueGetTypeID() else { return false }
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
