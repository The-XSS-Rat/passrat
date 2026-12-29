import Foundation

/// Where GitHub keeps secrets: a repo, or one environment of it.
public struct GitHubPlace: Codable, Hashable {
    public let repo: String
    public let environment: String?
    public init(repo: String, environment: String? = nil) { self.repo = repo; self.environment = environment }
    public var title: String { environment.map { "\(repo), \($0)" } ?? repo }
}

public struct GitHubRepo: Equatable, Identifiable {
    public let name: String
    public let isPrivate: Bool
    public var id: String { name }
    /// Without the owner.
    public var short: String { String(name.split(separator: "/").last ?? "") }
    public init(name: String, isPrivate: Bool) { self.name = name; self.isPrivate = isPrivate }
}

/// GitHub only ever tells the name and dates of a secret.
public struct GitHubSecret: Equatable {
    public let name, updated: String
    public init(name: String, updated: String) { self.name = name; self.updated = updated }

    /// What GitHub accepts as a name. It adds the rest of its rules itself.
    public static func isName(_ text: String) -> Bool {
        text.range(of: "^[A-Za-z_][A-Za-z0-9_]{0,127}$", options: .regularExpression) != nil && !text.uppercased().hasPrefix("GITHUB_")
    }
}

public enum GitHubProblem: LocalizedError, Equatable {
    case noToken, badToken, refused, notFound, busy, unreachable, failed(Int), tooLarge, unexpected, keychain
    public var errorDescription: String? {
        switch self {
        case .noToken: return "PassRat isn't connected to GitHub. Connect it under GitHub first."
        case .badToken: return "GitHub doesn't accept the token. It may have expired. Make a new one and connect again."
        case .refused: return "The token may not do this. It needs Secrets and Environments, read and write, for this repo."
        case .notFound: return "GitHub doesn't show this repo or environment to the token. It may be renamed, or not chosen for the token."
        case .busy: return "GitHub wants PassRat to slow down. Try again in an hour."
        case .unreachable: return "GitHub can't be reached right now."
        case .failed(let status): return "GitHub answered with error \(status)."
        case .tooLarge: return "GitHub takes secrets up to 48 KB."
        case .unexpected: return "GitHub's answer wasn't what PassRat expected."
        case .keychain: return "The token could not be saved in this Mac's Keychain."
        }
    }
    /// Trying the next repo makes no sense.
    var isFinal: Bool { [.noToken, .badToken, .busy, .unreachable].contains(self) }
}

/// Talks to GitHub with the person's own token. A value only goes out in `put`, locked for that one repo or environment.
public final class GitHub {
    public typealias Send = (URLRequest) throws -> (status: Int, headers: [String: String], data: Data)
    /// GitHub's page for a new token, with the fields filled in. It can't make one by itself.
    public static let newToken = URL(string: "https://github.com/settings/personal-access-tokens/new?name=PassRat&description=Lets+PassRat+compare+and+update+secrets&expires_in=90&secrets=write&environments=write&actions=read&metadata=read")!
    static let largest = 48 * 1024
    private let token: String
    private let send: Send

    /// A redirect could take the token to another address.
    private final class NoRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) { completionHandler(nil) }
    }
    private static let session: URLSession = {
        let settings = URLSessionConfiguration.ephemeral
        settings.timeoutIntervalForRequest = 20
        settings.urlCache = nil
        return URLSession(configuration: settings, delegate: NoRedirects(), delegateQueue: nil)
    }()
    /// Not for the main thread, because it waits.
    public static let overTheInternet: Send = { request in
        let done = DispatchSemaphore(value: 0)
        var result: (Data?, URLResponse?)
        session.dataTask(with: request) { data, response, _ in result = (data, response); done.signal() }.resume()
        done.wait()
        guard let response = result.1 as? HTTPURLResponse, let data = result.0 else { throw GitHubProblem.unreachable }
        var headers: [String: String] = [:]
        for (name, value) in response.allHeaderFields { headers["\(name)".lowercased()] = "\(value)" }
        return (response.statusCode, headers, data)
    }

    public init(token: String, send: @escaping Send = GitHub.overTheInternet) { self.token = token; self.send = send }

    /// A token has no spaces or line ends, which would also change the request.
    public static func isToken(_ text: String) -> Bool { text.range(of: "^[A-Za-z0-9_]{20,255}$", options: .regularExpression) != nil }

    /// The repos the token may change. Archived ones can't be changed by anyone.
    public func repos() throws -> [GitHubRepo] {
        struct Item: Decodable { struct May: Decodable { let push: Bool? }; let full_name: String; let `private`: Bool; let archived: Bool?; let permissions: May? }
        let all: [Item] = try pages("/user/repos", [URLQueryItem(name: "sort", value: "full_name")]) { try JSONDecoder().decode([Item].self, from: $0) }
        return all.filter { $0.archived != true && $0.permissions?.push != false && Self.isRepo($0.full_name) }.map { GitHubRepo(name: $0.full_name, isPrivate: $0.private) }
    }

    public func environments(of repo: String) throws -> [String] {
        struct Page: Decodable { struct Item: Decodable { let name: String }; let environments: [Item]? }
        return try pages(try path(GitHubPlace(repo: repo)) + "/environments") { try JSONDecoder().decode(Page.self, from: $0).environments ?? [] }
            .map(\.name).filter { !$0.isEmpty && Vault.isShowable($0) }
    }

    public func secrets(in place: GitHubPlace) throws -> [GitHubSecret] {
        struct Page: Decodable { struct Item: Decodable { let name, updated_at: String }; let secrets: [Item] }
        return try pages(try secretsPath(place)) { try JSONDecoder().decode(Page.self, from: $0).secrets }
            .filter { Secret.isName($0.name) }.map { GitHubSecret(name: $0.name, updated: $0.updated_at) }
    }

    public struct PublicKey: Decodable { let key_id, key: String }
    public func publicKey(of place: GitHubPlace) throws -> PublicKey { try decode { try JSONDecoder().decode(PublicKey.self, from: call("GET", try secretsPath(place) + "/public-key")) } }

    /// Makes the secret, or replaces the one with this name. GitHub keeps no old value.
    public func put(_ name: String, _ value: String, in place: GitHubPlace, key: PublicKey) throws {
        guard GitHubSecret.isName(name) else { throw PassRatError.badSecretName }
        let data = Data(value.utf8)
        guard data.count <= Self.largest else { throw GitHubProblem.tooLarge }
        guard let publicKey = Data(base64Encoded: key.key), publicKey.count == 32, let sealed = try? Sodium.seal(data, for: publicKey) else { throw GitHubProblem.unexpected }
        _ = try call("PUT", try secretsPath(place) + "/\(name)", body: JSONEncoder().encode(["encrypted_value": sealed.base64EncodedString(), "key_id": key.key_id]))
    }

    // MARK: Parts

    static func isRepo(_ text: String) -> Bool {
        text.range(of: "^[A-Za-z0-9._-]{1,100}/[A-Za-z0-9._-]{1,100}$", options: .regularExpression) != nil && !text.split(separator: "/").contains { $0 == "." || $0 == ".." }
    }
    private func path(_ place: GitHubPlace) throws -> String {
        guard Self.isRepo(place.repo) else { throw GitHubProblem.notFound }
        guard let environment = place.environment else { return "/repos/\(place.repo)" }
        let plain = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_~")
        return "/repos/\(place.repo)/environments/\(environment.addingPercentEncoding(withAllowedCharacters: plain)!)"
    }
    private func secretsPath(_ place: GitHubPlace) throws -> String { try path(place) + (place.environment == nil ? "/actions/secrets" : "/secrets") }

    private func decode<T>(_ work: () throws -> T) throws -> T { do { return try work() } catch is DecodingError { throw GitHubProblem.unexpected } }

    private func pages<T>(_ path: String, _ query: [URLQueryItem] = [], _ read: (Data) throws -> [T]) throws -> [T] {
        var all: [T] = []
        for page in 1...100 {
            let new = try decode { try read(call("GET", path, query + [URLQueryItem(name: "per_page", value: "100"), URLQueryItem(name: "page", value: "\(page)")])) }
            all += new
            if new.count < 100 { break }
        }
        return all
    }

    private func call(_ method: String, _ path: String, _ query: [URLQueryItem] = [], body: Data? = nil) throws -> Data {
        var parts = URLComponents(string: "https://api.github.com")!
        parts.percentEncodedPath = path
        if !query.isEmpty { parts.queryItems = query }
        var request = URLRequest(url: parts.url!)
        request.httpMethod = method
        request.httpBody = body
        for (name, value) in ["Authorization": "Bearer \(token)", "Accept": "application/vnd.github+json", "X-GitHub-Api-Version": "2022-11-28", "User-Agent": "PassRat"] { request.setValue(value, forHTTPHeaderField: name) }
        if body != nil { request.setValue("application/json", forHTTPHeaderField: "Content-Type") }
        let (status, headers, data) = try send(request)
        switch status {
        case 200..<300: return data
        case 401: throw GitHubProblem.badToken
        case 429: throw GitHubProblem.busy
        case 403: throw headers["x-ratelimit-remaining"] == "0" || headers["retry-after"] != nil ? GitHubProblem.busy : .refused
        case 300..<400, 404: throw GitHubProblem.notFound
        default: throw GitHubProblem.failed(status)
        }
    }
}

/// The names in one place, compared with the vault.
public struct GitHubFind: Equatable, Identifiable {
    public let place: GitHubPlace
    public let secrets: [GitHubSecret]
    public var id: GitHubPlace { place }
    public init(place: GitHubPlace, secrets: [GitHubSecret]) { self.place = place; self.secrets = secrets }
}

public struct GitHubLook: Equatable {
    public var finds: [GitHubFind] = []
    /// Repos that couldn't be read completely, and why.
    public var problems: [String: String] = [:]
}

extension GitHub {
    /// Goes through the repos and their environments, a few at a time. Only names come back.
    public func look(through repos: [GitHubRepo], progress: @escaping (Int) -> Void = { _ in }) throws -> GitHubLook {
        let queue = OperationQueue(), lock = NSLock()
        queue.maxConcurrentOperationCount = 4
        var out = GitHubLook(), done = 0, stop: GitHubProblem?
        for repo in repos {
            queue.addOperation { [self] in
                guard lock.withLock({ stop == nil }) else { return }
                var finds: [GitHubFind] = [], problem: Error?
                do {
                    finds.append(GitHubFind(place: GitHubPlace(repo: repo.name), secrets: try secrets(in: GitHubPlace(repo: repo.name))))
                    for name in try environments(of: repo.name) {
                        let place = GitHubPlace(repo: repo.name, environment: name)
                        finds.append(GitHubFind(place: place, secrets: try secrets(in: place)))
                    }
                } catch { problem = error }
                let count = lock.withLock { () -> Int in
                    if let problem = problem as? GitHubProblem, problem.isFinal { stop = stop ?? problem }
                    out.finds += finds.filter { !$0.secrets.isEmpty }
                    if let problem { out.problems[repo.name] = problem.localizedDescription }
                    done += 1
                    return done
                }
                progress(count)
            }
        }
        queue.waitUntilAllOperationsAreFinished()
        if let stop { throw stop }
        out.finds.sort { ($0.place.repo.lowercased(), $0.place.environment ?? "") < ($1.place.repo.lowercased(), $1.place.environment ?? "") }
        return out
    }
}
