import AVFoundation
import AppKit
import CoreImage
import CoreMediaIO

/// Owns the capture session. Published state is main-thread only; session work runs on `queue`.
final class Camera: NSObject, ObservableObject {
    enum Access { case unknown, granted, denied }

    @Published var access: Access = .unknown
    @Published var devices: [AVCaptureDevice] = []
    @Published var activeID: String?
    /// True for a cabled iPad or iPhone, which shows its screen: never mirrored, or its text reads backwards.
    @Published private(set) var showsScreen = false
    @Published var isRecording = false
    @Published var isBusy = false
    @Published var recordingStart: Date?
    @Published var lastFile: URL?
    @Published var message: String?
    @Published private(set) var zoom: CGFloat = 1
    @Published private(set) var aspect = CGSize(width: 16, height: 9)
    static let maxZoom: CGFloat = 5

    let session = AVCaptureSession()
    private let queue = DispatchQueue(label: "maccam.session")
    private let photoOutput = AVCapturePhotoOutput()
    private let recorder = Recorder()
    private let photoContext = CIContext()
    private var photoZoom: [Int64: CGFloat] = [:]
    private var videoInput: AVCaptureDeviceInput?
    private var audioInput: AVCaptureDeviceInput?
    private var outputsAdded = false
    private var paused = false
    private var observers: [NSObjectProtocol] = []
    var onRecordingFinished: (() -> Void)?

    static let folder = FileManager.default.urls(for: .picturesDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("MacCam", isDirectory: true)

    // MARK: Start-up

    func start() {
        guard access == .unknown else { return }
        recorder.onStart = { [weak self] in
            DispatchQueue.main.async { self?.isBusy = false; self?.isRecording = true; self?.recordingStart = Date() }
        }
        recorder.onFinish = { [weak self] url, error in self?.recordingEnded(url, error) }
        recorder.onSize = { [weak self] size in DispatchQueue.main.async { self?.aspect = size } }
        AVCaptureDevice.requestAccess(for: .video) { ok in
            DispatchQueue.main.async {
                self.access = ok ? .granted : .denied
                if ok { Self.allowCabledScreens(); self.watchDevices(); self.refreshDevices() }
            }
        }
    }

    /// Lets a cabled iPad or iPhone appear as a video source (its screen).
    private static func allowCabledScreens() {
        var address = CMIOObjectPropertyAddress(
            mSelector: CMIOObjectPropertySelector(kCMIOHardwarePropertyAllowScreenCaptureDevices),
            mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
            mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
        var allow: UInt32 = 1
        CMIOObjectSetPropertyData(CMIOObjectID(kCMIOObjectSystemObject), &address, 0, nil,
                                  UInt32(MemoryLayout<UInt32>.size), &allow)
    }

    private func watchDevices() {
        for name in [AVCaptureDevice.wasConnectedNotification, AVCaptureDevice.wasDisconnectedNotification] {
            observers.append(NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) {
                [weak self] _ in self?.refreshDevices()
            })
        }
        observers.append(NotificationCenter.default.addObserver(
            forName: AVCaptureSession.runtimeErrorNotification, object: session, queue: .main) { [weak self] note in
                let error = note.userInfo?[AVCaptureSessionErrorKey] as? Error
                self?.message = "Camera error: \(error?.localizedDescription ?? "unknown")"
            })
    }

    private func refreshDevices() {
        devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInWideAngleCamera, .external, .continuityCamera],
            mediaType: .video, position: .unspecified).devices
        // A cabled iPad or iPhone shows its screen as a combined picture-and-sound source.
        devices += AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external], mediaType: .muxed, position: .unspecified).devices
            .filter { d in !devices.contains(where: { $0.uniqueID == d.uniqueID }) }
        if let id = activeID, devices.contains(where: { $0.uniqueID == id }) { return }
        // Unplugged mid-recording: save what we have; finishing calls back here to pick another camera.
        if isRecording { if !isBusy { toggleRecording() }; return }
        // Prefer the Mac's own camera over a nearby iPhone.
        if let pick = devices.first(where: { $0.deviceType == .builtInWideAngleCamera }) ?? devices.first {
            select(pick.uniqueID)
        } else {
            activeID = nil
        }
    }

    func select(_ id: String) {
        guard !isRecording, !isBusy, id != activeID, let device = devices.first(where: { $0.uniqueID == id }) else { return }
        queue.async {
            do {
                let input = try AVCaptureDeviceInput(device: device)
                self.session.beginConfiguration()
                if self.session.canSetSessionPreset(.high) { self.session.sessionPreset = .high }
                let previous = self.videoInput
                if let previous { self.session.removeInput(previous) }
                guard self.session.canAddInput(input) else {
                    if let previous, self.session.canAddInput(previous) { self.session.addInput(previous) }
                    self.session.commitConfiguration()
                    self.say("Can't use \(device.localizedName).")
                    return
                }
                self.session.addInput(input)
                self.videoInput = input
                if !self.outputsAdded {
                    for output in [self.photoOutput, self.recorder.videoOutput, self.recorder.audioOutput] as [AVCaptureOutput]
                    where self.session.canAddOutput(output) { self.session.addOutput(output) }
                    self.outputsAdded = true
                }
                self.session.commitConfiguration()
                if !self.session.isRunning, !self.paused { self.session.startRunning() }
                let size = CMVideoFormatDescriptionGetDimensions(device.activeFormat.formatDescription)
                DispatchQueue.main.async {
                    // A cabled iPad reports no size up front; the first frame gives it (see `onSize`).
                    if size.width > 0, size.height > 0 { self.aspect = CGSize(width: Int(size.width), height: Int(size.height)) }
                    self.activeID = id
                    self.showsScreen = device.hasMediaType(.muxed)
                    self.setZoom(1)
                }
            } catch {
                self.say("Can't open \(device.localizedName): \(error.localizedDescription)")
            }
        }
    }

    /// Turns the Mac's camera off while the iPad is in use.
    func setPaused(_ paused: Bool) {
        queue.async {
            self.paused = paused
            if paused { self.session.stopRunning() } else if self.videoInput != nil { self.session.startRunning() }
        }
    }

    // MARK: Depth

    func save(_ shot: DepthShot) {
        queue.async {
            do {
                let folder = try Self.newFile("Depth", nil)
                try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
                try shot.save(to: folder)
                DispatchQueue.main.async { self.lastFile = folder.appendingPathComponent("photo.jpg"); self.message = nil }
            } catch { self.say("Couldn't save the depth capture: \(error.localizedDescription)") }
        }
    }

    /// Saves a picture that arrived from the iPad's browser.
    func savePhoto(_ jpeg: Data) {
        queue.async {
            do {
                let url = try Self.newFile("Photo", "jpg")
                try jpeg.write(to: url)
                DispatchQueue.main.async { self.lastFile = url; self.message = nil }
            } catch { self.say("Couldn't save the photo: \(error.localizedDescription)") }
        }
    }

    // MARK: Zoom

    /// macOS has no camera zoom of its own, so this crops: preview, photos and videos all use this value.
    func setZoom(_ value: CGFloat) {
        zoom = min(max(value, 1), Self.maxZoom)
        recorder.setZoom(zoom)
    }

    // MARK: Photo

    func takePhoto() {
        guard activeID != nil else { return }
        let zoom = zoom
        queue.async {
            // A cabled iPad or iPhone can't take a photo the usual way, so save the next video frame instead.
            if self.videoInput?.device.hasMediaType(.muxed) == true {
                guard self.recorder.videoOutput.connection(with: .video)?.isActive == true else {
                    return self.say("The camera isn't ready yet.")
                }
                return self.recorder.grabStill { jpeg in
                    guard let jpeg else { return self.say("Couldn't take the photo. Is the iPad unlocked?") }
                    self.savePhoto(jpeg)
                }
            }
            guard self.photoOutput.connection(with: .video)?.isActive == true else {
                return self.say("The camera isn't ready yet.")
            }
            let settings = AVCapturePhotoSettings(format: [AVVideoCodecKey: AVVideoCodecType.jpeg])
            self.photoZoom[settings.uniqueID] = zoom
            self.photoOutput.capturePhoto(with: settings, delegate: self)
        }
    }

    // MARK: Video

    func toggleRecording() {
        guard !isBusy else { return }
        if isRecording { isBusy = true; recorder.stop(); return }
        guard activeID != nil else { return }
        isBusy = true
        AVCaptureDevice.requestAccess(for: .audio) { micOK in
            self.queue.async { self.beginRecording(withSound: micOK) }
        }
    }

    private func beginRecording(withSound: Bool) {
        if withSound, let mic = AVCaptureDevice.default(for: .audio),
           let input = try? AVCaptureDeviceInput(device: mic), session.canAddInput(input) {
            session.beginConfiguration()
            session.addInput(input)
            session.commitConfiguration()
            audioInput = input
        }
        if audioInput == nil { say("Recording without sound: no microphone access.") }
        do {
            guard recorder.videoOutput.connection(with: .video)?.isActive == true else {
                throw CocoaError(.featureUnsupported)
            }
            // The recommended settings can come back empty right after the microphone is attached.
            let sound: [String: Any]? = audioInput == nil ? nil
                : recorder.audioOutput.recommendedAudioSettingsForAssetWriter(writingTo: .mov)
                    ?? [AVFormatIDKey: kAudioFormatMPEG4AAC, AVSampleRateKey: 48_000,
                        AVNumberOfChannelsKey: 1, AVEncoderBitRateKey: 128_000]
            recorder.start(url: try Self.newFile("Video", "mov"), audioSettings: sound)
        } catch {
            dropMic()
            say("Couldn't start recording: \(error.localizedDescription)")
            DispatchQueue.main.async { self.isBusy = false }
        }
    }

    /// The mic is attached only while recording, so its indicator stays off otherwise.
    private func dropMic() {
        if let audioInput { session.removeInput(audioInput) }
        audioInput = nil
    }

    private func recordingEnded(_ url: URL, _ error: Error?) {
        queue.async { self.dropMic() }
        DispatchQueue.main.async {
            self.isBusy = false
            self.isRecording = false
            self.recordingStart = nil
            if let error { self.message = "Recording failed: \(error.localizedDescription)" }
            else { self.lastFile = url; self.message = nil }
            self.refreshDevices()
            self.onRecordingFinished?()
        }
    }

    // MARK: Helpers

    private func crop(_ jpeg: Data, zoom: CGFloat) throws -> Data {
        guard let image = CIImage(data: jpeg, options: [.applyOrientationProperty: true]),
              let space = image.colorSpace ?? CGColorSpace(name: CGColorSpace.sRGB),
              let data = photoContext.jpegRepresentation(
                of: image.cropped(to: Recorder.cropRect(image.extent, zoom: zoom).integral), colorSpace: space,
                options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92])
        else { throw CocoaError(.fileWriteUnknown) }
        return data
    }

    private func say(_ text: String) { DispatchQueue.main.async { self.message = text } }

    private static func newFile(_ kind: String, _ ext: String?) throws -> URL {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let format = DateFormatter()
        format.locale = Locale(identifier: "en_US_POSIX")
        format.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let base = "\(kind) \(format.string(from: Date()))"
        let suffix = ext.map { ".\($0)" } ?? ""
        var url = folder.appendingPathComponent(base + suffix)
        var n = 2
        while FileManager.default.fileExists(atPath: url.path) {
            url = folder.appendingPathComponent("\(base) (\(n))\(suffix)")
            n += 1
        }
        return url
    }
}

extension Camera: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput, didFinishProcessingPhoto photo: AVCapturePhoto, error: Error?) {
        queue.async {
            let zoom = self.photoZoom.removeValue(forKey: photo.resolvedSettings.uniqueID) ?? 1
            do {
                if let error { throw error }
                guard var data = photo.fileDataRepresentation() else { throw CocoaError(.fileWriteUnknown) }
                if zoom > 1 { data = try self.crop(data, zoom: zoom) }
                let url = try Self.newFile("Photo", "jpg")
                try data.write(to: url, options: .atomic)
                DispatchQueue.main.async { self.lastFile = url; self.message = nil }
            } catch {
                self.say("Couldn't save the photo: \(error.localizedDescription)")
            }
        }
    }
}
