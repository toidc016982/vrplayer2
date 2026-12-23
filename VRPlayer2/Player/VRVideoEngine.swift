import AVFoundation
import Combine
import CoreMedia
import CoreVideo
import Foundation
import QuartzCore

/// Abstraction for VR video playback engines (AVFoundation VideoToolbox & FFmpeg/dav1d).
protocol VRVideoEngineProtocol: AnyObject {
    var hasVideo: Bool { get }
    var isPlaying: Bool { get }
    var duration: Double { get }
    var currentTime: Double { get }
    var videoResolution: CGSize { get }
    var videoCodecInfo: String { get }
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
    func copyCurrentPixelBuffer(forHostTime hostTime: CFTimeInterval) -> CVPixelBuffer?
}

extension VRVideoEngineProtocol {
    func copyCurrentPixelBuffer(forHostTime hostTime: CFTimeInterval) -> CVPixelBuffer? {
        copyCurrentPixelBuffer()
    }
}

/// Hardware-accelerated VideoToolbox/AVFoundation player outputting zero-copy NV12/P010 pixel buffers.
final class AVFoundationVideoEngine: NSObject, ObservableObject, VRVideoEngineProtocol {
    @Published private(set) var hasVideo: Bool = false
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var duration: Double = 0
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var videoResolution: CGSize = .zero
    @Published private(set) var videoCodecInfo: String = ""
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

    var activeBackendName: String { "VideoToolbox" }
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
    private var trackInspectTask: Task<Void, Never>?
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

    private static func fourCCString(_ code: FourCharCode) -> String {
        let bytes: [UInt8] = [
            UInt8((code >> 24) & 0xFF),
            UInt8((code >> 16) & 0xFF),
            UInt8((code >> 8) & 0xFF),
            UInt8(code & 0xFF)
        ]
        return String(bytes: bytes, encoding: .ascii)?.trimmingCharacters(in: .whitespaces) ?? ""
    }

    private static func codecLabel(from desc: CMFormatDescription) -> String {
        let subType = CMFormatDescriptionGetMediaSubType(desc)
        let fourCC = fourCCString(subType)
        let lower = fourCC.lowercased()
        let baseName: String
        switch lower {
        case "avc1", "avc3": baseName = "H.264"
        case "hvc1", "hev1": baseName = "HEVC"
        case "av01":         baseName = "AV1"
        case "vp09":         baseName = "VP9"
        case "vp08":         baseName = "VP8"
        case "mp4v":         baseName = "MPEG-4"
        default:             baseName = fourCC.uppercased()
        }
        if let bpc = CMFormatDescriptionGetExtension(
            desc,
            extensionKey: kCMFormatDescriptionExtension_BitsPerComponent
        ) as? NSNumber, bpc.intValue >= 10 {
            return "\(baseName) \(bpc.intValue)-bit"
        }
        return baseName
    }

    func load(url: URL, startPosition: Double = 0, autoPlay: Bool = true) {
        unload()
        errorMessage = nil
        currentTitle = url.lastPathComponent

        if url.startAccessingSecurityScopedResource() {
            activeSecurityURL = url
        }

        configureAudioSession()

        let asset = AVURLAsset(url: url)
        let item = AVPlayerItem(asset: asset)
        // Keep forward buffer healthy for large 4K/8K VR files (avoid starving to keyframe ~1 fps).
        item.preferredForwardBufferDuration = 2.0

        // Do not force 8-bit NV12 so 10-bit P010 and FullRange frames stay zero-copy on Metal.
        let attrs: [String: Any] = [
            kCVPixelBufferMetalCompatibilityKey as String: true
        ]
        let output = AVPlayerItemVideoOutput(pixelBufferAttributes: attrs)
        output.suppressesPlayerRendering = true
        item.add(output)

        let avPlayer = AVPlayer(playerItem: item)
        avPlayer.actionAtItemEnd = .none
        avPlayer.isMuted = isMuted

        self.player = avPlayer
        self.videoOutput = output
        self.hasDeliveredFirstFrame = false
        self.hasVideo = true

        trackInspectTask = Task { [weak self, weak item] in
            let tracks = try? await asset.loadTracks(withMediaType: .video)
            guard !Task.isCancelled else { return }
            var label = ""
            if let first = tracks?.first,
               let descs = try? await first.load(.formatDescriptions),
               let firstDesc = descs.first {
                label = Self.codecLabel(from: firstDesc)
            }
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard let self, let item, self.player?.currentItem === item else { return }
                if (tracks?.isEmpty ?? true) {
                    self.onFailedToLoad?(url, "AVFoundation không tìm thấy track hình ảnh hợp lệ")
                } else if !label.isEmpty {
                    self.videoCodecInfo = label
                }
            }
        }

        sizeObserver = item.observe(\.presentationSize, options: [.initial, .new]) { [weak self] observedItem, _ in
            let size = observedItem.presentationSize
            if size.width > 0 && size.height > 0 {
                DispatchQueue.main.async {
                    guard let self, self.player?.currentItem === observedItem else { return }
                    self.videoResolution = size
                }
            }
        }

        statusObserver = item.observe(\.status, options: [.initial, .new]) { [weak self] observedItem, _ in
            DispatchQueue.main.async {
                guard let self, self.player?.currentItem === observedItem else { return }
                switch observedItem.status {
                case .readyToPlay:
                    let dur = observedItem.duration.seconds
                    if dur.isFinite && dur > 0 {
                        self.duration = dur
                    }
                    let size = observedItem.presentationSize
                    if size.width > 0 && size.height > 0 {
                        self.videoResolution = size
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
            guard let self, self.player?.currentItem === item else { return }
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
                guard let self, self.player === p else { return }
                self.isPlaying = p.rate > 0.01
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
            guard let self, self.player?.currentItem === item else { return }
            if self.isLooping {
                self.seek(to: 0)
                self.play()
            } else {
                self.pause()
            }
        }
    }

    func unload() {
        trackInspectTask?.cancel()
        trackInspectTask = nil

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
        videoCodecInfo = ""
        currentTitle = "Lưới cân chỉnh 360°"
    }

    func play() {
        guard let player else { return }
        if let item = player.currentItem {
            let dur = item.duration.seconds
            let cur = item.currentTime().seconds
            if dur.isFinite && dur > 0 && cur.isFinite && cur >= dur - 0.15 {
                seek(to: 0)
            }
        }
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
        let tolerance: CMTime = (clamped <= 0.1) ? .zero : CMTime(seconds: 0.25, preferredTimescale: 600)
        hasDeliveredFirstFrame = false
        player.seek(to: target, toleranceBefore: tolerance, toleranceAfter: tolerance)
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
        copyCurrentPixelBuffer(forHostTime: CACurrentMediaTime())
    }

    func copyCurrentPixelBuffer(forHostTime hostTime: CFTimeInterval) -> CVPixelBuffer? {
        guard let output = videoOutput else { return nil }
        let itemTime = output.itemTime(forHostTime: hostTime)
        if itemTime.isValid, itemTime.isNumeric, output.hasNewPixelBuffer(forItemTime: itemTime) {
            hasDeliveredFirstFrame = true
            return output.copyPixelBuffer(forItemTime: itemTime, itemTimeForDisplay: nil)
        }
        let now = CACurrentMediaTime()
        if hostTime > now {
            let nowItemTime = output.itemTime(forHostTime: now)
            if nowItemTime.isValid, nowItemTime.isNumeric, output.hasNewPixelBuffer(forItemTime: nowItemTime) {
                hasDeliveredFirstFrame = true
                return output.copyPixelBuffer(forItemTime: nowItemTime, itemTimeForDisplay: nil)
            }
        }
        if (!hasDeliveredFirstFrame || !isPlaying), let item = player?.currentItem, item.status == .readyToPlay {
            let cur = item.currentTime()
            if cur.isValid, cur.isNumeric, output.hasNewPixelBuffer(forItemTime: cur) {
                hasDeliveredFirstFrame = true
                return output.copyPixelBuffer(forItemTime: cur, itemTimeForDisplay: nil)
            }
        }
        return nil
    }
}

/// Unified player routing H.264/HEVC to VideoToolbox and AV1/MKV/AVI/VP9/HEV1 to FFmpeg/dav1d.
final class HybridVRVideoEngine: ObservableObject, VRVideoEngineProtocol {
    @Published private(set) var hasVideo: Bool = false
    @Published private(set) var isPlaying: Bool = false
    @Published private(set) var duration: Double = 0
    @Published private(set) var currentTime: Double = 0
    @Published private(set) var videoResolution: CGSize = .zero
    @Published private(set) var videoCodecInfo: String = ""
    @Published private(set) var currentTitle: String = "Lưới cân chỉnh 360°"
    @Published private(set) var errorMessage: String?
    @Published private(set) var activeBackendName: String = "VideoToolbox"
    @Published var backendPreference: VRBackendPreference = .auto

    @Published var isLooping: Bool = true {
        didSet {
            avEngine.isLooping = isLooping
            #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
            if isFFmpegCreated {
                ffmpegEngine.isLooping = isLooping
            }
            #endif
        }
    }
    @Published var isMuted: Bool = false {
        didSet {
            avEngine.isMuted = isMuted
            #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
            if isFFmpegCreated {
                ffmpegEngine.isMuted = isMuted
            }
            #endif
        }
    }
    @Published var playbackRate: Float = 1.0 {
        didSet {
            avEngine.playbackRate = playbackRate
            #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
            if isFFmpegCreated {
                ffmpegEngine.playbackRate = playbackRate
            }
            #endif
        }
    }

    private let avEngine = AVFoundationVideoEngine()
    #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
    private lazy var ffmpegEngine: FFmpegVideoEngine = {
        let eng = FFmpegVideoEngine()
        eng.isLooping = isLooping
        eng.isMuted = isMuted
        eng.playbackRate = playbackRate
        bindFFmpegForwarders(for: eng)
        return eng
    }()
    private var isFFmpegCreated: Bool = false
    #endif
    private var usingFFmpeg: Bool = false
    private var isInspectingContainer: Bool = false
    private var isTransitioningEngine: Bool = false
    private var cancellables = Set<AnyCancellable>()
    private let inspectQueue = DispatchQueue(label: "com.vrplayer2.mp4inspect", qos: .userInitiated)
    private var loadGeneration: Int = 0
    private var currentURL: URL?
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
        return (usingFFmpeg && isFFmpegCreated) ? ffmpegEngine : avEngine
        #else
        return avEngine
        #endif
    }

    private func bindForwarders() {
        avEngine.$hasVideo.sink { [weak self] val in
            guard let self, !self.usingFFmpeg, !self.isTransitioningEngine, !self.isInspectingContainer else { return }
            self.hasVideo = val
        }.store(in: &cancellables)
        avEngine.$isPlaying.sink { [weak self] val in
            guard let self, !self.usingFFmpeg, !self.isTransitioningEngine, !self.isInspectingContainer else { return }
            self.isPlaying = val
        }.store(in: &cancellables)
        avEngine.$duration.sink { [weak self] val in
            guard let self, !self.usingFFmpeg, !self.isTransitioningEngine, !self.isInspectingContainer else { return }
            self.duration = val
        }.store(in: &cancellables)
        avEngine.$currentTime.sink { [weak self] val in
            guard let self, !self.usingFFmpeg, !self.isTransitioningEngine, !self.isInspectingContainer else { return }
            self.currentTime = val
        }.store(in: &cancellables)
        avEngine.$videoResolution.sink { [weak self] val in
            guard let self, !self.usingFFmpeg, !self.isTransitioningEngine, !self.isInspectingContainer else { return }
            self.videoResolution = val
        }.store(in: &cancellables)
        avEngine.$videoCodecInfo.sink { [weak self] val in
            guard let self, !self.usingFFmpeg, !self.isTransitioningEngine, !self.isInspectingContainer else { return }
            self.videoCodecInfo = val
        }.store(in: &cancellables)
        avEngine.$currentTitle.sink { [weak self] val in
            guard let self, !self.usingFFmpeg, !self.isTransitioningEngine, !self.isInspectingContainer else { return }
            self.currentTitle = val
        }.store(in: &cancellables)
        avEngine.$errorMessage.sink { [weak self] val in
            guard let self, !self.usingFFmpeg, !self.isTransitioningEngine, !self.isInspectingContainer else { return }
            self.errorMessage = val
        }.store(in: &cancellables)
    }

    #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
    private func bindFFmpegForwarders(for eng: FFmpegVideoEngine) {
        eng.$hasVideo.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.hasVideo = val
        }.store(in: &cancellables)
        eng.$isPlaying.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.isPlaying = val
        }.store(in: &cancellables)
        eng.$duration.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.duration = val
        }.store(in: &cancellables)
        eng.$currentTime.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.currentTime = val
        }.store(in: &cancellables)
        eng.$videoResolution.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.videoResolution = val
        }.store(in: &cancellables)
        eng.$videoCodecInfo.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.videoCodecInfo = val
        }.store(in: &cancellables)
        eng.$currentTitle.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.currentTitle = val
        }.store(in: &cancellables)
        eng.$errorMessage.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.errorMessage = val
        }.store(in: &cancellables)
        eng.$activeBackendName.sink { [weak self] val in
            guard let self, self.usingFFmpeg else { return }
            self.activeBackendName = val
        }.store(in: &cancellables)
    }
    #endif

    // MARK: - ISO-BMFF (MP4 / MOV) Box Walker

    private static func readUInt32BE(_ data: Data, offset: Int) -> UInt32 {
        guard offset >= 0, offset + 4 <= data.count else { return 0 }
        let b0 = UInt32(data[data.startIndex + offset])
        let b1 = UInt32(data[data.startIndex + offset + 1])
        let b2 = UInt32(data[data.startIndex + offset + 2])
        let b3 = UInt32(data[data.startIndex + offset + 3])
        return (b0 << 24) | (b1 << 16) | (b2 << 8) | b3
    }

    private static func readUInt64BE(_ data: Data, offset: Int) -> UInt64 {
        guard offset >= 0, offset + 8 <= data.count else { return 0 }
        let hi = UInt64(readUInt32BE(data, offset: offset))
        let lo = UInt64(readUInt32BE(data, offset: offset + 4))
        return (hi << 32) | lo
    }

    private static func readFourCC(_ data: Data, offset: Int) -> String {
        guard offset >= 0, offset + 4 <= data.count else { return "" }
        let start = data.startIndex + offset
        let slice = data[start..<(start + 4)]
        return String(bytes: slice, encoding: .ascii) ?? ""
    }

    private static func walkMP4Boxes(
        handle: FileHandle,
        start: UInt64,
        end: UInt64,
        depth: Int,
        codecs: inout Set<String>
    ) {
        guard depth <= 8 else { return }
        let containers: Set<String> = ["moov", "trak", "mdia", "minf", "stbl"]
        var offset = start
        var visited = 0

        while offset + 8 <= end && visited < 4096 {
            visited += 1
            do {
                try handle.seek(toOffset: offset)
                guard let header = try handle.read(upToCount: 8), header.count == 8 else { break }
                let size32 = UInt64(readUInt32BE(header, offset: 0))
                let type = readFourCC(header, offset: 4)
                var headerSize: UInt64 = 8
                var boxSize: UInt64

                if size32 == 1 {
                    guard offset + 16 <= end,
                          let ext = try handle.read(upToCount: 8),
                          ext.count == 8 else { break }
                    boxSize = readUInt64BE(ext, offset: 0)
                    headerSize = 16
                } else if size32 == 0 {
                    boxSize = end - offset
                } else {
                    boxSize = size32
                }

                guard boxSize >= headerSize, boxSize <= (end - offset) else { break }
                let boxEnd = offset + boxSize
                let payloadStart = offset + headerSize

                if containers.contains(type) {
                    walkMP4Boxes(handle: handle, start: payloadStart, end: boxEnd, depth: depth + 1, codecs: &codecs)
                } else if type == "stsd" && (boxEnd - payloadStart) >= 8 {
                    let readLen = Int(min(boxEnd - payloadStart, 4096))
                    try handle.seek(toOffset: payloadStart)
                    if let payload = try handle.read(upToCount: readLen), payload.count >= 8 {
                        let entryCount = Int(min(readUInt32BE(payload, offset: 4), 16))
                        var entryOffset = 8
                        for _ in 0..<entryCount {
                            guard entryOffset + 8 <= payload.count else { break }
                            let entrySize = Int(readUInt32BE(payload, offset: entryOffset))
                            let entryType = readFourCC(payload, offset: entryOffset + 4).lowercased()
                            if !entryType.isEmpty {
                                codecs.insert(entryType)
                            }
                            guard entrySize >= 8 else { break }
                            entryOffset += entrySize
                        }
                    }
                }

                offset = boxEnd
            } catch {
                break
            }
        }
    }

    /// Walks MP4/MOV ISO-BMFF container hierarchy (supporting 64-bit `largesize` boxes >4 GB) to read `stsd` codecs.
    static func inspectMP4Codecs(at url: URL) -> Set<String> {
        guard url.isFileURL else { return [] }
        let scoped = url.startAccessingSecurityScopedResource()
        defer {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
        guard let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }

        let fileSize = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? UInt64) ?? 0
        guard fileSize >= 8 else { return [] }

        var codecs = Set<String>()
        walkMP4Boxes(handle: handle, start: 0, end: fileSize, depth: 0, codecs: &codecs)
        return codecs
    }

    static func isKnownFFmpegExtension(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        let ffmpegExts: Set<String> = ["mkv", "avi", "wmv", "flv", "rmvb", "vob", "webm", "ts", "m2ts", "ogv"]
        return ffmpegExts.contains(ext)
    }

    static func shouldPreferFFmpeg(for url: URL) -> Bool {
        if isKnownFFmpegExtension(url) {
            return true
        }
        guard url.isFileURL else { return false }

        let codecs = inspectMP4Codecs(at: url)
        let hasAppleNative = codecs.contains("avc1") || codecs.contains("avc3") || codecs.contains("hvc1")
        let hasNonApple = codecs.contains("av01") || codecs.contains("vp09") || codecs.contains("vp08") || codecs.contains("hev1")
        return hasNonApple && !hasAppleNative
    }

    func setBackendPreference(_ pref: VRBackendPreference, reloadIfNeeded: Bool = true) {
        let changed = (backendPreference != pref)
        backendPreference = pref
        if reloadIfNeeded, changed, hasVideo, let url = currentURL {
            let resumePos = currentTime
            let shouldAutoPlay = isPlaying
            load(url: url, startPosition: resumePos, autoPlay: shouldAutoPlay)
        }
    }

    private func startSelectedEngine(useFFmpeg: Bool, url: URL, startPosition: Double, autoPlay: Bool) {
        #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
        if useFFmpeg {
            isFFmpegCreated = true
            usingFFmpeg = true
            activeBackendName = ffmpegEngine.activeBackendName
            ffmpegEngine.load(url: url, startPosition: startPosition, autoPlay: autoPlay)
            return
        }
        #endif
        usingFFmpeg = false
        activeBackendName = avEngine.activeBackendName
        isTransitioningEngine = true
        avEngine.load(url: url, startPosition: startPosition, autoPlay: autoPlay)
        isTransitioningEngine = false
        hasVideo = avEngine.hasVideo
        isPlaying = avEngine.isPlaying
        currentTitle = avEngine.currentTitle
        duration = avEngine.duration
        currentTime = avEngine.currentTime
        videoResolution = avEngine.videoResolution
        videoCodecInfo = avEngine.videoCodecInfo
        errorMessage = avEngine.errorMessage
    }

    func load(url: URL, startPosition: Double = 0, autoPlay: Bool = true) {
        unload()
        loadGeneration += 1
        let gen = loadGeneration
        errorMessage = nil
        currentURL = url
        pendingStartPosition = startPosition
        pendingAutoPlay = autoPlay

        #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
        switch backendPreference {
        case .videoToolbox:
            startSelectedEngine(useFFmpeg: false, url: url, startPosition: startPosition, autoPlay: autoPlay)
            return
        case .ffmpeg:
            startSelectedEngine(useFFmpeg: true, url: url, startPosition: startPosition, autoPlay: autoPlay)
            return
        case .auto:
            if Self.isKnownFFmpegExtension(url) {
                startSelectedEngine(useFFmpeg: true, url: url, startPosition: startPosition, autoPlay: autoPlay)
                return
            }
            if !url.isFileURL {
                startSelectedEngine(useFFmpeg: false, url: url, startPosition: startPosition, autoPlay: autoPlay)
                return
            }
            // Inspect MP4 container boxes off the main thread so iCloud Drive / SMB / NAS files never freeze UI.
            isInspectingContainer = true
            currentTitle = url.lastPathComponent
            hasVideo = true
            isPlaying = autoPlay
            currentTime = startPosition > 1 ? startPosition : 0
            inspectQueue.async { [weak self] in
                let preferFFmpeg = Self.shouldPreferFFmpeg(for: url)
                DispatchQueue.main.async {
                    guard let self, self.loadGeneration == gen else { return }
                    self.isInspectingContainer = false
                    self.startSelectedEngine(
                        useFFmpeg: preferFFmpeg,
                        url: url,
                        startPosition: self.pendingStartPosition,
                        autoPlay: self.pendingAutoPlay
                    )
                }
            }
            return
        }
        #else
        startSelectedEngine(useFFmpeg: false, url: url, startPosition: startPosition, autoPlay: autoPlay)
        #endif
    }

    private func handleAVFailure(url: URL, reason: String) {
        #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
        if backendPreference == .videoToolbox {
            errorMessage = "Lỗi phát \"\(url.lastPathComponent)\" (VideoToolbox): \(reason)"
            isPlaying = false
            return
        }
        avEngine.unload()
        currentURL = url
        isFFmpegCreated = true
        usingFFmpeg = true
        activeBackendName = ffmpegEngine.activeBackendName
        ffmpegEngine.load(url: url, startPosition: pendingStartPosition, autoPlay: pendingAutoPlay)
        #else
        errorMessage = "Lỗi phát \"\(url.lastPathComponent)\": \(reason)"
        isPlaying = false
        #endif
    }

    func unload() {
        loadGeneration += 1
        isInspectingContainer = false
        isTransitioningEngine = false
        avEngine.unload()
        #if canImport(Libavformat) && canImport(Libavcodec) && canImport(Libavutil) && canImport(Libswresample) && canImport(Libswscale)
        if isFFmpegCreated {
            ffmpegEngine.unload()
        }
        #endif
        usingFFmpeg = false
        currentURL = nil
        hasVideo = false
        isPlaying = false
        duration = 0
        currentTime = 0
        videoResolution = .zero
        videoCodecInfo = ""
        currentTitle = "Lưới cân chỉnh 360°"
        errorMessage = nil
    }

    func play() {
        if isInspectingContainer {
            pendingAutoPlay = true
            isPlaying = true
            return
        }
        activeEngine.play()
    }

    func pause() {
        if isInspectingContainer {
            pendingAutoPlay = false
            isPlaying = false
            return
        }
        activeEngine.pause()
    }

    func togglePlayPause() {
        if isInspectingContainer {
            pendingAutoPlay.toggle()
            isPlaying = pendingAutoPlay
            return
        }
        activeEngine.togglePlayPause()
    }

    func seek(to seconds: Double) {
        if isInspectingContainer {
            let clamped = max(0, seconds)
            pendingStartPosition = clamped
            currentTime = clamped
            return
        }
        activeEngine.seek(to: seconds)
    }

    func skip(by deltaSeconds: Double) {
        if isInspectingContainer {
            seek(to: currentTime + deltaSeconds)
            return
        }
        activeEngine.skip(by: deltaSeconds)
    }

    func cyclePlaybackRate() {
        guard let idx = AVFoundationVideoEngine.supportedRates.firstIndex(of: playbackRate) else {
            playbackRate = 1.0
            return
        }
        let next = (idx + 1) % AVFoundationVideoEngine.supportedRates.count
        playbackRate = AVFoundationVideoEngine.supportedRates[next]
    }

    func copyCurrentPixelBuffer() -> CVPixelBuffer? {
        isInspectingContainer ? nil : activeEngine.copyCurrentPixelBuffer()
    }

    func copyCurrentPixelBuffer(forHostTime hostTime: CFTimeInterval) -> CVPixelBuffer? {
        isInspectingContainer ? nil : activeEngine.copyCurrentPixelBuffer(forHostTime: hostTime)
    }
}
