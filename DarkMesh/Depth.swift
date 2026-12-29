import AVFoundation
import simd

/// Gather each rectified pixel from its corresponding measured location.
/// Apple's radial magnification table is sampled in calibration coordinates.
struct RadialCalibration {
    var center: SIMD2<Float>
    var dimensions: SIMD2<Float>
    var table: [Float]

    func source(_ pixel: SIMD2<Float>, size: SIMD2<Float>) -> SIMD2<Float> {
        guard table.count >= 2 else { return pixel }
        let scale = dimensions / size
        let delta = pixel * scale - center
        let radius = simd_length(simd_max(center,dimensions-center))
        guard radius > 0 else { return pixel }
        let position = min(1,simd_length(delta)/radius)*Float(table.count-1)
        let index = min(table.count-2,Int(position))
        let factor = table[index] + (table[index+1]-table[index])*(position-Float(index))
        return (center + delta*(1+factor))/scale
    }
}

struct Lens {
    // Normalized intrinsics in the sensor's native landscape orientation.
    var fx: Float = 1, fy: Float = 1, cx: Float = 0.5, cy: Float = 0.5
    var aspect: Float = 4/3
    var closeUp = false
    var correction: RadialCalibration?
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
            var x = x, y = y
            if let correction {
                let source = correction.source([Float(x)+0.5,Float(y)+0.5],size:[Float(w),Float(h)])
                guard source.x >= 0, source.y >= 0, source.x < Float(w), source.y < Float(h) else { return .nan }
                x = Int(source.x)
                y = Int(source.y)
            }
            if let c, c[y*row+x] == 0 { return .nan }
            let d = z[y*stride+x]
            return d > (closeUp ? 0.10 : 0.08) && d <= limit ? d : .nan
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
            let edge = factor * min(x,y,z)
            let threshold = closeUp ? min(0.016,0.004+edge) : min(0.16,0.024+edge)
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
                    if abs(d-center) < (closeUp ? 0.008 : 0.05) { window.append(d) }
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
    let front: Bool
    init(front: Bool) { self.front = front; super.init() }
    var rejected: ((String) -> Void)?
    private var reportedFormat = false
    private let depth = AVCaptureDepthDataOutput()
    private let video = AVCaptureVideoDataOutput()
    private var sync: AVCaptureDataOutputSynchronizer?
    var receive: ((CVPixelBuffer, Lens, Double, CVPixelBuffer?) -> Void)?

    func start(on queue: DispatchQueue) throws {
        if session.inputs.isEmpty {
            let type: AVCaptureDevice.DeviceType = front ? .builtInTrueDepthCamera : .builtInLiDARDepthCamera
            guard let device = AVCaptureDevice.default(type, for: .video, position: front ? .front : .back) else {
                throw front ? CaptureIssue.noTrueDepth : CaptureIssue.noDevice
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
        if front {
            // The captured geometry and IMU use the same unmirrored sensor basis.
            for connection in video.connections + depth.connections {
                if connection.isVideoMirroringSupported {
                    connection.automaticallyAdjustsVideoMirroring = false
                    connection.isVideoMirrored = false
                }
                if connection.isVideoRotationAngleSupported(0) { connection.videoRotationAngle = 0 }
            }
        }
        let choices = device.formats.flatMap { format in
            format.supportedDepthDataFormats.compactMap { d -> (AVCaptureDevice.Format, AVCaptureDevice.Format)? in
                let kind = CMFormatDescriptionGetMediaSubType(d.formatDescription)
                guard kind == kCVPixelFormatType_DepthFloat32 || (front && kind == kCVPixelFormatType_DepthFloat16),
                      CMFormatDescriptionGetMediaSubType(format.formatDescription) == kCVPixelFormatType_420YpCbCr8BiPlanarFullRange,
                      front || !format.isVideoBinned else { return nil }
                return (format,d)
            }
        }
        func score(_ pair: (AVCaptureDevice.Format, AVCaptureDevice.Format)) -> Int {
            let size = CMVideoFormatDescriptionGetDimensions(pair.0.formatDescription)
            let width = CMVideoFormatDescriptionGetDimensions(pair.1.formatDescription).width
            if front {
                let native = CMFormatDescriptionGetMediaSubType(pair.1.formatDescription) == kCVPixelFormatType_DepthFloat32
                return Int(width)*100 + (native ? 10 : 0) - abs(Int(size.width)-1280) - abs(Int(size.width*3-size.height*4))
            }
            return Int(width)*100 - abs(Int(size.width)-1920) - abs(Int(size.width*3-size.height*4))
        }
        guard let pair = choices.max(by: { score($0) < score($1) }) else { throw front ? CaptureIssue.noTrueDepth : CaptureIssue.noDevice }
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
        let raw = d.depthData
        if front && raw.depthDataAccuracy != .absolute {
            rejected?("前置仅返回相对深度 · 暂停测量和建图")
            return
        }
        let metric = raw.depthDataType == kCVPixelFormatType_DepthFloat32 ? raw :
            raw.converting(toDepthDataType:kCVPixelFormatType_DepthFloat32)
        var lens = Lens(k.intrinsicMatrix,k.intrinsicMatrixReferenceDimensions)
        lens.closeUp = front
        if front, let data = k.lensDistortionLookupTable {
            let dims = k.intrinsicMatrixReferenceDimensions, center = k.lensDistortionCenter
            let values = data.withUnsafeBytes { Array($0.bindMemory(to:Float.self)) }
            lens.correction = RadialCalibration(center:[Float(center.x),Float(center.y)],
                dimensions:[Float(dims.width),Float(dims.height)],table:values)
        }
        if front && !reportedFormat {
            reportedFormat = true
            let pixels = metric.depthDataMap
            print("DarkMesh TrueDepth metric \(CVPixelBufferGetWidth(pixels))x\(CVPixelBufferGetHeight(pixels)), radial LUT=\(lens.correction != nil)")
        }
        let v = data.synchronizedData(for: video) as? AVCaptureSynchronizedSampleBufferData
        let image = v.flatMap { $0.sampleBufferWasDropped ? nil : CMSampleBufferGetImageBuffer($0.sampleBuffer) }
        receive?(metric.depthDataMap,lens,d.timestamp.seconds,front ? nil : image)
    }
    enum CaptureIssue: LocalizedError {
        case noDevice, noTrueDepth, failed
        var errorDescription: String? {
            switch self {
            case .noDevice: return "需要支持 LiDAR 的 iPhone"
            case .noTrueDepth: return "前置 TrueDepth 或所需深度格式不可用"
            case .failed: return "深度相机启动失败"
            }
        }
    }
}
#endif
