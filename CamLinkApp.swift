import SwiftUI
import AVFoundation
import Network
import CoreImage
import ImageIO

@main
struct CamLinkApp: App {
    @StateObject private var s = Streamer()
    var body: some Scene {
        WindowGroup {
            ZStack(alignment: .bottom) {
                Preview(session: s.session).ignoresSafeArea()
                Text(s.status).padding().background(.black.opacity(0.6))
                    .foregroundColor(.white).cornerRadius(10).padding()
            }
            .onAppear { UIApplication.shared.isIdleTimerDisabled = true; s.start() }
        }
    }
}

struct Preview: UIViewRepresentable {
    let session: AVCaptureSession
    final class V: UIView {
        override class var layerClass: AnyClass { AVCaptureVideoPreviewLayer.self }
    }
    func makeUIView(context: Context) -> V {
        let v = V()
        (v.layer as! AVCaptureVideoPreviewLayer).session = session
        return v
    }
    func updateUIView(_ uiView: V, context: Context) {}
}

final class Streamer: NSObject, ObservableObject, AVCaptureVideoDataOutputSampleBufferDelegate {
    @Published var status = "Đang khởi động..."
    let session = AVCaptureSession()
    private let q = DispatchQueue(label: "camlink")   // mọi xử lý chạy trên queue này
    private let output = AVCaptureVideoDataOutput()
    private let ci = CIContext()
    private var listener: NWListener?
    private var conn: NWConnection?
    private var device: AVCaptureDevice?
    private var sending = false
    private var buffer = Data()
    private var front = false, res = "720p", fps = 30, quality = 0.6

    func start() {
        AVCaptureDevice.requestAccess(for: .video) { ok in
            guard ok else { self.show("Hãy cấp quyền Camera trong Cài đặt"); return }
            self.q.async {
                guard self.listener == nil else { return }
                self.configure()
                self.session.startRunning()
                self.listen()
            }
        }
    }

    private func show(_ t: String) { DispatchQueue.main.async { self.status = t } }

    private func configure() {
        session.beginConfiguration()
        session.inputs.forEach { session.removeInput($0) }
        session.sessionPreset = .high
        device = AVCaptureDevice.default(.builtInWideAngleCamera, for: .video, position: front ? .front : .back)
        if let d = device, let i = try? AVCaptureDeviceInput(device: d), session.canAddInput(i) {
            session.addInput(i)
        }
        if session.outputs.isEmpty {
            output.alwaysDiscardsLateVideoFrames = true
            output.setSampleBufferDelegate(self, queue: q)
            session.addOutput(output)
        }
        let presets: [String: AVCaptureSession.Preset] =
            ["720p": .hd1280x720, "1080p": .hd1920x1080, "4K": .hd4K3840x2160]
        let p = presets[res] ?? .hd1280x720
        session.sessionPreset = session.canSetSessionPreset(p) ? p : .hd1280x720
        session.commitConfiguration()
        if let d = device, d.activeFormat.videoSupportedFrameRateRanges.contains(where: { $0.maxFrameRate >= Double(fps) }),
           (try? d.lockForConfiguration()) != nil {
            let t = CMTime(value: 1, timescale: CMTimeScale(fps))
            d.activeVideoMinFrameDuration = t
            d.activeVideoMaxFrameDuration = t
            d.unlockForConfiguration()
        }
    }

    private func listen() {
        listener = try? NWListener(using: .tcp, on: 5000)
        listener?.newConnectionHandler = { [weak self] c in
            guard let self = self else { return }
            self.conn?.cancel()
            self.conn = c
            self.sending = false
            self.buffer = Data()
            c.start(queue: self.q)
            self.receive(c)
            self.show("Đã kết nối với máy tính")
        }
        listener?.start(queue: q)
        show("Chờ máy tính kết nối (cổng 5000)")
    }

    private func receive(_ c: NWConnection) {
        c.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] data, _, done, err in
            guard let self = self, c === self.conn else { return }
            if let data = data { self.buffer.append(data) }
            while let n = self.buffer.firstIndex(of: 10) {
                let line = Data(self.buffer[self.buffer.startIndex..<n])
                self.buffer = Data(self.buffer[self.buffer.index(after: n)...])
                if let j = try? JSONSerialization.jsonObject(with: line) as? [String: Any] { self.apply(j) }
            }
            if done || err != nil {
                c.cancel()
                self.conn = nil
                self.show("Mất kết nối, đang chờ lại")
            } else {
                self.receive(c)
            }
        }
    }

    private func apply(_ j: [String: Any]) {
        var reload = false
        if let v = j["front"] as? Bool, v != front { front = v; reload = true }
        if let v = j["res"] as? String, v != res { res = v; reload = true }
        if let v = j["fps"] as? Int, v != fps { fps = v; reload = true }
        if let v = j["quality"] as? Double { quality = v / 100 }
        if reload { configure() }
        guard let d = device, (try? d.lockForConfiguration()) != nil else { return }
        if let z = j["zoom"] as? Double {
            d.videoZoomFactor = max(1, min(CGFloat(z), d.maxAvailableVideoZoomFactor))
        }
        if let t = j["torch"] as? Bool, d.hasTorch { d.torchMode = t ? .on : .off }
        d.unlockForConfiguration()
    }

    func captureOutput(_ o: AVCaptureOutput, didOutput sb: CMSampleBuffer, from c: AVCaptureConnection) {
        // Bỏ khung hình nếu mạng chưa gửi xong, để không bị trễ dồn
        guard let conn = conn, !sending, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let key = CIImageRepresentationOption(rawValue: kCGImageDestinationLossyCompressionQuality as String)
        guard let jpg = ci.jpegRepresentation(of: CIImage(cvPixelBuffer: pb),
                                              colorSpace: CGColorSpaceCreateDeviceRGB(),
                                              options: [key: quality]) else { return }
        var len = UInt32(jpg.count).bigEndian
        var packet = Data(bytes: &len, count: 4)
        packet.append(jpg)
        sending = true
        conn.send(content: packet, completion: .contentProcessed { [weak self] _ in
            if conn === self?.conn { self?.sending = false }
        })
    }
}
