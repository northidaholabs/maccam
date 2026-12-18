import SwiftUI

struct DepthView: View {
    @ObservedObject var link: DepthLink
    @Binding var showDepth: Bool
    let reconnect: () -> Void
    @State private var place: CGPoint?

    var body: some View {
        switch link.state {
        case .failed(let reason):
            VStack(spacing: 12) { Text(reason); Button("Connect again…", action: reconnect) }
        case .live:
            if let shot = link.shot { picture(shot) }
        default:
            ProgressView("Connecting to the iPad…")
        }
    }

    private func picture(_ shot: DepthShot) -> some View {
        Image(decorative: showDepth ? shot.colored : shot.picture, scale: 1)
            .resizable().interpolation(showDepth ? .none : .medium)
            .aspectRatio(CGFloat(shot.picture.width) / CGFloat(shot.picture.height), contentMode: .fit)
            .overlay {
                GeometryReader { area in
                    Color.clear.contentShape(Rectangle()).onTapGesture { tap in
                        place = CGPoint(x: tap.x / area.size.width, y: tap.y / area.size.height)
                    }
                    if let place {
                        let x = place.x * area.size.width, y = place.y * area.size.height
                        Circle().stroke(.white, lineWidth: 2).frame(width: 16, height: 16).position(x: x, y: y)
                            .shadow(radius: 2).allowsHitTesting(false)
                        Text(Self.label(shot.distance(at: place))).monospacedDigit()
                            .padding(.horizontal, 10).padding(.vertical, 5).background(.black.opacity(0.7), in: Capsule())
                            .position(x: min(max(x, 80), area.size.width - 80), y: y > 50 ? y - 30 : y + 30)
                            .allowsHitTesting(false)
                    }
                }
            }
            .overlay(alignment: .topLeading) {
                if shot.frame.header.simulated {
                    Text("Simulated depth").font(.caption).padding(6).background(.orange.opacity(0.9), in: Capsule()).padding(10)
                }
            }
    }

    static func label(_ meters: Float?) -> String {
        guard let meters else { return "No reading" }
        let inches = Int((meters * 39.3701).rounded())
        return String(format: "%d′ %d″  (%.2f m)", inches / 12, inches % 12, meters)
    }
}

/// Pick an iPad and enter the code it shows.
struct PadSheet: View {
    @ObservedObject var link: DepthLink
    let connected: () -> Void
    @Environment(\.dismiss) private var dismiss
    @AppStorage("padCode") private var code = ""
    @State private var choice: String?

    private var pad: String? { choice ?? link.pads.first.map(DepthLink.name) }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Connect an iPad").font(.title3.bold())
            if let problem = link.searchProblem {
                Text(problem).foregroundStyle(.orange)
            } else if link.pads.isEmpty {
                HStack { ProgressView().controlSize(.small); Text("Open DepthPad on the iPad…") }
            } else {
                Picker("iPad", selection: Binding(get: { pad ?? "" }, set: { choice = $0 })) {
                    ForEach(link.pads.map(DepthLink.name), id: \.self) { Text($0).tag($0) }
                }
                TextField("Code on the iPad", text: $code).font(.body.monospaced()).onSubmit(go)
            }
            HStack {
                Spacer()
                Button("Cancel", role: .cancel) { dismiss() }.keyboardShortcut(.cancelAction)
                Button("Connect", action: go).keyboardShortcut(.defaultAction).disabled(!ready)
            }
        }
        .padding(22).frame(width: 380)
        .onAppear { link.search() }
        .onDisappear { link.stopSearching() }
    }

    private var ready: Bool { pad != nil && !link.pads.isEmpty && Pairing.clean(code).count == Pairing.length }

    private func go() {
        guard ready, let target = link.pads.first(where: { DepthLink.name($0) == pad }) else { return }
        connected()
        link.connect(target.endpoint, code: Pairing.clean(code))
        dismiss()
    }
}
