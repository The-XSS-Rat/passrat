import Foundation

/// A web server on this Mac that gives the answers a test wants, so the real network code runs without leaving the Mac.
final class LocalServer {
    struct Request { let method, path, query: String; let headers: [String: String]; let body: Data }
    struct Answer {
        var status = 200, headers: [String: String] = [:], body = Data()
        static func json(_ text: String, status: Int = 200) -> Answer { Answer(status: status, body: Data(text.utf8)) }
        /// Points at another page of the same server, which counts as followed when it is asked for.
        static let redirect = Answer(status: 307, headers: ["Location": "/followed"])
    }

    let url: URL
    private let lock = NSLock(), answer: (Request) -> Answer
    private var seen: [Request] = [], stopped = false
    var requests: [Request] { lock.withLock { seen } }
    /// An address where nothing listens.
    static let nobody = URL(string: "http://127.0.0.1:1")!

    init(_ answer: @escaping (Request) -> Answer) throws {
        self.answer = answer
        let listener = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var place = sockaddr_in(), length = socklen_t(MemoryLayout<sockaddr_in>.size)
        place.sin_family = sa_family_t(AF_INET); place.sin_addr.s_addr = inet_addr("127.0.0.1")
        let status = withUnsafeMutablePointer(to: &place) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(listener, $0, length) == 0 && listen(listener, 16) == 0 && getsockname(listener, $0, &length) == 0 }
        }
        guard status else { throw POSIXError(.EADDRNOTAVAIL) }
        url = URL(string: "http://127.0.0.1:\(UInt16(bigEndian: place.sin_port))")!
        Thread.detachNewThread { [weak self] in
            // Closed only here, so its number can't go to another server while this one still uses it.
            defer { close(listener) }
            while true {
                let client = accept(listener, nil, nil)
                guard client >= 0 else { return }
                defer { close(client) }
                guard let self, !self.lock.withLock({ self.stopped }) else { return }
                self.serve(client)
            }
        }
    }
    func stop() {
        lock.withLock { stopped = true }
        // One last visit, because it is waiting for one.
        let visit = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        var place = sockaddr_in()
        place.sin_family = sa_family_t(AF_INET); place.sin_addr.s_addr = inet_addr("127.0.0.1"); place.sin_port = in_port_t(url.port!).bigEndian
        withUnsafePointer(to: &place) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { _ = connect(visit, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        close(visit)
    }

    private func serve(_ client: Int32) {
        var on: Int32 = 1
        setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
        var data = Data(), chunk = [UInt8](repeating: 0, count: 65536)
        func more() -> Bool { let count = read(client, &chunk, chunk.count); if count > 0 { data.append(contentsOf: chunk[0..<count]) }; return count > 0 }
        while data.range(of: Data("\r\n\r\n".utf8)) == nil { guard more() else { return } }
        let end = data.range(of: Data("\r\n\r\n".utf8))!.upperBound
        let lines = String(decoding: data[..<end], as: UTF8.self).components(separatedBy: "\r\n"), first = lines[0].components(separatedBy: " ")
        var headers: [String: String] = [:]
        for line in lines.dropFirst() { if let cut = line.firstIndex(of: ":") { headers[line[..<cut].lowercased()] = line[line.index(after: cut)...].trimmingCharacters(in: .whitespaces) } }
        while data.count - end < Int(headers["content-length"] ?? "0")! { guard more() else { return } }
        let target = first[1].components(separatedBy: "?")
        let request = Request(method: first[0], path: target[0], query: target.dropFirst().joined(separator: "?"), headers: headers, body: Data(data[end...]))
        lock.withLock { seen.append(request) }
        let answer = answer(request)
        var out = Data("HTTP/1.1 \(answer.status) Made up\r\nConnection: close\r\nContent-Length: \(answer.body.count)\r\n".utf8)
        for (name, value) in answer.headers { out.append(Data("\(name): \(value)\r\n".utf8)) }
        out.append(Data("\r\n".utf8))
        if first[0] != "HEAD" { out.append(answer.body) }
        out.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count { let count = write(client, bytes.baseAddress! + sent, bytes.count - sent); if count <= 0 { return }; sent += count }
        }
    }
}

/// R2 as far as PassRat uses it, for `LocalServer`. It lists one name on each page.
final class MadeUpBucket {
    var files: [String: Data] = [:], broken = false
    func answer(_ request: LocalServer.Request) -> LocalServer.Answer {
        let name = String(request.path.dropFirst("/passrat/passrat/".count))
        guard request.path != "/passrat" else {
            let names = files.keys.sorted(), at = Int(request.query.components(separatedBy: "&").first { $0.hasPrefix("continuation-token=") }?.components(separatedBy: "=")[1] ?? "0")!
            let next = at + 1 < names.count ? "<NextContinuationToken>\(at + 1)</NextContinuationToken>" : ""
            return .json("<R>" + (names.isEmpty ? "" : "<Key>passrat/\(names[at])</Key>") + "<Key>else/where</Key>\(next)</R>")
        }
        switch request.method {
        case "PUT": files[name] = broken ? Data("other".utf8) : request.body; return .init()
        case "DELETE": files[name] = nil; return .init(status: 204)
        default:
            guard let data = files[name] else { return .init(status: 404) }
            let tag = "\"\(data.hashValue)\""
            return request.headers["if-none-match"] == tag ? .init(status: 304) : .init(headers: ["ETag": tag], body: data)
        }
    }
}
