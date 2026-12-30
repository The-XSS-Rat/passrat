import AppKit
import PassRatCore

/// Installs a newer signed version by itself, at a moment when PassRat isn't in use.
final class Updater {
    /// The version that waits for PassRat's windows to close.
    private(set) var waiting = false
    var isBusy: () -> Bool = { false }
    var folders: () -> [URL] = { [] }
    /// Called right before the app closes for an update.
    var leaving: () -> Void = {}
    var tell: (_ title: String, _ text: String) -> Void = { _, _ in }

    private let app: URL
    private let finder: UpdateFinder
    private let requirement: SecRequirement
    private let queue = DispatchQueue(label: "update")
    private var working = false

    init?(app: URL) {
        guard let build = (Bundle.main.infoDictionary?["CFBundleVersion"] as? String).flatMap(Int.init), let requirement = Update.ownRequirement() else { return nil }
        self.app = app.standardizedFileURL
        self.requirement = requirement
        finder = UpdateFinder(key: releasePublicKey, build: build)
    }

    func start() {
        Timer.scheduledTimer(withTimeInterval: 20, repeats: true) { [weak self] _ in self?.check() }
        check()
    }

    private func check() {
        guard !working else { return }
        working = true
        let folders = folders(), busy = isBusy()
        queue.async { [self] in
            let (found, refused) = finder.look(in: folders)
            var new: URL?, problem: Update.Problem?
            if let found, !busy {
                do { new = try found.update.unpack(toReplace: app, requirement: requirement) } catch {
                    problem = error as? Update.Problem ?? .cantReplace
                    finder.giveUp(on: found)
                }
            }
            DispatchQueue.main.async { [self] in
                working = false
                waiting = found != nil && problem == nil
                if let file = refused.first { refuse(file.file, file.problem, mark: file.mark) }
                if let found, let problem { refuse(found.file, problem, mark: nil) }
                guard let new else { return }
                if isBusy() { queue.async { Update.discard(new) } } else { install(new, found!) }
            }
        }
    }

    private func install(_ new: URL, _ found: UpdateFinder.Found) {
        let version = NSDictionary(contentsOf: new.appendingPathComponent("Contents/Info.plist"))?["CFBundleShortVersionString"] as? String
        do { try Update.replace(app, with: new) } catch {
            finder.giveUp(on: found)
            waiting = false
            return refuse(found.file, .cantReplace, mark: nil)
        }
        // The new version opens its setup window only when page filling was lost on the way.
        Surroundings.settings.set(version, forKey: "setUp")
        Surroundings.settings.set(Surroundings.mayFill(), forKey: "couldFill")
        leaving()
        // Right after the old one quit, macOS may still count it as running and open nothing. So it tries again until PassRat is there.
        let opener = Process()
        opener.executableURL = URL(fileURLWithPath: "/bin/sh")
        opener.arguments = ["-c", Self.reopen, "sh", String(getpid()), app.path]
        try? opener.run()
        NSApp.terminate(nil)
    }

    static let reopen = "while kill -0 \"$1\" 2>/dev/null; do sleep 0.2; done; for i in 1 2 3 4 5 6 7 8; do sleep 1; /usr/bin/pgrep -f \"^$2/Contents/MacOS/PassRat$\" >/dev/null && exit 0; /usr/bin/open \"$2\"; done"

    /// Says it once for each file, also after a restart.
    private func refuse(_ file: URL, _ problem: Update.Problem, mark: String?) {
        if let mark {
            guard Surroundings.settings.string(forKey: "refused") != mark else { return }
            Surroundings.settings.set(mark, forKey: "refused")
        }
        tell("PassRat didn't install an update", "\(file.lastPathComponent) in \(file.deletingLastPathComponent().path) was not used. \(problem.localizedDescription)\n\nYour current version and logins are unchanged."
            + (problem == .notSigned ? " If you didn't put that file there, delete it." : ""))
    }
}
