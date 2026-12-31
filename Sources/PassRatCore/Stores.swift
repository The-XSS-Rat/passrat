import CryptoKit
import Foundation

/// Where the sync files are. Everything put here is already encrypted.
public protocol SyncStore {
    func names() throws -> [String]
    /// Nil when there is no such file.
    func read(_ name: String) throws -> Data?
    func write(_ name: String, _ data: Data) throws
    func delete(_ name: String) throws
    func has(_ name: String) throws -> Bool
}

struct FolderStore: SyncStore {
    let folder: URL
    private func url(_ name: String) -> URL { folder.appendingPathComponent(name) }
    func names() throws -> [String] { try FileManager.default.contentsOfDirectory(atPath: folder.path) }
    func read(_ name: String) throws -> Data? { try? Data(contentsOf: url(name)) }
    func write(_ name: String, _ data: Data) throws { try data.write(to: url(name), options: .atomic) }
    func delete(_ name: String) throws { if has(name) { try FileManager.default.removeItem(at: url(name)) } }
    func has(_ name: String) -> Bool { FileManager.default.fileExists(atPath: url(name).path) }
}

/// A bucket in the person's own Cloudflare account.
public struct R2Place: Codable, Equatable {
    public let endpoint: URL
    public let bucket: String

    init(endpoint: URL, bucket: String) { self.endpoint = endpoint; self.bucket = bucket }

    /// Takes the address Cloudflare shows as "S3 API", with or without the bucket at the end.
    public init?(address: String, bucket: String) {
        guard let parts = URLComponents(string: address.trimmingCharacters(in: .whitespacesAndNewlines)), parts.scheme == "https", parts.user == nil, parts.port == nil,
              let host = parts.host?.lowercased(), host.range(of: "^[0-9a-f]{32}(\\.[a-z]+)?\\.r2\\.cloudflarestorage\\.com$", options: .regularExpression) != nil else { return nil }
        let path = parts.path.trimmingCharacters(in: CharacterSet(charactersIn: "/")), typed = bucket.trimmingCharacters(in: .whitespacesAndNewlines)
        let name = typed.isEmpty ? path : typed
        guard path.isEmpty || path == name, name.range(of: "^[a-z0-9][a-z0-9-]{1,61}[a-z0-9]$", options: .regularExpression) != nil else { return nil }
        self.init(endpoint: URL(string: "https://\(host)")!, bucket: name)
    }
}

public struct R2Key: Codable, Equatable {
    public let id, secret: String
    public init(id: String, secret: String) {
        self.id = id.trimmingCharacters(in: .whitespacesAndNewlines); self.secret = secret.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

public enum StoreProblem: LocalizedError, Equatable {
    case badAddress, noKey, refused, noBucket, unreachable, failed(Int), notArrived, keychain, filesMissing, needsCloud, noWorker, emptyLink
    public var errorDescription: String? {
        switch self {
        case .badAddress: return "That isn't an R2 address. Copy the S3 API address from the bucket's settings page. It ends in r2.cloudflarestorage.com."
        case .noKey: return "The R2 key is missing from this Mac's Keychain. Type it again under Storage."
        case .refused: return "Cloudflare refused the key. It needs the permission Object Read & Write for this bucket."
        case .noBucket: return "There is no bucket with that name at that address."
        case .unreachable: return "Cloudflare R2 can't be reached right now. Changes stay on this Mac until it can."
        case .failed(let status): return "Cloudflare R2 answered with error \(status). Changes stay on this Mac for now."
        case .needsCloud: return "This needs the vault to be in R2. Move it there under Storage first."
        case .noWorker: return "This needs the PassRat Worker in your Cloudflare account. Fill in its address under Links first."
        case .emptyLink: return "There is nothing to send."
        case .filesMissing: return "Some files haven't reached this Mac yet. Wait until they have, then try again."
        case .keychain: return "The key could not be saved in this Mac's Keychain."
        case .notArrived: return "What came back from storage wasn't what was sent, so nothing was switched."
        }
    }
}

/// Talks to R2 through its S3 interface, signed with AWS Signature Version 4.
public final class R2Store: SyncStore {
    private static let folder = "passrat/", largest = 50_000_000
    private let place: R2Place
    private let key: R2Key
    private let session: URLSession
    /// The last version of each file, so an unchanged one isn't sent again. Sync, phones and agents that read mail use one store at
    /// the same time, so only touch it with the lock. Never hold that while waiting for the network.
    private var known: [String: (tag: String, data: Data)] = [:]
    private let lock = NSLock()

    /// A redirect would send the signed request to another address.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }

    public init(place: R2Place, key: R2Key) {
        self.place = place; self.key = key
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 20
        settings.timeoutIntervalForResource = 600 // a large file on a slow line
        settings.urlCache = nil
        session = URLSession(configuration: settings, delegate: NoRedirects(), delegateQueue: nil)
    }
    deinit { session.finishTasksAndInvalidate() }

    public func names() throws -> [String] {
        var found: [String] = [], next: String?
        func inside(_ tag: String, _ text: String) -> [String] { text.components(separatedBy: "<\(tag)>").dropFirst().compactMap { $0.components(separatedBy: "</\(tag)>").first } }
        repeat { // at most 1000 at a time
            let (_, data, _) = try send("GET", nil, query: [("list-type", "2"), ("prefix", Self.folder)] + (next.map { [("continuation-token", $0)] } ?? []))
            let text = String(decoding: data, as: UTF8.self)
            found += inside("Key", text).filter { $0.hasPrefix(Self.folder) }.map { String($0.dropFirst(Self.folder.count)) }
            let token = inside("NextContinuationToken", text).first
            guard token != next else { break }
            next = token
        } while next != nil
        // What is gone needs no memory any more. If a file came in just now, the only cost is that it's sent once more.
        let there = Set(found)
        lock.withLock { known = known.filter { there.contains($0.key) } }
        return found
    }

    public func read(_ name: String) throws -> Data? {
        let old = lock.withLock { known[name] }
        let (status, data, tag) = try send("GET", name, headers: old.map { ["If-None-Match": $0.tag] } ?? [:])
        if status == 304, let old { return old.data }
        guard status == 200 else { lock.withLock { known[name] = nil }; return nil }
        if let tag, data.count < 5_000_000 { lock.withLock { known[name] = (tag, data) } }
        return data
    }

    public func write(_ name: String, _ data: Data) throws { _ = try send("PUT", name, body: data) }
    public func delete(_ name: String) throws { lock.withLock { known[name] = nil }; _ = try send("DELETE", name) }
    public func has(_ name: String) throws -> Bool { try send("HEAD", name).status == 200 }

    /// Tries everything PassRat needs, with a file of random bytes.
    func check() throws {
        let name = "check-\(UUID().uuidString.lowercased())", data = SymmetricKey(size: .bits256).withUnsafeBytes { Data($0) }
        try write(name, data)
        let back = try read(name), listed = try names().contains(name)
        try delete(name)
        guard back == data, listed else { throw StoreProblem.notArrived }
    }

    private func send(_ method: String, _ name: String?, query: [(String, String)] = [], headers: [String: String] = [:], body: Data = Data()) throws -> (status: Int, data: Data, tag: String?) {
        let request = Self.sign(method, place, name.map { Self.folder + $0 }, query: query, headers: headers, body: body, key: key, at: Date())
        let done = DispatchSemaphore(value: 0)
        var result: (Data?, URLResponse?)
        session.dataTask(with: request) { data, response, _ in result = (data, response); done.signal() }.resume()
        done.wait()
        guard let response = result.1 as? HTTPURLResponse, let data = result.0, data.count <= Self.largest else { throw StoreProblem.unreachable }
        switch response.statusCode {
        case 200..<300, 304: break
        case 404 where String(decoding: data.prefix(2000), as: UTF8.self).contains("NoSuchBucket") || name == nil: throw StoreProblem.noBucket
        case 404: break
        case 401, 403: throw StoreProblem.refused
        default: throw StoreProblem.failed(response.statusCode)
        }
        return (response.statusCode, data, response.value(forHTTPHeaderField: "ETag"))
    }

    static func sign(_ method: String, _ place: R2Place, _ object: String?, query: [(String, String)], headers extra: [String: String], body: Data, key: R2Key, at date: Date) -> URLRequest {
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        func escape(_ text: String) -> String { text.addingPercentEncoding(withAllowedCharacters: plain)! }
        func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 { bytes.map { String(format: "%02x", $0) }.joined() }
        func mac(_ key: Data, _ text: String) -> Data { Data(HMAC<SHA256>.authenticationCode(for: Data(text.utf8), using: SymmetricKey(data: key))) }

        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX"); format.timeZone = TimeZone(identifier: "UTC"); format.dateFormat = "yyyyMMdd'T'HHmmss'Z'"
        let time = format.string(from: date), day = String(time.prefix(8)), scope = "\(day)/auto/s3/aws4_request"
        let path = "/" + ([place.bucket] + (object.map { $0.components(separatedBy: "/") } ?? [])).map(escape).joined(separator: "/")
        let search = query.map { "\(escape($0.0))=\(escape($0.1))" }.sorted().joined(separator: "&")
        let host = place.endpoint.host! + (place.endpoint.port.map { ":\($0)" } ?? ""), digest = hex(SHA256.hash(data: body))
        let signed = "host;x-amz-content-sha256;x-amz-date"
        let canonical = [method, path, search, "host:\(host)", "x-amz-content-sha256:\(digest)", "x-amz-date:\(time)", "", signed, digest].joined(separator: "\n")
        let text = ["AWS4-HMAC-SHA256", time, scope, hex(SHA256.hash(data: Data(canonical.utf8)))].joined(separator: "\n")
        let signature = hex(mac(mac(mac(mac(mac(Data("AWS4\(key.secret)".utf8), day), "auto"), "s3"), "aws4_request"), text))

        var request = URLRequest(url: URL(string: "\(place.endpoint.scheme!)://\(host)\(path)\(search.isEmpty ? "" : "?\(search)")")!)
        request.httpMethod = method
        if method == "PUT" { request.httpBody = body }
        for (name, value) in extra { request.setValue(value, forHTTPHeaderField: name) }
        request.setValue(digest, forHTTPHeaderField: "x-amz-content-sha256")
        request.setValue(time, forHTTPHeaderField: "x-amz-date")
        request.setValue("AWS4-HMAC-SHA256 Credential=\(key.id)/\(scope),SignedHeaders=\(signed),Signature=\(signature)", forHTTPHeaderField: "Authorization")
        return request
    }
}
