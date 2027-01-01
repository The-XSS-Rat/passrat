import Foundation
import PassRatCore

/// The connection the Chrome extension talks to. It can ask which logins fit a page, open the entry
/// box and ask for a fill. The app fills the page itself, so no password ever passes through here. The person's own registration
/// details do, but only what they chose in PassRat's window for that one page. So does a sign-in code, picked in the extension's
/// window or for a site the person linked it to, but never the key that makes the codes.
enum ChromeHost {
    static let extensionOrigin = "chrome-extension://ohfjiaiiepdidgibfijgkmmdipomolhb/"

    private struct Ask: Decodable { var action: String; var site: String?; var id: String?; var username: String?; var passkey: PasskeyAsk?; var fields: [String]?; var mark: String?; var length: Int? }

    static func run(caller: String, input: FileHandle = .standardInput, output: FileHandle = .standardOutput, send: (Request) -> Reply = MCP.send) {
        guard caller == extensionOrigin else { return }
        while let data = read(input) {
            guard let ask = try? JSONDecoder().decode(Ask.self, from: data) else { return }
            // Only the names of the accounts and a code shown in the extension's own window have nothing to do with a page.
            guard ask.site != nil || ["codes", "code"].contains(ask.action) else { return }
            let reply: Reply
            switch ask.action {
            case "match": reply = send(Request(action: "match", site: ask.site, from: "Chrome", passkey: ask.passkey))
            case "add": reply = send(Request(action: "add", site: ask.site, username: ask.username, from: "Chrome"))
            case "fill": reply = send(Request(action: "fill", site: ask.site, id: ask.id, browser: "chrome", from: "Chrome"))
            case "assign", "create", "register": reply = send(Request(action: ask.action, site: ask.site, username: ask.username, from: "Chrome", fields: ask.fields, mark: ask.mark, length: ask.length))
            case "codes", "code", "linkCode", "siteCode": reply = send(Request(action: ask.action, site: ask.site, id: ask.id, from: "Chrome"))
            case "passkeyCreate", "passkeyGet": reply = send(Request(action: ask.action, site: ask.site, id: ask.id, from: "Chrome", passkey: ask.passkey))
            default: reply = Reply(ok: false, message: "Unknown request.")
            }
            write(reply, output)
        }
    }

    /// Chrome's framing: a 4-byte length in the Mac's own byte order, then JSON.
    private static func read(_ input: FileHandle) -> Data? {
        guard let head = exactly(4, input) else { return nil }
        let size = head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return size > 0 && size < 100_000 ? exactly(Int(size), input) : nil
    }

    private static func exactly(_ count: Int, _ input: FileHandle) -> Data? {
        guard let data = try? input.read(upToCount: count), data.count == count else { return nil }
        return data
    }

    private static func write(_ reply: Reply, _ output: FileHandle) {
        let body = try! JSONEncoder().encode(reply) // only text and lists, which always encode
        output.write(withUnsafeBytes(of: UInt32(body.count)) { Data($0) } + body)
    }
}
