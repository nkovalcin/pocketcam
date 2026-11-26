// pocketcam camera bridge
//
// Receives H.264 from the Pocketcam iPhone app (UDP, Bonjour type _pocketcam._udp),
// decodes it with VideoToolbox and pushes every frame into the sink stream of a
// CMIO camera extension. The extension forwards the frames to its source stream,
// so Meet, Zoom, FaceTime or any other app sees a normal camera with the iPhone image.
//
// It works with Halle Winkler's SinkCam (https://github.com/Halle/SinkCam), the
// output size is read from the extension, so a 720p or a 1080p build both work.
//
//   camera-bridge [--port 7332] [--camera "SinkCam"]

import CoreMedia
import CoreMediaIO
import CoreVideo
import Foundation
import Network
import VideoToolbox

func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

// MARK: - Options

var port: UInt16 = 7332
var cameraName = "SinkCam"
let args = CommandLine.arguments
if args.contains("--help") || args.contains("-h") {
    print("usage: camera-bridge [--port 7332] [--camera \"SinkCam\"]")
    exit(0)
}
if let i = args.firstIndex(of: "--port"), i + 1 < args.count, let p = UInt16(args[i + 1]) { port = p }
if let i = args.firstIndex(of: "--camera"), i + 1 < args.count { cameraName = args[i + 1] }

// MARK: - CMIO lookup

func globalAddress(_ selector: Int) -> CMIOObjectPropertyAddress {
    CMIOObjectPropertyAddress(
        mSelector: CMIOObjectPropertySelector(selector),
        mScope: CMIOObjectPropertyScope(kCMIOObjectPropertyScopeGlobal),
        mElement: CMIOObjectPropertyElement(kCMIOObjectPropertyElementMain))
}

func objectIDs(of object: CMIOObjectID, _ selector: Int) -> [CMIOObjectID] {
    var addr = globalAddress(selector)
    var size: UInt32 = 0
    CMIOObjectGetPropertyDataSize(object, &addr, 0, nil, &size)
    var ids = [CMIOObjectID](repeating: 0, count: Int(size) / MemoryLayout<CMIOObjectID>.size)
    var used: UInt32 = 0
    CMIOObjectGetPropertyData(object, &addr, 0, nil, size, &used, &ids)
    return ids
}

func stringProperty(_ object: CMIOObjectID, _ selector: Int) -> String? {
    var addr = globalAddress(selector)
    guard CMIOObjectHasProperty(object, &addr) else { return nil }
    var value: Unmanaged<CFString>?
    let size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
    var used: UInt32 = 0
    guard CMIOObjectGetPropertyData(object, &addr, 0, nil, size, &used, &value) == 0 else { return nil }
    return value?.takeRetainedValue() as String?
}

/// Size of the frames the stream expects, read from its format description.
func streamSize(_ stream: CMIOStreamID) -> (Int, Int)? {
    var addr = globalAddress(kCMIOStreamPropertyFormatDescription)
    guard CMIOObjectHasProperty(stream, &addr) else { return nil }
    var value: Unmanaged<CMFormatDescription>?
    let size = UInt32(MemoryLayout<Unmanaged<CMFormatDescription>?>.size)
    var used: UInt32 = 0
    guard CMIOObjectGetPropertyData(stream, &addr, 0, nil, size, &used, &value) == 0,
          let desc = value?.takeRetainedValue() else { return nil }
    let dims = CMVideoFormatDescriptionGetDimensions(desc)
    return dims.width > 0 && dims.height > 0 ? (Int(dims.width), Int(dims.height)) : nil
}

func findCamera(named name: String) -> (device: CMIOObjectID, sink: CMIOStreamID)? {
    for device in objectIDs(of: CMIOObjectID(kCMIOObjectSystemObject), kCMIOHardwarePropertyDevices) {
        let deviceName = stringProperty(device, kCMIOObjectPropertyName) ?? ""
        let uid = stringProperty(device, kCMIODevicePropertyDeviceUID) ?? ""
        guard deviceName == name || uid.contains(name) else { continue }
        let streams = objectIDs(of: device, kCMIODevicePropertyStreams)
        // SinkCam publishes the source stream first and the sink stream last.
        guard streams.count >= 2, let sink = streams.last else { continue }
        return (device, sink)
    }
    return nil
}

// MARK: - Sink

final class SinkPusher {
    private var queue: CMSimpleQueue?
    private var format: CMFormatDescription?
    private(set) var enqueued = 0, dropped = 0, failed = 0

    init?(device: CMIOObjectID, sink: CMIOStreamID) {
        let out = UnsafeMutablePointer<Unmanaged<CMSimpleQueue>?>.allocate(capacity: 1)
        defer { out.deallocate() }
        let refcon = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        let r = CMIOStreamCopyBufferQueue(sink, { _, _, _ in }, refcon, out)
        guard r == 0, let q = out.pointee else { log("could not open the sink queue (\(r))"); return nil }
        queue = q.takeUnretainedValue()
        let s = CMIODeviceStartStream(device, sink)
        guard s == 0 else { log("could not start the sink stream (\(s))"); return nil }
    }

    func push(_ pixel: CVPixelBuffer) {
        guard let queue else { return }
        // A full queue means nobody reads the camera right now, so the frame is dropped.
        if CMSimpleQueueGetCount(queue) >= CMSimpleQueueGetCapacity(queue) { dropped += 1; return }
        if format == nil {
            CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: pixel, formatDescriptionOut: &format)
        }
        guard let format else { failed += 1; return }
        var timing = CMSampleTimingInfo(
            duration: CMTime(value: 1, timescale: 30),
            presentationTimeStamp: CMClockGetTime(CMClockGetHostTimeClock()),
            decodeTimeStamp: .invalid)
        var sample: CMSampleBuffer?
        let st = CMSampleBufferCreateForImageBuffer(
            allocator: kCFAllocatorDefault, imageBuffer: pixel, dataReady: true,
            makeDataReadyCallback: nil, refcon: nil, formatDescription: format,
            sampleTiming: &timing, sampleBufferOut: &sample)
        guard st == noErr, let sample else { failed += 1; return }
        let e = CMSimpleQueueEnqueue(queue, element: UnsafeRawPointer(Unmanaged.passRetained(sample).toOpaque()))
        if e == 0 { enqueued += 1 } else { failed += 1 }
    }
}

// MARK: - Receiver and decoder

private extension Data {
    func u32BE(_ o: Int) -> UInt32 {
        (UInt32(self[startIndex + o]) << 24) | (UInt32(self[startIndex + o + 1]) << 16)
            | (UInt32(self[startIndex + o + 2]) << 8) | UInt32(self[startIndex + o + 3])
    }
    func u16BE(_ o: Int) -> UInt16 { (UInt16(self[startIndex + o]) << 8) | UInt16(self[startIndex + o + 1]) }
}

/// Packet: 4 bytes frame number, 2 bytes fragment index, 2 bytes fragment count, then
/// a slice of one Annex B H.264 access unit. Parameter sets travel with every key frame.
final class VideoReceiver {
    var onFrame: ((CVPixelBuffer) -> Void)?
    private let port: UInt16
    private let outW: Int, outH: Int
    private var listener: NWListener?
    private var assemblies: [UInt32: (count: Int, frags: [Int: Data])] = [:]
    private var lastSeq: UInt32 = 0
    private var sps: Data?, pps: Data?
    private var formatDesc: CMVideoFormatDescription?
    private var session: VTDecompressionSession?
    private(set) var decoded = 0

    init(port: UInt16, width: Int, height: Int) { self.port = port; outW = width; outH = height }

    func start() throws {
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        l.service = NWListener.Service(name: Host.current().localizedName ?? "Mac", type: "_pocketcam._udp")
        l.newConnectionHandler = { [weak self] c in c.start(queue: .global()); self?.receive(on: c) }
        l.stateUpdateHandler = { [port] st in
            if case .ready = st { log("listening on UDP :\(port), Bonjour _pocketcam._udp") }
            if case .failed(let e) = st { log("listener failed: \(e)"); exit(1) }
        }
        l.start(queue: .global())
        listener = l
    }

    private func receive(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, err in
            if let data, data.count > 8 { self?.ingest(data) }
            if err == nil { self?.receive(on: conn) }
        }
    }

    private func ingest(_ pkt: Data) {
        let seq = pkt.u32BE(0), idx = Int(pkt.u16BE(4)), cnt = Int(pkt.u16BE(6))
        var asm = assemblies[seq] ?? (count: cnt, frags: [:])
        asm.frags[idx] = pkt.subdata(in: (pkt.startIndex + 8)..<pkt.endIndex)
        assemblies[seq] = asm
        if asm.frags.count == cnt {
            assemblies[seq] = nil
            var frame = Data()
            for i in 0..<cnt { if let f = asm.frags[i] { frame.append(f) } }
            process(annexB: frame)
        }
        // Forget frames that are more than 8 behind: a lost fragment never arrives.
        if seq > lastSeq { lastSeq = seq; assemblies = assemblies.filter { $0.key + 8 > seq } }
    }

    private func process(annexB: Data) {
        var vcl: [Data] = []
        for nal in Self.splitAnnexB(annexB) where !nal.isEmpty {
            switch nal[nal.startIndex] & 0x1F {
            case 7: sps = nal
            case 8: pps = nal
            default: vcl.append(nal)
            }
        }
        if formatDesc == nil, let sps, let pps { makeFormat(sps: sps, pps: pps) }
        guard let fmt = formatDesc, !vcl.isEmpty else { return }
        var avcc = Data()
        for nal in vcl {
            var len = UInt32(nal.count).bigEndian
            withUnsafeBytes(of: &len) { avcc.append(contentsOf: $0) }
            avcc.append(nal)
        }
        decode(avcc: avcc, fmt: fmt)
    }

    private func makeFormat(sps: Data, pps: Data) {
        sps.withUnsafeBytes { sp in
            pps.withUnsafeBytes { pp in
                let ptrs = [sp.bindMemory(to: UInt8.self).baseAddress!, pp.bindMemory(to: UInt8.self).baseAddress!]
                let sizes = [sps.count, pps.count]
                ptrs.withUnsafeBufferPointer { pBuf in
                    sizes.withUnsafeBufferPointer { sBuf in
                        var fmt: CMFormatDescription?
                        if CMVideoFormatDescriptionCreateFromH264ParameterSets(
                            allocator: kCFAllocatorDefault, parameterSetCount: 2,
                            parameterSetPointers: pBuf.baseAddress!, parameterSetSizes: sBuf.baseAddress!,
                            nalUnitHeaderLength: 4, formatDescriptionOut: &fmt) == noErr, let fmt {
                            formatDesc = fmt
                            makeSession(fmt)
                        }
                    }
                }
            }
        }
    }

    private func makeSession(_ fmt: CMVideoFormatDescription) {
        // The decoder scales straight into the size and format the extension expects.
        let attrs: [CFString: Any] = [
            kCVPixelBufferPixelFormatTypeKey: kCVPixelFormatType_32BGRA,
            kCVPixelBufferWidthKey: outW,
            kCVPixelBufferHeightKey: outH,
            kCVPixelBufferIOSurfacePropertiesKey: [:] as CFDictionary,
        ]
        VTDecompressionSessionCreate(
            allocator: kCFAllocatorDefault, formatDescription: fmt, decoderSpecification: nil,
            imageBufferAttributes: attrs as CFDictionary, outputCallback: nil,
            decompressionSessionOut: &session)
    }

    private func decode(avcc: Data, fmt: CMVideoFormatDescription) {
        guard let session else { return }
        var block: CMBlockBuffer?
        let mem = UnsafeMutableRawPointer.allocate(byteCount: avcc.count, alignment: 1)
        avcc.copyBytes(to: mem.assumingMemoryBound(to: UInt8.self), count: avcc.count)
        guard CMBlockBufferCreateWithMemoryBlock(
            allocator: kCFAllocatorDefault, memoryBlock: mem, blockLength: avcc.count,
            blockAllocator: kCFAllocatorDefault, customBlockSource: nil, offsetToData: 0,
            dataLength: avcc.count, flags: 0, blockBufferOut: &block) == kCMBlockBufferNoErr,
            let block else { mem.deallocate(); return }
        var sample: CMSampleBuffer?
        var sizes = [avcc.count]
        guard CMSampleBufferCreateReady(
            allocator: kCFAllocatorDefault, dataBuffer: block, formatDescription: fmt,
            sampleCount: 1, sampleTimingEntryCount: 0, sampleTimingArray: nil,
            sampleSizeEntryCount: 1, sampleSizeArray: &sizes, sampleBufferOut: &sample) == noErr,
            let sample else { return }
        VTDecompressionSessionDecodeFrame(
            session, sampleBuffer: sample, flags: [._EnableAsynchronousDecompression],
            infoFlagsOut: nil) { [weak self] status, _, image, _, _ in
            guard let self, status == noErr, let image else { return }
            self.decoded += 1
            self.onFrame?(image)
        }
    }

    static func splitAnnexB(_ data: Data) -> [Data] {
        let bytes = [UInt8](data)
        var nals: [Data] = []
        var i = 0, nalStart = -1
        func startCode(_ j: Int) -> Int {
            if j + 3 < bytes.count, bytes[j] == 0, bytes[j + 1] == 0, bytes[j + 2] == 0, bytes[j + 3] == 1 { return 4 }
            if j + 2 < bytes.count, bytes[j] == 0, bytes[j + 1] == 0, bytes[j + 2] == 1 { return 3 }
            return 0
        }
        while i < bytes.count {
            let sc = startCode(i)
            if sc > 0 {
                if nalStart >= 0, i > nalStart { nals.append(Data(bytes[nalStart..<i])) }
                i += sc
                nalStart = i
            } else {
                i += 1
            }
        }
        if nalStart >= 0, nalStart < bytes.count { nals.append(Data(bytes[nalStart..<bytes.count])) }
        return nals
    }
}

// MARK: - Main

guard let cam = findCamera(named: cameraName) else {
    log("camera \"\(cameraName)\" not found. Is the camera extension installed and active?")
    log("check with: systemextensionsctl list")
    exit(1)
}
let (width, height) = streamSize(cam.sink) ?? (1280, 720)
guard let pusher = SinkPusher(device: cam.device, sink: cam.sink) else { exit(1) }
log("found \"\(cameraName)\", sink stream \(width)x\(height)")

let rx = VideoReceiver(port: port, width: width, height: height)
rx.onFrame = { pixel in
    pusher.push(pixel)
    if rx.decoded == 1 { log("first frame from the iPhone, the camera is live") }
    if rx.decoded % 300 == 0 {
        log("frames \(rx.decoded)  sent \(pusher.enqueued)  dropped \(pusher.dropped)  failed \(pusher.failed)")
    }
}
do { try rx.start() } catch { log("\(error)"); exit(1) }
log("waiting for the iPhone. Tap Start in Pocketcam. Ctrl-C stops.")
RunLoop.main.run()
