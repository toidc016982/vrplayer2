import AVFoundation
import CoreVideo
import Foundation

#if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
import Libavcodec
import Libavformat
import Libavutil
import Libswresample
import Libswscale

private let kAVNoPTSValue: Int64 = Int64.min
private let kAVErrorEOF: Int32 = -Int32(0x20464F45) // -('E' | ('O'<<8) | ('F'<<16) | (' '<<24))
private let kAVErrorEAGAIN: Int32 = -EAGAIN

private let ffmpegNetworkOnce: Void = {
    avformat_network_init()
}()

private let videotoolboxGetFormat: @convention(c) (
    UnsafeMutablePointer<AVCodecContext>?,
    UnsafePointer<AVPixelFormat>?
) -> AVPixelFormat = { _, pixFmts in
    guard let pixFmts else { return AV_PIX_FMT_NONE }
    var ptr = pixFmts
    var fallback = AV_PIX_FMT_NONE
    while ptr.pointee != AV_PIX_FMT_NONE {
        let fmt = ptr.pointee
        if fmt == AV_PIX_FMT_VIDEOTOOLBOX {
            return AV_PIX_FMT_VIDEOTOOLBOX
        }
        if fallback == AV_PIX_FMT_NONE,
           let desc = av_pix_fmt_desc_get(fmt),
           (desc.pointee.flags & UInt64(AV_PIX_FMT_FLAG_HWACCEL)) == 0 {
            fallback = fmt
        }
        ptr = ptr.advanced(by: 1)
    }
    return fallback
}

/// FFmpeg + libdav1d (AV1) + VideoToolbox player engine outputting NV12/YUV420P CVPixelBuffers for Metal.
final class FFmpegVideoEngine: NSObject, ObservableObject, VRVideoEngineProtocol {
    @Published private(set) var hasVideo: Bool = false
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var duration: Double = 0
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var videoResolution: CGSize = .zero
    @Published private(set) var currentTitle: String = "Lưới cân chỉnh 360°"
    @Published private(set) var errorMessage: String?
    @Published private(set) var activeBackendName: String = "FFmpeg / dav1d"

    @Published var isLooping: Bool = true
    @Published var isMuted: Bool = false {
        didSet { audioEngine.mainMixerNode.outputVolume = isMuted ? 0 : 1 }
    }
    @Published var playbackRate: Float = 1.0 {
        didSet { timePitchNode.rate = playbackRate }
    }

    private let decodeQueue = DispatchQueue(label: "com.vrplayer2.ffmpeg.decode", qos: .userInitiated)
    private let bufferLock = NSLock()
    private var latestPixelBuffer: CVPixelBuffer?
    private var hasNewBuffer: Bool = false

    private var fmtCtx: UnsafeMutablePointer<AVFormatContext>?
    private var videoCodecCtx: UnsafeMutablePointer<AVCodecContext>?
    private var audioCodecCtx: UnsafeMutablePointer<AVCodecContext>?
    private var swrCtx: OpaquePointer?
    private var swsCtx: UnsafeMutablePointer<SwsContext>?
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth: Int = 0
    private var poolHeight: Int = 0
    private var poolPixelFormat: OSType = 0
    private var lastPublishedPTS: Double = -1

    private var videoStreamIndex: Int32 = -1
    private var audioStreamIndex: Int32 = -1
    private var videoTimeBase: Double = 1.0 / 30.0
    private var audioTimeBase: Double = 1.0 / 48000.0

    private let audioEngine = AVAudioEngine()
    private let audioPlayerNode = AVAudioPlayerNode()
    private let timePitchNode = AVAudioUnitTimePitch()
    private let audioFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    private var pendingAudioBuffers: Int = 0
    private let audioQueueLock = NSLock()

    private var activeSecurityURL: URL?
    private var loadGeneration: Int = 0
    private var isPausedInternal: Bool = true
    private var pendingSeekSeconds: Double?
    private var loopRunning: Bool = false

    // Wall-clock PTS sync
    private var syncBasePTS: Double = 0
    private var syncBaseHostTime: CFAbsoluteTime = 0
    private var hasSyncAnchor: Bool = false

    override init() {
        super.init()
        _ = ffmpegNetworkOnce
        setupAudioGraph()
    }

    deinit {
        unload()
    }

    private func setupAudioGraph() {
        audioEngine.attach(audioPlayerNode)
        audioEngine.attach(timePitchNode)
        audioEngine.connect(audioPlayerNode, to: timePitchNode, format: audioFormat)
        audioEngine.connect(timePitchNode, to: audioEngine.mainMixerNode, format: audioFormat)
    }

    private func startAudioEngineIfNeeded() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        try? session.setActive(true)
        if !audioEngine.isRunning {
            try? audioEngine.start()
        }
        audioEngine.mainMixerNode.outputVolume = isMuted ? 0 : 1
        timePitchNode.rate = playbackRate
    }

    func load(url: URL, startPosition: Double = 0, autoPlay: Bool = true) {
        unload()
        errorMessage = nil
        currentTitle = url.lastPathComponent
        loadGeneration += 1
        let gen = loadGeneration

        if url.startAccessingSecurityScopedResource() {
            activeSecurityURL = url
        }

        isPausedInternal = !autoPlay
        pendingSeekSeconds = startPosition > 1 ? startPosition : nil
        hasVideo = true
        isPlaying = autoPlay

        decodeQueue.async { [weak self] in
            self?.openAndRun(url: url, generation: gen)
        }
    }

    func unload() {
        loadGeneration += 1
        loopRunning = false
        isPausedInternal = true

        audioPlayerNode.stop()
        if audioEngine.isRunning {
            audioEngine.pause()
        }

        decodeQueue.sync {
            cleanupFFmpegContexts()
        }

        bufferLock.lock()
        latestPixelBuffer = nil
        hasNewBuffer = false
        bufferLock.unlock()

        if let activeSecurityURL {
            activeSecurityURL.stopAccessingSecurityScopedResource()
            self.activeSecurityURL = nil
        }

        DispatchQueue.main.async {
            self.hasVideo = false
            self.isPlaying = false
            self.duration = 0
            self.currentTime = 0
            self.videoResolution = .zero
            self.currentTitle = "Lưới cân chỉnh 360°"
        }
    }

    func play() {
        guard hasVideo else { return }
        startAudioEngineIfNeeded()
        isPausedInternal = false
        hasSyncAnchor = false
        if !audioPlayerNode.isPlaying {
            audioPlayerNode.play()
        }
        DispatchQueue.main.async {
            self.isPlaying = true
        }
    }

    func pause() {
        isPausedInternal = true
        hasSyncAnchor = false
        audioPlayerNode.pause()
        DispatchQueue.main.async {
            self.isPlaying = false
        }
    }

    func togglePlayPause() {
        if isPausedInternal {
            play()
        } else {
            pause()
        }
    }

    func seek(to seconds: Double) {
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        pendingSeekSeconds = clamped
        hasSyncAnchor = false
        audioPlayerNode.stop()
        if !isPausedInternal {
            audioPlayerNode.play()
        }
        DispatchQueue.main.async {
            self.currentTime = clamped
        }
    }

    func skip(by deltaSeconds: Double) {
        seek(to: currentTime + deltaSeconds)
    }

    func copyCurrentPixelBuffer() -> CVPixelBuffer? {
        bufferLock.lock()
        defer { bufferLock.unlock() }
        guard hasNewBuffer, let pb = latestPixelBuffer else { return nil }
        hasNewBuffer = false
        return pb
    }

    // MARK: - FFmpeg Pipeline

    private func cleanupFFmpegContexts() {
        if let swsCtx {
            sws_freeContext(swsCtx)
            self.swsCtx = nil
        }
        if let swrCtx {
            var tmp: OpaquePointer? = swrCtx
            swr_free(&tmp)
            self.swrCtx = nil
        }
        if let vCtx = videoCodecCtx {
            var tmp: UnsafeMutablePointer<AVCodecContext>? = vCtx
            avcodec_free_context(&tmp)
            self.videoCodecCtx = nil
        }
        if let aCtx = audioCodecCtx {
            var tmp: UnsafeMutablePointer<AVCodecContext>? = aCtx
            avcodec_free_context(&tmp)
            self.audioCodecCtx = nil
        }
        if let fCtx = fmtCtx {
            var tmp: UnsafeMutablePointer<AVFormatContext>? = fCtx
            avformat_close_input(&tmp)
            self.fmtCtx = nil
        }
        pixelBufferPool = nil
        poolWidth = 0
        poolHeight = 0
        poolPixelFormat = 0
        lastPublishedPTS = -1
        videoStreamIndex = -1
        audioStreamIndex = -1
    }

    private func openAndRun(url: URL, generation: Int) {
        guard generation == loadGeneration else { return }

        var fCtx: UnsafeMutablePointer<AVFormatContext>?
        var opts: OpaquePointer?
        if url.scheme?.hasPrefix("http") == true {
            av_dict_set(&opts, "reconnect", "1", 0)
            av_dict_set(&opts, "reconnect_streamed", "1", 0)
            av_dict_set(&opts, "reconnect_delay_max", "3", 0)
        }

        let openErr = avformat_open_input(&fCtx, url.isFileURL ? url.path : url.absoluteString, nil, &opts)
        if opts != nil { av_dict_free(&opts) }

        guard openErr >= 0, let fCtx else {
            reportError("FFmpeg không mở được tệp (mã \(openErr)).")
            return
        }
        self.fmtCtx = fCtx

        guard avformat_find_stream_info(fCtx, nil) >= 0 else {
            reportError("Không đọc được thông tin luồng video.")
            return
        }

        var vCodec: UnsafePointer<AVCodec>?
        let vIdx = av_find_best_stream(fCtx, AVMEDIA_TYPE_VIDEO, -1, -1, &vCodec, 0)
        guard vIdx >= 0, let vCodec else {
            reportError("Không tìm thấy luồng video hợp lệ trong tệp.")
            return
        }
        self.videoStreamIndex = vIdx

        guard let vCtx = avcodec_alloc_context3(vCodec) else {
            reportError("Không cấp phát được bộ giải mã video.")
            return
        }
        self.videoCodecCtx = vCtx

        let vStream = fCtx.pointee.streams[Int(vIdx)]!
        guard avcodec_parameters_to_context(vCtx, vStream.pointee.codecpar) >= 0 else {
            reportError("Không nạp được tham số bộ giải mã video.")
            return
        }

        vCtx.pointee.thread_count = 0 // Auto multi-thread (fast for libdav1d AV1)
        vCtx.pointee.thread_type = FF_THREAD_FRAME | FF_THREAD_SLICE

        // Enable VideoToolbox hardware acceleration when supported (H.264/HEVC/AV1 on A17+).
        var hwDeviceCtx: UnsafeMutablePointer<AVBufferRef>?
        let codecID = vCodec.pointee.id
        let isAV1 = (codecID == AV_CODEC_ID_AV1)
        var chosenBackend = isAV1 ? "FFmpeg / dav1d (AV1)" : "FFmpeg"
        if av_hwdevice_ctx_create(&hwDeviceCtx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) >= 0,
           let hwDeviceCtx {
            vCtx.pointee.hw_device_ctx = av_buffer_ref(hwDeviceCtx)
            vCtx.pointee.get_format = videotoolboxGetFormat
            chosenBackend = isAV1 ? "FFmpeg + VT / dav1d" : "FFmpeg + VideoToolbox"
        }

        guard avcodec_open2(vCtx, vCodec, nil) >= 0 else {
            if let hwDeviceCtx {
                var tmp: UnsafeMutablePointer<AVBufferRef>? = hwDeviceCtx
                av_buffer_unref(&tmp)
            }
            reportError("Không mở được bộ giải mã \(String(cString: vCodec.pointee.name)).")
            return
        }
        if let hwDeviceCtx {
            var tmp: UnsafeMutablePointer<AVBufferRef>? = hwDeviceCtx
            av_buffer_unref(&tmp)
        }

        let tb = vStream.pointee.time_base
        videoTimeBase = tb.den > 0 ? Double(tb.num) / Double(tb.den) : (1.0 / 30.0)
        let durSec = fCtx.pointee.duration > 0 ? Double(fCtx.pointee.duration) / Double(AV_TIME_BASE) : 0
        let res = CGSize(width: Int(vCtx.pointee.width), height: Int(vCtx.pointee.height))

        setupAudioStreamIfPresent(fCtx: fCtx)

        DispatchQueue.main.async {
            guard generation == self.loadGeneration else { return }
            self.activeBackendName = chosenBackend
            self.duration = durSec
            self.videoResolution = res
            if !self.isPausedInternal {
                self.startAudioEngineIfNeeded()
                self.audioPlayerNode.play()
            }
        }

        runDecodeLoop(fCtx: fCtx, vCtx: vCtx, generation: generation)
    }

    private func setupAudioStreamIfPresent(fCtx: UnsafeMutablePointer<AVFormatContext>) {
        var aCodec: UnsafePointer<AVCodec>?
        let aIdx = av_find_best_stream(fCtx, AVMEDIA_TYPE_AUDIO, -1, videoStreamIndex, &aCodec, 0)
        guard aIdx >= 0, let aCodec,
              let aCtx = avcodec_alloc_context3(aCodec) else {
            return
        }
        let aStream = fCtx.pointee.streams[Int(aIdx)]!
        guard avcodec_parameters_to_context(aCtx, aStream.pointee.codecpar) >= 0,
              avcodec_open2(aCtx, aCodec, nil) >= 0 else {
            var tmp: UnsafeMutablePointer<AVCodecContext>? = aCtx
            avcodec_free_context(&tmp)
            return
        }

        var outLayout = AVChannelLayout()
        av_channel_layout_default(&outLayout, 2)
        var inLayout = aCtx.pointee.ch_layout
        var swr: OpaquePointer?
        let ret = swr_alloc_set_opts2(
            &swr,
            &outLayout,
            AV_SAMPLE_FMT_FLTP,
            48000,
            &inLayout,
            aCtx.pointee.sample_fmt,
            aCtx.pointee.sample_rate,
            0,
            nil
        )
        av_channel_layout_uninit(&outLayout)

        guard ret >= 0, let swr, swr_init(swr) >= 0 else {
            if let swr {
                var tmp: OpaquePointer? = swr
                swr_free(&tmp)
            }
            var tmpCtx: UnsafeMutablePointer<AVCodecContext>? = aCtx
            avcodec_free_context(&tmpCtx)
            return
        }

        self.audioStreamIndex = aIdx
        self.audioCodecCtx = aCtx
        self.swrCtx = swr
        let atb = aStream.pointee.time_base
        self.audioTimeBase = atb.den > 0 ? Double(atb.num) / Double(atb.den) : (1.0 / 48000.0)
    }

    private func runDecodeLoop(
        fCtx: UnsafeMutablePointer<AVFormatContext>,
        vCtx: UnsafeMutablePointer<AVCodecContext>,
        generation: Int
    ) {
        guard let pkt = av_packet_alloc(),
              let vFrame = av_frame_alloc(),
              let aFrame = av_frame_alloc() else {
            reportError("Không cấp phát được bộ đệm khung hình FFmpeg.")
            return
        }
        defer {
            var p: UnsafeMutablePointer<AVPacket>? = pkt
            var vf: UnsafeMutablePointer<AVFrame>? = vFrame
            var af: UnsafeMutablePointer<AVFrame>? = aFrame
            av_packet_free(&p)
            av_frame_free(&vf)
            av_frame_free(&af)
        }

        loopRunning = true
        while loopRunning && generation == loadGeneration {
            if let seekTarget = pendingSeekSeconds {
                pendingSeekSeconds = nil
                let ts = Int64(seekTarget * Double(AV_TIME_BASE))
                av_seek_frame(fCtx, -1, ts, AVSEEK_FLAG_BACKWARD)
                avcodec_flush_buffers(vCtx)
                if let aCtx = audioCodecCtx {
                    avcodec_flush_buffers(aCtx)
                }
                hasSyncAnchor = false
            }

            if isPausedInternal {
                Thread.sleep(forTimeInterval: 0.025)
                continue
            }

            let readRet = av_read_frame(fCtx, pkt)
            if readRet < 0 {
                if readRet == kAVErrorEOF {
                    if isLooping {
                        av_seek_frame(fCtx, -1, 0, AVSEEK_FLAG_BACKWARD)
                        avcodec_flush_buffers(vCtx)
                        if let aCtx = audioCodecCtx {
                            avcodec_flush_buffers(aCtx)
                        }
                        hasSyncAnchor = false
                        continue
                    } else {
                        pause()
                        Thread.sleep(forTimeInterval: 0.05)
                        continue
                    }
                }
                Thread.sleep(forTimeInterval: 0.01)
                continue
            }

            let streamIdx = pkt.pointee.stream_index
            if streamIdx == videoStreamIndex {
                if avcodec_send_packet(vCtx, pkt) >= 0 {
                    while loopRunning && generation == loadGeneration {
                        let recvRet = avcodec_receive_frame(vCtx, vFrame)
                        if recvRet == kAVErrorEAGAIN || recvRet == kAVErrorEOF || recvRet < 0 {
                            break
                        }
                        presentVideoFrame(vFrame, generation: generation)
                        av_frame_unref(vFrame)
                    }
                }
            } else if streamIdx == audioStreamIndex, let aCtx = audioCodecCtx {
                if avcodec_send_packet(aCtx, pkt) >= 0 {
                    while loopRunning && generation == loadGeneration {
                        let recvRet = avcodec_receive_frame(aCtx, aFrame)
                        if recvRet == kAVErrorEAGAIN || recvRet == kAVErrorEOF || recvRet < 0 {
                            break
                        }
                        scheduleAudioFrame(aFrame)
                        av_frame_unref(aFrame)
                    }
                }
            }

            av_packet_unref(pkt)
        }
    }

    private func presentVideoFrame(_ frame: UnsafeMutablePointer<AVFrame>, generation: Int) {
        let rawPTS = frame.pointee.best_effort_timestamp
        let ptsSeconds: Double = (rawPTS != kAVNoPTSValue) ? Double(rawPTS) * videoTimeBase : lastPublishedPTS

        let rate = Double(max(0.25, playbackRate))
        let now = CFAbsoluteTimeGetCurrent()
        if !hasSyncAnchor {
            syncBasePTS = ptsSeconds
            syncBaseHostTime = now
            hasSyncAnchor = true
        } else {
            let expectedHostTime = syncBaseHostTime + (ptsSeconds - syncBasePTS) / rate
            let late = now - expectedHostTime
            if late > 0.40 {
                syncBasePTS = ptsSeconds
                syncBaseHostTime = now
            } else if late > 0.12 {
                // Skip rendering frame when software decode falls behind so A/V stays responsive.
                return
            }
        }

        // Convert/extract CVPixelBuffer before sleeping so conversion time is hidden in the frame interval.
        let pb = makePixelBuffer(from: frame)

        if hasSyncAnchor {
            let expectedHostTime = syncBaseHostTime + (ptsSeconds - syncBasePTS) / rate
            let delay = expectedHostTime - CFAbsoluteTimeGetCurrent()
            if delay > 0.002 && delay < 0.5 {
                Thread.sleep(forTimeInterval: delay)
            }
        }

        if let pb {
            bufferLock.lock()
            latestPixelBuffer = pb
            hasNewBuffer = true
            bufferLock.unlock()
        }

        if lastPublishedPTS < 0 || abs(ptsSeconds - lastPublishedPTS) >= 0.25 {
            lastPublishedPTS = ptsSeconds
            DispatchQueue.main.async {
                guard generation == self.loadGeneration else { return }
                self.currentTime = ptsSeconds
            }
        }
    }

    private func copyPlane(
        src: UnsafePointer<UInt8>,
        srcStride: Int,
        dst: UnsafeMutablePointer<UInt8>,
        dstStride: Int,
        width: Int,
        height: Int
    ) {
        if srcStride == dstStride {
            memcpy(dst, src, srcStride * height)
        } else {
            for row in 0..<height {
                memcpy(dst.advanced(by: row * dstStride), src.advanced(by: row * srcStride), width)
            }
        }
    }

    private func makePixelBuffer(from frame: UnsafeMutablePointer<AVFrame>) -> CVPixelBuffer? {
        let width = Int(frame.pointee.width)
        let height = Int(frame.pointee.height)
        guard width > 0, height > 0 else { return nil }

        let fmt = AVPixelFormat(rawValue: frame.pointee.format)
        if fmt == AV_PIX_FMT_VIDEOTOOLBOX, let rawPtr = frame.pointee.data.3 {
            return Unmanaged<CVPixelBuffer>.fromOpaque(rawPtr).takeUnretainedValue()
        }

        if (fmt == AV_PIX_FMT_YUV420P || fmt == AV_PIX_FMT_YUVJ420P),
           let ySrc = frame.pointee.data.0,
           let uSrc = frame.pointee.data.1,
           let vSrc = frame.pointee.data.2 {
            let targetFmt: OSType = (fmt == AV_PIX_FMT_YUVJ420P)
                ? kCVPixelFormatType_420YpCbCr8PlanarFullRange
                : kCVPixelFormatType_420YpCbCr8Planar
            guard let pool = ensurePixelBufferPool(width: width, height: height, pixelFormat: targetFmt) else {
                return nil
            }
            var outBuffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outBuffer) == kCVReturnSuccess,
                  let pixelBuffer = outBuffer else {
                return nil
            }

            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

            if let yDest = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?.assumingMemoryBound(to: UInt8.self),
               let uDest = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)?.assumingMemoryBound(to: UInt8.self),
               let vDest = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 2)?.assumingMemoryBound(to: UInt8.self) {
                copyPlane(
                    src: ySrc, srcStride: Int(frame.pointee.linesize.0),
                    dst: yDest, dstStride: CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0),
                    width: width, height: height
                )
                copyPlane(
                    src: uSrc, srcStride: Int(frame.pointee.linesize.1),
                    dst: uDest, dstStride: CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1),
                    width: width / 2, height: height / 2
                )
                copyPlane(
                    src: vSrc, srcStride: Int(frame.pointee.linesize.2),
                    dst: vDest, dstStride: CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 2),
                    width: width / 2, height: height / 2
                )
                return pixelBuffer
            }
            return nil
        }

        guard let pool = ensurePixelBufferPool(
            width: width,
            height: height,
            pixelFormat: kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange
        ) else { return nil }
        var outBuffer: CVPixelBuffer?
        guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outBuffer) == kCVReturnSuccess,
              let pixelBuffer = outBuffer else {
            return nil
        }

        CVPixelBufferLockBaseAddress(pixelBuffer, [])
        defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

        guard let yDest = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0)?.assumingMemoryBound(to: UInt8.self),
              let uvDest = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1)?.assumingMemoryBound(to: UInt8.self) else {
            return nil
        }
        let yDestStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0)
        let uvDestStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1)

        // Fallback via libswscale (e.g. 10-bit YUV420P10LE AV1 -> NV12).
        swsCtx = sws_getCachedContext(
            swsCtx,
            Int32(width), Int32(height), fmt,
            Int32(width), Int32(height), AV_PIX_FMT_NV12,
            Int32(SWS_BILINEAR.rawValue), nil, nil, nil
        )
        guard let swsCtx else { return nil }

        var srcData: [UnsafePointer<UInt8>?] = [
            UnsafePointer(frame.pointee.data.0),
            UnsafePointer(frame.pointee.data.1),
            UnsafePointer(frame.pointee.data.2),
            UnsafePointer(frame.pointee.data.3)
        ]
        var srcLinesize: [Int32] = [
            frame.pointee.linesize.0,
            frame.pointee.linesize.1,
            frame.pointee.linesize.2,
            frame.pointee.linesize.3
        ]
        var dstData: [UnsafeMutablePointer<UInt8>?] = [yDest, uvDest, nil, nil]
        var dstLinesize: [Int32] = [Int32(yDestStride), Int32(uvDestStride), 0, 0]

        srcData.withUnsafeMutableBufferPointer { sPtr in
            srcLinesize.withUnsafeMutableBufferPointer { slPtr in
                dstData.withUnsafeMutableBufferPointer { dPtr in
                    dstLinesize.withUnsafeMutableBufferPointer { dlPtr in
                        _ = sws_scale(
                            swsCtx,
                            sPtr.baseAddress,
                            slPtr.baseAddress,
                            0,
                            Int32(height),
                            dPtr.baseAddress,
                            dlPtr.baseAddress
                        )
                    }
                }
            }
        }
        return pixelBuffer
    }

    private func ensurePixelBufferPool(width: Int, height: Int, pixelFormat: OSType) -> CVPixelBufferPool? {
        if let pixelBufferPool, poolWidth == width, poolHeight == height, poolPixelFormat == pixelFormat {
            return pixelBufferPool
        }
        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(pixelFormat),
            kCVPixelBufferWidthKey as String: width,
            kCVPixelBufferHeightKey as String: height,
            kCVPixelBufferMetalCompatibilityKey as String: true,
            kCVPixelBufferIOSurfacePropertiesKey as String: [:]
        ]
        var newPool: CVPixelBufferPool?
        CVPixelBufferPoolCreate(kCFAllocatorDefault, nil, attrs as CFDictionary, &newPool)
        self.pixelBufferPool = newPool
        self.poolWidth = width
        self.poolHeight = height
        self.poolPixelFormat = pixelFormat
        return newPool
    }

    private func scheduleAudioFrame(_ frame: UnsafeMutablePointer<AVFrame>) {
        guard let swrCtx else { return }

        audioQueueLock.lock()
        let queued = pendingAudioBuffers
        audioQueueLock.unlock()
        if queued > 14 { return }

        let inSamples = frame.pointee.nb_samples
        let outSamples = Int32(av_rescale_rnd(
            swr_get_delay(swrCtx, Int64(frame.pointee.sample_rate)) + Int64(inSamples),
            48000,
            Int64(max(1, frame.pointee.sample_rate)),
            AV_ROUND_UP
        ))
        guard outSamples > 0,
              let pcm = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: AVAudioFrameCount(outSamples)),
              let chData = pcm.floatChannelData else {
            return
        }

        var outPtrs: [UnsafeMutablePointer<UInt8>?] = [
            UnsafeMutableRawPointer(chData[0]).assumingMemoryBound(to: UInt8.self),
            UnsafeMutableRawPointer(chData[1]).assumingMemoryBound(to: UInt8.self)
        ]
        var inPtrs: [UnsafePointer<UInt8>?] = [
            UnsafePointer(frame.pointee.extended_data?[0]),
            UnsafePointer(frame.pointee.extended_data?[1])
        ]

        let converted = outPtrs.withUnsafeMutableBufferPointer { oBuf in
            inPtrs.withUnsafeMutableBufferPointer { iBuf in
                swr_convert(swrCtx, oBuf.baseAddress, outSamples, iBuf.baseAddress, inSamples)
            }
        }
        guard converted > 0 else { return }
        pcm.frameLength = AVAudioFrameCount(converted)

        audioQueueLock.lock()
        pendingAudioBuffers += 1
        audioQueueLock.unlock()

        audioPlayerNode.scheduleBuffer(pcm) { [weak self] in
            guard let self else { return }
            self.audioQueueLock.lock()
            self.pendingAudioBuffers = max(0, self.pendingAudioBuffers - 1)
            self.audioQueueLock.unlock()
        }
    }

    private func reportError(_ message: String) {
        DispatchQueue.main.async {
            self.errorMessage = "Lỗi phát \"\(self.currentTitle)\": \(message)"
            self.isPlaying = false
        }
    }
}
#endif
