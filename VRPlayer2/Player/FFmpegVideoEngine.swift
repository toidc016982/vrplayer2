import AVFoundation
import CoreVideo
import Foundation
import QuartzCore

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

/// Thread-safe cancellation token polled by FFmpeg's `AVIOInterruptCB` so `unload()` never blocks UI.
private final class FFmpegInterruptToken {
    private let lock = NSLock()
    private var _cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return _cancelled
    }

    func cancel() {
        lock.lock()
        _cancelled = true
        lock.unlock()
    }
}

private let ffmpegInterruptCallback: @convention(c) (UnsafeMutableRawPointer?) -> Int32 = { opaque in
    guard let opaque else { return 0 }
    let token = Unmanaged<FFmpegInterruptToken>.fromOpaque(opaque).takeUnretainedValue()
    return token.isCancelled ? 1 : 0
}

private let videotoolboxGetFormat: @convention(c) (
    UnsafeMutablePointer<AVCodecContext>?,
    UnsafePointer<AVPixelFormat>?
) -> AVPixelFormat = { ctx, pixFmts in
    guard let pixFmts else { return AV_PIX_FMT_NONE }
    var ptr = pixFmts
    while ptr.pointee != AV_PIX_FMT_NONE {
        if ptr.pointee == AV_PIX_FMT_VIDEOTOOLBOX {
            return AV_PIX_FMT_VIDEOTOOLBOX
        }
        ptr = ptr.advanced(by: 1)
    }
    return avcodec_default_get_format(ctx, pixFmts)
}

/// FFmpeg + libdav1d (AV1) + VideoToolbox player engine outputting NV12 / P010 / YUV420P CVPixelBuffers for Metal.
final class FFmpegVideoEngine: NSObject, ObservableObject, VRVideoEngineProtocol {
    @Published private(set) var hasVideo: Bool = false
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var duration: Double = 0
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var videoResolution: CGSize = .zero
    @Published private(set) var videoCodecInfo: String = ""
    @Published private(set) var currentTitle: String = "Lưới cân chỉnh 360°"
    @Published private(set) var errorMessage: String?
    @Published private(set) var activeBackendName: String = "FFmpeg / dav1d"

    @Published var isLooping: Bool = true {
        didSet {
            stateLock.lock()
            _isLoopingInternal = isLooping
            stateLock.unlock()
        }
    }
    @Published var isMuted: Bool = false {
        didSet {
            let muted = isMuted
            stateLock.lock()
            _isMutedInternal = muted
            stateLock.unlock()
            audioControlLock.lock()
            audioEngine.mainMixerNode.outputVolume = muted ? 0 : 1
            audioControlLock.unlock()
        }
    }
    @Published var playbackRate: Float = 1.0 {
        didSet {
            let clamped = max(0.25, playbackRate)
            stateLock.lock()
            _playbackRateInternal = clamped
            _hasSyncAnchor = false
            stateLock.unlock()
            audioControlLock.lock()
            timePitchNode.rate = clamped
            audioControlLock.unlock()
        }
    }

    private struct QueuedVideoFrame {
        let pixelBuffer: CVPixelBuffer
        let pts: Double
    }

    private let decodeQueue = DispatchQueue(label: "com.vrplayer2.ffmpeg.decode", qos: .userInitiated)
    // Strictly a leaf lock: never acquire stateLock or audioControlLock while holding bufferLock.
    private let bufferLock = NSLock()
    private var frameQueue: [QueuedVideoFrame] = []
    private let maxFrameQueueSize: Int = 5
    private var previewPixelBuffer: CVPixelBuffer?

    // Shared mutable playback state protected by stateLock.
    private let stateLock = NSLock()
    private var _loadGeneration: Int = 0
    private var _loopRunning: Bool = false
    private var _isPaused: Bool = true
    private var _reachedEOF: Bool = false
    private var _pendingSeekSeconds: Double?
    private var _hasSyncAnchor: Bool = false
    private var _syncBasePTS: Double = 0
    private var _syncBaseHostTime: CFAbsoluteTime = 0
    private var _isLoopingInternal: Bool = true
    private var _isMutedInternal: Bool = false
    private var _playbackRateInternal: Float = 1.0
    private var _activeInterruptToken: FFmpegInterruptToken?
    private var _audioGeneration: Int = 0
    private var _audioBasePTS: Double = 0
    private var _hasAudioClock: Bool = false
    private var _hasAudioStream: Bool = false
    private var _durationInternal: Double = 0
    private var _currentTimeInternal: Double = 0
    private var _lastPublishedPTS: Double = -1

    // Decode-thread-only reusable scaling / pooling objects.
    private var swsCtx: UnsafeMutablePointer<SwsContext>?
    private var pixelBufferPool: CVPixelBufferPool?
    private var poolWidth: Int = 0
    private var poolHeight: Int = 0
    private var poolPixelFormat: OSType = 0
    private var lastVideoPTS: Double = 0
    private var frameDuration: Double = 1.0 / 30.0
    private var videoTimeBase: Double = 1.0 / 30.0
    private var audioTimeBase: Double = 1.0 / 48000.0

    private let audioEngine = AVAudioEngine()
    private let audioPlayerNode = AVAudioPlayerNode()
    private let timePitchNode = AVAudioUnitTimePitch()
    private let audioFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
    // Strict lock hierarchy: audioControlLock -> audioQueueLock -> stateLock
    private let audioControlLock = NSLock()
    private var pendingAudioBuffers: Int = 0
    private let audioQueueLock = NSLock()
    private var interruptionObserver: NSObjectProtocol?
    private var configChangeObserver: NSObjectProtocol?
    private var resumeAudioAfterInterruption: Bool = false

    private var activeSecurityURL: URL?

    override init() {
        super.init()
        _ = ffmpegNetworkOnce
        setupAudioGraph()
        observeAudioNotifications()
    }

    deinit {
        cleanupOnDeinit()
    }

    private func setupAudioGraph() {
        audioEngine.attach(audioPlayerNode)
        audioEngine.attach(timePitchNode)
        audioEngine.connect(audioPlayerNode, to: timePitchNode, format: audioFormat)
        audioEngine.connect(timePitchNode, to: audioEngine.mainMixerNode, format: audioFormat)
    }

    private func observeAudioNotifications() {
        interruptionObserver = NotificationCenter.default.addObserver(
            forName: AVAudioSession.interruptionNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let self,
                  let info = note.userInfo,
                  let rawType = info[AVAudioSessionInterruptionTypeKey] as? UInt,
                  let type = AVAudioSession.InterruptionType(rawValue: rawType) else {
                return
            }
            switch type {
            case .began:
                self.resumeAudioAfterInterruption = !self.isPausedState()
                self.audioControlLock.lock()
                self.audioPlayerNode.pause()
                self.audioControlLock.unlock()
            case .ended:
                let rawOpts = (info[AVAudioSessionInterruptionOptionKey] as? UInt) ?? 0
                let opts = AVAudioSession.InterruptionOptions(rawValue: rawOpts)
                if self.resumeAudioAfterInterruption && opts.contains(.shouldResume) && !self.isPausedState() {
                    self.audioControlLock.lock()
                    self.startAudioEngineIfNeeded()
                    self.safeAudioNodePlay()
                    self.audioControlLock.unlock()
                }
                self.resumeAudioAfterInterruption = false
            @unknown default:
                break
            }
        }

        configChangeObserver = NotificationCenter.default.addObserver(
            forName: .AVAudioEngineConfigurationChange,
            object: audioEngine,
            queue: .main
        ) { [weak self] _ in
            guard let self, !self.isPausedState() else { return }
            self.audioControlLock.lock()
            self.startAudioEngineIfNeeded()
            self.safeAudioNodePlay()
            self.audioControlLock.unlock()
        }
    }

    /// Caller must hold `audioControlLock`.
    private func startAudioEngineIfNeeded() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        try? session.setActive(true)
        if !audioEngine.isRunning {
            try? audioEngine.start()
        }
        stateLock.lock()
        let muted = _isMutedInternal
        let rate = max(0.25, _playbackRateInternal)
        stateLock.unlock()
        audioEngine.mainMixerNode.outputVolume = muted ? 0 : 1
        timePitchNode.rate = rate
    }

    private func safeAudioNodePlay() {
        guard audioEngine.isRunning else { return }
        if !audioPlayerNode.isPlaying {
            audioPlayerNode.play()
        }
    }

    /// Synchronously stops audio, resets buffer counter & audio clock, bumps audio generation,
    /// and optionally resumes playback. Eliminates Seek/Loop races between decodeQueue and main thread.
    @discardableResult
    private func flushAudioForSeekOrLoop(resumeIfUnpaused: Bool) -> Int {
        audioControlLock.lock()
        defer { audioControlLock.unlock() }

        audioPlayerNode.stop()

        audioQueueLock.lock()
        pendingAudioBuffers = 0
        audioQueueLock.unlock()

        stateLock.lock()
        _audioGeneration += 1
        let newGen = _audioGeneration
        _hasAudioClock = false
        _hasSyncAnchor = false
        let paused = _isPaused
        stateLock.unlock()

        if resumeIfUnpaused && !paused {
            startAudioEngineIfNeeded()
            safeAudioNodePlay()
        }
        return newGen
    }

    private func currentGeneration() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _loadGeneration
    }

    private func currentAudioGeneration() -> Int {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _audioGeneration
    }

    private func isPausedState() -> Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isPaused
    }

    private func cleanupOnDeinit() {
        if let interruptionObserver {
            NotificationCenter.default.removeObserver(interruptionObserver)
        }
        if let configChangeObserver {
            NotificationCenter.default.removeObserver(configChangeObserver)
        }

        stateLock.lock()
        _loadGeneration += 1
        _loopRunning = false
        _isPaused = true
        let token = _activeInterruptToken
        _activeInterruptToken = nil
        stateLock.unlock()

        token?.cancel()
        audioControlLock.lock()
        audioPlayerNode.stop()
        if audioEngine.isRunning {
            audioEngine.pause()
        }
        audioControlLock.unlock()
        if let activeSecurityURL {
            activeSecurityURL.stopAccessingSecurityScopedResource()
            self.activeSecurityURL = nil
        }
    }

    private func stopAndInvalidate(resetPublished: Bool) {
        stateLock.lock()
        _loadGeneration += 1
        let gen = _loadGeneration
        _loopRunning = false
        _isPaused = true
        _reachedEOF = false
        _pendingSeekSeconds = nil
        _hasSyncAnchor = false
        _hasAudioClock = false
        _hasAudioStream = false
        _durationInternal = 0
        _currentTimeInternal = 0
        _lastPublishedPTS = -1
        let token = _activeInterruptToken
        _activeInterruptToken = nil
        _audioGeneration += 1
        stateLock.unlock()

        token?.cancel()

        audioControlLock.lock()
        audioPlayerNode.stop()
        if audioEngine.isRunning {
            audioEngine.pause()
        }
        audioQueueLock.lock()
        pendingAudioBuffers = 0
        audioQueueLock.unlock()
        audioControlLock.unlock()

        bufferLock.lock()
        frameQueue.removeAll()
        previewPixelBuffer = nil
        bufferLock.unlock()

        if let activeSecurityURL {
            activeSecurityURL.stopAccessingSecurityScopedResource()
            self.activeSecurityURL = nil
        }

        guard resetPublished else { return }

        let applyReset = { [weak self] in
            guard let self, self.currentGeneration() == gen else { return }
            self.hasVideo = false
            self.isPlaying = false
            self.duration = 0
            self.currentTime = 0
            self.videoResolution = .zero
            self.videoCodecInfo = ""
            self.currentTitle = "Lưới cân chỉnh 360°"
        }

        if Thread.isMainThread {
            applyReset()
        } else {
            DispatchQueue.main.async(execute: applyReset)
        }
    }

    func load(url: URL, startPosition: Double = 0, autoPlay: Bool = true) {
        stopAndInvalidate(resetPublished: false)

        if url.startAccessingSecurityScopedResource() {
            activeSecurityURL = url
        }

        let token = FFmpegInterruptToken()
        stateLock.lock()
        _loadGeneration += 1
        let gen = _loadGeneration
        _activeInterruptToken = token
        _isPaused = !autoPlay
        _reachedEOF = false
        _pendingSeekSeconds = startPosition > 1 ? startPosition : nil
        _hasSyncAnchor = false
        _hasAudioClock = false
        _durationInternal = 0
        _currentTimeInternal = startPosition > 1 ? startPosition : 0
        _lastPublishedPTS = -1
        _isLoopingInternal = isLooping
        _isMutedInternal = isMuted
        _playbackRateInternal = max(0.25, playbackRate)
        stateLock.unlock()

        let title = url.lastPathComponent
        let updateStartState = { [weak self] in
            guard let self, self.currentGeneration() == gen else { return }
            self.errorMessage = nil
            self.currentTitle = title
            self.duration = 0
            self.currentTime = startPosition > 1 ? startPosition : 0
            self.videoResolution = .zero
            self.videoCodecInfo = ""
            self.hasVideo = true
            self.isPlaying = autoPlay
        }
        if Thread.isMainThread {
            updateStartState()
        } else {
            DispatchQueue.main.async(execute: updateStartState)
        }

        decodeQueue.async { [weak self] in
            self?.openAndRun(url: url, generation: gen, interruptToken: token)
        }
    }

    func unload() {
        stopAndInvalidate(resetPublished: true)
    }

    func play() {
        guard hasVideo else { return }

        stateLock.lock()
        let shouldRestartFromBeginning = _reachedEOF || (_durationInternal > 0 && _currentTimeInternal >= _durationInternal - 0.15)
        if shouldRestartFromBeginning {
            _pendingSeekSeconds = 0
            _currentTimeInternal = 0
            _lastPublishedPTS = -1
            _reachedEOF = false
            _hasAudioClock = false
        }
        _isPaused = false
        _hasSyncAnchor = false
        stateLock.unlock()

        if shouldRestartFromBeginning {
            bufferLock.lock()
            frameQueue.removeAll()
            previewPixelBuffer = nil
            bufferLock.unlock()
            flushAudioForSeekOrLoop(resumeIfUnpaused: true)
            let applyRestart = { [weak self] in
                guard let self else { return }
                self.currentTime = 0
                self.isPlaying = true
            }
            if Thread.isMainThread {
                applyRestart()
            } else {
                DispatchQueue.main.async(execute: applyRestart)
            }
            return
        }

        audioControlLock.lock()
        startAudioEngineIfNeeded()
        safeAudioNodePlay()
        audioControlLock.unlock()

        if Thread.isMainThread {
            self.isPlaying = true
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.isPlaying = true
            }
        }
    }

    func pause() {
        audioControlLock.lock()
        stateLock.lock()
        _isPaused = true
        _hasSyncAnchor = false
        stateLock.unlock()
        audioPlayerNode.pause()
        audioControlLock.unlock()

        if Thread.isMainThread {
            self.isPlaying = false
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.isPlaying = false
            }
        }
    }

    func togglePlayPause() {
        if isPausedState() {
            play()
        } else {
            pause()
        }
    }

    func seek(to seconds: Double) {
        stateLock.lock()
        let dur = _durationInternal
        let clamped = max(0, dur > 0 ? min(seconds, dur) : seconds)
        _pendingSeekSeconds = clamped
        _currentTimeInternal = clamped
        _lastPublishedPTS = clamped
        _reachedEOF = false
        _hasSyncAnchor = false
        _hasAudioClock = false
        stateLock.unlock()

        bufferLock.lock()
        frameQueue.removeAll()
        previewPixelBuffer = nil
        bufferLock.unlock()

        flushAudioForSeekOrLoop(resumeIfUnpaused: true)

        if Thread.isMainThread {
            self.currentTime = clamped
        } else {
            DispatchQueue.main.async { [weak self] in
                self?.currentTime = clamped
            }
        }
    }

    func skip(by deltaSeconds: Double) {
        stateLock.lock()
        let cur = _currentTimeInternal
        stateLock.unlock()
        seek(to: cur + deltaSeconds)
    }

    func copyCurrentPixelBuffer() -> CVPixelBuffer? {
        copyCurrentPixelBuffer(forHostTime: CACurrentMediaTime())
    }

    func copyCurrentPixelBuffer(forHostTime hostTime: CFTimeInterval) -> CVPixelBuffer? {
        // 1. Always deliver an immediate paused seek / initial preview frame if queued.
        bufferLock.lock()
        if let preview = previewPixelBuffer {
            previewPixelBuffer = nil
            bufferLock.unlock()
            return preview
        }
        bufferLock.unlock()

        stateLock.lock()
        let paused = _isPaused
        let rate = Double(max(0.25, _playbackRateInternal))
        let hasAnchor = _hasSyncAnchor
        let basePTS = _syncBasePTS
        let baseHost = _syncBaseHostTime
        let gen = _loadGeneration
        stateLock.unlock()

        if paused { return nil }

        let mediaNow = CACurrentMediaTime()
        let lookahead = max(0, hostTime - mediaNow) * rate
        let targetPTS: Double
        var usingAudioClock = false

        if let audioClock = currentAudioClockSeconds() {
            targetPTS = audioClock + lookahead
            usingAudioClock = true
        } else if hasAnchor {
            targetPTS = basePTS + (hostTime - baseHost) * rate
        } else {
            bufferLock.lock()
            let firstPTS = frameQueue.first?.pts
            bufferLock.unlock()
            guard let firstPTS else { return nil }
            stateLock.lock()
            _syncBasePTS = firstPTS
            _syncBaseHostTime = hostTime
            _hasSyncAnchor = true
            stateLock.unlock()
            targetPTS = firstPTS
        }

        var chosen: QueuedVideoFrame?
        var shouldResetAnchor = false

        bufferLock.lock()
        if let head = frameQueue.first {
            if head.pts > targetPTS + 0.004 {
                if (head.pts - targetPTS) > 0.75 {
                    // Clock jumped backward or lagged badly: emit head and re-anchor so video never freezes.
                    chosen = frameQueue.removeFirst()
                    shouldResetAnchor = true
                }
            } else {
                // Pop all frames due by this VSync, presenting the most recent one.
                while let next = frameQueue.first, next.pts <= targetPTS + 0.004 {
                    chosen = frameQueue.removeFirst()
                }
            }
        }
        bufferLock.unlock()

        guard let frame = chosen else { return nil }

        var shouldPublish = false
        stateLock.lock()
        _currentTimeInternal = frame.pts
        if usingAudioClock || shouldResetAnchor {
            _syncBasePTS = frame.pts
            _syncBaseHostTime = hostTime
            _hasSyncAnchor = true
        }
        if _lastPublishedPTS < 0 || abs(frame.pts - _lastPublishedPTS) >= 0.25 {
            _lastPublishedPTS = frame.pts
            shouldPublish = true
        }
        stateLock.unlock()

        if shouldPublish {
            let pts = frame.pts
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentGeneration() == gen else { return }
                self.currentTime = pts
            }
        }

        return frame.pixelBuffer
    }

    // MARK: - FFmpeg Pipeline

    private static func codecLabel(
        for vCodec: UnsafePointer<AVCodec>,
        vCtx: UnsafePointer<AVCodecContext>,
        codecPar: UnsafePointer<AVCodecParameters>
    ) -> String {
        let base: String
        switch vCodec.pointee.id {
        case AV_CODEC_ID_H264: base = "H.264"
        case AV_CODEC_ID_HEVC: base = "HEVC"
        case AV_CODEC_ID_AV1:  base = "AV1"
        case AV_CODEC_ID_VP9:  base = "VP9"
        case AV_CODEC_ID_VP8:  base = "VP8"
        default:               base = String(cString: vCodec.pointee.name).uppercased()
        }
        let ctxPix = vCtx.pointee.pix_fmt
        let parPix = AVPixelFormat(rawValue: codecPar.pointee.format)
        let tenBitFmts: [AVPixelFormat] = [
            AV_PIX_FMT_YUV420P10LE,
            AV_PIX_FMT_YUV422P10LE,
            AV_PIX_FMT_YUV444P10LE,
            AV_PIX_FMT_P010LE
        ]
        let is10Bit = tenBitFmts.contains(ctxPix) || tenBitFmts.contains(parPix)
        return is10Bit ? "\(base) 10-bit" : base
    }

    private func cleanupLocalScalerState() {
        if let swsCtx {
            sws_freeContext(swsCtx)
            self.swsCtx = nil
        }
        pixelBufferPool = nil
        poolWidth = 0
        poolHeight = 0
        poolPixelFormat = 0
        lastVideoPTS = 0
    }

    private func openAndRun(url: URL, generation: Int, interruptToken: FFmpegInterruptToken) {
        withExtendedLifetime(interruptToken) {
            guard generation == currentGeneration(), !interruptToken.isCancelled else { return }

            var fmtCtx: UnsafeMutablePointer<AVFormatContext>? = avformat_alloc_context()
            var videoCodecCtx: UnsafeMutablePointer<AVCodecContext>?
            var audioCodecCtx: UnsafeMutablePointer<AVCodecContext>?
            var swrCtx: OpaquePointer?
            var inputOpened = false

            defer {
                cleanupLocalScalerState()
                if swrCtx != nil {
                    swr_free(&swrCtx)
                }
                if videoCodecCtx != nil {
                    avcodec_free_context(&videoCodecCtx)
                }
                if audioCodecCtx != nil {
                    avcodec_free_context(&audioCodecCtx)
                }
                if inputOpened {
                    avformat_close_input(&fmtCtx)
                } else if fmtCtx != nil {
                    avformat_free_context(fmtCtx)
                    fmtCtx = nil
                }
            }

            guard let allocatedFmt = fmtCtx else {
                reportError("Không cấp phát được ngữ cảnh FFmpeg.", generation: generation)
                return
            }

            allocatedFmt.pointee.interrupt_callback = AVIOInterruptCB(
                callback: ffmpegInterruptCallback,
                opaque: Unmanaged.passUnretained(interruptToken).toOpaque()
            )

            var opts: OpaquePointer?
            if url.scheme?.hasPrefix("http") == true {
                av_dict_set(&opts, "reconnect", "1", 0)
                av_dict_set(&opts, "reconnect_streamed", "1", 0)
                av_dict_set(&opts, "reconnect_delay_max", "3", 0)
                av_dict_set(&opts, "rw_timeout", "10000000", 0)
            }

            let openErr = avformat_open_input(
                &fmtCtx,
                url.isFileURL ? url.path : url.absoluteString,
                nil,
                &opts
            )
            if opts != nil { av_dict_free(&opts) }

            if interruptToken.isCancelled || generation != currentGeneration() {
                if openErr >= 0 { inputOpened = true }
                return
            }

            guard openErr >= 0, let fCtx = fmtCtx else {
                // On failure, avformat_open_input already freed fmtCtx and set it to nil.
                reportError("FFmpeg không mở được tệp (mã \(openErr)).", generation: generation)
                return
            }
            inputOpened = true

            guard avformat_find_stream_info(fCtx, nil) >= 0 else {
                if !interruptToken.isCancelled && generation == currentGeneration() {
                    reportError("Không đọc được thông tin luồng video.", generation: generation)
                }
                return
            }
            guard !interruptToken.isCancelled && generation == currentGeneration() else { return }

            var vCodec: UnsafePointer<AVCodec>?
            let vIdx = av_find_best_stream(fCtx, AVMEDIA_TYPE_VIDEO, -1, -1, &vCodec, 0)
            guard vIdx >= 0, let vCodec else {
                reportError("Không tìm thấy luồng video hợp lệ trong tệp.", generation: generation)
                return
            }

            guard let vCtx = avcodec_alloc_context3(vCodec) else {
                reportError("Không cấp phát được bộ giải mã video.", generation: generation)
                return
            }
            videoCodecCtx = vCtx

            let vStream = fCtx.pointee.streams[Int(vIdx)]!
            guard avcodec_parameters_to_context(vCtx, vStream.pointee.codecpar) >= 0 else {
                reportError("Không nạp được tham số bộ giải mã video.", generation: generation)
                return
            }

            vCtx.pointee.thread_count = 0 // Auto multi-thread (fast for libdav1d AV1)
            vCtx.pointee.thread_type = Int32(FF_THREAD_FRAME | FF_THREAD_SLICE)

            var hwDeviceCtx: UnsafeMutablePointer<AVBufferRef>?
            let codecID = vCodec.pointee.id
            let isAV1 = (codecID == AV_CODEC_ID_AV1)
            var chosenBackend = isAV1 ? "FFmpeg / dav1d" : "FFmpeg"
            if av_hwdevice_ctx_create(&hwDeviceCtx, AV_HWDEVICE_TYPE_VIDEOTOOLBOX, nil, nil, 0) >= 0,
               let hwDeviceCtx {
                vCtx.pointee.hw_device_ctx = av_buffer_ref(hwDeviceCtx)
                vCtx.pointee.get_format = videotoolboxGetFormat
                chosenBackend = isAV1 ? "FFmpeg + VT / dav1d" : "FFmpeg + VT"
            }

            let openCodecRet = avcodec_open2(vCtx, vCodec, nil)
            if hwDeviceCtx != nil {
                av_buffer_unref(&hwDeviceCtx)
            }
            guard openCodecRet >= 0 else {
                reportError("Không mở được bộ giải mã \(String(cString: vCodec.pointee.name)).", generation: generation)
                return
            }

            let tb = vStream.pointee.time_base
            videoTimeBase = tb.den > 0 ? Double(tb.num) / Double(tb.den) : (1.0 / 30.0)

            let avgFR = vStream.pointee.avg_frame_rate
            let rawFR = vStream.pointee.r_frame_rate
            if avgFR.num > 0 && avgFR.den > 0 {
                frameDuration = max(1.0 / 240.0, min(1.0, Double(avgFR.den) / Double(avgFR.num)))
            } else if rawFR.num > 0 && rawFR.den > 0 {
                frameDuration = max(1.0 / 240.0, min(1.0, Double(rawFR.den) / Double(rawFR.num)))
            } else {
                frameDuration = 1.0 / 30.0
            }

            let durSec = fCtx.pointee.duration > 0 ? Double(fCtx.pointee.duration) / Double(AV_TIME_BASE) : 0
            let res = CGSize(width: Int(vCtx.pointee.width), height: Int(vCtx.pointee.height))
            let codecInfo = Self.codecLabel(for: vCodec, vCtx: vCtx, codecPar: vStream.pointee.codecpar)

            let audioSetup = setupAudioStreamIfPresent(fCtx: fCtx, videoStreamIndex: vIdx)
            let audioStreamIndex = audioSetup?.streamIndex ?? -1
            audioCodecCtx = audioSetup?.codecCtx
            swrCtx = audioSetup?.swrCtx
            if let audioSetup {
                audioTimeBase = audioSetup.timeBase
            }

            stateLock.lock()
            _durationInternal = durSec
            _hasAudioStream = (audioSetup != nil)
            _loopRunning = true
            stateLock.unlock()

            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentGeneration() == generation else { return }
                self.hasVideo = true
                self.currentTitle = url.lastPathComponent
                self.activeBackendName = chosenBackend
                self.videoCodecInfo = codecInfo
                self.duration = durSec
                self.videoResolution = res
                self.audioControlLock.lock()
                if !self.isPausedState() {
                    self.startAudioEngineIfNeeded()
                    self.safeAudioNodePlay()
                }
                self.audioControlLock.unlock()
            }

            runDecodeLoop(
                fCtx: fCtx,
                vCtx: vCtx,
                vIdx: vIdx,
                aCtx: audioCodecCtx,
                aIdx: audioStreamIndex,
                swrCtx: swrCtx,
                generation: generation,
                interruptToken: interruptToken
            )
        }
    }

    private struct AudioSetupResult {
        let streamIndex: Int32
        let codecCtx: UnsafeMutablePointer<AVCodecContext>
        let swrCtx: OpaquePointer
        let timeBase: Double
    }

    private func setupAudioStreamIfPresent(
        fCtx: UnsafeMutablePointer<AVFormatContext>,
        videoStreamIndex: Int32
    ) -> AudioSetupResult? {
        var aCodec: UnsafePointer<AVCodec>?
        let aIdx = av_find_best_stream(fCtx, AVMEDIA_TYPE_AUDIO, -1, videoStreamIndex, &aCodec, 0)
        guard aIdx >= 0, let aCodec,
              let aCtx = avcodec_alloc_context3(aCodec) else {
            return nil
        }
        let aStream = fCtx.pointee.streams[Int(aIdx)]!
        guard avcodec_parameters_to_context(aCtx, aStream.pointee.codecpar) >= 0,
              avcodec_open2(aCtx, aCodec, nil) >= 0 else {
            var tmp: UnsafeMutablePointer<AVCodecContext>? = aCtx
            avcodec_free_context(&tmp)
            return nil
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

        guard ret >= 0, let validSwr = swr, swr_init(validSwr) >= 0 else {
            if swr != nil {
                swr_free(&swr)
            }
            var tmpCtx: UnsafeMutablePointer<AVCodecContext>? = aCtx
            avcodec_free_context(&tmpCtx)
            return nil
        }

        let atb = aStream.pointee.time_base
        let timeBase = atb.den > 0 ? Double(atb.num) / Double(atb.den) : (1.0 / 48000.0)
        return AudioSetupResult(streamIndex: aIdx, codecCtx: aCtx, swrCtx: validSwr, timeBase: timeBase)
    }

    private func runDecodeLoop(
        fCtx: UnsafeMutablePointer<AVFormatContext>,
        vCtx: UnsafeMutablePointer<AVCodecContext>,
        vIdx: Int32,
        aCtx: UnsafeMutablePointer<AVCodecContext>?,
        aIdx: Int32,
        swrCtx: OpaquePointer?,
        generation: Int,
        interruptToken: FFmpegInterruptToken
    ) {
        guard let pkt = av_packet_alloc(),
              let vFrame = av_frame_alloc(),
              let aFrame = av_frame_alloc() else {
            reportError("Không cấp phát được bộ đệm khung hình FFmpeg.", generation: generation)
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

        var consecutiveReadErrors = 0
        var seekDiscardUntilPTS: Double?
        var seekDiscardFramesRemaining = 0
        var needPausedPreviewFrame = isPausedState()

        while !interruptToken.isCancelled {
            stateLock.lock()
            let shouldRun = _loopRunning && _loadGeneration == generation
            let seekTarget = _pendingSeekSeconds
            if seekTarget != nil { _pendingSeekSeconds = nil }
            let paused = _isPaused
            let looping = _isLoopingInternal
            var audioGen = _audioGeneration
            stateLock.unlock()

            if !shouldRun { break }

            if let seekTarget {
                let ts = Int64(seekTarget * Double(AV_TIME_BASE))
                av_seek_frame(fCtx, -1, ts, AVSEEK_FLAG_BACKWARD)
                avcodec_flush_buffers(vCtx)
                vCtx.pointee.skip_frame = AVDISCARD_DEFAULT
                if let aCtx {
                    avcodec_flush_buffers(aCtx)
                }
                bufferLock.lock()
                frameQueue.removeAll()
                previewPixelBuffer = nil
                bufferLock.unlock()
                audioGen = flushAudioForSeekOrLoop(resumeIfUnpaused: true)
                lastVideoPTS = seekTarget
                seekDiscardUntilPTS = max(0, seekTarget - 0.15)
                seekDiscardFramesRemaining = 90
                consecutiveReadErrors = 0
                needPausedPreviewFrame = paused
            }

            if paused && !needPausedPreviewFrame {
                Thread.sleep(forTimeInterval: 0.025)
                continue
            }

            if !paused {
                bufferLock.lock()
                let queueCount = frameQueue.count
                bufferLock.unlock()
                if queueCount >= maxFrameQueueSize {
                    Thread.sleep(forTimeInterval: 0.005)
                    continue
                }
            }

            let readRet = av_read_frame(fCtx, pkt)
            if readRet < 0 {
                if interruptToken.isCancelled || generation != currentGeneration() {
                    break
                }
                if readRet == kAVErrorEOF {
                    if looping {
                        av_seek_frame(fCtx, -1, 0, AVSEEK_FLAG_BACKWARD)
                        avcodec_flush_buffers(vCtx)
                        vCtx.pointee.skip_frame = AVDISCARD_DEFAULT
                        if let aCtx {
                            avcodec_flush_buffers(aCtx)
                        }
                        bufferLock.lock()
                        frameQueue.removeAll()
                        previewPixelBuffer = nil
                        bufferLock.unlock()
                        stateLock.lock()
                        _reachedEOF = false
                        stateLock.unlock()
                        audioGen = flushAudioForSeekOrLoop(resumeIfUnpaused: true)
                        lastVideoPTS = 0
                        consecutiveReadErrors = 0
                        needPausedPreviewFrame = paused
                        continue
                    } else {
                        needPausedPreviewFrame = false
                        stateLock.lock()
                        _reachedEOF = true
                        stateLock.unlock()
                        pause()
                        Thread.sleep(forTimeInterval: 0.05)
                        continue
                    }
                }

                consecutiveReadErrors += 1
                if consecutiveReadErrors >= 15 {
                    reportError("Mất kết nối hoặc lỗi đọc luồng video (mã \(readRet)).", generation: generation)
                    break
                }
                Thread.sleep(forTimeInterval: 0.02)
                continue
            }

            consecutiveReadErrors = 0
            let streamIdx = pkt.pointee.stream_index

            if streamIdx == vIdx {
                if avcodec_send_packet(vCtx, pkt) >= 0 {
                    while !interruptToken.isCancelled && generation == currentGeneration() {
                        let recvRet = avcodec_receive_frame(vCtx, vFrame)
                        if recvRet == kAVErrorEAGAIN || recvRet == kAVErrorEOF || recvRet < 0 {
                            break
                        }

                        if let targetPTS = seekDiscardUntilPTS, seekDiscardFramesRemaining > 0 {
                            let raw = vFrame.pointee.best_effort_timestamp
                            if raw != kAVNoPTSValue {
                                let pts = Double(raw) * videoTimeBase
                                if pts < targetPTS {
                                    seekDiscardFramesRemaining -= 1
                                    av_frame_unref(vFrame)
                                    continue
                                }
                            }
                            seekDiscardUntilPTS = nil
                            seekDiscardFramesRemaining = 0
                        }

                        let deliverAsPreview = paused && needPausedPreviewFrame
                        enqueueOrPreviewVideoFrame(
                            vFrame,
                            vCtx: vCtx,
                            generation: generation,
                            asPausedPreview: deliverAsPreview
                        )
                        av_frame_unref(vFrame)
                        if deliverAsPreview {
                            needPausedPreviewFrame = false
                            break
                        }
                    }
                }
            } else if streamIdx == aIdx, let aCtx, let swrCtx {
                if paused && needPausedPreviewFrame {
                    av_packet_unref(pkt)
                    continue
                }
                if avcodec_send_packet(aCtx, pkt) >= 0 {
                    while !interruptToken.isCancelled && generation == currentGeneration() {
                        let recvRet = avcodec_receive_frame(aCtx, aFrame)
                        if recvRet == kAVErrorEAGAIN || recvRet == kAVErrorEOF || recvRet < 0 {
                            break
                        }
                        if let targetPTS = seekDiscardUntilPTS {
                            let raw = aFrame.pointee.best_effort_timestamp
                            if raw != kAVNoPTSValue && Double(raw) * audioTimeBase < targetPTS {
                                av_frame_unref(aFrame)
                                continue
                            }
                        }
                        scheduleAudioFrame(aFrame, swrCtx: swrCtx, audioGen: audioGen)
                        av_frame_unref(aFrame)
                    }
                }
            }

            av_packet_unref(pkt)
        }
    }

    private func currentAudioClockSeconds() -> Double? {
        audioControlLock.lock()
        let isRunning = audioEngine.isRunning && audioPlayerNode.isPlaying
        let nodeTime = isRunning ? audioPlayerNode.lastRenderTime : nil
        let playerTime: AVAudioTime?
        if let nodeTime, nodeTime.isSampleTimeValid {
            playerTime = audioPlayerNode.playerTime(forNodeTime: nodeTime)
        } else {
            playerTime = nil
        }
        audioControlLock.unlock()

        guard let playerTime,
              playerTime.isSampleTimeValid,
              playerTime.sampleTime >= 0,
              playerTime.sampleRate > 0 else {
            return nil
        }

        stateLock.lock()
        let hasStream = _hasAudioStream
        let hasClock = _hasAudioClock
        let basePTS = _audioBasePTS
        stateLock.unlock()

        guard hasStream, hasClock else { return nil }
        return basePTS + (Double(playerTime.sampleTime) / playerTime.sampleRate)
    }

    private func enqueueOrPreviewVideoFrame(
        _ frame: UnsafeMutablePointer<AVFrame>,
        vCtx: UnsafeMutablePointer<AVCodecContext>,
        generation: Int,
        asPausedPreview: Bool
    ) {
        let rawPTS = frame.pointee.best_effort_timestamp
        let ptsSeconds: Double
        if rawPTS != kAVNoPTSValue {
            ptsSeconds = Double(rawPTS) * videoTimeBase
        } else {
            ptsSeconds = lastVideoPTS + frameDuration
        }
        lastVideoPTS = ptsSeconds

        guard let pb = makePixelBuffer(from: frame) else { return }

        if asPausedPreview {
            bufferLock.lock()
            previewPixelBuffer = pb
            bufferLock.unlock()
            stateLock.lock()
            _currentTimeInternal = ptsSeconds
            _lastPublishedPTS = ptsSeconds
            stateLock.unlock()
            DispatchQueue.main.async { [weak self] in
                guard let self, self.currentGeneration() == generation else { return }
                self.currentTime = ptsSeconds
            }
            return
        }

        bufferLock.lock()
        frameQueue.append(QueuedVideoFrame(pixelBuffer: pb, pts: ptsSeconds))
        if frameQueue.count > maxFrameQueueSize + 1 {
            frameQueue.removeFirst()
        }
        let queueCount = frameQueue.count
        bufferLock.unlock()

        // Adaptively skip non-reference B-frames only when queue is empty and decode falls behind audio clock.
        if let audioClock = currentAudioClockSeconds() {
            let late = audioClock - ptsSeconds
            if queueCount == 0 && late > 0.12 {
                vCtx.pointee.skip_frame = AVDISCARD_NONREF
            } else if queueCount >= 2 || late < 0.03 {
                vCtx.pointee.skip_frame = AVDISCARD_DEFAULT
            }
        } else if queueCount >= 2 {
            vCtx.pointee.skip_frame = AVDISCARD_DEFAULT
        }
    }

    private func attachColorMatrix(from frame: UnsafeMutablePointer<AVFrame>, to pixelBuffer: CVPixelBuffer) {
        let matrix: CFString
        switch frame.pointee.colorspace {
        case AVCOL_SPC_BT470BG, AVCOL_SPC_SMPTE170M:
            matrix = kCVImageBufferYCbCrMatrix_ITU_R_601_4
        case AVCOL_SPC_BT2020_NCL, AVCOL_SPC_BT2020_CL:
            matrix = kCVImageBufferYCbCrMatrix_ITU_R_2020
        default:
            matrix = kCVImageBufferYCbCrMatrix_ITU_R_709_2
        }
        CVBufferSetAttachment(pixelBuffer, kCVImageBufferYCbCrMatrixKey, matrix, .shouldPropagate)
    }

    private func copyPlane(
        src: UnsafeMutablePointer<UInt8>,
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

        // Fast direct 8-bit 3-plane YUV420P path (avoids sws_scale).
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
                attachColorMatrix(from: frame, to: pixelBuffer)
                return pixelBuffer
            }
            return nil
        }

        // Fast direct 10-bit YUV420P10LE -> P010 (16-bit shifted << 6) SIMD8 path (avoids heavy CPU sws_scale).
        if fmt == AV_PIX_FMT_YUV420P10LE,
           let ySrcRaw = frame.pointee.data.0,
           let uSrcRaw = frame.pointee.data.1,
           let vSrcRaw = frame.pointee.data.2 {
            let isFullRange = (frame.pointee.color_range == AVCOL_RANGE_JPEG)
            let p010Format: OSType = isFullRange
                ? kCVPixelFormatType_420YpCbCr10BiPlanarFullRange
                : kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            guard let pool = ensurePixelBufferPool(
                width: width,
                height: height,
                pixelFormat: p010Format
            ) else {
                return nil
            }
            var outBuffer: CVPixelBuffer?
            guard CVPixelBufferPoolCreatePixelBuffer(kCFAllocatorDefault, pool, &outBuffer) == kCVReturnSuccess,
                  let pixelBuffer = outBuffer else {
                return nil
            }

            CVPixelBufferLockBaseAddress(pixelBuffer, [])
            defer { CVPixelBufferUnlockBaseAddress(pixelBuffer, []) }

            guard let yDestBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 0),
                  let uvDestBase = CVPixelBufferGetBaseAddressOfPlane(pixelBuffer, 1) else {
                return nil
            }

            let ySrcStride = Int(frame.pointee.linesize.0) / 2
            let uSrcStride = Int(frame.pointee.linesize.1) / 2
            let vSrcStride = Int(frame.pointee.linesize.2) / 2
            let yDstStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 0) / 2
            let uvDstStride = CVPixelBufferGetBytesPerRowOfPlane(pixelBuffer, 1) / 2

            let cW = min(width / 2, CVPixelBufferGetWidthOfPlane(pixelBuffer, 1))
            let cH = min(height / 2, CVPixelBufferGetHeightOfPlane(pixelBuffer, 1))
            guard ySrcStride >= width, uSrcStride >= cW, vSrcStride >= cW,
                  yDstStride >= width, uvDstStride >= cW * 2 else {
                return nil
            }

            let ySrc = UnsafeRawPointer(ySrcRaw).assumingMemoryBound(to: UInt16.self)
            let uSrc = UnsafeRawPointer(uSrcRaw).assumingMemoryBound(to: UInt16.self)
            let vSrc = UnsafeRawPointer(vSrcRaw).assumingMemoryBound(to: UInt16.self)
            let yDst = yDestBase.assumingMemoryBound(to: UInt16.self)
            let uvDst = uvDestBase.assumingMemoryBound(to: UInt16.self)

            let vecWidth = width & ~7
            for row in 0..<height {
                let sRow = ySrc.advanced(by: row * ySrcStride)
                let dRow = yDst.advanced(by: row * yDstStride)
                var x = 0
                while x < vecWidth {
                    var vec = SIMD8<UInt16>(
                        sRow[x], sRow[x + 1], sRow[x + 2], sRow[x + 3],
                        sRow[x + 4], sRow[x + 5], sRow[x + 6], sRow[x + 7]
                    )
                    vec = vec &<< 6
                    dRow[x] = vec[0]
                    dRow[x + 1] = vec[1]
                    dRow[x + 2] = vec[2]
                    dRow[x + 3] = vec[3]
                    dRow[x + 4] = vec[4]
                    dRow[x + 5] = vec[5]
                    dRow[x + 6] = vec[6]
                    dRow[x + 7] = vec[7]
                    x += 8
                }
                while x < width {
                    dRow[x] = sRow[x] << 6
                    x += 1
                }
            }

            for row in 0..<cH {
                let uRow = uSrc.advanced(by: row * uSrcStride)
                let vRow = vSrc.advanced(by: row * vSrcStride)
                let dRow = uvDst.advanced(by: row * uvDstStride)
                for x in 0..<cW {
                    dRow[x * 2] = uRow[x] << 6
                    dRow[x * 2 + 1] = vRow[x] << 6
                }
            }

            attachColorMatrix(from: frame, to: pixelBuffer)
            return pixelBuffer
        }

        // Fallback via libswscale for uncommon pixel formats.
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

        swsCtx = sws_getCachedContext(
            swsCtx,
            Int32(width), Int32(height), fmt,
            Int32(width), Int32(height), AV_PIX_FMT_NV12,
            Int32(SWS_FAST_BILINEAR.rawValue), nil, nil, nil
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
        attachColorMatrix(from: frame, to: pixelBuffer)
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

    private func scheduleAudioFrame(
        _ frame: UnsafeMutablePointer<AVFrame>,
        swrCtx: OpaquePointer,
        audioGen: Int
    ) {
        guard let extData = frame.pointee.extended_data else { return }

        audioQueueLock.lock()
        let queued = pendingAudioBuffers
        audioQueueLock.unlock()

        let inSamples = frame.pointee.nb_samples
        let inRate = max(1, frame.pointee.sample_rate)
        if queued > 24 {
            // Compensate audio clock base when dropping audio frames under backpressure.
            let droppedSeconds = Double(inSamples) / Double(inRate)
            stateLock.lock()
            if _hasAudioClock && _audioGeneration == audioGen {
                _audioBasePTS += droppedSeconds
            }
            stateLock.unlock()
            return
        }
        let outSamples = Int32(av_rescale_rnd(
            swr_get_delay(swrCtx, Int64(inRate)) + Int64(inSamples),
            48000,
            Int64(inRate),
            AV_ROUND_UP
        ))
        guard outSamples > 0,
              let pcm = AVAudioPCMBuffer(pcmFormat: audioFormat, frameCapacity: AVAudioFrameCount(outSamples)),
              let chData = pcm.floatChannelData else {
            return
        }

        // Build input plane pointer array sized to actual channel count (fixes 5.1 / 7.1 planar crash).
        let sampleFmt = AVSampleFormat(rawValue: frame.pointee.format)
        let isPlanar = av_sample_fmt_is_planar(sampleFmt) != 0
        let inChannels = max(1, Int(frame.pointee.ch_layout.nb_channels))
        let ptrCount = isPlanar ? inChannels : 1
        var inPtrs: [UnsafePointer<UInt8>?] = (0..<ptrCount).map { UnsafePointer(extData[$0]) }

        var outPtrs: [UnsafeMutablePointer<UInt8>?] = [
            UnsafeMutableRawPointer(chData[0]).assumingMemoryBound(to: UInt8.self),
            UnsafeMutableRawPointer(chData[1]).assumingMemoryBound(to: UInt8.self)
        ]

        let converted = outPtrs.withUnsafeMutableBufferPointer { oBuf in
            inPtrs.withUnsafeMutableBufferPointer { iBuf in
                swr_convert(swrCtx, oBuf.baseAddress, outSamples, iBuf.baseAddress, inSamples)
            }
        }
        guard converted > 0 else { return }
        pcm.frameLength = AVAudioFrameCount(converted)

        audioControlLock.lock()
        // Anchor audio clock on first scheduled buffer after open/seek/loop and guard generation under lock.
        stateLock.lock()
        let isCurrentAudioGen = (_audioGeneration == audioGen)
        if isCurrentAudioGen && !_hasAudioClock {
            let rawPTS = frame.pointee.best_effort_timestamp
            if rawPTS != kAVNoPTSValue {
                _audioBasePTS = Double(rawPTS) * audioTimeBase
                _hasAudioClock = true
            }
        }
        stateLock.unlock()

        guard isCurrentAudioGen else {
            audioControlLock.unlock()
            return
        }

        audioQueueLock.lock()
        pendingAudioBuffers += 1
        audioQueueLock.unlock()

        audioPlayerNode.scheduleBuffer(pcm) { [weak self] in
            guard let self, self.currentAudioGeneration() == audioGen else { return }
            self.audioQueueLock.lock()
            self.pendingAudioBuffers = max(0, self.pendingAudioBuffers - 1)
            self.audioQueueLock.unlock()
        }
        audioControlLock.unlock()
    }

    private func reportError(_ message: String, generation: Int) {
        DispatchQueue.main.async { [weak self] in
            guard let self, self.currentGeneration() == generation else { return }
            self.errorMessage = "Lỗi phát \"\(self.currentTitle)\": \(message)"
            self.isPlaying = false
        }
    }
}
#endif
