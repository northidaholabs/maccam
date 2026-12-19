import SwiftUI

/// Starts and finishes a walk-around scan. The same button is on the iPad, since that is what you are carrying.
struct WalkButton: View {
    @ObservedObject var walk: Walk

    var body: some View {
        let on = walk.start != nil
        Button(action: walk.toggle) {
            Group {
                if on { RoundedRectangle(cornerRadius: 5).fill(.red).frame(width: 24, height: 24) }
                else { Image(systemName: "figure.walk").font(.title2) }
            }
            .frame(width: 44, height: 44)
        }
        .keyboardShortcut("w", modifiers: [])
        .help(on ? "Finish walk-around (W)" : "Start walk-around (W)")
        .accessibilityLabel(on ? "Finish walk-around" : "Start walk-around")
    }
}

/// While a scan is on: how long, how much, a plan of it so far, and anything that needs doing.
struct WalkStatus: View {
    @ObservedObject var walk: Walk

    var body: some View {
        if let start = walk.start {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 8) {
                    TimelineView(.periodic(from: start, by: 1)) { context in
                        let s = max(0, Int(context.date.timeIntervalSince(start)))
                        let doing = walk.filled.map { "Shadows \(Int(($0 * 100).rounded(.down)))% filled" } ?? "\(walk.points.formatted()) points"
                        Label(String(format: "%d:%02d   %@", s / 60, s % 60, doing), systemImage: "figure.walk")
                            .monospacedDigit().padding(.horizontal, 12).padding(.vertical, 6)
                            .background(.red.opacity(0.85), in: Capsule())
                    }
                    if let hint = walk.hint {
                        Text(hint).padding(.horizontal, 12).padding(.vertical, 6).background(.orange.opacity(0.9), in: Capsule())
                    }
                }
                Spacer()
                if let map = walk.map {
                    Image(decorative: map, scale: 1).resizable().frame(width: 170, height: 170)
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                        .overlay(RoundedRectangle(cornerRadius: 12).stroke(.white.opacity(0.4)))
                        .accessibilityLabel("The scan so far, seen from above")
                }
            }
        }
    }
}
