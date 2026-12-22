import AVFoundation
import Combine
import CoreVideo
import Foundation

/// Abstraction for VR video playback engines (AVFoundation VideoToolbox & FFmpeg/dav1d).
protocol VRVideoEngineProtocol: AnyObject {
    var hasVideo: Bool { get }
    var isPlaying: Bool { get }
    var duration: Double { get }
    var currentTime: Double { get }
    var videoResolution: CGSize { get }
    var isLooping: Bool { get set }
    var isMuted: Bool { get set }
    var playbackRate: Float { get set }
    var errorMessage: String? { get }
    var activeBackendName: String { get }

    func load(url: URL, startPosition: Double, autoPlay: Bool)
    func unload()
    func play()
    func pause()
    func togglePlayPause()
    func seek(to seconds: Double)
    func skip(by deltaSeconds: Double)
    func copyCurrentPixelBuffer() -> CVPixelBuffer?
}

/// Hardware-accelerated VideoToolbox/AVFoundation player outputting zero-copy NV12 pixel buffers.
final class AVFoundationVideoEngine: NSObject, ObservableObject, VRVideoEngineProtocol {
    @Published private(set) var hasVideo: Bool = false
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var duration: Double = 0
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var videoResolution: CGSize = .zero
    @Published private(set) var currentTitle: String = "Lưới cân chỉnh 360°"
    @Published private(set) var errorMessage: String?

    @Published var isLooping: Bool = true
    @Published var isMuted: Bool = false {
        didSet { player?.isMuted = isMuted }
    }
    @Published var playbackRate: Float = 1.0 {
        didSet {
            if isPlaying {
                player?.rate = playbackRate
            }
        }
    }

    var activeBackendName: String { "VideoToolbox NV12" }
    var onFailedToLoad: ((URL, String) -> Void)?

    static let supportedRates: [Float] = [0.5, 0.75, 1.0, 1.25, 1.5, 2.0]

    private var player: AVPlayer?
    private var videoOutput: AVPlayerItemVideoOutput?
    private var timeObserver: Any?
    private var endObserver: NSObjectProtocol?
    private var failedEndObserver: NSObjectProtocol?
    private var statusObserver: NSKeyValueObservation?
    private var rateObserver: NSKeyValueObservation?
    private var sizeObserver: NSKeyValueObservation?
    private var activeSecurityURL: URL?
    private var hasDeliveredFirstFrame: Bool = false

    override init() {
        super.init()
        configureAudioSession()
    }

    deinit {
        unload()
    }

    private func configureAudioSession() {
        let session = AVAudioSession.sharedInstance()
        try? session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
        try? session.setActive(true)
    }

    func load(url: URL, startPosition: Double = 0, autoPlay: Bool = true) {
        unload()
        errorMessage = nil
        currentTitle = url.lastPathComponent

        if url.startAccessingSecurityScopedResource() {
            activeSecurityURL = url
        }

        configureAudioSession()

        let asset = AVURLAsset(url: url, options: [AVURLAssetPreferPreciseDurationAndTimingKey: true])
        let item = AVPlayerItem(asset: asset)

        let attrs: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: Int(kCVPixelFormatType_420YpCbCr8BiPlanarVideoRange),
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        output.suppressesPlayerRendering = true
        item.add(output)

        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.actionAtItemEnd = .none
        avPlayer.isMuted = isMuted
        if url.isFileURL {
            avPlayer.automaticallyWaitsToMinimizeStalling = false
        }

        self.player = avPlayer
        self.videoOutput = output
        self.hasDeliveredFirstFrame = false
        self.hasVideo = true

        sizeObserver = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] observedItem, _ in
            let size = observedItem.presentationSize
            if size.width > 0 && size.height > 0 {
                DispatchQueue.main.async {
                    self?.videoResolution = size
                }
            }
        }

        statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            DispatchQueue.main.async {
                guard let self else { return }
                switch observedItem.status {
                case .readyToPlay:
                    let dur = observedItem.duration.seconds
                    if dur.isFinite && dur > 0 {
                        self.duration = dur
                    }
                    let size = observedItem.presentationSize
                    if size.width > 0 && size.height > 0 {
                        self.videoResolution = size
                    } else {
                        Task {
                            let tracks = try? await asset.loadTracks(withMediaType: .video)
                            if (tracks?.isEmpty ?? true) {
                                await MainActor.run {
                                    self.onFailedToLoad?(url, "AVFoundation không tìm thấy track hình ảnh hợp lệ")
                                }
                            }
                        }
                    }
                    if startPosition > 1 && dur.isFinite && startPosition < dur - 1 {
                        self.seek(to: startPosition)
                    }
                    if autoPlay {
                        self.play()
                    }
                case .failed:
                    let detail = observedItem.error?.localizedDescription ?? "Không thể giải mã video"
                    if let onFailed = self.onFailedToLoad {
                        onFailed(url, detail)
                    } else {
                        self.errorMessage = "Lỗi phát \"\(self.currentTitle)\": \(detail)"
                        self.isPlaying = false
                    }
                default:
                    break
                }
            }
        }

        failedEndObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemFailedToPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] note in
            guard let self else { return }
            let err = note.userInfo?[AVPlayerItemFailedToPlayToEndTimeErrorKey] as? NSError
            let detail = err?.localizedDescription ?? "AVFoundation dừng phát giữa chừng"
            if let onFailed = self.onFailedToLoad {
                onFailed(url, detail)
            } else {
                self.errorMessage = "Lỗi phát \"\(self.currentTitle)\": \(detail)"
                self.isPlaying = false
            }
        }

        rateObserver = avPlayer.observe(\.rate, options: [.new]) { [weak self] p, _ in
            DispatchQueue.main.async {
                self?.isPlaying = p.rate > 0.01
            }
        }

        let interval = CMTime(seconds: 0.25, preferredTimescale: CMTimeScale(NSEC_PER_SEC))
        timeObserver = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            guard let self else { return }
            let sec = time.seconds
            if sec.isFinite {
                self.currentTime = sec
            }
            if let dur = self.player?.currentItem?.duration.seconds, dur.isFinite && dur > 0 {
                self.duration = dur
            }
        }

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            guard let self else { return }
            if self.isLooping {
                self.seek(to: 0)
                self.play()
            } else {
                self.pause()
            }
        }
    }

    func unload() {
        if let timeObserver, let player {
            player.removeTimeObserver(timeObserver)
        }
        timeObserver = nil

        if let endObserver {
            NotificationCenter.default.removeObserver(endObserver)
        }
        endObserver = nil

        if let failedEndObserver {
            NotificationCenter.default.removeObserver(failedEndObserver)
        }
        failedEndObserver = nil

        statusObserver?.invalidate()
        statusObserver = nil
        rateObserver?.invalidate()
        rateObserver = nil
        sizeObserver?.invalidate()
        sizeObserver = nil
        hasDeliveredFirstFrame = false

        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        videoOutput = nil

        if let activeSecurityURL {
            activeSecurityURL.stopAccessingSecurityScopedResource()
            self.activeSecurityURL = nil
        }

        hasVideo = false
        isPlaying = false
        duration = 0
        currentTime = 0
        videoResolution = .zero
        currentTitle = "Lưới cân chỉnh 360°"
    }

    func play() {
        guard let player else { return }
        player.play()
        player.rate = playbackRate
        isPlaying = true
    }

    func pause() {
        player?.pause()
        isPlaying = false
    }

    func togglePlayPause() {
        if isPlaying {
            pause()
        } else {
            play()
        }
    }

    func seek(to seconds: Double) {
        guard let player else { return }
        let clamped = max(0, duration > 0 ? min(seconds, duration) : seconds)
        let target = CMTime(seconds: clamped, preferredTimescale: 600)
        player.seek(to: target, toleranceBefore: .zero, toleranceAfter: .zero)
        currentTime = clamped
    }

    func skip(by deltaSeconds: Double) {
        seek(to: currentTime + deltaSeconds)
    }

    func cyclePlaybackRate() {
        guard let idx = Self.supportedRates.firstIndex(of: playbackRate) else {
            playbackRate = 1.0
            return
        }
        let next = (idx + 1) % Self.supportedRates.count
        playbackRate = Self.supportedRates[next]
    }

    func copyCurrentPixelBuffer() -> CVPixelBuffer? {
        guard let output = videoOutput else { return nil }
        let hostTime = CACurrentMediaTime()
        let itemTime = output.itemTime(forHostTime: hostTime)
        if itemTime.isValid, itemTime.isNumeric, output.hasNewPixelBuffer(forItemTime: itemTime) {
            hasDeliveredFirstFrame = true
            return output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil)
        }
        if !hasDeliveredFirstFrame, let item = player?.currentItem, item.status == .readyToPlay {
            let cur = item.currentTime()
            if cur.isValid, cur.isNumeric, output.hasNewPixelBuffer(forItemTime: cur) {
                hasDeliveredFirstFrame = true
                return output.copyPixelBuffer(forItemTime: cur, itemTimeForDisplay: nil)
            }
        }
        return nil
    }
}

/// Unified player routing H.264/HEVC to VideoToolbox NV12 and AV1/MKV/AVI/VP9 to FFmpeg/dav1d.
final class HybridVRVideoEngine: ObservableObject, VRVideoEngineProtocol {
    @Published private(set) var hasVideo: Bool = false
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var duration: Double = 0
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var videoResolution: CGSize = .zero
    @Published private(set) var currentTitle: String = "Lưới cân chỉnh 360°"
    @Published private(set) var errorMessage: String?
    @Published private(set) var activeBackendName: String = "VideoToolbox NV12"

    @Published var isLooping: Bool = true {
        didSet {
            avEngine.isLooping = isLooping
            #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
            ffmpegEngine.isLooping = isLooping
            #endif
        }
    }
    @Published var isMuted: Bool = false {
        didSet {
            avEngine.isMuted = isMuted
            #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
            ffmpegEngine.isMuted = isMuted
            #endif
        }
    }
    @Published var playbackRate: Float = 1.0 {
        didSet {
            avEngine.playbackRate = playbackRate
            #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
            ffmpegEngine.playbackRate = playbackRate
            #endif
        }
    }

    private let avEngine = AVFoundationVideoEngine()
    #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
    private let ffmpegEngine = FFmpegVideoEngine()
    #endif
    private var usingFFmpeg: Bool = false
    private var cancellables = Set<AnyCancellable>()
    private var pendingStartPosition: Double = 0
    private var pendingAutoPlay: Bool = true

    init() {
        avEngine.onFailedToLoad = { [weak self] url, reason in
            self?.handleAVFailure(url: url, reason: reason)
        }
        bindForwarders()
    }

    private var activeEngine: any VRVideoEngineProtocol {
        #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
        return usingFFmpeg ? ffmpegEngine : avEngine
        #else
        return avEngine
        #endif
    }

    private func bindForwarders() {
        avEngine.$hasVideo.sink { [weak self] val in
            guard let self, !self.usingFFmpeg else { return }
            self.hasVideo = val
        }.store(in: &cancellables)
        avEngine.$isPlaying.sink { [weak self] val in
            guard let self, !self.usingFFmpeg else { return }
            self.isPlaying = val
        }.store(in: &cancellables)
        avEngine.$duration.sink { [weak self] val in
            guard let self, !self.usingFFmpeg else { return }
            self.duration = val
        }.store(in: &cancellables)
        avEngine.$currentTime.sink { [weak self] val in
            guard let self, !self.usingFFmpeg else { return }
            self.currentTime = val
        }.store(in: &cancellables)
        avEngine.$videoResolution.sink { [weak self] val in
            guard let self, !self.usingFFmpeg else { return }
            self.videoResolution = val
        }.store(in: &cancellables)
        avEngine.$currentTitle.sink { [weak self] val in
            guard let self, !self.usingFFmpeg else { return }
            self.currentTitle = val
        }.store(in: &cancellables)
        avEngine.$errorMessage.sink { [weak self] val in
            guard let self, !self.usingFFmpeg else { return }
            self.errorMessage = val
        }.store(in: &cancellables)

        #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
        ffmpegEngine.$hasVideo.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.hasVideo = val
        }.store(in: &cancellables)
        ffmpegEngine.$isPlaying.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.isPlaying = val
        }.store(in: &cancellables)
        ffmpegEngine.$duration.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.duration = val
        }.store(in: &cancellables)
        ffmpegEngine.$currentTime.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.currentTime = val
        }.store(in: &cancellables)
        ffmpegEngine.$videoResolution.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.videoResolution = val
        }.store(in: &cancellables)
        ffmpegEngine.$currentTitle.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.currentTitle = val
        }.store(in: &cancellables)
        ffmpegEngine.$errorMessage.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.errorMessage = val
        }.store(in: &cancellables)
        ffmpegEngine.$activeBackendName.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.activeBackendName = val
        }.store(in: &cancellables)
        #endif
    }

    static func shouldPreferFFmpeg(for url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        let ffmpegExts: Set<String> = ["mkv", "avi", "wmv", "flv", "rmvb", "vob", "webm", "ts", "m2ts", "ogv"]
        if ffmpegExts.contains(ext) {
            return true
        }
        guard url.isFileURL else { return false }

        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return false }
        defer { try? handle.close() }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
        let chunkSize = 65536
        var ascii = ""

        if let head = try? handle.read(upToCount: chunkSize) {
            ascii += String(bytes: head, encoding: .ascii) ?? String(decoding: head, as: UTF8.self)
        }
        if fileSize > UInt64(chunkSize) {
            let tailOffset = fileSize - UInt64(chunkSize)
            try? handle.seek(toOffset: tailOffset)
            if let tail = try? handle.read(upToCount: chunkSize) {
                ascii += " " + (String(bytes: tail, encoding: .ascii) ?? String(decoding: tail, as: UTF8.self))
            }
        }

        let hasAppleNative = ascii.contains("avc1") || ascii.contains("avc3") || ascii.contains("hvc1")
        let hasNonApple = ascii.contains("av01") || ascii.contains("vp09") || ascii.contains("vp08") || ascii.contains("hev1")
        return hasNonApple && !hasAppleNative
    }

    func load(url: URL, startPosition: Double = 0, autoPlay: Bool = true) {
        unload()
        errorMessage = nil
        pendingStartPosition = startPosition
        pendingAutoPlay = autoPlay

        #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
        if Self.shouldPreferFFmpeg(for: url) {
            usingFFmpeg = true
            activeBackendName = ffmpegEngine.activeBackendName
            ffmpegEngine.load(url: url, startPosition: startPosition, autoPlay: autoPlay)
            return
        }
        #endif

        usingFFmpeg = false
        activeBackendName = avEngine.activeBackendName
        avEngine.load(url: url, startPosition: startPosition, autoPlay: autoPlay)
    }

    private func handleAVFailure(url: URL, reason: String) {
        #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
        avEngine.unload()
        usingFFmpeg = true
        activeBackendName = ffmpegEngine.activeBackendName
        ffmpegEngine.load(url: url, startPosition: pendingStartPosition, autoPlay: pendingAutoPlay)
        #else
        errorMessage = "Lỗi phát \"\(url.lastPathComponent)\": \(reason)"
        isPlaying = false
        #endif
    }

    func unload() {
        avEngine.unload()
        #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
        ffmpegEngine.unload()
        #endif
        usingFFmpeg = false
        hasVideo = false
        isPlaying = false
        duration = 0
        currentTime = 0
        videoResolution = .zero
        currentTitle = "Lưới cân chỉnh 360°"
        errorMessage = nil
    }

    func play() { activeEngine.play() }
    func pause() { activeEngine.pause() }
    func togglePlayPause() { activeEngine.togglePlayPause() }
    func seek(to seconds: Double) { activeEngine.seek(to: seconds) }
    func skip(by deltaSeconds: Double) { activeEngine.skip(by: deltaSeconds) }

    func cyclePlaybackRate() {
        guard let idx = AVFoundationVideoEngine.supportedRates.firstIndex(of: playbackRate) else {
            playbackRate = 1.0
            return
        }
        let next = (idx + 1) % AVFoundationVideoEngine.supportedRates.count
        playbackRate = AVFoundationVideoEngine.supportedRates[next]
    }

    func copyCurrentPixelBuffer() -> CVPixelBuffer? {
        activeEngine.copyCurrentPixelBuffer()
    }
}
