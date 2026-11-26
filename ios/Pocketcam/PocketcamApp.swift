// Pocketcam: the iPhone camera and microphone for a Mac on the same Wi-Fi.
//
// One Start button runs both:
//   camera (back, ultra wide or front) -> H.264 -> UDP _pocketcam._udp -> Mac camera-bridge
//   microphone -> 16 bit 48 kHz mono   -> UDP _pocketmic._udp -> Mac mic-bridge
// The Mac is found through Bonjour. No account, no pairing, no Continuity.

import AVFoundation
import CoreImage
import Network
import SwiftUI
import VideoToolbox

@main
struct PocketcamApp: App {
    var body: some Scene { WindowGroup { ContentView() } }
}

// MARK: - Camera

final class CameraStreamer: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    enum Lens: String, CaseIterable { case back = "Back", ultraWide = "Ultra wide", front = "Front" }

    @Published var streaming = false
    @Published var connected = false
    @Published var lens: Lens = .back
    @Published var hasUltraWide = false
    @Published var hasFront = false
    @Published var bitrateMbps: Int = {
        let v = UserDefaults.standard.integer(forKey: "bitrateMbps")
        return v > 0 ? v : 10
    }()

    let session = AVCaptureSession()
    private var videoInput: AVCaptureDeviceInput?
    private var videoOutput: AVCaptureVideoDataOutput?
    private var compressor: VTCompressionSession?
    private var conn: NWConnection?
    private var browser: NWBrowser?
    private let queue = DispatchQueue(label: "pocketcam.camera")
    private var frameSeq: UInt32 = 0
    private var rotationObservation: NSKeyValueObservation?
    private var rotationCoordinator: Any?
    // Every frame leaves the phone as 1920x1080 landscape. Held upright, the picture
    // gets black bars at the sides, so the Mac side never has to change format.
    private let outW = 1920, outH = 1080
    private lazy var ciContext = CIContext(options: [.useSoftwareRenderer: false])
    private var pool: CVPixelBufferPool?

    override init() {
        super.init()
        hasUltraWide = AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back) != nil
        hasFront = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front) != nil
    }

    func start() {
        guard configureSession() else { return }
        discoverMac()
        queue.async { [weak self] in self?.session.startRunning() }
        streaming = true
    }

    func stop() {
        queue.async { [weak self] in self?.session.stopRunning() }
        if let c = compressor { VTCompressionSessionInvalidate(c); compressor = nil }
        conn?.cancel(); conn = nil
        browser?.cancel(); browser = nil
        streaming = false
        connected = false
    }

    func select(_ new: Lens) {
        let previous = lens
        DispatchQueue.main.async { self.lens = new } // remembered for the next Start too
        guard streaming, new != previous, let dev = device(for: new),
              let input = try? AVCaptureDeviceInput(device: dev) else { return }
        session.beginConfiguration()
        if let old = videoInput { session.removeInput(old) }
        if session.canAddInput(input) {
            session.addInput(input)
            videoInput = input
            tuneForMotion(dev)
        } else if let old = videoInput {
            session.addInput(old)
            DispatchQueue.main.async { self.lens = previous }
        }
        session.commitConfiguration()
        applyOrientation()
    }

    /// Two causes of a soft picture when you move, both can be switched off:
    /// in dim light iOS stretches the exposure to about 1/30 s (motion blur), so it is
    /// capped at 1/125 s and ISO makes up for it; and smooth autofocus is slow on
    /// purpose, which suits film and not a call. Focus prefers the near range.
    private func tuneForMotion(_ dev: AVCaptureDevice) {
        guard (try? dev.lockForConfiguration()) != nil else { return }
        defer { dev.unlockForConfiguration() }
        if dev.isSmoothAutoFocusSupported { dev.isSmoothAutoFocusEnabled = false }
        if dev.isFocusModeSupported(.continuousAutoFocus) { dev.focusMode = .continuousAutoFocus }
        if dev.isAutoFocusRangeRestrictionSupported { dev.autoFocusRangeRestriction = .near }
        if dev.isFocusPointOfInterestSupported { dev.focusPointOfInterest = CGPoint(x: 0.5, y: 0.5) }
        if dev.isExposurePointOfInterestSupported { dev.exposurePointOfInterest = CGPoint(x: 0.5, y: 0.5) }
        if dev.isExposureModeSupported(.continuousAutoExposure) { dev.exposureMode = .continuousAutoExposure }
        if dev.isLowLightBoostSupported { dev.automaticallyEnablesLowLightBoostWhenAvailable = false }
        let cap = CMTime(value: 1, timescale: 125)
        if CMTimeCompare(cap, dev.activeFormat.minExposureDuration) >= 0 { dev.activeMaxExposureDuration = cap }
    }

    private func device(for lens: Lens) -> AVCaptureDevice? {
        switch lens {
        case .back: return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .back)
        case .ultraWide: return AVCaptureDevice.default(.builtInUltraWideCamera, for: .video, position: .back)
        case .front: return AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: .front)
        }
    }

    private func configureSession() -> Bool {
        // Video only: leave the audio session to the microphone, or it gets cut off.
        session.automaticallyConfiguresApplicationAudioSession = false
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        session.outputs.forEach { session.removeOutput($0) }
        session.sessionPreset = .hd1920x1080
        guard let cam = device(for: lens) ?? AVCaptureDevice.default(for: .video),
              let input = try? AVCaptureDeviceInput(device: cam), session.canAddInput(input)
        else { session.commitConfiguration(); return false }
        session.addInput(input)
        videoInput = input
        tuneForMotion(cam)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: queue)
        guard session.canAddOutput(output) else { session.commitConfiguration(); return false }
        session.addOutput(output)
        videoOutput = output
        session.commitConfiguration()
        applyOrientation()
        setupCompressor(width: Int32(outW), height: Int32(outH))
        return true
    }

    /// The output follows how the phone is held, so the picture is always upright.
    private func applyOrientation() {
        guard let conn = videoOutput?.connection(with: .video) else { return }
        if conn.isVideoMirroringSupported {
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = false // the other side sees you the right way round
        }
        rotationObservation = nil
        if #available(iOS 17.0, *), let dev = videoInput?.device {
            let rc = AVCaptureDevice.RotationCoordinator(device: dev, previewLayer: nil)
            rotationCoordinator = rc
            setAngle(rc.videoRotationAngleForHorizonLevelCapture)
            rotationObservation = rc.observe(\.videoRotationAngleForHorizonLevelCapture, options: [.new]) { [weak self] c, _ in
                self?.setAngle(c.videoRotationAngleForHorizonLevelCapture)
            }
        } else if conn.isVideoOrientationSupported {
            conn.videoOrientation = .landscapeRight
        }
    }

    private func setAngle(_ angle: CGFloat) {
        guard let conn = videoOutput?.connection(with: .video) else { return }
        if #available(iOS 17.0, *), conn.isVideoRotationAngleSupported(angle) { conn.videoRotationAngle = angle }
    }

    private func letterbox(_ src: CVPixelBuffer) -> CVPixelBuffer? {
        if pool == nil {
            let attrs: [String: Any] = [
                kCVPixelBufferWidthKey as String: outW,
                kCVPixelBufferHeightKey as String: outH,
                kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                kCVPixelBufferIOSurfacePropertiesKey as String: [:],
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
        }
        guard let pool else { return nil }
        var dst: CVPixelBuffer?
        CVPixelBufferPoolCreatePixelBuffer(nil, pool, &dst)
        guard let dst else { return nil }
        let image = CIImage(cvPixelBuffer: src)
        let w = image.extent.width, h = image.extent.height
        guard w > 0, h > 0 else { return nil }
        let scale = min(CGFloat(outW) / w, CGFloat(outH) / h)
        let t = CGAffineTransform(scaleX: scale, y: scale)
            .concatenating(CGAffineTransform(translationX: (CGFloat(outW) - w * scale) / 2,
                                             y: (CGFloat(outH) - h * scale) / 2))
        let black = CIImage(color: .black).cropped(to: CGRect(x: 0, y: 0, width: outW, height: outH))
        ciContext.render(image.transformed(by: t).composited(over: black), to: dst)
        return dst
    }

    private func setupCompressor(width: Int32, height: Int32) {
        VTCompressionSessionCreate(
            allocator: nil, width: width, height: height, codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &compressor)
        guard let c = compressor else { return }
        VTSessionSetProperty(c, key: kVTCompressionPropertyKey_RealTime, value: kCFBooleanTrue)
        VTSessionSetProperty(c, key: kVTCompressionPropertyKey_ProfileLevel, value: kVTProfileLevel_H264_Baseline_AutoLevel)
        VTSessionSetProperty(c, key: kVTCompressionPropertyKey_AllowFrameReordering, value: kCFBooleanFalse)
        VTSessionSetProperty(c, key: kVTCompressionPropertyKey_MaxKeyFrameInterval, value: 30 as CFNumber)
        VTSessionSetProperty(c, key: kVTCompressionPropertyKey_AverageBitRate, value: bitrateMbps * 1_000_000 as CFNumber)
        VTCompressionSessionPrepareToEncodeFrames(c)
    }

    /// Quality is the bitrate. It can change while streaming.
    func setBitrate(_ mbps: Int) {
        DispatchQueue.main.async { self.bitrateMbps = mbps }
        UserDefaults.standard.set(mbps, forKey: "bitrateMbps")
        if let c = compressor {
            VTSessionSetProperty(c, key: kVTCompressionPropertyKey_AverageBitRate, value: mbps * 1_000_000 as CFNumber)
        }
    }

    func captureOutput(_: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from _: AVCaptureConnection) {
        guard let comp = compressor, let pixel = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        let frame = letterbox(pixel) ?? pixel
        let pts = CMSampleBufferGetPresentationTimeStamp(sampleBuffer)
        VTCompressionSessionEncodeFrame(
            comp, imageBuffer: frame, presentationTimeStamp: pts, duration: .invalid,
            frameProperties: nil, infoFlagsOut: nil) { [weak self] status, _, buf in
            if status == noErr, let buf { self?.send(buf) }
        }
    }

    /// Turns one encoded frame into Annex B, with SPS and PPS before every key frame.
    private func send(_ sample: CMSampleBuffer) {
        guard conn != nil else { return }
        let startCode: [UInt8] = [0, 0, 0, 1]
        var annexB = Data()
        var isKey = true
        if let atts = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[CFString: Any]],
           let notSync = atts.first?[kCMSampleAttachmentKey_NotSync] as? Bool { isKey = !notSync }
        if isKey, let fmt = CMSampleBufferGetFormatDescription(sample) {
            var count = 0
            CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                fmt, parameterSetIndex: 0, parameterSetPointerOut: nil, parameterSetSizeOut: nil,
                parameterSetCountOut: &count, nalUnitHeaderLengthOut: nil)
            for i in 0..<count {
                var ptr: UnsafePointer<UInt8>?
                var size = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(
                    fmt, parameterSetIndex: i, parameterSetPointerOut: &ptr, parameterSetSizeOut: &size,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if let ptr { annexB.append(contentsOf: startCode); annexB.append(ptr, count: size) }
            }
        }
        if let bb = CMSampleBufferGetDataBuffer(sample) {
            var lenAtOffset = 0, totalLen = 0
            var dp: UnsafeMutablePointer<Int8>?
            CMBlockBufferGetDataPointer(bb, atOffset: 0, lengthAtOffsetOut: &lenAtOffset,
                                        totalLengthOut: &totalLen, dataPointerOut: &dp)
            if let dp {
                dp.withMemoryRebound(to: UInt8.self, capacity: totalLen) { base in
                    var off = 0
                    while off + 4 <= totalLen {
                        var nalLen: UInt32 = 0
                        memcpy(&nalLen, base + off, 4)
                        nalLen = CFSwapInt32BigToHost(nalLen)
                        let s = off + 4, e = min(s + Int(nalLen), totalLen)
                        if s >= e { break }
                        annexB.append(contentsOf: startCode)
                        annexB.append(UnsafeBufferPointer(start: base + s, count: e - s))
                        off = e
                    }
                }
            }
        }
        sendFragmented(annexB)
    }

    /// Packet: 4 bytes frame number, 2 bytes fragment index, 2 bytes fragment count,
    /// then up to 1200 bytes of the frame, small enough to never fragment on Wi-Fi.
    private func sendFragmented(_ frame: Data) {
        guard let conn, !frame.isEmpty else { return }
        frameSeq &+= 1
        let maxPayload = 1200
        let count = max(1, (frame.count + maxPayload - 1) / maxPayload)
        for i in 0..<count {
            let s = i * maxPayload, e = min(s + maxPayload, frame.count)
            var pkt = Data()
            var seq = frameSeq.bigEndian; withUnsafeBytes(of: &seq) { pkt.append(contentsOf: $0) }
            var idx = UInt16(i).bigEndian; withUnsafeBytes(of: &idx) { pkt.append(contentsOf: $0) }
            var cnt = UInt16(count).bigEndian; withUnsafeBytes(of: &cnt) { pkt.append(contentsOf: $0) }
            pkt.append(frame.subdata(in: s..<e))
            conn.send(content: pkt, completion: .idempotent)
        }
    }

    private func discoverMac() {
        browser = browse("_pocketcam._udp") { [weak self] c in
            guard let self, self.conn == nil else { return false }
            self.conn = c
            return true
        } onReady: { [weak self] in self?.connected = true }
    }
}

// MARK: - Microphone

final class MicStreamer: NSObject, ObservableObject {
    @Published var streaming = false
    @Published var connected = false
    @Published var level: Float = 0
    @Published var micName = ""
    @Published var healthy = true // false: the engine stopped, the watchdog is bringing it back

    /// The phone usually stands about half a metre away, as a camera would.
    private let gain: Float = 4.0
    private let engine = AVAudioEngine()
    private var conn: NWConnection?
    private var browser: NWBrowser?
    private var converter: AVAudioConverter?
    private let outFmt = AVAudioFormat(commonFormat: .pcmFormatInt16, sampleRate: 48_000, channels: 1, interleaved: true)!
    private var lastBufferAt = Date()
    private var watchdog: Timer?
    private var restarting = false

    override init() {
        super.init()
        // Bluetooth headphones, a phone call or Siri can stop the engine without an error
        // while the screen still says streaming. Hence the observers and a watchdog.
        let nc = NotificationCenter.default
        nc.addObserver(self, selector: #selector(interrupted(_:)), name: AVAudioSession.interruptionNotification, object: nil)
        nc.addObserver(self, selector: #selector(routeChanged), name: AVAudioSession.routeChangeNotification, object: nil)
        nc.addObserver(self, selector: #selector(servicesReset), name: AVAudioSession.mediaServicesWereResetNotification, object: nil)
    }

    func start() {
        discoverMac()
        lastBufferAt = Date()
        healthy = startEngine()
        streaming = true
        watchdog?.invalidate()
        watchdog = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in self?.checkAlive() }
    }

    func stop() {
        watchdog?.invalidate(); watchdog = nil
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        conn?.cancel(); conn = nil
        browser?.cancel(); browser = nil
        try? AVAudioSession.sharedInstance().setActive(false)
        streaming = false
        connected = false
        level = 0
        healthy = true
    }

    /// One path for the first start and every restart.
    @discardableResult
    private func startEngine() -> Bool {
        engine.inputNode.removeTap(onBus: 0)
        engine.stop()
        let session = AVAudioSession.sharedInstance()
        // .videoRecording uses the good built-in microphones. .voiceChat would add the
        // phone call noise gate, which cuts your voice when the phone is on a stand.
        // No .allowBluetooth: a headset microphone is never picked.
        try? session.setCategory(.playAndRecord, mode: .videoRecording, options: [.defaultToSpeaker, .mixWithOthers])
        try? session.setActive(true)
        if let builtIn = session.availableInputs?.first(where: { $0.portType == .builtInMic }) {
            try? session.setPreferredInput(builtIn)
            if let sources = builtIn.dataSources, let first = sources.first {
                let pick = sources.first(where: { $0.dataSourceName.localizedCaseInsensitiveContains("bottom") })
                    ?? sources.first(where: { $0.dataSourceName.localizedCaseInsensitiveContains("front") })
                    ?? first
                if let patterns = pick.supportedPolarPatterns, patterns.contains(.omnidirectional) {
                    try? pick.setPreferredPolarPattern(.omnidirectional)
                }
                try? builtIn.setPreferredDataSource(pick)
                DispatchQueue.main.async { self.micName = pick.dataSourceName }
            }
        }
        let input = engine.inputNode
        let inFmt = input.outputFormat(forBus: 0)
        guard inFmt.sampleRate > 0, inFmt.channelCount > 0 else { return false } // route is changing
        converter = AVAudioConverter(from: inFmt, to: outFmt)
        input.installTap(onBus: 0, bufferSize: 960, format: inFmt) { [weak self] buf, _ in self?.handle(buf, inFmt: inFmt) }
        engine.prepare()
        do { try engine.start(); return true } catch { return false }
    }

    private func checkAlive() {
        guard streaming else { return }
        let ok = engine.isRunning && Date().timeIntervalSince(lastBufferAt) < 2
        if healthy != ok { healthy = ok }
        if !ok { restartEngine() }
    }

    private func restartEngine() {
        guard streaming, !restarting else { return }
        restarting = true
        lastBufferAt = Date()
        if startEngine() { healthy = true }
        restarting = false
    }

    @objc private func interrupted(_ n: Notification) {
        let type = (n.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt).flatMap(AVAudioSession.InterruptionType.init)
        DispatchQueue.main.async {
            guard self.streaming else { return }
            if type == .began { self.healthy = false } else { self.restartEngine() }
        }
    }

    @objc private func routeChanged() {
        DispatchQueue.main.async {
            guard self.streaming else { return }
            let input = AVAudioSession.sharedInstance().currentRoute.inputs.first
            if input?.portType != .builtInMic || !self.engine.isRunning { self.restartEngine() }
        }
    }

    @objc private func servicesReset() {
        DispatchQueue.main.async { if self.streaming { self.restartEngine() } }
    }

    private func discoverMac() {
        browser = browse("_pocketmic._udp") { [weak self] c in
            guard let self, self.conn == nil else { return false }
            self.conn = c
            return true
        } onReady: { [weak self] in self?.connected = true }
    }

    private func handle(_ buf: AVAudioPCMBuffer, inFmt: AVAudioFormat) {
        DispatchQueue.main.async { self.lastBufferAt = Date() }
        guard let converter, let conn else { return }
        let cap = AVAudioFrameCount(Double(buf.frameLength) * 48_000 / inFmt.sampleRate) + 32
        guard let out = AVAudioPCMBuffer(pcmFormat: outFmt, frameCapacity: cap) else { return }
        var fed = false
        converter.convert(to: out, error: nil) { _, status in
            if fed { status.pointee = .noDataNow; return nil }
            fed = true
            status.pointee = .haveData
            return buf
        }
        let n = Int(out.frameLength)
        guard n > 0, let ch = out.int16ChannelData else { return }
        for i in 0..<n {
            let v = Float(ch[0][i]) * gain
            ch[0][i] = Int16(max(-32_768, min(32_767, v)))
        }
        var peak: UInt32 = 0
        for i in 0..<n { peak = max(peak, Int32(ch[0][i]).magnitude) }
        DispatchQueue.main.async { self.level = Float(peak) / 32_768 }
        conn.send(content: Data(bytes: ch[0], count: n * 2), completion: .idempotent)
    }
}

// MARK: - Bonjour

/// Browses for the Mac and opens a UDP connection to the first one found.
private func browse(_ type: String, adopt: @escaping (NWConnection) -> Bool,
                    onReady: @escaping () -> Void) -> NWBrowser {
    let params = NWParameters.udp
    params.includePeerToPeer = true
    let browser = NWBrowser(for: .bonjour(type: type, domain: nil), using: params)
    browser.browseResultsChangedHandler = { results, _ in
        guard let first = results.first else { return }
        let c = NWConnection(to: first.endpoint, using: .udp)
        guard adopt(c) else { return }
        c.stateUpdateHandler = { st in if case .ready = st { DispatchQueue.main.async(execute: onReady) } }
        c.start(queue: .global())
    }
    browser.start(queue: .global())
    return browser
}

// MARK: - UI

struct CameraPreview: UIViewRepresentable {
    let session: AVCaptureSession

    func makeUIView(context _: Context) -> PreviewView {
        let v = PreviewView()
        v.previewLayer.session = session
        v.previewLayer.videoGravity = .resizeAspectFill
        v.followRotation()
        return v
    }

    func updateUIView(_ view: PreviewView, context _: Context) { view.followRotation() }

    final class PreviewView: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
        var previewLayer: AVCaptureVideoPreviewLayer { layer as! AVCaptureVideoPreviewLayer }
        private var coordinator: Any?
        private var observation: NSKeyValueObservation?

        func followRotation() {
            guard observation == nil, #available(iOS 17.0, *),
                  let input = previewLayer.session?.inputs.compactMap({ $0 as? AVCaptureDeviceInput }).first
            else { return }
            let rc = AVCaptureDevice.RotationCoordinator(device: input.device, previewLayer: previewLayer)
            coordinator = rc
            apply(rc.videoRotationAngleForHorizonLevelPreview)
            observation = rc.observe(\.videoRotationAngleForHorizonLevelPreview, options: [.new]) { [weak self] c, _ in
                self?.apply(c.videoRotationAngleForHorizonLevelPreview)
            }
        }

        private func apply(_ angle: CGFloat) {
            guard #available(iOS 17.0, *), let conn = previewLayer.connection,
                  conn.isVideoRotationAngleSupported(angle) else { return }
            conn.videoRotationAngle = angle
        }
    }
}

struct ContentView: View {
    @StateObject private var cam = CameraStreamer()
    @StateObject private var mic = MicStreamer()
    private var live: Bool { cam.streaming || mic.streaming }
    private var micStalled: Bool { mic.streaming && !mic.healthy }

    var body: some View {
        ZStack(alignment: .bottom) {
            Color.black.ignoresSafeArea()
            CameraPreview(session: cam.session).ignoresSafeArea()
            VStack(spacing: 14) {
                HStack(spacing: 14) {
                    status("Camera", cam.connected)
                    status("Microphone", mic.connected)
                }
                .padding(.horizontal, 12).padding(.vertical, 8)
                .background(.black.opacity(0.4), in: Capsule())

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule().fill(.white.opacity(0.2))
                        Capsule().fill(micStalled ? Color.red : (mic.level > 0.6 ? .orange : .green))
                            .frame(width: micStalled ? geo.size.width : geo.size.width * CGFloat(min(mic.level * 3, 1)))
                            .animation(.linear(duration: 0.05), value: mic.level)
                    }
                }
                .frame(height: 8).padding(.horizontal, 24)
                .opacity(mic.streaming ? 1 : 0.25)

                if micStalled {
                    Text("Microphone stopped, restarting").font(.caption2).foregroundColor(.red)
                } else if mic.streaming, !mic.micName.isEmpty {
                    Text("Microphone: \(mic.micName)").font(.caption2).foregroundColor(.white.opacity(0.6))
                }

                picker(bitrates, selected: cam.bitrateMbps, font: .caption.weight(.semibold)) { cam.setBitrate($0) }
                picker(lenses, selected: cam.lens, font: .subheadline.weight(.semibold)) { cam.select($0) }

                Button(action: toggle) {
                    Text(live ? "Stop" : "Start").font(.title2.bold())
                        .frame(maxWidth: .infinity).padding(.vertical, 14)
                }
                .buttonStyle(.borderedProminent)
                .tint(live ? .red : .green)
            }
            .padding(24)
        }
    }

    private func toggle() {
        // Camera first, then the microphone: the camera does not touch the audio session.
        if live {
            cam.stop(); mic.stop()
            UIApplication.shared.isIdleTimerDisabled = false
        } else {
            cam.start(); mic.start()
            UIApplication.shared.isIdleTimerDisabled = true // keep the phone awake while streaming
        }
    }

    private func status(_ label: String, _ on: Bool) -> some View {
        HStack(spacing: 6) {
            Circle().fill(on ? .green : .gray).frame(width: 9, height: 9)
            Text(label).font(.caption).foregroundStyle(.white)
        }
    }

    private func picker<T: Hashable>(_ options: [(T, String)], selected: T, font: Font,
                                     action: @escaping (T) -> Void) -> some View {
        HStack(spacing: 8) {
            ForEach(options, id: \.0) { value, label in
                Button { action(value) } label: {
                    Text(label).font(font).padding(.vertical, 7).frame(maxWidth: .infinity)
                }
                .background(selected == value ? Color.white.opacity(0.9) : Color.black.opacity(0.35), in: Capsule())
                .foregroundStyle(selected == value ? .black : .white)
            }
        }
    }

    private var bitrates: [(Int, String)] { [(6, "6 Mbps"), (10, "10 Mbps"), (16, "16 Mbps")] }

    private var lenses: [(CameraStreamer.Lens, String)] {
        var o: [CameraStreamer.Lens] = [.back]
        if cam.hasUltraWide { o.append(.ultraWide) }
        if cam.hasFront { o.append(.front) }
        return o.map { ($0, $0.rawValue) }
    }
}
