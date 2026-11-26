// pocketcam microphone bridge
//
// Receives the iPhone microphone from the Pocketcam app (UDP, Bonjour type
// _pocketmic._udp, 16 bit little endian mono at 48 kHz) and plays it into a
// loopback audio device. Pick that device as the microphone in Meet or Zoom and
// the other side hears the iPhone.
//
// The loopback device is BlackHole (https://github.com/ExistentialAudio/BlackHole),
// built by ./install-mic.sh under the name "Pocketcam Mic". A stock "BlackHole 2ch"
// works as well.
//
//   mic-bridge [--port 7331] [--device "Pocketcam Mic"]

import AVFoundation
import CoreAudio
import Foundation
import Network

func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

// MARK: - Audio device

func audioDevice(nameContains needle: String) -> AudioDeviceID? {
    var addr = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
    var size: UInt32 = 0
    AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size)
    var ids = [AudioDeviceID](repeating: 0, count: Int(size) / MemoryLayout<AudioDeviceID>.size)
    AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids)
    for id in ids {
        var name: Unmanaged<CFString>?
        var s = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        var na = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        if AudioObjectGetPropertyData(id, &na, 0, nil, &s, &name) == noErr,
           let n = name?.takeRetainedValue() as String?, n.contains(needle) { return id }
    }
    return nil
}

// MARK: - Ring buffer

/// One second of mono Float32. When it is full the oldest samples go first,
/// so a hiccup on Wi-Fi never builds up latency.
final class Ring {
    private var buf: [Float]
    private var head = 0, tail = 0, count = 0
    private let cap: Int
    private let lock = NSLock()

    init(seconds: Double = 1.0, rate: Double = 48_000) {
        cap = Int(seconds * rate)
        buf = [Float](repeating: 0, count: cap)
    }

    func write(_ s: [Float]) {
        lock.lock(); defer { lock.unlock() }
        for v in s {
            buf[tail] = v
            tail = (tail + 1) % cap
            if count < cap { count += 1 } else { head = (head + 1) % cap }
        }
    }

    func read(_ out: UnsafeMutablePointer<Float>, _ need: Int) {
        lock.lock(); defer { lock.unlock() }
        for i in 0..<need {
            if count > 0 { out[i] = buf[head]; head = (head + 1) % cap; count -= 1 } else { out[i] = 0 }
        }
    }
}

// MARK: - Player

final class Player {
    let engine = AVAudioEngine()
    let ring = Ring()
    private let fmt = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 1, interleaved: false)!
    private let needle: String
    private let restartQueue = DispatchQueue(label: "pocketcam.player.restart")

    init?(device needle: String) {
        self.needle = needle
        let src = AVAudioSourceNode(format: fmt) { [ring] _, _, frameCount, abl in
            let list = UnsafeMutableAudioBufferListPointer(abl)
            if let ptr = list[0].mData?.assumingMemoryBound(to: Float.self) { ring.read(ptr, Int(frameCount)) }
            if list.count > 1, let ch0 = list[0].mData, let ch1 = list[1].mData {
                memcpy(ch1, ch0, Int(list[0].mDataByteSize))
            }
            return noErr
        }
        engine.attach(src)
        engine.connect(src, to: engine.mainMixerNode, format: fmt)
        guard start(reason: "start") else { return nil }
        // Connecting Bluetooth headphones changes the audio graph and stops the engine
        // without an error. Restart it, the device id may have changed too.
        NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange, object: engine, queue: nil
        ) { [weak self] _ in self?.restart(reason: "audio route changed") }
    }

    @discardableResult
    private func start(reason: String) -> Bool {
        guard let dev = audioDevice(nameContains: needle) else {
            log("audio device \"\(needle)\" not found. Run ./install-mic.sh or pass --device.")
            return false
        }
        if let au = engine.outputNode.audioUnit {
            var d = dev
            let st = AudioUnitSetProperty(
                au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0,
                &d, UInt32(MemoryLayout.size(ofValue: d)))
            if st != noErr { log("could not route the output to \"\(needle)\" (\(st))") }
        }
        engine.prepare()
        do {
            try engine.start()
            log("playing into \"\(needle)\" (\(reason))")
            return true
        } catch {
            log("audio engine failed (\(reason)): \(error)")
            return false
        }
    }

    func restart(reason: String) {
        restartQueue.async { [self] in
            engine.stop()
            start(reason: reason)
        }
    }

    func ensureRunning() {
        if !engine.isRunning { restart(reason: "engine had stopped") }
    }
}

// MARK: - Receiver

final class MicReceiver {
    var onSamples: (([Float]) -> Void)?
    private let port: UInt16
    private var listener: NWListener?
    private(set) var packets = 0
    private var peak: Float = 0

    init(port: UInt16) { self.port = port }

    func takePeak() -> Float { let p = peak; peak = 0; return p }

    func start() throws {
        let params = NWParameters.udp
        params.allowLocalEndpointReuse = true
        let l = try NWListener(using: params, on: NWEndpoint.Port(rawValue: port)!)
        l.service = NWListener.Service(name: Host.current().localizedName ?? "Mac", type: "_pocketmic._udp")
        l.newConnectionHandler = { [weak self] c in c.start(queue: .global()); self?.receive(on: c) }
        l.stateUpdateHandler = { [port] st in
            if case .ready = st { log("listening on UDP :\(port), Bonjour _pocketmic._udp") }
            if case .failed(let e) = st { log("listener failed: \(e)"); exit(1) }
        }
        l.start(queue: .global())
        listener = l
    }

    private func receive(on conn: NWConnection) {
        conn.receiveMessage { [weak self] data, _, _, err in
            if let data, !data.isEmpty { self?.handle(data) }
            if err == nil { self?.receive(on: conn) }
        }
    }

    private func handle(_ data: Data) {
        packets += 1
        let n = data.count / 2
        var floats = [Float](repeating: 0, count: n)
        data.withUnsafeBytes { raw in
            let i16 = raw.bindMemory(to: Int16.self)
            for i in 0..<n { floats[i] = Float(Int16(littleEndian: i16[i])) / 32_768 }
        }
        for v in floats where abs(v) > peak { peak = abs(v) }
        onSamples?(floats)
    }
}

// MARK: - Main

var port: UInt16 = 7331
var needle = audioDevice(nameContains: "Pocketcam Mic") != nil ? "Pocketcam Mic" : "BlackHole"
let args = CommandLine.arguments
if args.contains("--help") || args.contains("-h") {
    print("usage: mic-bridge [--port 7331] [--device \"Pocketcam Mic\"]")
    exit(0)
}
if let i = args.firstIndex(of: "--port"), i + 1 < args.count, let p = UInt16(args[i + 1]) { port = p }
if let i = args.firstIndex(of: "--device"), i + 1 < args.count { needle = args[i + 1] }

guard let player = Player(device: needle) else { exit(1) }
let rx = MicReceiver(port: port)
rx.onSamples = { player.ring.write($0) }

var lastPackets = 0
var silentSeconds = 0
let timer = DispatchSource.makeTimerSource(queue: .global())
timer.schedule(deadline: .now() + 1, repeating: 1)
timer.setEventHandler {
    player.ensureRunning()
    let perSecond = rx.packets - lastPackets
    lastPackets = rx.packets
    let pk = rx.takePeak()
    if perSecond == 0 {
        silentSeconds += 1
        if silentSeconds == 3 { log("no audio from the iPhone yet. Is Pocketcam started, on the same Wi-Fi?") }
    } else {
        if silentSeconds >= 3 { log("audio from the iPhone is coming in") }
        silentSeconds = 0
    }
    if rx.packets > 0, Int(Date().timeIntervalSince1970) % 30 == 0 {
        let db = pk > 0 ? String(format: "%.1f dBFS", 20 * log10(pk)) : "silence"
        log("packets/s \(perSecond)  peak \(db)")
    }
}
timer.resume()

do { try rx.start() } catch { log("\(error)"); exit(1) }
log("pick \"\(needle)\" as the microphone in your call app. Ctrl-C stops.")
RunLoop.main.run()
