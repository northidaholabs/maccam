import ARKit
import AVFoundation
import SwiftUI

@main
struct DepthPadApp: App {
    @StateObject private var model = Model()
    @Environment(\.scenePhase) private var phase

    var body: some Scene {
        WindowGroup {
            ContentView(model: model, sender: model.sender)
                .onChange(of: phase, initial: true) { _, phase in
                    if phase == .active { model.start() } else if phase == .background { model.stop() }
                }
        }
    }
}

final class Model: ObservableObject {
    let sender = Sender()
    let source: DepthSource
    @Published var cameraDenied = false
    @Published var lost = false

    init() {
        source = DepthSource(sender: sender)
        source.onLost = { [weak self] lost in if self?.lost != lost { self?.lost = lost } }
    }

    func start() {
        guard DepthSource.supported else { return }
        UIApplication.shared.isIdleTimerDisabled = true
        sender.start()
        #if targetEnvironment(simulator)
        source.start()
        #else
        AVCaptureDevice.requestAccess(for: .video) { ok in
            DispatchQueue.main.async { self.cameraDenied = !ok; if ok { self.source.start() } }
        }
        #endif
    }

    func stop() {
        UIApplication.shared.isIdleTimerDisabled = false
        source.stop()
        sender.stop()
    }
}

struct ContentView: View {
    @ObservedObject var model: Model
    @ObservedObject var sender: Sender

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            #if !targetEnvironment(simulator)
            if DepthSource.supported { CameraView(session: model.source.session).ignoresSafeArea() }
            #endif
            panel.padding(20).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20)).padding(30)
        }
        .preferredColorScheme(.dark)
    }

    @ViewBuilder private var panel: some View {
        if !DepthSource.supported {
            Text("This iPad has no LiDAR sensor, so it can't send depth.")
        } else if model.cameraDenied {
            Text("Allow the camera for DepthPad in Settings, then come back.")
        } else if sender.connected {
            VStack(spacing: 12) {
                if sender.walking {
                    if model.lost {
                        Text("Lost its place. Hold still, facing something with detail.").foregroundStyle(.orange)
                    } else {
                        Text("Walk slowly. Sweep across the walls and floor.")
                    }
                } else {
                    Label("Sending to your Mac", systemImage: "dot.radiowaves.left.and.right")
                }
                Button(sender.walking ? "Finish walk-around" : "Start walk-around", action: sender.askWalk)
                    .buttonStyle(.borderedProminent).tint(sender.walking ? .red : .accentColor).controlSize(.large)
            }
            .font(.title3)
        } else {
            VStack(spacing: 10) {
                Text("Enter this code in MacCam")
                Text(Pairing.pretty(sender.code)).font(.system(size: 40, weight: .semibold, design: .monospaced))
                if let problem = sender.problem { Text(problem).font(.callout).foregroundStyle(.orange) }
                Button("New code", action: sender.resetCode).font(.callout)
            }
        }
    }
}

#if !targetEnvironment(simulator)
struct CameraView: UIViewRepresentable {
    let session: ARSession
    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView()
        view.session = session
        return view
    }
    func updateUIView(_ view: ARSCNView, context: Context) {}
}
#endif
