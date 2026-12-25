import SwiftUI

@main
struct PassRatApp: App {
    @StateObject private var model = PhoneModel()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            RootView(model: model)
                .overlay { if phase != .active { Cover() } }
                .onChange(of: phase, initial: true) { _, now in
                    if now == .background { model.lock() }
                    if now == .active { model.unlockOnce(); model.sync() }
                }
        }
    }
}

/// A sheet is in front of the app's own cover, so it needs one too.
struct Covered: ViewModifier {
    @Environment(\.scenePhase) private var phase
    func body(content: Content) -> some View { content.overlay { if phase != .active { Cover() } } }
}

/// Hides everything in the app switcher.
struct Cover: View {
    var body: some View {
        ZStack {
            Color(.systemBackground).ignoresSafeArea()
            Image(systemName: "key.fill").font(.system(size: 56)).foregroundStyle(.tint)
        }
    }
}
