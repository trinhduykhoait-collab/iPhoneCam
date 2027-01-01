import SwiftUI
import AVFoundation
import Network
import VideoToolbox
import Vision
import CoreImage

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
    private var encoder: VTCompressionSession?
    private var size = (Int32(0), Int32(0))
    private var epoch = 0, inflight = 0
    private var frames = 0, bytes = 0, dropped = 0, rtt = 0.0, mark = Date()
    private var link = ""
    private var blur = false
    private let ci = CIContext()
    private var pool: CVPixelBufferPool?
    private var poolSize = (0, 0)
    private let segment: VNGeneratePersonSegmentationRequest = {
        let r = VNGeneratePersonSegmentationRequest()
        r.qualityLevel = .balanced
        r.outputPixelFormat = kCVPixelFormatType_OneComponent8
        return r
    }()
    private var listener: NWListener?
    private var conn: NWConnection?
    private var device: AVCaptureDevice?
    private var buffer = Data()
    private var front = false, res = "720p", fps = 30, bitrate = 8.0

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
            ["720p": .hd1280x720, "1080p": .hd1920x1080, "2K": .hd4K3840x2160, "4K": .hd4K3840x2160]
        let p = presets[res] ?? .hd1280x720
        session.sessionPreset = session.canSetSessionPreset(p) ? p : .hd1280x720
        session.commitConfiguration()
        // Chọn đúng định dạng camera hỗ trợ FPS yêu cầu (preset mặc định thường chỉ 30 fps)
        let width: Int32 = res == "4K" || res == "2K" ? 3840 : (res == "1080p" ? 1920 : 1280)
        let height: Int32 = res == "4K" || res == "2K" ? 2160 : (res == "1080p" ? 1080 : 720)
        let format = device?.formats.first { f in
            let s = CMVideoFormatDescriptionGetDimensions(f.formatDescription)
            return s.width == width && s.height == height
                && CMFormatDescriptionGetMediaSubType(f.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
                && f.videoSupportedFrameRateRanges.contains { $0.maxFrameRate >= Double(fps) }
        }
        if let d = device, let f = format, (try? d.lockForConfiguration()) != nil {
            d.activeFormat = f
            let t = CMTime(value: 1, timescale: CMTimeScale(fps))
            d.activeVideoMinFrameDuration = t
            d.activeVideoMaxFrameDuration = t
            d.unlockForConfiguration()
        }
        resetEncoder()
    }

    private func resetEncoder() {
        if let e = encoder { VTCompressionSessionInvalidate(e) }
        encoder = nil
        epoch += 1
        inflight = 0
    }

    private func listen() {
        let tcp = NWProtocolTCP.Options()
        tcp.noDelay = true
        listener = try? NWListener(using: NWParameters(tls: nil, tcp: tcp), on: 5000)
        listener?.newConnectionHandler = { [weak self] c in
            guard let self = self else { return }
            self.conn?.cancel()
            self.conn = c
            self.resetEncoder()
            self.link = "\(c.endpoint)".contains("127.0.0.1") ? "USB" : "Wi-Fi"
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
        if let v = j["bitrate"] as? Double, v != bitrate { bitrate = v; reload = true }
        if let v = j["blur"] as? Bool { blur = v }
        if let v = j["rtt"] as? Double { rtt = v }
        if let t = j["ping"] as? Double, let c = conn,
           let d = try? JSONSerialization.data(withJSONObject: ["pong": t]) {
            c.send(content: packet(1, d), completion: .idempotent)
        }
        if reload { configure() }
        guard j["zoom"] != nil || j["torch"] != nil, let d = device, (try? d.lockForConfiguration()) != nil else { return }
        if let z = j["zoom"] as? Double {
            d.videoZoomFactor = max(1, min(CGFloat(z), d.maxAvailableVideoZoomFactor))
        }
        if let t = j["torch"] as? Bool, d.hasTorch { d.torchMode = t ? .on : .off }
        d.unlockForConfiguration()
    }

    private func packet(_ type: UInt8, _ body: Data) -> Data {
        var p = Data([type])
        var n = UInt32(body.count).bigEndian
        p.append(Data(bytes: &n, count: 4))
        p.append(body)
        return p
    }

    private func makeEncoder(_ w: Int32, _ h: Int32) {
        resetEncoder()
        size = (w, h)
        VTCompressionSessionCreate(allocator: nil, width: w, height: h, codecType: kCMVideoCodecType_H264,
            encoderSpecification: nil, imageBufferAttributes: nil, compressedDataAllocator: nil,
            outputCallback: nil, refcon: nil, compressionSessionOut: &encoder)
        guard let e = encoder else { return }
        let props: [CFString: Any] = [
            kVTCompressionPropertyKey_RealTime: true,
            kVTCompressionPropertyKey_AllowFrameReordering: false,
            kVTCompressionPropertyKey_ProfileLevel: kVTProfileLevel_H264_High_AutoLevel,
            kVTCompressionPropertyKey_AverageBitRate: Int(bitrate * 1_000_000),
            kVTCompressionPropertyKey_MaxKeyFrameInterval: fps * 2,
            kVTCompressionPropertyKey_ExpectedFrameRate: fps
        ]
        VTSessionSetProperties(e, propertyDictionary: props as CFDictionary)
    }

    // Đổi dữ liệu của bộ nén sang dạng Annex B (có mã bắt đầu 00 00 00 01)
    private func annexB(_ sb: CMSampleBuffer) -> Data? {
        guard let block = CMSampleBufferGetDataBuffer(sb), let fmt = CMSampleBufferGetFormatDescription(sb) else { return nil }
        let start = Data([0, 0, 0, 1])
        var out = Data()
        let att = CMSampleBufferGetSampleAttachmentsArray(sb, createIfNecessary: false) as? [[CFString: Any]]
        if !(att?.first?[kCMSampleAttachmentKey_NotSync] as? Bool ?? false) {
            for i in 0..<2 {
                var ptr: UnsafePointer<UInt8>?
                var n = 0
                CMVideoFormatDescriptionGetH264ParameterSetAtIndex(fmt, parameterSetIndex: i,
                    parameterSetPointerOut: &ptr, parameterSetSizeOut: &n,
                    parameterSetCountOut: nil, nalUnitHeaderLengthOut: nil)
                if let p = ptr { out.append(start); out.append(p, count: n) }
            }
        }
        var raw = [UInt8](repeating: 0, count: CMBlockBufferGetDataLength(block))
        CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: raw.count, destination: &raw)
        var i = 0
        while i + 4 <= raw.count {
            let n = raw[i..<i+4].reduce(0) { $0 << 8 | Int($1) }
            guard i + 4 + n <= raw.count else { break }
            out.append(start)
            out.append(contentsOf: raw[(i+4)..<(i+4+n)])
            i += 4 + n
        }
        return out
    }

    private func blurred(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        try? VNImageRequestHandler(cvPixelBuffer: pb, options: [:]).perform([segment])
        guard let mask = segment.results?.first?.pixelBuffer else { return nil }
        let img = CIImage(cvPixelBuffer: pb)
        let m = CIImage(cvPixelBuffer: mask)
        let fit = m.transformed(by: CGAffineTransform(scaleX: img.extent.width / m.extent.width,
                                                      y: img.extent.height / m.extent.height))
        let bg = img.clampedToExtent().applyingGaussianBlur(sigma: Double(img.extent.height) / 60).cropped(to: img.extent)
        let mixed = img.applyingFilter("CIBlendWithMask",
            parameters: [kCIInputBackgroundImageKey: bg, kCIInputMaskImageKey: fit])
        let w = CVPixelBufferGetWidth(pb), h = CVPixelBufferGetHeight(pb)
        if pool == nil || poolSize != (w, h) {
            let attrs: [CFString: Any] = [
                kCVPixelBufferWidthKey: w, kCVPixelBufferHeightKey: h,
                kCVPixelBufferPixelFormatTypeKey: CVPixelBufferGetPixelFormatType(pb),
                kCVPixelBufferIOSurfacePropertiesKey: [String: Any]()
            ]
            CVPixelBufferPoolCreate(nil, nil, attrs as CFDictionary, &pool)
            poolSize = (w, h)
        }
        var out: CVPixelBuffer?
        if let p = pool { CVPixelBufferPoolCreatePixelBuffer(nil, p, &out) }
        if let o = out { ci.render(mixed, to: o) }
        return out
    }

    func captureOutput(_ o: AVCaptureOutput, didOutput sb: CMSampleBuffer, from c: AVCaptureConnection) {
        guard let conn = conn, let pb = CMSampleBufferGetImageBuffer(sb) else { return }
        let w = Int32(CVPixelBufferGetWidth(pb)), h = Int32(CVPixelBufferGetHeight(pb))
        // 2K: quay 4K rồi bộ nén tự thu xuống 2560x1440
        let scale = res == "2K" && w > 2560
        let ow: Int32 = scale ? 2560 : w, oh: Int32 = scale ? 1440 : h
        let dt = Date().timeIntervalSince(mark)
        if dt >= 1 {
            let signal = rtt < 20 && dropped == 0 ? "Tốt" : (rtt < 60 ? "Trung bình" : "Yếu")
            show(String(format: "%dx%d · %.0f fps · %.1f Mbps\n%@ · trễ mạng %.0f ms · bỏ %d khung · %@",
                        ow, oh, Double(frames) / dt, Double(bytes) * 8 / dt / 1e6, link, rtt, dropped, signal))
            frames = 0; bytes = 0; dropped = 0; mark = Date()
        }
        // Mạng nghẽn thì bỏ khung TRƯỚC khi nén, để không hỏng hình và không trễ dồn
        if inflight >= 4 { dropped += 1; return }
        if encoder == nil || size != (ow, oh) { makeEncoder(ow, oh) }
        guard let e = encoder else { return }
        let image = blur ? (blurred(pb) ?? pb) : pb
        inflight += 1
        let id = epoch
        let status = VTCompressionSessionEncodeFrame(e, imageBuffer: image,
            presentationTimeStamp: CMSampleBufferGetPresentationTimeStamp(sb),
            duration: .invalid, frameProperties: nil, infoFlagsOut: nil) { [weak self] st, _, out in
            self?.q.async {
                guard let self = self, id == self.epoch else { return }
                guard st == noErr, let out = out, let body = self.annexB(out) else { self.resetEncoder(); return }
                let p = self.packet(0, body)
                conn.send(content: p, completion: .contentProcessed { [weak self] _ in
                    guard let self = self, id == self.epoch else { return }
                    self.inflight -= 1
                    self.frames += 1
                    self.bytes += p.count
                })
            }
        }
        if status != noErr { resetEncoder() }
    }
}
