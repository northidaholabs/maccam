import SwiftUI

/// The iPad-over-Wi-Fi view: a code to scan until pictures arrive, then the picture.
struct WebView: View {
    @ObservedObject var web: WebCam

    var body: some View {
        switch web.state {
        case .failed(let reason):
            VStack(spacing: 12) { Text(reason); Button("Try again") { web.start() } }
        case .live, .stalled:
            if let picture = web.picture {
                Image(decorative: picture, scale: 1).resizable()
                    .aspectRatio(CGFloat(picture.width) / CGFloat(picture.height), contentMode: .fit)
                    .opacity(web.state == .stalled ? 0.4 : 1)
                    .overlay {
                        if web.state == .stalled {
                            Text("The iPad stopped sending. Bring Safari back to the front.")
                                .padding(.horizontal, 12).padding(.vertical, 6).background(.black.opacity(0.7), in: Capsule())
                        }
                    }
            }
        default:
            if let code = web.code, let link = web.link {
                VStack(spacing: 14) {
                    Image(nsImage: code).interpolation(.none).resizable().frame(width: 220, height: 220)
                        .padding(10).background(.white, in: RoundedRectangle(cornerRadius: 12))
                        .accessibilityLabel("Code to scan with the iPad")
                    Text("Point the iPad's Camera app at this code and tap the link.").font(.title3)
                    Text(link).font(.callout.monospaced()).textSelection(.enabled).foregroundStyle(.secondary)
                    Text("Safari will warn about the connection once. Tap Show Details, then visit the website.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                .padding(.bottom, 90)
            } else { ProgressView("Getting ready…") }
        }
    }
}
