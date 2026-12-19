import AVFoundation
import SwiftUI

@main
struct MacCamApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var delegate

    var body: some Scene {
        Window("MacCam", id: "main") {
            ContentView(camera: delegate.camera, link: delegate.link, web: delegate.web)
        }
        .defaultSize(width: 960, height: 600)
        .commands {
            CommandGroup(replacing: .newItem) {
                Button("Connect iPad with Depth…") {
                    if !delegate.camera.isRecording, !delegate.camera.isBusy { delegate.link.choosing = true }
                }
                .keyboardShortcut("i")
                Button("Connect iPad over Wi-Fi…") {
                    guard !delegate.camera.isRecording, !delegate.camera.isBusy else { return }
                    delegate.link.disconnect(); delegate.camera.setPaused(true); delegate.web.start()
                }
                .keyboardShortcut("i", modifiers: [.command, .shift])
                Divider()
                BaseMenu(walk: delegate.link.walk, camera: delegate.camera)
            }
            CommandMenu("Camera") { CameraMenu(camera: delegate.camera, link: delegate.link, web: delegate.web) }
        }
    }
}

final class AppDelegate: NSObject, NSApplicationDelegate {
    let camera = Camera()
    let link = DepthLink()
    let web = WebCam()

    override init() {
        super.init()
        link.walk.newFolder = { try Camera.newFile("Walk", nil) }
        link.walk.restoreBase()
        link.onReturn = { [camera, web] in web.stop(); camera.setPaused(true) }
        link.mayReturn = { [camera] in !camera.isRecording && !camera.isBusy }
        link.resume()
        link.walk.finished = { [camera] result in
            switch result {
            case .success(let map): camera.lastFile = map; camera.message = nil
            case .failure(let error): camera.message = error.localizedDescription
            }
        }
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ app: NSApplication) -> Bool { true }

    /// Finish writing a recording before quitting so the file isn't lost.
    func applicationShouldTerminate(_ app: NSApplication) -> NSApplication.TerminateReply {
        if link.walk.isRunning {
            link.walk.finish { app.reply(toApplicationShouldTerminate: true) }
            return .terminateLater
        }
        guard camera.isRecording else { return .terminateNow }
        camera.onRecordingFinished = { app.reply(toApplicationShouldTerminate: true) }
        camera.toggleRecording()
        return .terminateLater
    }
}

struct ContentView: View {
    @ObservedObject var camera: Camera
    @ObservedObject var link: DepthLink
    @ObservedObject var web: WebCam
    @AppStorage("mirror") private var mirror = true
    @State private var flash = false
    @State private var pinchStart: CGFloat?
    @State private var showDepth = true
    @State private var thumb: NSImage?

    private var usingPad: Bool { link.state != .off }
    private var usingWeb: Bool { !usingPad && web.state != .off }
    private var usingMac: Bool { !usingPad && !usingWeb }

    var body: some View {
        ZStack {
            Color.black
            if usingPad {
                DepthView(link: link, showDepth: $showDepth) { link.choosing = true }
            } else if usingWeb {
                WebView(web: web)
            } else {
                macCamera
            }
            Color.white.opacity(flash ? 0.8 : 0).allowsHitTesting(false)
            VStack {
                if let start = camera.recordingStart { RecordingClock(start: start) }
                if usingPad { WalkStatus(walk: link.walk) }
                Spacer()
                if let message = camera.message {
                    Text(message).padding(.horizontal, 12).padding(.vertical, 6)
                        .background(.black.opacity(0.65), in: Capsule())
                }
                if usingWeb { if web.picture != nil { zoomBar }; controls } else if usingPad { controls } else if camera.activeID != nil { zoomBar; controls }
                else if camera.access == .denied { Button("Use an iPad instead…") { link.choosing = true } }
            }
            .padding(20)
        }
        .frame(minWidth: 560, minHeight: 360)
        .preferredColorScheme(.dark)
        .onAppear { camera.start() }
        .onReceive(NotificationCenter.default.publisher(for: .takePhoto)) { _ in snap() }
        .sheet(isPresented: $link.choosing) { PadSheet(link: link) { web.stop(); camera.setPaused(true) } }
    }

    @ViewBuilder private var macCamera: some View {
        switch camera.access {
        case .unknown: Text("Waiting for camera permission…").foregroundStyle(.secondary)
        case .denied: denied
        case .granted:
            if camera.activeID == nil {
                Text(camera.devices.isEmpty ? "No camera found" : "Starting camera…").foregroundStyle(.secondary)
            } else {
                Preview(session: camera.session, mirror: mirror, deviceID: camera.activeID,
                        zoom: camera.zoom, aspect: camera.aspect)
                    .gesture(MagnifyGesture()
                        .onChanged { pinch in
                            let start = pinchStart ?? camera.zoom
                            pinchStart = start
                            camera.setZoom(start * pinch.magnification)
                        }
                        .onEnded { _ in pinchStart = nil })
            }
        }
    }

    /// One zoom for whichever picture is showing.
    private var zoomNow: CGFloat { usingWeb ? web.zoom : camera.zoom }
    private func setZoom(_ value: CGFloat) {
        if usingWeb { web.zoom = min(max(value, 1), WebCam.maxZoom) } else { camera.setZoom(value) }
    }

    private var zoomBar: some View {
        HStack(spacing: 10) {
            zoomKey("minus", "Zoom out (−)", "-") { setZoom(zoomNow - 0.5) }
            Slider(value: Binding(get: { zoomNow }, set: setZoom), in: 1...Camera.maxZoom)
                .controlSize(.small).frame(width: 150).accessibilityLabel("Zoom")
            zoomKey("plus", "Zoom in (+)", "=") { setZoom(zoomNow + 0.5) }
            Button(String(format: "%.1f×", zoomNow)) { setZoom(1) }
                .monospacedDigit().frame(width: 38)
                .keyboardShortcut("0", modifiers: []).help("Reset zoom (0)")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 14).padding(.vertical, 7)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private func zoomKey(_ icon: String, _ label: String, _ key: KeyEquivalent, action: @escaping () -> Void) -> some View {
        Button(action: action) { Image(systemName: icon).frame(width: 18, height: 18).contentShape(Rectangle()) }
            .keyboardShortcut(key, modifiers: []).help(label).accessibilityLabel(label)
    }

    private var controls: some View {
        HStack(spacing: 18) {
            Button(action: openLast) {
                if let thumb {
                    Image(nsImage: thumb).resizable().scaledToFill()
                        .frame(width: 44, height: 44).clipShape(RoundedRectangle(cornerRadius: 8))
                } else {
                    Image(systemName: camera.lastFile == nil ? "folder" : "film").font(.title2).frame(width: 44, height: 44)
                }
            }
            .help("Show saved photos and videos").accessibilityLabel("Show saved photos and videos")
            .task(id: camera.lastFile) {  // made once per saved file, not on every frame
                let url = camera.lastFile
                let small = await Task.detached { url.flatMap(smallPicture) }.value
                thumb = small.map { NSImage(cgImage: $0, size: NSSize(width: $0.width, height: $0.height)) }
            }

            Button(action: snap) {
                Circle().fill(.white).frame(width: 52, height: 52)
                    .padding(4).overlay(Circle().stroke(.white, lineWidth: 2))
            }
            .keyboardShortcut(.space, modifiers: [])
            .help("Take photo (Space)").accessibilityLabel("Take photo")

            if usingPad {
                Button { showDepth.toggle() } label: {
                    Image(systemName: showDepth ? "photo" : "square.3.layers.3d").font(.title2).frame(width: 44, height: 44)
                }
                .keyboardShortcut("d", modifiers: [])
                .help(showDepth ? "Show picture (D)" : "Show depth (D)").accessibilityLabel(showDepth ? "Show picture" : "Show depth")
                WalkButton(walk: link.walk).disabled(link.state != .live)
            } else if usingMac { Button(action: camera.toggleRecording) {
                RoundedRectangle(cornerRadius: camera.isRecording ? 5 : 18).fill(.red)
                    .frame(width: camera.isRecording ? 24 : 36, height: camera.isRecording ? 24 : 36)
                    .frame(width: 44, height: 44)
            }
            .keyboardShortcut("r", modifiers: [])
            .disabled(camera.isBusy)
            .help(camera.isRecording ? "Stop recording (R)" : "Record video (R)")
            .accessibilityLabel(camera.isRecording ? "Stop recording" : "Record video") }

            Menu {
                Picker("Camera", selection: Binding(
                    get: { usingMac ? camera.activeID ?? "" : "" },
                    set: { id in
                        link.disconnect()  // also stops MacCam going back to the iPad by itself
                        if !usingMac { web.stop(); camera.setPaused(false) }
                        camera.select(id)
                    })) {
                    ForEach(camera.devices, id: \.uniqueID) { Text($0.localizedName).tag($0.uniqueID) }
                }
                .pickerStyle(.inline).disabled(camera.isRecording || camera.isBusy)
                Button("iPad with depth…") { link.choosing = true }.disabled(camera.isRecording || camera.isBusy)
                Button("iPad over Wi-Fi…") { link.disconnect(); camera.setPaused(true); web.start() }
                    .disabled(camera.isRecording || camera.isBusy)
                Toggle("Mirror preview", isOn: $mirror).disabled(!usingMac)
            } label: {
                Image(systemName: "ellipsis.circle").font(.title2)
            }
            .menuStyle(.button).menuIndicator(.hidden).frame(width: 44, height: 44)
            .help("Camera and options").accessibilityLabel("Camera and options")
        }
        .buttonStyle(.plain)
        .padding(.horizontal, 20).padding(.vertical, 10)
        .background(.ultraThinMaterial, in: Capsule())
    }

    private var denied: some View {
        VStack(spacing: 12) {
            Text("MacCam needs permission to use the camera.")
            Button("Open Privacy Settings") {
                NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Camera")!)
            }
            Text("Turn MacCam on there, then reopen the app.").font(.callout).foregroundStyle(.secondary)
        }
    }

    private func snap() {
        if usingPad {
            guard let shot = link.shot else { return }
            camera.save(shot)
        } else if usingWeb {
            guard web.state == .live, let jpeg = web.jpeg else { return }
            camera.savePhoto(jpeg)
        } else { camera.takePhoto() }
        flash = true
        withAnimation(.easeOut(duration: 0.35)) { flash = false }
    }

    private func openLast() {
        if let url = camera.lastFile, FileManager.default.fileExists(atPath: url.path) {
            NSWorkspace.shared.activateFileViewerSelecting([url])
        } else {
            try? FileManager.default.createDirectory(at: Camera.folder, withIntermediateDirectories: true)
            NSWorkspace.shared.open(Camera.folder)
        }
    }
}

struct RecordingClock: View {
    let start: Date
    var body: some View {
        TimelineView(.periodic(from: start, by: 1)) { context in
            let s = max(0, Int(context.date.timeIntervalSince(start)))
            Label(String(format: "%d:%02d", s / 60, s % 60), systemImage: "record.circle")
                .monospacedDigit().padding(.horizontal, 12).padding(.vertical, 6)
                .background(.red.opacity(0.85), in: Capsule())
        }
    }
}

struct Preview: NSViewRepresentable {
    let session: AVCaptureSession
    let mirror: Bool
    let deviceID: String?  // a new camera means a new connection, so mirroring is reapplied

    let zoom: CGFloat
    let aspect: CGSize

    /// `frameLayer` is the picture's exact outline and clips the enlarged preview,
    /// so what's visible is what gets saved.
    final class LayerView: NSView {
        let preview: AVCaptureVideoPreviewLayer
        let frameLayer = CALayer()
        var zoom: CGFloat = 1
        var aspect = CGSize(width: 16, height: 9)

        init(session: AVCaptureSession) {
            preview = AVCaptureVideoPreviewLayer(session: session)
            super.init(frame: .zero)
            preview.videoGravity = .resizeAspect
            frameLayer.masksToBounds = true
            frameLayer.addSublayer(preview)
            wantsLayer = true
            layer?.addSublayer(frameLayer)
        }
        required init?(coder: NSCoder) { fatalError() }

        override func layout() { super.layout(); place() }

        func place() {
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            let shape = aspect.width > 0 && aspect.height > 0 ? aspect : CGSize(width: 16, height: 9)
            frameLayer.frame = AVMakeRect(aspectRatio: shape, insideRect: bounds)
            let size = frameLayer.bounds.size
            preview.bounds = CGRect(origin: .zero, size: size)
            preview.position = CGPoint(x: size.width / 2, y: size.height / 2)
            preview.setAffineTransform(CGAffineTransform(scaleX: zoom, y: zoom))
            CATransaction.commit()
        }
    }

    func makeNSView(context: Context) -> LayerView { LayerView(session: session) }

    func updateNSView(_ view: LayerView, context: Context) {
        view.zoom = zoom
        view.aspect = aspect
        view.place()
        guard let connection = view.preview.connection, connection.isVideoMirroringSupported else { return }
        connection.automaticallyAdjustsVideoMirroring = false
        connection.isVideoMirrored = mirror
    }
}

/// A small version of a saved photo for the corner button. Nothing for a video.
private func smallPicture(_ url: URL) -> CGImage? {
    guard let source = CGImageSourceCreateWithURL(url as CFURL, nil) else { return nil }
    return CGImageSourceCreateThumbnailAtIndex(source, 0, [
        kCGImageSourceCreateThumbnailFromImageAlways: true, kCGImageSourceCreateThumbnailWithTransform: true,
        kCGImageSourceThumbnailMaxPixelSize: 176] as CFDictionary)
}

/// Choosing a tripod scan for walk-around scans to fill in.
struct BaseMenu: View {
    @ObservedObject var walk: Walk
    @ObservedObject var camera: Camera

    var body: some View {
        Button(walk.readingBase ? "Reading the Tripod Scan…" : "Fill In a Tripod Scan…") {
            let panel = NSOpenPanel()
            panel.message = "Choose a tripod scan saved as a PLY file. Walk-around scans will show what it missed and fill it in."
            panel.allowedContentTypes = [.init(filenameExtension: "ply") ?? .data]
            if panel.runModal() == .OK, let url = panel.url {
                camera.message = nil
                walk.useBase(url) { camera.message = $0 }
            }
        }
        .disabled(walk.readingBase || walk.start != nil)
        if let name = walk.baseName {
            Button("Stop Filling In “\(name)”") { walk.useBase(nil) }.disabled(walk.start != nil)
        }
    }
}

/// The cameras, in the menu bar as well as behind the options button.
struct CameraMenu: View {
    @ObservedObject var camera: Camera
    @ObservedObject var link: DepthLink
    @ObservedObject var web: WebCam

    var body: some View {
        Button("Take Photo") { NotificationCenter.default.post(name: .takePhoto, object: nil) }
        Divider()
        if camera.devices.isEmpty { Text("No camera found") }
        ForEach(camera.devices, id: \.uniqueID) { device in
            Button(device.localizedName) {
                link.disconnect(); web.stop(); camera.setPaused(false)
                camera.select(device.uniqueID)
            }
            .disabled(camera.isRecording || camera.isBusy)
        }
    }
}

extension Notification.Name { static let takePhoto = Notification.Name("maccam.takePhoto") }
