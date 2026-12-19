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

    /// During a walk the Mac's map fills the screen and the camera sits in the corner. Tapping the corner swaps them.
    @State private var mapFirst = true

    private var marks: [SIMD3<Float>] { sender.walking ? sender.shadows?.places ?? [] : [] }

    var body: some View {
        let map = sender.walking ? sender.map : nil
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            if let map, mapFirst {
                Image(uiImage: map).resizable().aspectRatio(contentMode: .fit)
                    .padding(.horizontal, 12).padding(.bottom, 170)
                    .accessibilityLabel("Map of the scan so far")
            } else {
                #if !targetEnvironment(simulator)
                if DepthSource.supported { CameraView(session: model.source.session, places: marks).ignoresSafeArea() }
                #endif
            }
            panel.padding(20).background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 20)).padding(30)
            if let map {
                Corner {
                    if mapFirst {
                        #if !targetEnvironment(simulator)
                        CameraView(session: model.source.session, places: marks)
                        #else
                        Color.gray.opacity(0.3)
                        #endif
                    } else {
                        Image(uiImage: map).resizable().aspectRatio(contentMode: .fill)
                    }
                }
                .onTapGesture { mapFirst.toggle() }
                .accessibilityLabel(mapFirst ? "Camera. Tap to see it big." : "Map. Tap to see it big.")
                .accessibilityAddTraits(.isButton)
                .padding(24)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            }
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
                    } else if let shadows = sender.shadows {
                        switch shadows.state {
                        case .finding: Text("Look around the room, walls and corners too, so the Mac can find where you are.")
                        case .stray: Text("Point at something the scanner saw, so the Mac keeps your place.").foregroundStyle(.orange)
                        default: Text(shadows.places.isEmpty ? "No shadows left in reach."
                                                             : "Shadows \(shadows.filled)% filled. Point at the red.")
                        }
                    } else {
                        Text("Walk slowly. Sweep across the walls and floor.")
                    }
                } else {
                    if let saved = sender.status?.saved { Text(saved) }
                    Group {
                        if sender.status == nil {
                            Label("Sending to your Mac", systemImage: "dot.radiowaves.left.and.right")
                        } else if let base = sender.status?.base {
                            Label("Ready to fill in the tripod scan “\(base)”", systemImage: "dot.radiowaves.left.and.right")
                        } else {
                            Label("Connected. No tripod scan is loaded on the Mac, so this will be a plain walk-around.",
                                  systemImage: "dot.radiowaves.left.and.right")
                        }
                    }
                    .font(sender.status?.saved == nil ? .title3 : .callout)
                    .foregroundStyle(sender.status?.saved == nil ? .primary : .secondary)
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

/// Whichever of the map and the camera isn't filling the screen, small, in the top corner.
struct Corner<Content: View>: View {
    @ViewBuilder var content: Content

    var body: some View {
        content
            .frame(width: 220, height: 220)
            .clipShape(RoundedRectangle(cornerRadius: 12))
            .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.5)))
            .contentShape(RoundedRectangle(cornerRadius: 12))
    }
}

#if !targetEnvironment(simulator)
/// The camera's view, with the tripod scan's open shadows drawn on the room as red marks.
/// They show through whatever is in front of them: a mark behind a desk means go and look behind the desk.
struct CameraView: UIViewRepresentable {
    let session: ARSession
    let places: [SIMD3<Float>]

    final class Marks {
        let node = SCNNode()
        var shown: [SIMD3<Float>] = []

        func show(_ places: [SIMD3<Float>]) {
            guard places != shown else { return }
            shown = places
            guard !places.isEmpty else { node.geometry = nil; return }
            let element = SCNGeometryElement(indices: (0..<Int32(places.count)).map { $0 }, primitiveType: .point)
            element.pointSize = 0.1  // meters, so near marks look bigger than far ones
            element.minimumPointScreenSpaceRadius = 3
            element.maximumPointScreenSpaceRadius = 60
            let geometry = SCNGeometry(sources: [SCNGeometrySource(vertices: places.map { SCNVector3($0) })], elements: [element])
            let material = SCNMaterial()
            material.lightingModel = .constant
            material.diffuse.contents = UIColor.systemRed.withAlphaComponent(0.6)
            material.readsFromDepthBuffer = false
            material.writesToDepthBuffer = false
            geometry.materials = [material]
            node.geometry = geometry
        }
    }

    func makeCoordinator() -> Marks { Marks() }

    func makeUIView(context: Context) -> ARSCNView {
        let view = ARSCNView()
        view.session = session
        view.scene.rootNode.addChildNode(context.coordinator.node)
        return view
    }

    func updateUIView(_ view: ARSCNView, context: Context) { context.coordinator.show(places) }
}
#endif
