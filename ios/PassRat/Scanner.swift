import AVFoundation
import SwiftUI

/// Reads the serial key from the QR code on the Mac. Any other code is ignored.
struct ScannerView: View {
    let found: (String) -> Void
    @Environment(\.dismiss) private var dismiss
    @Environment(\.openURL) private var openURL
    @State private var camera = Access.asking
    @State private var wrong = false

    private enum Access { case asking, ready, refused, missing }

    var body: some View {
        NavigationStack {
            Group {
                switch camera {
                case .asking: ProgressView()
                case .ready:
                    CameraView { text in
                        guard Serial(text) != nil else { wrong = true; return false }
                        found(text)
                        dismiss()
                        return true
                    }
                    .ignoresSafeArea(edges: .bottom)
                    .overlay(alignment: .bottom) {
                        Text(wrong ? "That isn't a PassRat serial key. Scan the code next to the new serial key on your Mac." : "Point at the QR code next to the serial key on your Mac.")
                            .multilineTextAlignment(.center).padding().background(.regularMaterial, in: .rect(cornerRadius: 12)).padding()
                    }
                case .refused:
                    ContentUnavailableView {
                        Label("PassRat can't use the camera", systemImage: "camera")
                    } description: { Text("Allow it in Settings, or paste the serial key.") } actions: {
                        Button("Open Settings") { if let url = URL(string: UIApplication.openSettingsURLString) { openURL(url) } }
                    }
                case .missing:
                    ContentUnavailableView("No camera", systemImage: "camera", description: Text("Paste the serial key instead."))
                }
            }
            .navigationTitle("Scan QR Code").navigationBarTitleDisplayMode(.inline)
            .toolbar { ToolbarItem(placement: .cancellationAction) { Button("Cancel") { dismiss() } } }
        }
        .task {
            guard AVCaptureDevice.default(for: .video) != nil else { camera = .missing; return }
            camera = await AVCaptureDevice.requestAccess(for: .video) ? .ready : .refused
        }
    }
}

private struct CameraView: UIViewRepresentable {
    /// Returns whether the code was the right one. Then no more are read.
    let read: (String) -> Bool

    func makeCoordinator() -> Reader { Reader(read) }

    func makeUIView(context: Context) -> Preview {
        let view = Preview()
        view.layer.session = context.coordinator.session
        view.layer.videoGravity = .resizeAspectFill
        context.coordinator.start()
        return view
    }

    func updateUIView(_ view: Preview, context: Context) {}

    static func dismantleUIView(_ view: Preview, coordinator: Reader) { coordinator.stop() }

    final class Preview: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        override var layer: AVCaptureVideoPreviewLayer { super.layer as! AVCaptureVideoPreviewLayer }
    }

    final class Reader: NSObject, AVCaptureMetadataOutputObjectsDelegate {
        let session = AVCaptureSession()
        private let queue = DispatchQueue(label: "passrat.camera")
        private let read: (String) -> Bool
        private var done = false

        init(_ read: @escaping (String) -> Bool) { self.read = read }

        func start() {
            queue.async { [self] in
                guard let device = AVCaptureDevice.default(for: .video), let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else { return }
                let output = AVCaptureMetadataOutput()
                session.beginConfiguration()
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

        func stop() {
            done = true
            queue.async { [session] in session.stopRunning() }
        }

        func metadataOutput(_ output: AVCaptureMetadataOutput, didOutput objects: [AVMetadataObject], from connection: AVCaptureConnection) {
            guard !done, let text = objects.lazy.compactMap({ ($0 as? AVMetadataMachineReadableCodeObject)?.stringValue }).first else { return }
            done = read(text)
        }
    }
}
