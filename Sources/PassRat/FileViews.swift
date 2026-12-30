import PassRatCore
import SwiftUI

/// The files in a project.
struct FilesView: View {
    @ObservedObject var model: AppModel
    let project: Project
    @State private var doomed: StoredFile?

    var body: some View {
        let files = model.vault.files(project: project.id)
        VStack(spacing: 0) {
            HStack {
                Text("Up to 45 MB each. Agents can't use files.").foregroundStyle(.secondary)
                Spacer()
                if !project.received { Button("Add File…", action: add) }
            }.padding(12)
            if files.isEmpty { Empty(title: "No files yet", text: "Certificates, recovery codes and other files that should stay private.", icon: "doc") } else {
                List(files) { file in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(file.name)
                            Text("\(Int64(file.size).formatted(.byteCount(style: .file))), saved \(file.savedAt.formatted(.relative(presentation: .named)))").font(.caption).foregroundStyle(.secondary)
                            if file.twoVersions { warn("Two files have this name.") }
                            if !file.ready { warn("Waiting for approval on your other Mac.") } else if !file.here { warn("The content is still on its way from your other Mac.") }
                            if file.exposed { warn("Someone who lost access could open this file.") }
                        }
                        Spacer()
                        if file.ready && file.here {
                            Button("Save As…") { save(file) }
                            Button("Send Once…") { model.sendOnce(.stored(file)) }
                        }
                        if !file.received { Button("Delete…") { doomed = file } }
                    }.padding(.vertical, 2)
                }
            }
        }
        .alert("Delete this file?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }), presenting: doomed) { file in
            Button("Delete", role: .destructive) { model.attempt { try model.vault.deleteFile(id: file.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("\($0.name) in \(project.name), on all your Macs. This can't be undone.") }
    }

    private func warn(_ text: String) -> some View { Text(text).font(.caption).foregroundStyle(.orange) }

    private func add() {
        let panel = NSOpenPanel()
        panel.allowsMultipleSelection = true
        let urls = Surroundings.pick(panel)
        guard !urls.isEmpty else { return }
        let names = Set(model.vault.files(project: project.id).map(\.name)), again = urls.map(\.lastPathComponent).filter(names.contains)
        if !again.isEmpty {
            let alert = NSAlert()
            alert.messageText = "Replace \(again.joined(separator: ", "))?"
            alert.informativeText = "This project already has a file with that name. The saved one is deleted."
            alert.addButton(withTitle: "Replace"); alert.addButton(withTitle: "Cancel")
            guard Surroundings.confirm(alert) else { return }
        }
        model.attempt {
            for url in urls {
                // Checked before reading, so a huge file isn't read into memory.
                if let size = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, size > Vault.largestFile { throw PassRatError.fileTooLarge }
                try model.vault.addFile(Data(contentsOf: url), name: url.lastPathComponent, project: project.id)
            }
        }
        if model.note.isEmpty { model.note = "Saved. The original stays where it was, so delete it there if you don't want an open copy." }
    }

    private func save(_ file: StoredFile) {
        let panel = NSSavePanel()
        panel.nameFieldStringValue = file.name
        guard let url = Surroundings.pick(panel).first else { return }
        model.approve("save an open copy of \(file.name)") { context in
            try model.vault.openFile(id: file.id, context: context).data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }
}
