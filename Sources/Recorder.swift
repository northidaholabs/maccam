import AVFoundation
import CoreImage

/// Writes camera frames to a movie, cropping each one to the current zoom.
/// All mutable state is confined to `queue`.
final class Recorder: NSObject {
    let queue = DispatchQueue(label: "maccam.frames")
    let videoOutput = AVCaptureVideoDataOutput()
    let audioOutput = AVCaptureAudioDataOutput()
    var onStart: (() -> Void)?
    var onFinish: ((URL, Error?) -> Void)?
    /// Called when the picture's size is first known or changes (an iPad being turned, for one).
    var onSize: ((CGSize) -> Void)?
    private var size = CGSize.zero

    private var zoom: CGFloat = 1
    private var url: URL?
    private var audioSettings: [String: Any]?
    // Attaching the microphone makes the camera switch clocks, and frame times jump. So with sound, the file
    // doesn't begin until the first sound has arrived (or a short wait has passed) and the times have settled.
    private var heardSound = false
    private var armed = Date.distantPast
    private var began = CMTime.invalid
    private var writer: AVAssetWriter?
    private var video: AVAssetWriterInput?
    private var audio: AVAssetWriterInput?
    private var adaptor: AVAssetWriterInputPixelBufferAdaptor?
    // No color management: pixel values pass through, so zooming never shifts color.
    private let context = CIContext(options: [.workingColorSpace: NSNull(), .cacheIntermediates: false])

    override init() {
        super.init()
        videoOutput.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        videoOutput.setSampleBufferDelegate(self, queue: queue)
        audioOutput.setSampleBufferDelegate(self, queue: queue)
    }

    static func cropRect(_ full: CGRect, zoom: CGFloat) -> CGRect {
        full.insetBy(dx: full.width * (1 - 1 / zoom) / 2, dy: full.height * (1 - 1 / zoom) / 2)
    }

    func setZoom(_ value: CGFloat) { queue.async { self.zoom = value } }

    private var wantsStill: ((Data?) -> Void)?
    private let stillContext = CIContext()

    /// Hands back the next video frame as a JPEG, cropped to the zoom. For sources that can't take a photo
    /// the usual way, such as a cabled iPad.
    func grabStill(_ done: @escaping (Data?) -> Void) {
        queue.async {
            self.wantsStill?(nil)
            self.wantsStill = done
            self.queue.asyncAfter(deadline: .now() + 2) {
                if let waiting = self.wantsStill { self.wantsStill = nil; waiting(nil) }
            }
        }
    }

    private func still(from frame: CVPixelBuffer) -> Data? {
        let source = CIImage(cvPixelBuffer: frame)
        let image = source.cropped(to: Self.cropRect(source.extent, zoom: zoom))
        return stillContext.jpegRepresentation(of: image, colorSpace: CGColorSpace(name: CGColorSpace.sRGB)!,
                                               options: [kCGImageDestinationLossyCompressionQuality as CIImageRepresentationOption: 0.92])
    }

    /// The file is created when the first frame arrives, because that gives the video size.
    func start(url: URL, audioSettings: [String: Any]?) {
        queue.async {
            self.url = url
            self.audioSettings = audioSettings
            self.heardSound = false
            self.armed = Date()
            self.queue.asyncAfter(deadline: .now() + 5) {
                if self.url == url, self.writer == nil { self.end(CocoaError(.featureUnsupported)) }
            }
        }
    }

    func stop() {
        queue.async {
            guard let writer = self.writer else { return self.end(CocoaError(.userCancelled)) }
            guard writer.status == .writing else { return self.end(writer.error ?? CocoaError(.fileWriteUnknown)) }
            self.video?.markAsFinished()
            self.audio?.markAsFinished()
            self.video = nil
            self.audio = nil
            writer.finishWriting {
                self.queue.async { self.end(writer.status == .completed ? nil : writer.error ?? CocoaError(.fileWriteUnknown)) }
            }
        }
    }

    private func end(_ error: Error?) {
        guard let url else { return }
        self.url = nil
        writer = nil; video = nil; audio = nil; adaptor = nil
        onFinish?(url, error)
    }

    private func open(_ url: URL, firstFrame: CVPixelBuffer, at time: CMTime) throws {
        let width = CVPixelBufferGetWidth(firstFrame), height = CVPixelBufferGetHeight(firstFrame)
        let writer = try AVAssetWriter(url: url, fileType: .mov)
        let video = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264, AVVideoWidthKey: width, AVVideoHeightKey: height])
        video.expectsMediaDataInRealTime = true
        writer.add(video)
        adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: video, sourcePixelBufferAttributes: [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey as String: width, kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferIOSurfacePropertiesKey as String: [String: Any]()])
        if let audioSettings {
            let input = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
            input.expectsMediaDataInRealTime = true
            if writer.canAdd(input) { writer.add(input); audio = input }
        }
        guard writer.startWriting() else { throw writer.error ?? CocoaError(.fileWriteUnknown) }
        writer.startSession(atSourceTime: time)
        began = time
        self.writer = writer
        self.video = video
        onStart?()
    }

    func write(frame: CVPixelBuffer, at time: CMTime) {
        guard let url else { return }
        if writer == nil {
            if audioSettings != nil, !heardSound, Date().timeIntervalSince(armed) < 1.5 { return }
            do { try open(url, firstFrame: frame, at: time) } catch { return end(error) }
        }
        if let writer, writer.status == .failed { return end(writer.error ?? CocoaError(.fileWriteUnknown)) }
        guard let video, let adaptor, video.isReadyForMoreMediaData else { return }
        if let output = zoomed(frame, pool: adaptor.pixelBufferPool) { adaptor.append(output, withPresentationTime: time) }
    }

    private func zoomed(_ frame: CVPixelBuffer, pool: CVPixelBufferPool?) -> CVPixelBuffer? {
        guard zoom > 1 else { return frame }
        var output: CVPixelBuffer?
        guard let pool, CVPixelBufferPoolCreatePixelBuffer(nil, pool, &output) == kCVReturnSuccess, let output else { return nil }
        CVBufferPropagateAttachments(frame, output)
        let size = CGRect(x: 0, y: 0, width: CVPixelBufferGetWidth(output), height: CVPixelBufferGetHeight(output))
        let source = CIImage(cvPixelBuffer: frame)
        let crop = Self.cropRect(source.extent, zoom: zoom)
        let image = source.clampedToExtent()
            .transformed(by: CGAffineTransform(translationX: -crop.minX, y: -crop.minY)
                .concatenating(CGAffineTransform(scaleX: size.width / crop.width, y: size.height / crop.height)))
        context.render(image, to: output, bounds: size, colorSpace: nil)
        return output
    }
}

extension Recorder: AVCaptureVideoDataOutputSampleBufferDelegate, AVCaptureAudioDataOutputSampleBufferDelegate {
    func captureOutput(_ output: AVCaptureOutput, didOutput sample: CMSampleBuffer, from connection: AVCaptureConnection) {
        if output === videoOutput {
            guard let frame = CMSampleBufferGetImageBuffer(sample) else { return }
            let now = CGSize(width: CVPixelBufferGetWidth(frame), height: CVPixelBufferGetHeight(frame))
            if now != size, now.width > 0, now.height > 0 { size = now; onSize?(now) }
            if let done = wantsStill { wantsStill = nil; done(still(from: frame)) }
            write(frame: frame, at: CMSampleBufferGetPresentationTimeStamp(sample))
        } else if url != nil {
            heardSound = true
            guard let audio, writer?.status == .writing, audio.isReadyForMoreMediaData,
                  CMSampleBufferGetPresentationTimeStamp(sample) >= began else { return }
            audio.append(sample)
        }
    }
}
