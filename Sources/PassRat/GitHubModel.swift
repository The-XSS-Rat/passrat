import AppKit
import LocalAuthentication
import PassRatCore

/// The person's GitHub token, in this Mac's login Keychain. Only PassRat can read it without macOS asking.
enum GitHubKeychain {
    /// Test copies use another name, so they never touch the real token.
    private static let query: [CFString: Any] = [kSecClass: kSecClassGenericPassword, kSecAttrService: (Bundle.main.bundleIdentifier ?? "PassRat") + ".github", kSecAttrAccount: "token"]
    static func save(_ token: String) throws {
        let data = Data(token.utf8)
        var status = SecItemUpdate(query as CFDictionary, [kSecValueData: data] as CFDictionary)
        if status == errSecItemNotFound { status = SecItemAdd(query.merging([kSecValueData: data, kSecAttrLabel: "PassRat GitHub token"]) { $1 } as CFDictionary, nil) }
        guard status == errSecSuccess else { throw GitHubProblem.keychain }
    }
    static func load() -> String? {
        var found: CFTypeRef?
        guard SecItemCopyMatching(query.merging([kSecReturnData: true]) { $1 } as CFDictionary, &found) == errSecSuccess, let data = found as? Data else { return nil }
        return String(decoding: data, as: UTF8.self)
    }
    static func delete() { SecItemDelete(query as CFDictionary) }
}

/// Sends secrets to GitHub when the person approves, and looks which names GitHub has that have no value here.
/// Only the windows use this: there is no request an agent can make for it.
final class GitHubModel: ObservableObject {
    /// A place on GitHub, and where its missing names go.
    struct Target: Equatable { var project: String?; var name: String; var environment: String }
    /// The parts that go outside the app, so tests can replace them.
    struct Outside {
        var load: () -> String? = GitHubKeychain.load
        var save: (String) throws -> Void = GitHubKeychain.save
        var delete: () -> Void = GitHubKeychain.delete
        var send: GitHub.Send = GitHub.overTheInternet
        var approve: (String, @escaping (LAContext) throws -> Void, @escaping (String?) -> Void) -> Void = { withApproval($0, $1, done: $2) }
    }

    @Published private(set) var connected = false
    @Published private(set) var repos: [GitHubRepo]?
    @Published private(set) var busy = false
    @Published private(set) var progress = ""
    @Published private(set) var look: GitHubLook?
    @Published var targets: [GitHubPlace: Target] = [:]
    /// What the person ticked or unticked, away from what is usual.
    @Published var picked: [GitHubPlace: Set<String>] = [:]
    @Published var note = ""

    let vault: Vault
    let book: GitHubBook
    private let service: Service
    private let outside: Outside
    private var timer: Timer?

    init(_ service: Service, directory: URL, outside: Outside = Outside()) {
        self.service = service; self.outside = outside; vault = service.vault; book = GitHubBook(directory: directory)
        connected = outside.load() != nil
    }

    private func github() throws -> GitHub {
        guard let token = outside.load() else { throw GitHubProblem.noToken }
        return GitHub(token: token, send: outside.send)
    }

    private func run<T>(_ work: @escaping () throws -> T, _ done: @escaping (T) -> Void) {
        guard !busy else { return }
        busy = true; note = ""
        DispatchQueue.global().async { [weak self] in
            let result = Result(catching: work)
            DispatchQueue.main.async {
                guard let self else { return }
                self.busy = false; self.progress = ""
                switch result {
                case .success(let value): done(value)
                case .failure(let error): self.note = Self.words(error)
                }
            }
        }
    }
    private static func words(_ error: Error) -> String { (error as? GitHubProblem)?.localizedDescription ?? (error as? PassRatError)?.localizedDescription ?? "That did not work." }

    // MARK: Connecting

    func connect(_ token: String, done: @escaping (Bool) -> Void) {
        let token = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard GitHub.isToken(token) else { note = "That isn't a GitHub token. It starts with github_pat_ or ghp_."; done(false); return }
        run({ [outside] in
            let repos = try GitHub(token: token, send: outside.send).repos()
            try outside.save(token)
            return repos
        }) { [weak self] repos in self?.repos = repos; self?.connected = true; done(true) }
    }

    func disconnect() {
        outside.delete(); book.forget()
        connected = false; repos = nil; look = nil; targets = [:]; picked = [:]
        note = "The token is gone from this Mac. Delete it on GitHub too, so it stops working everywhere."
    }

    func loadRepos() {
        guard connected, repos == nil else { return }
        run({ try self.github().repos() }) { [weak self] in self?.repos = $0 }
    }

    // MARK: From GitHub

    private func lookNow() throws -> (repos: [GitHubRepo], look: GitHubLook) {
        let github = try github(), repos = try github.repos()
        return (repos, try github.look(through: repos) { count in DispatchQueue.main.async { [weak self] in if self?.busy == true { self?.progress = "\(count) of \(repos.count) repos" } } })
    }

    func check() {
        run({ try self.lookNow() }) { [weak self] found in
            self?.take(found)
            _ = self.map { $0.book.checked($0.missing) }
        }
    }

    private func take(_ found: (repos: [GitHubRepo], look: GitHubLook)) {
        repos = found.repos; look = found.look; picked = [:]
        for place in found.look.finds.map(\.place) where targets[place] == nil || (targets[place]?.project).flatMap({ $0 }).map({ vault.project(id: $0) == nil }) == true {
            let usual = vault.target(for: place, links: book.links)
            targets[place] = Target(project: usual.project, name: usual.name, environment: usual.environment)
        }
    }

    func matches(_ find: GitHubFind) -> [GitHubMatch] {
        guard let target = targets[find.place] else { return [] }
        return vault.matches(find.secrets.map(\.name), project: target.project, environment: target.environment)
    }
    func isPicked(_ place: GitHubPlace, _ match: GitHubMatch) -> Bool {
        switch match.state {
        case .filled, .empty: return false
        case .missing: return picked[place]?.contains(match.name) != true
        case .elsewhere: return picked[place]?.contains(match.name) == true
        }
    }
    func toggle(_ place: GitHubPlace, _ match: GitHubMatch) { picked[place, default: []].formSymmetricDifference([match.name]) }

    /// Names GitHub has that aren't in the vault anywhere, with or without a value.
    private var missing: Set<String> {
        Set((look?.finds ?? []).flatMap { find in matches(find).filter { $0.state == .missing }.map { "\(find.place.title)/\($0.name)" } })
    }

    var toAdd: Int { (look?.finds ?? []).reduce(0) { sum, find in sum + matches(find).filter { isPicked(find.place, $0) }.count } }

    /// Adds the ticked names without a value. It changes nothing on GitHub.
    func addEmpty() {
        note = ""
        var added = 0
        do {
            for find in look?.finds ?? [] {
                guard let target = targets[find.place] else { continue }
                let names = matches(find).filter { isPicked(find.place, $0) }.map(\.name)
                guard !names.isEmpty else { continue }
                // The repo and its environments can share one new project.
                let project = try target.project ?? vault.projects.first { !$0.received && $0.name.lowercased() == target.name.lowercased() }?.id ?? vault.addProject(name: target.name).id
                added += try vault.addWanted(names, project: project, environment: target.environment, source: find.place.title)
                targets[find.place]?.project = project
                book.link(find.place, project: project, environment: target.environment)
            }
            note = "Added \(added) empty \(added == 1 ? "entry" : "entries"). Fill them in above, or under Projects."
        } catch { note = Self.words(error) }
        picked = [:]
        for (place, target) in targets where target.project == nil { targets[place]?.project = vault.projects.first { !$0.received && $0.name.lowercased() == target.name.lowercased() }?.id }
    }

    /// Looks once a day, while PassRat runs, and tells the person when GitHub has something new. It adds nothing by itself.
    func start() {
        timer = Timer.scheduledTimer(withTimeInterval: 1800, repeats: true) { [weak self] _ in self?.lookIfDue() }
        DispatchQueue.main.asyncAfter(deadline: .now() + 60) { [weak self] in self?.lookIfDue() }
    }
    func lookIfDue() {
        guard connected, !busy, book.isDue() else { return }
        run({ try self.lookNow() }) { [weak self] found in
            guard let self else { return }
            self.take(found)
            let new = self.book.checked(self.missing).count, empty = self.vault.wanted().count
            guard new > 0 else { return }
            _ = self.service.questions.add(agent: "PassRat", topic: "GitHub", text: "\(new) new secret \(new == 1 ? "name" : "names") on GitHub \(new == 1 ? "isn't" : "aren't") in PassRat yet.\(empty > 0 ? " \(empty) \(empty == 1 ? "entry is" : "entries are") still empty." : "") Open PassRat and choose GitHub to see which.", options: [])
        }
    }

    // MARK: To GitHub

    func environments(of repo: String, done: @escaping ([String]) -> Void) { run({ try self.github().environments(of: repo) }, done) }

    func rows(for project: Project, _ environment: String, in place: GitHubPlace, done: @escaping ([GitHubRow]) -> Void) {
        run({ try self.github().secrets(in: place) }) { [vault, book] there in
            done(GitHubBook.rows(vault.secrets(project: project.id, environment: environment), on: there, link: book.links.first { $0.place == place && $0.project == project.id && $0.environment == environment }))
        }
    }

    /// Always asks for Touch ID, also when something else was approved a minute ago.
    func push(_ secrets: [Secret], of project: Project, _ environment: String, to place: GitHubPlace, done: @escaping (Bool) -> Void) {
        guard !busy, !secrets.isEmpty else { return }
        busy = true; note = ""
        var result: (sent: Int, failed: [String: String])?, problem: String?
        let count = "\(secrets.count) \(secrets.count == 1 ? "secret" : "secrets")"
        outside.approve("send \(count) from \(project.name), \(environment), to \(place.title) on GitHub", { [self] context in
            do {
                let github = try github(), values = try vault.openSecrets(ids: secrets.map(\.id), context: context)
                result = try book.push(secrets, values: values, to: place, project: project.id, environment: environment, with: github)
            } catch let error as GitHubProblem { problem = error.localizedDescription }
        }) { [self] refused in
            busy = false
            if let refused { note = refused == PassRatError.notApproved.localizedDescription ? "Not approved, so nothing was sent." : refused; done(false); return }
            if let problem { note = "Nothing was sent. \(problem)"; done(false); return }
            guard let result else { done(false); return }
            service.log.add(Activity(agent: "You", what: "Sent \(result.sent) of \(count) to \(place.title) on GitHub: \(secrets.map(\.name).filter { result.failed[$0] == nil }.joined(separator: ", "))", project: project.name, environment: environment, ok: result.failed.isEmpty))
            note = result.failed.isEmpty ? "GitHub has the new \(result.sent == 1 ? "value" : "values") in \(place.title). Workflows that start from now on use \(result.sent == 1 ? "it" : "them")."
                : "\(result.sent) sent. Not sent: " + result.failed.sorted { $0.key < $1.key }.map { "\($0.key) (\($0.value))" }.joined(separator: " ")
            done(result.failed.isEmpty)
        }
    }
}
