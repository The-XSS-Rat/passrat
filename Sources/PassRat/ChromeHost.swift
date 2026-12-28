import Foundation
import PassRatCore

/// The connection the Chrome extension talks to. It can ask which logins fit a page, open the entry
/// box and ask for a fill. The app fills the page itself, so no password ever passes through here. The person's own registration
/// details do, but only what they chose in PassRat's window for that one page.
enum ChromeHost {
    static let extensionOrigin = "chrome-extension://ohfjiaiiepdidgibfijgkmmdipomolhb/"

    private struct Ask: Decodable { var action: String; var site: String; var id: String?; var username: String?; var passkey: PasskeyAsk?; var fields: [String]?; var mark: String?; var length: Int? }

    static func run(caller: String) {
        guard caller == extensionOrigin else { return }
        while let data = read() {
            guard let ask = try? JSONDecoder().decode(Ask.self, from: data) else { return }
            let reply: Reply
            switch ask.action {
            case "match": reply = MCP.send(Request(action: "match", site: ask.site, from: "Chrome", passkey: ask.passkey))
            case "add": reply = MCP.send(Request(action: "add", site: ask.site, username: ask.username, from: "Chrome"))
            case "fill": reply = MCP.send(Request(action: "fill", site: ask.site, id: ask.id, browser: "chrome", from: "Chrome"))
            case "assign", "create", "register": reply = MCP.send(Request(action: ask.action, site: ask.site, username: ask.username, from: "Chrome", fields: ask.fields, mark: ask.mark, length: ask.length))
            case "passkeyCreate", "passkeyGet": reply = MCP.send(Request(action: ask.action, site: ask.site, id: ask.id, from: "Chrome", passkey: ask.passkey))
            default: reply = Reply(ok: false, message: "Unknown request.")
            }
            write(reply)
        }
    }

    /// Chrome's framing: a 4-byte length in the Mac's own byte order, then JSON.
    private static func read() -> Data? {
        guard let head = exactly(4) else { return nil }
        let size = head.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
        return size > 0 && size < 100_000 ? exactly(Int(size)) : nil
    }

    private static func exactly(_ count: Int) -> Data? {
        guard let data = try? FileHandle.standardInput.read(upToCount: count), data.count == count else { return nil }
        return data
    }

    private static func write(_ reply: Reply) {
        guard let body = try? JSONEncoder().encode(reply) else { return }
        FileHandle.standardOutput.write(withUnsafeBytes(of: UInt32(body.count)) { Data($0) } + body)
    }
}
