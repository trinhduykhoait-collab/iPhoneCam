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
            .overlay {
                if s.dark { Color.black.ignoresSafeArea().onTapGesture { s.setScreen(off: false) } }
            }
            .statusBar(hidden: s.dark)
            .onAppear {
                UIApplication.shared.isIdleTimerDisabled = true
                UIDevice.current.isBatteryMonitoringEnabled = true
                s.start()
            }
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
    @Published var dark = false
    private var screenOff = false
    private var brightness: CGFloat = 0.5

    func setScreen(off: Bool) {
        DispatchQueue.main.async {
            guard off != self.dark else { return }
            if off { self.brightness = UIScreen.main.brightness }
            UIScreen.main.brightness = off ? 0 : self.brightness
            self.dark = off
            self.q.async { self.screenOff = off }
        }
    }
    private let q = DispatchQueue(label: "camlink")   // mọi xử lý chạy trên queue này
    private let output = AVCaptureVideoDataOutput()
    private var encoder: VTCompressionSession?
    private var size = (Int32(0), Int32(0))
    private var epoch = 0, inflight = 0
    private var frames = 0, bytes = 0, dropped = 0, rtt = 0.0, mark = Date()
    private var link = ""
    private var blur = 0.0, teeth = 0.0
    private let analysis = DispatchQueue(label: "camlink.vision", qos: .userInitiated)
    private var analyzing = false
    private var mask: CIImage?
    private var lips: [[CGPoint]] = []
    private let ci = CIContext(options: [.cacheIntermediates: false, .workingColorSpace: NSNull()])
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
        mask = nil
        lips = []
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
            if let d = try? JSONSerialization.data(withJSONObject: ["hello": UIDevice.current.name, "ver": 4]) {
                c.send(content: self.packet(1, d), completion: .idempotent)
            }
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
                self.setScreen(off: false)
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
        if let v = j["bitrate"] as? Double, v != bitrate { bitrate = v; resetEncoder() }
        if let v = j["blur"] as? Double { blur = v }
        if let v = j["teeth"] as? Double { teeth = v }
        if let v = j["screen"] as? Bool { setScreen(off: !v) }
        if let v = j["rtt"] as? Double { rtt = v }
        if let t = j["ping"] as? Double, let c = conn,
           let d = try? JSONSerialization.data(withJSONObject:
               ["pong": t, "ver": 4, "screen": !screenOff,
                "battery": Int(UIDevice.current.batteryLevel * 100), "person": mask != nil, "faces": lips.count] as [String: Any]) {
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

    // Nhận diện chạy ở luồng riêng; khung hình dùng kết quả mới nhất nên không phải chờ
    private func analyze(_ pb: CVPixelBuffer) {
        guard !analyzing else { return }
        analyzing = true
        let wantMask = blur > 0, wantFace = teeth > 0
        let id = epoch
        analysis.async {
            let face = VNDetectFaceLandmarksRequest()
            var requests: [VNRequest] = []
            if wantMask { requests.append(self.segment) }
            if wantFace { requests.append(face) }
            try? VNImageRequestHandler(cvPixelBuffer: pb, orientation: .right, options: [:]).perform(requests)
            let m = wantMask ? self.segment.results?.first.map { CIImage(cvPixelBuffer: $0.pixelBuffer).oriented(.left) } : nil
            let size = CGSize(width: CVPixelBufferGetWidth(pb) / 4, height: CVPixelBufferGetHeight(pb) / 4)
            let mouths = (face.results ?? []).compactMap { $0.landmarks?.innerLips?
                .pointsInImage(imageSize: CGSize(width: size.height, height: size.width))
                .map { CGPoint(x: size.width - $0.y, y: $0.x) } }
            self.q.async {
                self.analyzing = false
                guard id == self.epoch else { return }
                self.mask = m.flatMap { new -> CIImage? in
                    var mixed = new
                    if let old = self.mask, old.extent == new.extent {
                        mixed = old.applyingFilter("CIDissolveTransition",
                            parameters: [kCIInputTargetImageKey: new, kCIInputTimeKey: 0.65])
                    }
                    // kết xuất ngay để các phép trộn không nối chuỗi dài mãi
                    return self.ci.createCGImage(mixed, from: new.extent).map { CIImage(cgImage: $0) }
                }
                self.lips = mouths
            }
        }
    }

    private func whiten(_ img: CIImage) -> CIImage {
        let w = Int(img.extent.width) / 4, h = Int(img.extent.height) / 4
        guard !lips.isEmpty, let g = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue) else { return img }
        g.setFillColor(gray: 1, alpha: 1)
        g.setStrokeColor(gray: 1, alpha: 1)
        g.setLineWidth(2)
        for points in lips { g.addLines(between: points); g.closePath(); g.drawPath(using: .fillStroke) }
        guard let cg = g.makeImage() else { return img }
        let area = CIImage(cgImage: cg).applyingGaussianBlur(sigma: 1.5)
            .transformed(by: CGAffineTransform(scaleX: 4, y: 4)).cropped(to: img.extent)
        // Chỉ lấy điểm đủ sáng trong miệng (răng), bỏ khoang miệng tối
        let lum = CIVector(x: 0, y: 3, z: 1, w: 0)  // răng sáng hơn lợi và lưỡi
        let bright = img.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": lum, "inputGVector": lum, "inputBVector": lum,
            "inputBiasVector": CIVector(x: -1.4, y: -1.4, z: -1.4, w: 0)
        ]).applyingFilter("CIColorClamp")
        let toothMask = area.applyingFilter("CIMultiplyCompositing", parameters: [kCIInputBackgroundImageKey: bright])
        let k = teeth / 100
        let white = img.applyingFilter("CIColorControls", parameters: [
            kCIInputSaturationKey: 1 - 0.85 * k, kCIInputBrightnessKey: 0.18 * k, kCIInputContrastKey: 1.0])
            .applyingFilter("CIColorMatrix", parameters: ["inputBiasVector": CIVector(x: 0, y: 0, z: 0.05 * k, w: 0)])
        return white.applyingFilter("CIBlendWithMask",
            parameters: [kCIInputBackgroundImageKey: img, kCIInputMaskImageKey: toothMask])
    }

    private func effects(_ pb: CVPixelBuffer) -> CVPixelBuffer? {
        analyze(pb)
        var mixed = CIImage(cvPixelBuffer: pb)
        let extent = mixed.extent
        if teeth > 0 { mixed = whiten(mixed) }
        if blur > 0, let m = mask {
            let soft = m.clampedToExtent().applyingGaussianBlur(sigma: 2).cropped(to: m.extent)
            let fit = soft.transformed(by: CGAffineTransform(scaleX: extent.width / m.extent.width,
                                                          y: extent.height / m.extent.height))
            // Làm mờ trên ảnh thu nhỏ 1/4 rồi phóng lại: nhẹ hơn nhiều
            let small = mixed.transformed(by: CGAffineTransform(scaleX: 0.25, y: 0.25))
            let bg = small.clampedToExtent()
                .applyingGaussianBlur(sigma: blur / 100 * Double(extent.height) / 120)
                .transformed(by: CGAffineTransform(scaleX: 4, y: 4)).cropped(to: extent)
            mixed = mixed.applyingFilter("CIBlendWithMask",
                parameters: [kCIInputBackgroundImageKey: bg, kCIInputMaskImageKey: fit])
        }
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
        if let o = out {
            CVBufferPropagateAttachments(pb, o)
            ci.render(mixed, to: o)
        }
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
            show("Bản 4 · mờ \(Int(blur))% · răng \(Int(teeth))% · mặt: \(lips.count)\n" + String(format: "%dx%d · %.0f fps · %.1f Mbps\n%@ · trễ mạng %.0f ms · bỏ %d khung · %@",
                        ow, oh, Double(frames) / dt, Double(bytes) * 8 / dt / 1e6, link, rtt, dropped, signal))
            frames = 0; bytes = 0; dropped = 0; mark = Date()
        }
        // Mạng nghẽn thì bỏ khung TRƯỚC khi nén, để không hỏng hình và không trễ dồn
        if inflight >= 4 { dropped += 1; return }
        if encoder == nil || size != (ow, oh) { makeEncoder(ow, oh) }
        guard let e = encoder else { return }
        let image = blur > 0 || teeth > 0 ? (effects(pb) ?? pb) : pb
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
