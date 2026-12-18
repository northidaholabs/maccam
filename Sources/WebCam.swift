import AppKit
import CoreImage
import Network
import Security

/// Shows an iPad's (or any phone's) camera without installing anything on it:
/// MacCam serves a small page, Safari on the iPad opens it and sends pictures back.
/// The link carries a random key, and the connection is encrypted with a certificate made on this Mac.
final class WebCam: ObservableObject {
    enum State: Equatable { case off, waiting, live, stalled, failed(String) }

    @Published private(set) var state: State = .off
    @Published private(set) var picture: CGImage?
    @Published private(set) var link: String?
    @Published private(set) var code: NSImage?

    /// How far in the picture is zoomed. The iPad's own camera zooms as far as it can; the Mac crops the rest.
    @Published var zoom: CGFloat = 1 { didSet { let z = zoom; queue.async { self.wanted = z } } }
    static let maxZoom: CGFloat = 5
    private var wanted: CGFloat = 1  // `queue` only

    private(set) var jpeg: Data?  // main thread; the newest picture as shown
    private var listener: NWListener?
    private var session = 0  // main thread; goes up on every start and stop, so late callbacks from an old one are ignored
    private var key = ""  // `queue` only; empty while off, so nothing is answered
    private var open: [ObjectIdentifier: NWConnection] = [:]  // `queue` only
    private static let maxConnections = 8
    private var lastFrame = Date.distantPast
    private var watchdog: Timer?
    private let queue = DispatchQueue(label: "maccam.web")
    static let port: UInt16 = 8443
    private static let maxBody = 8 << 20

    func start() {
        stop()
        state = .waiting
        guard let address = Self.address() else { state = .failed("This Mac isn't on Wi-Fi."); return }
        let id = session, key = Self.randomKey()
        queue.async {
            self.key = key
            do {
                let identity = try Self.identity(for: address)
                let tls = NWProtocolTLS.Options()
                sec_protocol_options_set_min_tls_protocol_version(tls.securityProtocolOptions, .TLSv12)
                guard let local = sec_identity_create(identity) else { throw Problem("Couldn't use the certificate.") }
                sec_protocol_options_set_local_identity(tls.securityProtocolOptions, local)
                let parameters = NWParameters(tls: tls)
                parameters.allowLocalEndpointReuse = true
                let listener = try NWListener(using: parameters, on: NWEndpoint.Port(rawValue: Self.port)!)
                listener.newConnectionHandler = { [weak self] connection in
                    guard let self, self.open.count < Self.maxConnections else { connection.cancel(); return }
                    let name = ObjectIdentifier(connection)
                    self.open[name] = connection
                    connection.stateUpdateHandler = { [weak self] change in
                        switch change {
                        case .failed, .cancelled: self?.open[name] = nil
                        default: break
                        }
                    }
                    connection.start(queue: self.queue)
                    self.read(connection, Data())
                }
                listener.stateUpdateHandler = { [weak self] update in
                    if case .failed(let error) = update {
                        DispatchQueue.main.async {
                            guard let self, self.session == id else { return }
                            self.fail("Couldn't open the link: \(error.localizedDescription)")
                        }
                    }
                }
                listener.start(queue: self.queue)
                DispatchQueue.main.async {
                    guard self.session == id else { listener.cancel(); return }
                    self.listener = listener
                    let link = "https://\(address):\(Self.port)/\(key)"
                    self.link = link
                    self.code = Self.qr(link)
                    self.watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
                        guard let self, self.state == .live, Date().timeIntervalSince(self.lastFrame) > 3 else { return }
                        self.state = .stalled
                    }
                }
            } catch {
                let text = (error as? Problem)?.text ?? error.localizedDescription
                DispatchQueue.main.async { if self.session == id { self.fail(text) } }
            }
        }
    }

    func stop() {
        session += 1
        listener?.cancel(); listener = nil
        queue.async {  // the old link stops working and the iPad is told to stop sending
            self.key = ""
            self.open.values.forEach { $0.cancel() }
            self.open.removeAll()
        }
        watchdog?.invalidate(); watchdog = nil
        state = .off; picture = nil; jpeg = nil; link = nil; code = nil; zoom = 1
    }

    private func fail(_ reason: String) { stop(); state = .failed(reason) }

    // MARK: Requests

    /// Reads one request (headers, then the body the headers promise), answers it, and waits for the next.
    private func read(_ connection: NWConnection, _ far: Data) {
        if let end = far.range(of: Data("\r\n\r\n".utf8)) {
            let head = String(decoding: far[..<end.lowerBound], as: UTF8.self)
            let lines = head.components(separatedBy: "\r\n")
            let first = lines.first?.split(separator: " ") ?? []
            var length = 0, applied: CGFloat = 1
            for line in lines.dropFirst() {
                let parts = line.split(separator: ":", maxSplits: 1)
                guard parts.count == 2 else { continue }
                let value = parts[1].trimmingCharacters(in: .whitespaces)
                switch parts[0].lowercased() {
                case "content-length": length = Int(value) ?? -1
                case "x-zoom": if let z = Double(value), z.isFinite { applied = CGFloat(min(max(z, 1), 100)) }
                default: break
                }
            }
            guard first.count >= 2, length >= 0, length <= Self.maxBody else { connection.cancel(); return }
            let bodyStart = end.upperBound
            if far.count - bodyStart >= length {
                let body = far.subdata(in: bodyStart..<(bodyStart + length))
                let rest = far.subdata(in: (bodyStart + length)..<far.count)
                answer(connection, method: String(first[0]), path: String(first[1]), body: body, applied: applied) {
                    self.read(connection, rest)
                }
                return
            }
        } else if far.count > 16 << 10 { connection.cancel(); return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 1 << 18) { [weak self] data, _, _, error in
            guard let self, let data, !data.isEmpty, error == nil else { connection.cancel(); return }
            self.read(connection, far + data)
        }
    }

    private func answer(_ connection: NWConnection, method: String, path: String, body: Data, applied: CGFloat, then: @escaping () -> Void) {
        var status = "404 Not Found", type = "text/plain", payload = Data("Not found".utf8)
        let route = path.split(separator: "?").first.map(String.init) ?? ""
        if key.isEmpty {
        } else if method == "GET", route == "/\(key)" {
            status = "200 OK"; type = "text/html; charset=utf-8"; payload = Data(Self.page.utf8)
        } else if method == "POST", route == "/\(key)/frame" {
            status = "200 OK"; payload = Data(String(format: "%.2f", Double(wanted)).utf8)  // tells the iPad the zoom to use
            if let source = CGImageSourceCreateWithData(body as CFData, nil),
               var image = CGImageSourceCreateImageAtIndex(source, 0, nil) {
                var data = body
                let rest = wanted / applied  // what the iPad's camera didn't cover
                if rest > 1.01 {
                    let w = (CGFloat(image.width) / rest).rounded(), h = (CGFloat(image.height) / rest).rounded()
                    let box = CGRect(x: ((CGFloat(image.width) - w) / 2).rounded(), y: ((CGFloat(image.height) - h) / 2).rounded(),
                                     width: w, height: h)
                    if let cut = image.cropping(to: box), let packed = Self.jpegData(cut) { image = cut; data = packed }
                }
                DispatchQueue.main.async {
                    guard self.listener != nil else { return }
                    self.picture = image; self.jpeg = data; self.lastFrame = Date(); self.state = .live
                }
            }
        }
        let head = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(payload.count)\r\n"
            + "Cache-Control: no-store\r\nConnection: keep-alive\r\n\r\n"
        connection.send(content: Data(head.utf8) + payload, completion: .contentProcessed { error in
            if error == nil { then() } else { connection.cancel() }
        })
    }

    private static func jpegData(_ image: CGImage) -> Data? {
        let data = NSMutableData()
        guard let out = CGImageDestinationCreateWithData(data, "public.jpeg" as CFString, 1, nil) else { return nil }
        CGImageDestinationAddImage(out, image, [kCGImageDestinationLossyCompressionQuality: 0.9] as CFDictionary)
        return CGImageDestinationFinalize(out) ? data as Data : nil
    }

    // MARK: Set-up

    struct Problem: Error { let text: String; init(_ text: String) { self.text = text } }

    private static func randomKey() -> String {
        let letters = Array("abcdefghjkmnpqrstuvwxyz23456789")
        return String((0..<16).map { _ in letters[Int.random(in: 0..<letters.count)] })
    }

    /// This Mac's address on the local network (Wi-Fi first).
    static func address() -> String? {
        var found: [String: String] = [:]
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0 else { return nil }
        defer { freeifaddrs(list) }
        var item = list
        while let entry = item?.pointee {
            if let raw = entry.ifa_addr, raw.pointee.sa_family == UInt8(AF_INET), entry.ifa_flags & UInt32(IFF_LOOPBACK) == 0 {
                var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(raw, socklen_t(raw.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 {
                    found[String(cString: entry.ifa_name)] = String(cString: host)
                }
            }
            item = entry.ifa_next
        }
        let usable = found.filter { !$0.value.hasPrefix("169.254.") }
        return usable["en0"] ?? usable.sorted { $0.key < $1.key }.first(where: { $0.key.hasPrefix("en") })?.value
    }

    /// A certificate for this address, made once with the system's openssl and kept in Application Support.
    private static func identity(for address: String) throws -> SecIdentity {
        let folder = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("MacCam/web", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder.path)  // private key lives here
        let p12 = folder.appendingPathComponent("\(address).p12")
        let secret = "maccam"  // the file never leaves this Mac; the folder is private to the user
        // The certificate lasts a year; make a fresh one well before that.
        if let made = (try? FileManager.default.attributesOfItem(atPath: p12.path))?[.modificationDate] as? Date,
           Date().timeIntervalSince(made) > 300 * 86_400 {
            try? FileManager.default.removeItem(at: p12)
        }
        if !FileManager.default.fileExists(atPath: p12.path) {
            let config = folder.appendingPathComponent("cert.cnf"), keyFile = folder.appendingPathComponent("key.pem")
            let cert = folder.appendingPathComponent("cert.pem")
            defer { for file in [keyFile, config, cert] { try? FileManager.default.removeItem(at: file) } }
            try """
            [req]
            distinguished_name=dn
            x509_extensions=ext
            prompt=no
            [dn]
            CN=MacCam on this Mac
            [ext]
            subjectAltName=IP:\(address)
            basicConstraints=critical,CA:FALSE
            keyUsage=critical,digitalSignature,keyEncipherment
            extendedKeyUsage=serverAuth
            """.write(to: config, atomically: true, encoding: .utf8)
            try run(["req", "-x509", "-newkey", "rsa:2048", "-nodes", "-sha256", "-days", "365",
                     "-keyout", keyFile.path, "-out", cert.path, "-config", config.path])
            try run(["pkcs12", "-export", "-inkey", keyFile.path, "-in", cert.path, "-out", p12.path,
                     "-passout", "pass:\(secret)", "-name", "MacCam"])
            try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: p12.path)
        }
        var options: [String: Any] = [kSecImportExportPassphrase as String: secret]
        if #available(macOS 15.0, *) { options[kSecImportToMemoryOnly as String] = true }
        var items: CFArray?
        let status = SecPKCS12Import(try Data(contentsOf: p12) as CFData, options as CFDictionary, &items)
        guard status == errSecSuccess, let first = (items as? [[String: Any]])?.first,
              let identity = first[kSecImportItemIdentity as String] else {
            try? FileManager.default.removeItem(at: p12)
            throw Problem("Couldn't load the certificate (\(status)). Try again.")
        }
        return identity as! SecIdentity
    }

    private static func run(_ arguments: [String]) throws {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/openssl")
        task.arguments = arguments
        task.standardOutput = FileHandle.nullDevice
        task.standardError = FileHandle.nullDevice
        try task.run()
        task.waitUntilExit()
        if task.terminationStatus != 0 { throw Problem("Couldn't make a certificate for the link.") }
    }

    private static func qr(_ text: String) -> NSImage? {
        guard let filter = CIFilter(name: "CIQRCodeGenerator") else { return nil }
        filter.setValue(Data(text.utf8), forKey: "inputMessage")
        filter.setValue("M", forKey: "inputCorrectionLevel")
        guard let output = filter.outputImage?.transformed(by: CGAffineTransform(scaleX: 8, y: 8)) else { return nil }
        let rep = NSCIImageRep(ciImage: output)
        let image = NSImage(size: rep.size)
        image.addRepresentation(rep)
        return image
    }

    // MARK: The page the iPad opens

    /// `?test` sends a moving test pattern instead of the camera, for checking without a camera.
    static let page = """
    <!doctype html><html><head><meta charset="utf-8">
    <meta name="viewport" content="width=device-width,initial-scale=1,viewport-fit=cover">
    <title>MacCam</title>
    <style>
    html,body{margin:0;height:100%;background:#000;color:#fff;font:17px -apple-system,sans-serif}
    video{position:fixed;inset:0;width:100%;height:100%;object-fit:contain}
    #bar{position:fixed;left:0;right:0;bottom:0;padding:16px;display:flex;gap:12px;align-items:center;
      justify-content:center;background:linear-gradient(transparent,rgba(0,0,0,.7))}
    button{font:inherit;color:#fff;background:rgba(255,255,255,.2);border:0;border-radius:22px;padding:10px 18px}
    #say{opacity:.9}
    </style></head><body>
    <video id="v" playsinline muted autoplay></video>
    <div id="bar"><span id="say">Starting…</span><button id="flip" hidden>Other camera</button>
    <button id="go" hidden>Start camera</button></div>
    <script>
    const v=document.getElementById('v'),say=document.getElementById('say'),flip=document.getElementById('flip'),
      go=document.getElementById('go'),c=document.createElement('canvas'),x=c.getContext('2d');
    const test=location.search.includes('test');let facing='environment',stream=null,sent=0,running=false,applied=1,asked=0;
    async function startCam(){
      go.hidden=true;
      if(test){say.textContent='Sending a test pattern';return true}
      if(!navigator.mediaDevices){say.textContent='This browser will not share the camera here.';return false}
      try{
        if(stream)stream.getTracks().forEach(t=>t.stop());
        stream=await navigator.mediaDevices.getUserMedia({audio:false,
          video:{facingMode:{ideal:facing},width:{ideal:1920},height:{ideal:1080}}});
        applied=1;asked=0;v.srcObject=stream;await v.play();flip.hidden=false;say.textContent='Showing on your Mac';
        try{if(navigator.wakeLock)await navigator.wakeLock.request('screen')}catch(e){}
        return true;
      }catch(e){
        say.textContent=e.name==='NotAllowedError'?'Camera not allowed. Tap Start camera and choose Allow.':'Camera problem: '+e.message;
        go.hidden=false;return false;
      }
    }
    function draw(){
      if(test){c.width=1280;c.height=720;x.fillStyle='#234';x.fillRect(0,0,1280,720);
        x.fillStyle='#fc3';x.fillRect((sent*20)%1180,310,100,100);return true}
      if(!v.videoWidth)return false;
      c.width=v.videoWidth;c.height=v.videoHeight;x.drawImage(v,0,0);return true;
    }
    // Use the camera's own zoom as far as it goes; the Mac crops whatever is left.
    async function setZoom(want){
      if(want===asked)return;asked=want;
      const t=stream&&stream.getVideoTracks()[0];
      try{
        const z=t&&t.getCapabilities&&t.getCapabilities().zoom;
        if(!z||!(z.max>z.min))return;
        const base=Math.max(z.min,1e-3),value=Math.min(Math.max(want*base,z.min),z.max);
        await t.applyConstraints({advanced:[{zoom:value}]});
        await new Promise(r=>setTimeout(r,120));
        applied=value/base;
      }catch(e){}
    }
    async function loop(){
      if(running)return;running=true;let misses=0;
      for(;;){
        if(!draw()){await new Promise(r=>setTimeout(r,100));continue}
        const blob=await new Promise(r=>c.toBlob(r,'image/jpeg',0.82));
        try{
          const r=await fetch(location.pathname+'/frame',{method:'POST',body:blob,headers:{'X-Zoom':applied.toFixed(3)}});
          if(r.status===404){say.textContent='This link is old. Open the new one from your Mac.';
            if(stream)stream.getTracks().forEach(t=>t.stop());flip.hidden=true;break}
          const want=parseFloat(await r.text());if(want>=1&&!test)await setZoom(want);
          sent++;if(misses){misses=0;say.textContent=test?'Sending a test pattern':'Showing on your Mac'}
        }catch(e){
          if(++misses>3)say.textContent='Lost the Mac. Still trying…';
          if(misses>40){say.textContent='Lost the Mac. Open the link again when it is back.';
            if(stream)stream.getTracks().forEach(t=>t.stop());flip.hidden=true;break}
          await new Promise(r=>setTimeout(r,500));
        }
        await new Promise(r=>setTimeout(r,test?60:15));
      }
      running=false;
    }
    flip.onclick=async()=>{facing=facing==='environment'?'user':'environment';await startCam()};
    go.onclick=async()=>{if(await startCam())loop()};
    startCam().then(ok=>{if(ok)loop()});
    </script></body></html>
    """
}
