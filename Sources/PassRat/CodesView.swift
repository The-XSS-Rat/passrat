import AVFoundation
import PassRatCore
import SwiftUI
import UniformTypeIdentifiers

/// The accounts from an authenticator app. The code itself only shows after an approval.
struct CodesView: View {
    @ObservedObject var model: AppModel
    @State private var search = ""
    @State private var doomed: CodeAccount?

    private var shown: [CodeAccount] { search.isEmpty ? model.codes : model.codes.filter { "\($0.issuer) \($0.account)".localizedCaseInsensitiveContains(search) } }

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                TextField("Search", text: $search).textFieldStyle(.roundedBorder).frame(maxWidth: 260)
                Spacer()
                Button("Add From Authenticator…", action: model.addCodes)
            }.padding(12)
            if model.codes.isEmpty { Empty(title: "No sign-in codes yet", text: "Bring your accounts over from Google Authenticator, or scan the QR code a site shows.", icon: Section.codes.icon) } else {
                List(shown) { code in
                    HStack {
                        VStack(alignment: .leading) {
                            Text(code.title)
                            if !code.issuer.isEmpty && !code.account.isEmpty { Text(code.account).foregroundStyle(.secondary) }
                            if twins(code) { Text("Another one has the same name. This one was saved \(code.savedAt.formatted(date: .abbreviated, time: .shortened)).").font(.caption).foregroundStyle(.orange) }
                            if !code.ready { Text("Waiting for approval on your other Mac.").font(.caption).foregroundStyle(.orange) }
                        }
                        Spacer()
                        if code.ready {
                            Button("Copy Code…") { model.copy(name(code)) { try model.vault.code(id: code.id, context: $0).now } }
                            Button("Show Code…") { model.show(name(code)) { Self.words(try model.vault.code(id: code.id, context: $0)) } }
                        }
                        Button("Delete…") { doomed = code }
                    }.padding(.vertical, 2)
                }
            }
        }
        .alert("Delete this account?", isPresented: Binding(get: { doomed != nil }, set: { if !$0 { doomed = nil } }), presenting: doomed) { code in
            Button("Delete", role: .destructive) { model.attempt { try model.vault.deleteCode(id: code.id) } }
            Button("Cancel", role: .cancel) {}
        } message: { Text("\($0.account.isEmpty || $0.issuer.isEmpty ? "" : "\($0.account), ")\($0.title), on all your Macs. Without its codes you may not be able to sign in there. First make sure they also work somewhere else. This can't be undone.") }
    }

    private func twins(_ code: CodeAccount) -> Bool { model.codes.filter { $0.issuer == code.issuer && $0.account == code.account }.count > 1 }
    private func name(_ code: CodeAccount) -> String { "the sign-in code for \(code.title)\(code.issuer.isEmpty || code.account.isEmpty ? "" : ", \(code.account)")" }
    /// The window stays open for 30 seconds, which is longer than most codes still work.
    static func words(_ code: (now: String, seconds: Int, next: String)) -> String { "\(code.now)   for \(code.seconds) more second\(code.seconds == 1 ? "" : "s")\n\(code.next)   after that" }
}

/// What was read so far. The keys stay in memory until they are saved or the window closes.
struct CodeBasket {
    private(set) var keys: [CodeKey] = []
    private(set) var skipped: [String] = []
    private(set) var note = ""
    /// The parts of one export that were read, and how many it has.
    private var batch: UInt64?, seen: Set<Int> = [], parts = 1
    var missing: Int { parts - seen.count }
    var isUnfinished: Bool { batch != nil && missing > 0 }

    /// Returns whether the text was a code for an authenticator app.
    @discardableResult
    mutating func take(_ text: String) -> Bool {
        guard let scan = CodeScan(text) else { note = "That isn't a QR code from an authenticator app or for one."; return false }
        note = ""
        if scan.parts > 1 {
            if batch != scan.batch { batch = scan.batch; seen = []; parts = scan.parts }
            seen.insert(scan.part)
        }
        for key in scan.keys where !keys.contains(key) { keys.append(key) }
        for name in scan.skipped where !skipped.contains(name) { skipped.append(name) }
        return true
    }
    mutating func add(_ key: CodeKey) { note = ""; if !keys.contains(key) { keys.append(key) } }
    mutating func say(_ text: String) { note = text }
}

struct AddCodesView: View {
    let vault: Vault
    let unlock: Unlock
    let close: () -> Void
    @State var basket = CodeBasket()
    @State private var scanning = false
    @State private var typing = false
    @State private var name = ""
    @State private var typed = ""
    @State private var busy = false
    @State private var result = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add sign-in codes").font(.headline)
            if !result.isEmpty {
                words(result)
                words("Try one code on its site before you delete anything from your authenticator app. If you made a screenshot of the QR code, delete it, also from the Trash and your phone's photos: anyone who has it can make your codes.").foregroundStyle(.secondary)
                HStack { Spacer(); Button("Done", action: close).keyboardShortcut(.defaultAction) }
            } else {
                words("In Google Authenticator on your phone, open the menu, choose Transfer accounts and then Export accounts. Hold the QR code it shows in front of this Mac's camera. If the camera can't read it, export fewer accounts at a time, which gives a simpler code. Other apps and sites work too when they show a QR code for an authenticator app.")
                if scanning { CodeCamera { text in basket.take(text) }.frame(height: 300).clipShape(.rect(cornerRadius: 8)) }
                HStack {
                    Button(scanning ? "Stop Camera" : "Use Camera") { scanning.toggle() }
                    Button("Choose Picture…", action: choose)
                    Button(typing ? "Don't Type a Key" : "Type a Key") { typing.toggle() }
                }
                if typing {
                    HStack {
                        TextField("Site", text: $name)
                        SecureField("Key the site shows, or an otpauth link", text: $typed).onSubmit(add)
                        Button("Add", action: add).disabled(typed.isEmpty || (name.isEmpty && !typed.hasPrefix("otpauth")))
                    }.textFieldStyle(.roundedBorder)
                }
                if !basket.note.isEmpty { words(basket.note).foregroundStyle(.orange) }
                if basket.isUnfinished { words("This export has more QR codes. Tap Next on your phone and scan the other \(basket.missing == 1 ? "one" : "\(basket.missing)").").foregroundStyle(.orange) }
                if !basket.keys.isEmpty {
                    Text("Found \(basket.keys.count)").font(.subheadline.bold())
                    ScrollView {
                        VStack(alignment: .leading, spacing: 4) {
                            ForEach(Array(basket.keys.enumerated()), id: \.offset) { _, key in Text([key.issuer, key.account].filter { !$0.isEmpty }.joined(separator: ", ")) }
                        }.frame(maxWidth: .infinity, alignment: .leading)
                    }.frame(height: min(140, CGFloat(basket.keys.count) * 21))
                }
                if !basket.skipped.isEmpty { words("PassRat can't keep these, because their codes count up or work in a way it doesn't know. Leave them in your authenticator app: \(basket.skipped.joined(separator: "; "))").foregroundStyle(.orange) }
                HStack {
                    if busy { ProgressView().controlSize(.small) }
                    Spacer()
                    Button("Cancel", action: close).keyboardShortcut(.cancelAction)
                    Button("Save…", action: save).keyboardShortcut(.defaultAction).disabled(busy || basket.keys.isEmpty)
                }
            }
        }.padding(20).roomy()
    }

    private func add() {
        if typed.hasPrefix("otpauth") { if basket.take(typed) { typed = "" } } else if let key = CodeKey(name: name, typed: typed) { basket.add(key); name = ""; typed = "" } else { basket.say("That key isn't complete. It has only letters and the digits 2 to 7.") }
    }

    private func choose() {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.image]; panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        let found = panel.urls.flatMap(Self.read)
        if found.isEmpty { basket.say("There is no QR code in that picture that PassRat can read.") }
        for text in found { basket.take(text) }
    }

    /// The text of every QR code in a picture.
    static func read(_ url: URL) -> [String] {
        guard let image = CIImage(contentsOf: url) else { return [] }
        return read(image)
    }
    static func read(_ image: CIImage) -> [String] {
        let detector = CIDetector(ofType: CIDetectorTypeQRCode, context: nil, options: [CIDetectorAccuracy: CIDetectorAccuracyHigh])
        return (detector?.features(in: image) ?? []).compactMap { ($0 as? CIQRCodeFeature)?.messageString }
    }

    private func save() {
        busy = true; scanning = false
        let keys = basket.keys
        var added = 0
        unlock.approve("add sign-in codes", { added = try vault.addCodes(keys, context: $0) }) { problem in
            busy = false
            if let problem { basket.say(problem); return }
            let same = keys.count - added
            result = "Added \(added)." + (same > 0 ? " Already there: \(same)." : "")
            basket = CodeBasket()
        }
    }
}

/// The camera's picture. It reads QR codes and keeps nothing else.
private struct CodeCamera: View {
    let read: (String) -> Void
    @State private var access = Access.asking
    private enum Access { case asking, ready, refused, missing }

    var body: some View {
        Group {
            switch access {
            case .asking: ProgressView().frame(maxWidth: .infinity, maxHeight: .infinity)
            case .ready: CameraPicture(read: read)
            case .refused: Empty(title: "PassRat can't use the camera", text: "Allow it in System Settings, Privacy & Security, Camera. Or choose a picture.", icon: "camera")
            case .missing: Empty(title: "No camera", text: "Choose a picture of the QR code instead.", icon: "camera")
            }
        }
        .task {
            // macOS ends an app that asks for the camera without saying why in its Info.plist, such as one started by `swift run`.
            guard Bundle.main.object(forInfoDictionaryKey: "NSCameraUsageDescription") != nil, AVCaptureDevice.default(for: .video) != nil else { access = .missing; return }
            access = await AVCaptureDevice.requestAccess(for: .video) ? .ready : .refused
        }
    }
}

private struct CameraPicture: NSViewRepresentable {
    let read: (String) -> Void

    func makeCoordinator() -> Reader { Reader(read) }

    func makeNSView(context: Context) -> NSView {
        let view = NSView(), picture = AVCaptureVideoPreviewLayer(session: context.coordinator.session)
        picture.videoGravity = .resizeAspect
        view.layer = picture; view.wantsLayer = true
        context.coordinator.start()
        return view
    }

    func updateNSView(_ view: NSView, context: Context) {}

    static func dismantleNSView(_ view: NSView, coordinator: Reader) { coordinator.stop() }

    final class Reader: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "passrat.camera")
        private let read: (String) -> Void
        private var last = ""

        init(_ read: @escaping (String) -> Void) { self.read = read }

        func start() {
            queue.async { [self] in
                guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return }
                let output = AVCaptureMetadataOutput()
                session.beginConfiguration()
                // An export of ten accounts is a dense code.
                if session.canSetSessionPreset(.high) { session.sessionPreset = .high }
                session.addInput(input)
                if session.canAddOutput(output) {
                    session.addOutput(output)
                    output.setMetadataObjectsDelegate(self, queue: .main)
                    if output.availableMetadataObjectTypes.contains(.qr) { output.metadataObjectTypes = [.qr] }
                }
                session.commitConfiguration()
                session.startRunning()
            }
        }

        func stop() { queue.async { [session] in session.stopRunning() } }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            for case let object as AVMetadataMachineReadableCodeObject in objects {
                // The same code is seen many times a second.
                guard let text = object.stringValue, text != last else { continue }
                last = text
                read(text)
            }
        }
    }
}
