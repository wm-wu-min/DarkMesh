import AVFoundation
import simd

struct Lens {
    // Normalized intrinsics in the sensor's native landscape orientation.
    var fx: Float = 1, fy: Float = 1, cx: Float = 0.5, cy: Float = 0.5
    var aspect: Float = 4/3
    init() {}
    init(_ k: simd_float3x3, _ size: CGSize) {
        let w = Float(size.width), h = Float(size.height)
        fx = k[0,0]/w
        fy = k[1,1]/h
        cx = k[2,0]/w
        cy = k[2,1]/h
        aspect = w/h
    }

    func grid(_ depth: CVPixelBuffer, confidence: CVPixelBuffer?, step: Int, limit: Float) -> (DepthGrid, SIMD3<Float>?) {
        let w = CVPixelBufferGetWidth(depth), h = CVPixelBufferGetHeight(depth)
        let empty = DepthGrid(width:0,height:0,points:[],triangles:[])
        guard w >= 3, h >= 3, step > 0, step <= min(w,h), fx > 0, fy > 0,
              CVPixelBufferGetPixelFormatType(depth) == kCVPixelFormatType_DepthFloat32 else { return (empty,nil) }
        if let confidence {
            guard CVPixelBufferGetWidth(confidence) == w, CVPixelBufferGetHeight(confidence) == h else { return (empty,nil) }
        }
        guard CVPixelBufferLockBaseAddress(depth,.readOnly) == kCVReturnSuccess else { return (empty,nil) }
        if let confidence { CVPixelBufferLockBaseAddress(confidence, .readOnly) }
        defer {
            CVPixelBufferUnlockBaseAddress(depth, .readOnly)
            if let confidence { CVPixelBufferUnlockBaseAddress(confidence, .readOnly) }
        }
        let stride = CVPixelBufferGetBytesPerRow(depth)/4
        let z = CVPixelBufferGetBaseAddress(depth)!.assumingMemoryBound(to: Float.self)
        let c = confidence.flatMap { CVPixelBufferGetBaseAddress($0)?.assumingMemoryBound(to: UInt8.self) }
        let row = confidence.map { CVPixelBufferGetBytesPerRow($0) } ?? 0
        let nx = w / step, ny = h / step
        var p = [SIMD3<Float>](repeating: .init(repeating: .nan), count: nx*ny)
        var indices: [UInt32] = []
        indices.reserveCapacity(nx*ny*6)
        @inline(__always) func read(_ x: Int, _ y: Int) -> Float {
            if let c, c[y*row+x] == 0 { return .nan }
            let d = z[y*stride+x]
            return d > 0.08 && d <= limit ? d : .nan
        }
        for j in 0..<ny {
            let y = j*step + step/2
            let v = (cy - (Float(y)+0.5)/Float(h))/fy
            for i in 0..<nx {
                let x = i*step + step/2
                let d = read(x,y)
                if d.isFinite {
                    let u = ((Float(x)+0.5)/Float(w) - cx)/fx
                    p[j*nx+i] = [u*d, v*d, -d]
                }
            }
        }
        // Reject discontinuities, including the diagonal. Do not bridge invalid returns.
        let factor = min(0.09, 2.6 * Float(step) / (fx*Float(w)))
        @inline(__always) func triangle(_ a: Int, _ b: Int, _ c: Int) {
            let x = -p[a].z, y = -p[b].z, z = -p[c].z
            let threshold = min(0.16, 0.024 + factor * min(x,y,z))
            guard abs(x-y) < threshold, abs(y-z) < threshold, abs(z-x) < threshold else { return }
            indices.append(UInt32(a)); indices.append(UInt32(b)); indices.append(UInt32(c))
        }
        for j in 1..<ny {
            for i in 1..<nx {
                let d = j*nx+i, a = d-nx-1, b = d-nx, c = d-1
                if !p[b].z.isFinite || !p[c].z.isFinite || abs(p[a].z-p[d].z) < abs(p[b].z-p[c].z) {
                    triangle(a,c,d); triangle(a,d,b)
                } else {
                    triangle(a,c,b); triangle(b,c,d)
                }
            }
        }
        let center = read(w/2,h/2)
        var hit: SIMD3<Float>?
        if center.isFinite {
            var window: [Float] = []
            for y in h/2-1...h/2+1 {
                for x in w/2-1...w/2+1 {
                    let d = read(x,y)
                    if abs(d-center) < 0.05 { window.append(d) }
                }
            }
            let d = window.sorted()[window.count/2]
            hit = SIMD3((0.5-cx)/fx, (cy-0.5)/fy, -1)*d
        }
        let offset = Float(step/2) + 0.5
        let k = SIMD4(fx*Float(w), fy*Float(h), cx*Float(w)-offset, cy*Float(h)-offset) / Float(step)
        return (DepthGrid(width: nx,height: ny,points: p,triangles: indices,intrinsics: k), hit)
    }
}

#if os(iOS)
/// Runs instead of ARSession when the user explicitly selects depth-only tracking.
final class DirectCapture: NSObject, AVCaptureDataOutputSynchronizerDelegate {
    let session = AVCaptureSession()
    private let depth = AVCaptureDepthDataOutput()
    private let video = AVCaptureVideoDataOutput()
    private var sync: AVCaptureDataOutputSynchronizer?
    var receive: ((CVPixelBuffer, Lens, Double, CVPixelBuffer?) -> Void)?

    func start(on queue: DispatchQueue) throws {
        if session.inputs.isEmpty {
            guard let device = AVCaptureDevice.default(.builtInLiDARDepthCamera, for: .video, position: .back) else {
                throw CaptureIssue.noDevice
            }
            let input = try AVCaptureDeviceInput(device: device)
            try configure(input, device, queue)
        }
        session.startRunning()
        if !session.isRunning { throw CaptureIssue.failed }
    }

    private func configure(_ input: AVCaptureDeviceInput, _ device: AVCaptureDevice, _ queue: DispatchQueue) throws {
        session.beginConfiguration()
        defer { session.commitConfiguration() }
        session.sessionPreset = .inputPriority
        video.videoSettings = [kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr8BiPlanarFullRange]
        video.alwaysDiscardsLateVideoFrames = true
        depth.isFilteringEnabled = false
        depth.alwaysDiscardsLateDepthData = true
        guard session.canAddInput(input) else { throw CaptureIssue.failed }
        session.addInput(input)
        guard session.canAddOutput(video) else { throw CaptureIssue.failed }
        session.addOutput(video)
        guard session.canAddOutput(depth) else { throw CaptureIssue.failed }
        session.addOutput(depth)
        let choices = device.formats.flatMap { format in
            format.supportedDepthDataFormats.compactMap { d -> (AVCaptureDevice.Format, AVCaptureDevice.Format)? in
                guard CMFormatDescriptionGetMediaSubType(d.formatDescription) == kCVPixelFormatType_DepthFloat32,
                      CMFormatDescriptionGetMediaSubType(format.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                      !format.isVideoBinned else { return nil }
                return (format,d)
            }
        }
        func score(_ pair: (AVCaptureDevice.Format, AVCaptureDevice.Format)) -> Int {
            let size = CMVideoFormatDescriptionGetDimensions(pair.0.formatDescription)
            let width = CMVideoFormatDescriptionGetDimensions(pair.1.formatDescription).width
            return Int(width)*100 - abs(Int(size.width)-1920) - abs(Int(size.width*3-size.height*4))
        }
        guard let pair = choices.max(by: { score($0) < score($1) }) else { throw CaptureIssue.noDevice }
        try device.lockForConfiguration()
        device.activeFormat = pair.0
        device.activeDepthDataFormat = pair.1
        device.unlockForConfiguration()
        sync = AVCaptureDataOutputSynchronizer(dataOutputs: [depth,video])
        sync?.setDelegate(self, queue: queue)
    }

    func dataOutputSynchronizer(_ synchronizer: AVCaptureDataOutputSynchronizer,
                                didOutput data: AVCaptureSynchronizedDataCollection) {
        guard let d = data.synchronizedData(for: depth) as? AVCaptureSynchronizedDepthData,
              !d.depthDataWasDropped, let k = d.depthData.cameraCalibrationData else { return }
        let v = data.synchronizedData(for: video) as? AVCaptureSynchronizedSampleBufferData
        let image = v.flatMap { $0.sampleBufferWasDropped ? nil : CMSampleBufferGetImageBuffer($0.sampleBuffer) }
        receive?(d.depthData.depthDataMap,Lens(k.intrinsicMatrix,k.intrinsicMatrixReferenceDimensions),d.timestamp.seconds,image)
    }
    enum CaptureIssue: LocalizedError {
        case noDevice, failed
        var errorDescription: String? { self == .noDevice ? "需要支持 LiDAR 的 iPhone" : "深度相机启动失败" }
    }
}
#endif
