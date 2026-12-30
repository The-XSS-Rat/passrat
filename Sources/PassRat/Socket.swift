import Foundation

/// A private socket in the vault folder. Only this Mac user can open it; nothing listens on the network.
enum Socket {
    /// Tests use another folder, so they never reach the PassRat that is running.
    static var folder = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support/PassRat")
    static var path: String { folder.appendingPathComponent("passrat.sock").path }

    private static func open(_ use: (Int32, UnsafePointer<sockaddr>, socklen_t) -> Int32) -> Int32? {
        let fd = socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else { return nil }
        var address = sockaddr_un()
        address.sun_family = sa_family_t(AF_UNIX)
        let bytes = Array(path.utf8)
        guard bytes.count < MemoryLayout.size(ofValue: address.sun_path) else { close(fd); return nil }
        withUnsafeMutableBytes(of: &address.sun_path) { $0.copyBytes(from: bytes) }
        let size = socklen_t(MemoryLayout<sockaddr_un>.size)
        let result = withUnsafePointer(to: &address) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { use(fd, $0, size) }
        }
        guard result == 0 else { close(fd); return nil }
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
        return fd
    }

    static func serve(_ handle: @escaping (Request, pid_t) -> Reply) -> Bool {
        if let other = open(connect) { close(other); return false } // already running
        unlink(path)
        let old = umask(0o177)
        defer { umask(old) }
        guard let server = open(bind), listen(server, 8) == 0 else { return false }
        Thread.detachNewThread {
            while true {
                let client = accept(server, nil, nil)
                guard client >= 0 else { usleep(100_000); continue }
                Thread.detachNewThread {
                    defer { close(client) }
                    var user = uid_t(), group = gid_t(), on: Int32 = 1
                    setsockopt(client, SOL_SOCKET, SO_NOSIGPIPE, &on, 4)
                    guard getpeereid(client, &user, &group) == 0, user == getuid(), let line = readLine(client) else { return }
                    var pid = pid_t(), size = socklen_t(MemoryLayout<pid_t>.size)
                    let known = getsockopt(client, SOL_LOCAL, LOCAL_PEERPID, &pid, &size) == 0
                    let reply = (try? JSONDecoder().decode(Request.self, from: line)).map { handle($0, known ? pid : 0) } ?? Reply(ok: false, message: "Bad request.")
                    send(client, reply)
                }
            }
        }
        return true
    }

    static func ask(_ request: Request) -> Reply? {
        guard let fd = open(connect) else { return nil }
        defer { close(fd) }
        send(fd, request)
        return readLine(fd).flatMap { try? JSONDecoder().decode(Reply.self, from: $0) }
            ?? Reply(ok: false, message: "PassRat closed before answering.")
    }

    static func send<T: Encodable>(_ fd: Int32, _ value: T) {
        guard var data = try? JSONEncoder().encode(value) else { return }
        data.append(10)
        data.withUnsafeBytes { raw in
            var sent = 0
            while sent < raw.count {
                let n = write(fd, raw.baseAddress! + sent, raw.count - sent)
                if n <= 0 { return }
                sent += n
            }
        }
    }

    static func readLine(_ fd: Int32) -> Data? {
        var data = Data(), chunk = [UInt8](repeating: 0, count: 65536)
        while data.count < 4_000_000 {
            let n = read(fd, &chunk, chunk.count)
            if n <= 0 { return nil }
            data.append(contentsOf: chunk[0..<n])
            if let end = data.firstIndex(of: 10) { return data[..<end] }
        }
        return nil
    }
}
