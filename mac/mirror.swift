// pocketcam mirror
//
// A small floating window that shows the virtual camera, mirrored like a bathroom
// mirror, without opening a call app. Space or Return saves the current frame as a
// PNG on the Desktop, exactly as you see it.
//
//   mirror [--camera "SinkCam"]

import AppKit
import AVFoundation
import CoreImage

var cameraName = "SinkCam"
let args = CommandLine.arguments
if args.contains("--help") || args.contains("-h") {
    print("usage: mirror [--camera \"SinkCam\"]")
    exit(0)
}
if let i = args.firstIndex(of: "--camera"), i + 1 < args.count { cameraName = args[i + 1] }

func log(_ s: String) { FileHandle.standardError.write((s + "\n").data(using: .utf8)!) }

final class MirrorView: NSView {
    var onSnapshot: (() -> Void)?
    override var acceptsFirstResponder: Bool { true }
    override func keyDown(with event: NSEvent) {
        if event.keyCode == 49 || event.keyCode == 36 { onSnapshot?() } else { super.keyDown(with: event) }
    }
}

final class Mirror: NSObject, NSApplicationDelegate, NSWindowDelegate, AVCaptureVideoDataOutputSampleBufferDelegate {
    private var window: NSWindow?
    private let session = AVCaptureSession()
    private let frameQueue = DispatchQueue(label: "pocketcam.mirror.frames")
    private var lastFrame: CVPixelBuffer?

    func applicationDidFinishLaunching(_: Notification) {
        switch AVCaptureDevice.authorizationStatus(for: .video) {
        case .authorized:
            open()
        case .notDetermined:
            AVCaptureDevice.requestAccess(for: .video) { ok in
                DispatchQueue.main.async { ok ? self.open() : self.fail("camera access was denied") }
            }
        default:
            fail("camera access is off. Allow it in System Settings, Privacy & Security, Camera.")
        }
    }

    private func fail(_ message: String) {
        log(message)
        NSApp.terminate(nil)
    }

    private func open() {
        let discovery = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.external], mediaType: .video, position: .unspecified)
        guard let device = discovery.devices.first(where: {
            $0.localizedName.localizedCaseInsensitiveContains(cameraName)
        }) else {
            return fail("camera \"\(cameraName)\" not found. Is the camera extension active?")
        }
        guard let input = try? AVCaptureDeviceInput(device: device), session.canAddInput(input) else {
            return fail("could not open \"\(device.localizedName)\"")
        }
        session.addInput(input)
        let output = AVCaptureVideoDataOutput()
        output.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA]
        output.alwaysDiscardsLateVideoFrames = true
        output.setSampleBufferDelegate(self, queue: frameQueue)
        if session.canAddOutput(output) { session.addOutput(output) }

        let layer = AVCaptureVideoPreviewLayer(session: session)
        layer.videoGravity = .resizeAspect
        layer.backgroundColor = NSColor.black.cgColor
        if let conn = layer.connection, conn.isVideoMirroringSupported {
            conn.automaticallyAdjustsVideoMirroring = false
            conn.isVideoMirrored = true // only this window is mirrored, the call app is not
        }
        let view = MirrorView(frame: NSRect(x: 0, y: 0, width: 720, height: 405))
        view.layer = layer
        view.wantsLayer = true
        view.onSnapshot = { [weak self] in self?.snapshot() }

        let w = NSWindow(
            contentRect: view.frame, styleMask: [.titled, .closable, .resizable, .miniaturizable],
            backing: .buffered, defer: false)
        w.title = "Mirror  (space saves a snapshot)"
        w.contentView = view
        w.level = .floating
        w.isReleasedWhenClosed = false
        w.delegate = self
        let button = NSButton(title: "Snapshot", target: self, action: #selector(snapshotClicked))
        button.bezelStyle = .accessoryBarAction
        let accessory = NSTitlebarAccessoryViewController()
        accessory.view = button
        accessory.layoutAttribute = .trailing
        w.addTitlebarAccessoryViewController(accessory)
        w.center()
        w.makeKeyAndOrderFront(nil)
        w.makeFirstResponder(view)
        NSApp.activate(ignoringOtherApps: true)
        window = w
        DispatchQueue.global().async { self.session.startRunning() }
    }

    func captureOutput(_: AVCaptureOutput, didOutput sample: CMSampleBuffer, from _: AVCaptureConnection) {
        lastFrame = CMSampleBufferGetImageBuffer(sample)
    }

    @objc private func snapshotClicked() { snapshot() }

    private func snapshot() {
        frameQueue.async {
            guard let pixel = self.lastFrame else { return log("no picture yet. Is the iPhone streaming?") }
            var image = CIImage(cvPixelBuffer: pixel)
            image = image.transformed(by: CGAffineTransform(scaleX: -1, y: 1).translatedBy(x: -image.extent.width, y: 0))
            guard let cg = CIContext().createCGImage(image, from: image.extent),
                  let png = NSBitmapImageRep(cgImage: cg).representation(using: .png, properties: [:]) else { return }
            let stamp = DateFormatter()
            stamp.dateFormat = "yyyyMMdd-HHmmss"
            let url = FileManager.default.homeDirectoryForCurrentUser
                .appendingPathComponent("Desktop/mirror-\(stamp.string(from: Date())).png")
            do {
                try png.write(to: url)
                log("saved \(url.path)")
            } catch {
                log("could not save the snapshot: \(error.localizedDescription)")
            }
        }
    }

    func windowWillClose(_: Notification) {
        session.stopRunning()
        NSApp.terminate(nil)
    }
}

let app = NSApplication.shared
let delegate = Mirror()
app.delegate = delegate
app.setActivationPolicy(.regular)
app.run()
