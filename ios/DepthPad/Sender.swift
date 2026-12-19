import Foundation
import Network
import ImageIO
import UIKit

/// Waits for a Mac with the right code, then sends it frames.
final class Sender: ObservableObject {
    @Published private(set) var code: String
    @Published private(set) var connected = false
    @Published private(set) var problem: String?
    /// Whether the Mac is building a walk-around scan, as it last said.
    @Published private(set) var walking = false
    /// With a tripod scan in use on the Mac: how the filling is going and where its shadows are still open.
    @Published private(set) var shadows: ShadowNote?
    /// What the Mac is working from and how the last scan ended.
    @Published private(set) var status: PadStatus?  // nil until the Mac says (an older MacCam never does)
    /// The Mac's map of the scan so far, while one is on.
    @Published private(set) var map: UIImage?

    private let queue = DispatchQueue(label: "depthpad.sender")
    private var listener: NWListener?
    private var active: NWConnection?
    private var pending: [ObjectIdentifier: NWConnection] = [:]
    private var unacknowledged = 0
    private var lastSent = Date.distantPast
    private var ask = 0
    private var inbox = Data()  // answers from the Mac not yet read through

    init() {
        var saved = UserDefaults.standard.string(forKey: "code") ?? ""
        #if targetEnvironment(simulator)
        saved = ProcessInfo.processInfo.environment["DEPTHPAD_CODE"].map(Pairing.clean) ?? saved
        #endif
        if saved.count != Pairing.length { saved = Pairing.newCode() }
        UserDefaults.standard.set(saved, forKey: "code")
        code = saved
    }

    func start() {
        let code = code, name = UIDevice.current.name
        queue.async { [self] in
            guard listener == nil else { return }
            do {
                let listener = try NWListener(using: Pairing.parameters(code: code))
                listener.service = .init(name: name, type: Wire.service)
                listener.newConnectionHandler = { [weak self] in self?.accept($0) }
                listener.stateUpdateHandler = { [weak self] state in
                    switch state {
                    case .ready: self?.show(nil)
                    case .waiting, .failed:
                        self?.show("Can't be found by the Mac. Check that Wi-Fi is on and Local Network is allowed in Settings.")
                        if case .failed = state { self?.listener = nil }
                    default: break
                    }
                }
                listener.start(queue: self.queue)
                self.listener = listener
            } catch { self.show(error.localizedDescription) }
        }
    }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
            self.pending.values.forEach { $0.cancel() }
            self.pending = [:]
            self.active?.cancel()
            self.drop()
        }
    }

    func resetCode() {
        stop()
        code = Pairing.newCode()
        UserDefaults.standard.set(code, forKey: "code")
        start()
    }

    /// Calls `make` only when a Mac is ready for another frame, so slow links skip frames instead of lagging.
    func offer(_ make: () throws -> DepthFrame) {
        let ask = queue.sync { () -> Int? in
            guard active != nil, unacknowledged < 2, Date().timeIntervalSince(lastSent) > 1 / 16 else { return nil }
            lastSent = Date()
            return self.ask
        }
        guard let ask, var frame = try? make() else { return }
        frame.header.ask = ask
        frame.header.speaks = 3
        guard let data = try? Wire.encode(frame) else { return }
        queue.async {
            guard let active = self.active else { return }
            self.unacknowledged += 1
            active.send(content: data, completion: .contentProcessed { _ in })
        }
    }

    /// Asks the Mac to start a walk-around scan, or to finish the one that is on.
    func askWalk() { queue.async { self.ask += 1 } }

    private func accept(_ connection: NWConnection) {
        guard pending.count < 4 else { return connection.cancel() }
        let id = ObjectIdentifier(connection)
        pending[id] = connection
        connection.stateUpdateHandler = { [weak self, weak connection] state in
            guard let self, let connection else { return }
            switch state {
            case .ready:  // the code has been proven by now
                self.pending[id] = nil
                self.active?.cancel()
                self.active = connection
                self.unacknowledged = 0
                self.inbox = Data()
                DispatchQueue.main.async { self.walking = false; self.shadows = nil; self.status = nil; self.map = nil }  // nothing carries over from another Mac
                self.show(connected: true)
                self.readAcks(connection)
            case .failed, .cancelled, .waiting:
                self.pending[id] = nil
                if self.active === connection { self.drop() }
                if case .cancelled = state {} else { connection.cancel() }
            default: break
            }
        }
        connection.start(queue: queue)
        queue.asyncAfter(deadline: .now() + 10) { [weak self] in self?.pending.removeValue(forKey: id)?.cancel() }
    }

    private func readAcks(_ connection: NWConnection) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65536) { [weak self] data, _, done, error in
            guard let self, self.active === connection else { return }
            self.inbox.append(data ?? Data())
            guard self.read() else { connection.cancel(); self.drop(); return }
            if done || error != nil { connection.cancel(); self.drop() } else { self.readAcks(connection) }
        }
    }

    /// Works through what the Mac has sent: one byte per frame it took, and now and then a shadow note.
    /// False if it sent something that makes no sense.
    private func read() -> Bool {
        var walking: Bool?, note: ShadowNote?, status: PadStatus?, map: UIImage??
        while let first = inbox.first {
            if first == Wire.note || first == Wire.status || first == Wire.map {
                guard inbox.count >= 5 else { break }
                let length = inbox.dropFirst().prefix(4).reduce(0) { $0 << 8 | Int($1) }
                guard length <= Wire.noteLimit else { return false }
                guard inbox.count >= 5 + length else { break }
                let body = Data(inbox.dropFirst(5).prefix(length))
                switch first {
                case Wire.note:
                    guard let read = ShadowNote(body: body) else { return false }
                    note = read
                case Wire.status:
                    guard let read = try? JSONDecoder().decode(PadStatus.self, from: body) else { return false }
                    status = read
                default:
                    if body.isEmpty { map = .some(nil) } else if let image = Self.picture(body) { map = .some(image) } else { return false }
                }
                inbox = Data(inbox.dropFirst(5 + length))
            } else {
                guard first == Wire.idle || first == Wire.walking else { return false }
                unacknowledged = max(0, unacknowledged - 1)
                walking = first == Wire.walking
                inbox = Data(inbox.dropFirst())
            }
        }
        if walking != nil || note != nil || status != nil || map != nil {
            DispatchQueue.main.async {
                if let walking { self.walking = walking }
                if let note { self.shadows = note.state == .off ? nil : note }
                if let status { self.status = status }
                if let map { self.map = map }
            }
        }
        return true
    }

    /// A picture from the Mac, refused if it isn't one or claims to be bigger than a map ever is.
    private static func picture(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let about = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let wide = about[kCGImagePropertyPixelWidth] as? Int, let high = about[kCGImagePropertyPixelHeight] as? Int,
              wide > 0, high > 0, wide <= 2048, high <= 2048 else { return nil }
        return UIImage(data: data)
    }

    private func drop() { active = nil; unacknowledged = 0; inbox = Data(); show(connected: false) }
    private func show(connected: Bool) {
        DispatchQueue.main.async { self.connected = connected; if !connected { self.walking = false; self.shadows = nil; self.status = nil; self.map = nil } }
    }
    private func show(_ problem: String?) { DispatchQueue.main.async { self.problem = problem } }
}
