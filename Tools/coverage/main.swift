// Which statements and branches the unit tests ran. Swift's own report counts lines and regions, but no branches,
// so this puts the run counts it does have on the statements and branches in the source.
// It uses the SwiftSyntax that comes with Xcode, so there is nothing to download. `coverage.sh` builds and runs it.
//
//   coverage <codecov.json> <folder> [--all] [--require Target=100]… [--allow Target/File.swift=7]…
//
// --allow is how many statements of a file may be missed without counting for --require, such as real steps no test may do.
import Foundation
import SwiftParser
import SwiftSyntax

func stop(_ text: String) -> Never { FileHandle.standardError.write(Data((text + "\n").utf8)); exit(2) }

/// The run counts of one file: each entry holds from its place to the next one.
struct Counts {
    private struct Entry { let line, column, count: Int; let counted: Bool }
    private let entries: [Entry]

    init(_ segments: [[Any]]) {
        entries = segments.compactMap { part in
            guard part.count >= 4, let line = part[0] as? Int, let column = part[1] as? Int, let count = part[2] as? Int, let counted = part[3] as? Bool else { return nil }
            return Entry(line: line, column: column, count: count, counted: counted)
        }
    }

    /// Nil where the compiler counts nothing, such as in code for another system.
    func at(_ place: SourceLocation) -> Int? {
        var low = 0, high = entries.count
        while low < high {
            let middle = (low + high) / 2, entry = entries[middle]
            if (entry.line, entry.column) <= (place.line, place.column) { low = middle + 1 } else { high = middle }
        }
        guard low > 0, entries[low - 1].counted else { return nil }
        return entries[low - 1].count
    }
}

struct Tally { var ran = 0, all = 0 }

final class Reader: SyntaxVisitor {
    let counts: Counts, places: SourceLocationConverter
    var statements = Tally(), branches = Tally()
    var missedStatements: [Int] = [], missedBranches: [(line: Int, what: String)] = []

    init(_ counts: Counts, _ tree: SourceFileSyntax, _ name: String) {
        self.counts = counts; places = SourceLocationConverter(fileName: name, tree: tree)
        super.init(viewMode: .sourceAccurate)
    }

    private func line(_ node: some SyntaxProtocol) -> Int { places.location(for: node.positionAfterSkippingLeadingTrivia).line }
    private func count(_ node: some SyntaxProtocol) -> Int? { counts.at(places.location(for: node.positionAfterSkippingLeadingTrivia)) }
    /// Just inside the braces, because an empty body has nothing else to look at.
    private func inside(_ body: CodeBlockSyntax) -> Int? { counts.at(places.location(for: body.leftBrace.endPositionBeforeTrailingTrivia)) }

    private func branch(_ node: some SyntaxProtocol, _ what: String, _ count: Int?) {
        guard let count else { return }
        branches.all += 1
        if count > 0 { branches.ran += 1 } else { missedBranches.append((line(node), what)) }
    }

    override func visit(_ node: CodeBlockItemSyntax) -> SyntaxVisitorContinueKind {
        // A type or function inside a body is no statement; what is in it is.
        if let inner = node.item.as(DeclSyntax.self), !inner.is(VariableDeclSyntax.self) { return .visitChildren }
        guard let count = count(node) else { return .visitChildren }
        statements.all += 1
        if count > 0 { statements.ran += 1 } else { missedStatements.append(line(node)) }
        return .visitChildren
    }

    override func visit(_ node: IfExprSyntax) -> SyntaxVisitorContinueKind {
        guard let all = count(node), let yes = inside(node.body) else { return .visitChildren }
        branch(node, "if is true", yes)
        // A condition that throws is neither true nor false. That only shows when there is an `else`.
        let no: Int? = switch node.elseBody { case .codeBlock(let body): inside(body); case .ifExpr(let next): count(next); case nil: nil }
        branch(node, "if is false", no ?? max(0, all - yes))
        return .visitChildren
    }
    override func visit(_ node: GuardStmtSyntax) -> SyntaxVisitorContinueKind {
        guard let all = count(node), let left = inside(node.body) else { return .visitChildren }
        // What comes after a guard only runs when it passed, and not when its condition threw.
        let after = node.parent?.as(CodeBlockItemSyntax.self).flatMap { item in item.parent?.as(CodeBlockItemListSyntax.self).flatMap { list in list.index(of: item).flatMap { list[list.index(after: $0)...].first } } }
        branch(node, "guard passes", after.flatMap { count($0) } ?? max(0, all - left))
        branch(node, "guard stops", left)
        return .visitChildren
    }
    override func visit(_ node: SwitchCaseSyntax) -> SyntaxVisitorContinueKind {
        if let first = node.statements.first { branch(node, "case", count(first)) }
        return .visitChildren
    }
    override func visit(_ node: ForStmtSyntax) -> SyntaxVisitorContinueKind { branch(node, "loop runs", inside(node.body)); return .visitChildren }
    override func visit(_ node: WhileStmtSyntax) -> SyntaxVisitorContinueKind { branch(node, "loop runs", inside(node.body)); return .visitChildren }
    override func visit(_ node: CatchClauseSyntax) -> SyntaxVisitorContinueKind { branch(node, "catch", inside(node.body)); return .visitChildren }

    /// `a ? b : c`, `a && b`, `a || b` and `a ?? b` stand in one flat list, as the parser doesn't know which goes first.
    override func visit(_ node: ExprListSyntax) -> SyntaxVisitorContinueKind {
        let parts = Array(node)
        for (index, part) in parts.enumerated() where index + 1 < parts.count {
            let next = parts[index + 1]
            if let choice = part.as(UnresolvedTernaryExprSyntax.self) {
                branch(part, "? is true", count(choice.thenExpression)); branch(part, "? is false", count(next))
            } else if let sign = part.as(BinaryOperatorExprSyntax.self)?.operator.text, ["&&", "||", "??"].contains(sign), let all = count(part), let right = count(next) {
                branch(part, "\(sign) looks at the right side", right); branch(part, "\(sign) stops at the left side", max(0, all - right))
            }
        }
        return .visitChildren
    }
}

var arguments = Array(CommandLine.arguments.dropFirst()), required: [String: Double] = [:], allowed: [String: Int] = [:], everything = false, plain: [String] = []
while !arguments.isEmpty {
    let next = arguments.removeFirst()
    switch next {
    case "--all": everything = true
    case "--require":
        let parts = arguments.isEmpty ? [] : arguments.removeFirst().split(separator: "=")
        guard parts.count == 2, let least = Double(parts[1]) else { stop("--require needs Target=percentage") }
        required[String(parts[0])] = least
    case "--allow":
        let parts = arguments.isEmpty ? [] : arguments.removeFirst().split(separator: "=")
        guard parts.count == 2, let most = Int(parts[1]) else { stop("--allow needs Target/File.swift=number") }
        allowed[String(parts[0])] = most
    default: plain.append(next)
    }
}
guard plain.count == 2 else { stop("usage: coverage <codecov.json> <folder> [--all] [--require Target=100] [--allow Target/File.swift=7]") }
guard let raw = FileManager.default.contents(atPath: plain[0]), let report = try? JSONSerialization.jsonObject(with: raw) as? [String: Any],
      let data = (report["data"] as? [[String: Any]])?.first, let files = data["files"] as? [[String: Any]] else { stop("There is no coverage report at \(plain[0]).") }

func percent(_ tally: Tally) -> Double { tally.all == 0 ? 100 : Double(tally.ran) / Double(tally.all) * 100 }
/// Rounded down, so 100% always means all of them.
func show(_ tally: Tally) -> String { String(format: "%6.1f%% %11@", (percent(tally) * 10).rounded(.down) / 10, "\(tally.ran)/\(tally.all)" as NSString) }

let root = URL(fileURLWithPath: plain[1]).resolvingSymlinksInPath().path + "/"
var targets: [String: [(name: String, reader: Reader)]] = [:]
for file in files {
    guard let path = file["filename"] as? String, let segments = file["segments"] as? [[Any]] else { continue }
    let real = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
    guard real.hasPrefix(root), let text = try? String(contentsOfFile: real, encoding: .utf8) else { continue }
    let name = String(real.dropFirst(root.count)), tree = Parser.parse(source: text), reader = Reader(Counts(segments), tree, name)
    reader.walk(tree)
    targets[name.components(separatedBy: "/")[0], default: []].append((name, reader))
}
guard !targets.isEmpty else { stop("The report has nothing about \(root).") }

var short = false
for (target, list) in targets.sorted(by: { $0.key < $1.key }) {
    var statements = Tally(), branches = Tally(), excused = 0
    print("\n" + target.padding(toLength: 40, withPad: " ", startingAt: 0) + "          statements            branches")
    for (name, reader) in list.sorted(by: { $0.name < $1.name }) {
        statements.ran += reader.statements.ran; statements.all += reader.statements.all; branches.ran += reader.branches.ran; branches.all += reader.branches.all
        excused += min(reader.statements.all - reader.statements.ran, allowed.removeValue(forKey: name) ?? 0)
        print("  " + name.padding(toLength: 38, withPad: " ", startingAt: 0) + " " + show(reader.statements) + " " + show(reader.branches))
    }
    print("  " + "Together".padding(toLength: 38, withPad: " ", startingAt: 0) + " " + show(statements) + " " + show(branches))
    // Such as a file with only constants. The compiler counts nothing there.
    let inside = FileManager.default.enumerator(atPath: root + target)?.compactMap { $0 as? String } ?? []
    let absent = inside.filter { $0.hasSuffix(".swift") && !list.map(\.name).contains("\(target)/\($0)") }.sorted()
    if !absent.isEmpty { print("  Nothing to count in: \(absent.joined(separator: ", "))") }
    let least = required.removeValue(forKey: target), low = least.map { percent(Tally(ran: statements.ran + excused, all: statements.all)) < $0 } ?? false
    if low || everything {
        for (name, reader) in list { for line in reader.missedStatements { print("Sources/\(name):\(line): statement never ran") } }
    }
    if everything { for (name, reader) in list { for (line, what) in reader.missedBranches { print("Sources/\(name):\(line): branch never taken: \(what)") } } }
    if low { short = true; print("\(target) needs \(least!)% of statements\(excused > 0 ? ", apart from the \(excused) that may be missed" : "").") }
}
guard allowed.isEmpty else { stop("The report has no file \(allowed.keys.sorted().joined(separator: ", ")).") }
guard required.isEmpty else { stop("The report has no target \(required.keys.sorted().joined(separator: ", ")).") }
exit(short ? 1 : 0)
