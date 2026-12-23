import Foundation

/// Represents a recently opened local VR video with resume progress and saved projection.
struct VideoHistoryItem: Codable, Identifiable, Equatable {
    let id: UUID
    var title: String
    var bookmarkData: Data?
    var filePathFallback: String?
    var remoteURLString: String?
    var lastPosition: Double
    var duration: Double
    var projectionMode: VRProjectionMode
    var lastPlayedAt: Date

    var progressFraction: Double {
        guard duration > 1 else { return 0 }
        return min(max(lastPosition / duration, 0), 1)
    }
}

/// Persists recently played videos, security-scoped bookmarks, and resume timestamps.
final class VideoHistoryStore: ObservableObject {
    private static let storageKey = "vrplayer2_video_history_v1"
    private static let maxItems = 25

    @Published private(set) var items: [VideoHistoryItem] = []

    private let userDefaults: UserDefaults

    init(userDefaults: UserDefaults = .standard) {
        self.userDefaults = userDefaults
        load()
    }

    static func documentsRelativeName(for path: String) -> String? {
        let marker = "/Documents/"
        guard let range = path.range(of: marker, options: .backwards) else { return nil }
        let relative = String(path[range.upperBound...])
        return relative.isEmpty ? nil : relative
    }

    private func matches(_ item: VideoHistoryItem, url: URL) -> Bool {
        let isRemote = !url.isFileURL
        if isRemote {
            return item.remoteURLString == url.absoluteString
        }
        if item.filePathFallback == url.path {
            return true
        }
        if let storedPath = item.filePathFallback,
           let storedRel = Self.documentsRelativeName(for: storedPath),
           let targetRel = Self.documentsRelativeName(for: url.path) {
            return storedRel == targetRel
        }
        return false
    }

    func existingItem(for url: URL) -> VideoHistoryItem? {
        items.first(where: { matches($0, url: url) })
    }

    func recordOpen(url: URL, title: String? = nil, projection: VRProjectionMode) -> VideoHistoryItem {
        let isRemote = !url.isFileURL
        let displayTitle = title ?? (url.lastPathComponent.isEmpty ? url.absoluteString : url.lastPathComponent)
        let bookmark: Data?
        if isRemote {
            bookmark = nil
        } else {
            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }
            bookmark = try? url.bookmarkData(
                options: [],
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        }

        if let idx = items.firstIndex(where: { matches($0, url: url) }) {
            var existing = items[idx]
            if let bookmark {
                existing.bookmarkData = bookmark
            }
            existing.filePathFallback = isRemote ? nil : url.path
            existing.remoteURLString = isRemote ? url.absoluteString : nil
            existing.lastPlayedAt = Date()
            items.remove(at: idx)
            items.insert(existing, at: 0)
            save()
            return existing
        }

        let item = VideoHistoryItem(
            id: UUID(),
            title: displayTitle,
            bookmarkData: bookmark,
            filePathFallback: isRemote ? nil : url.path,
            remoteURLString: isRemote ? url.absoluteString : nil,
            lastPosition: 0,
            duration: 0,
            projectionMode: projection,
            lastPlayedAt: Date()
        )
        items.insert(item, at: 0)
        if items.count > Self.maxItems {
            items = Array(items.prefix(Self.maxItems))
        }
        save()
        return item
    }

    func updateProgress(id: UUID, position: Double, duration: Double, projection: VRProjectionMode? = nil) {
        guard let idx = items.firstIndex(where: { $0.id == id }) else { return }
        items[idx].lastPosition = max(0, position)
        if duration > 0 {
            items[idx].duration = duration
        }
        if let projection {
            items[idx].projectionMode = projection
        }
        items[idx].lastPlayedAt = Date()
        save()
    }

    func resolveURL(for item: VideoHistoryItem) -> URL? {
        if let remote = item.remoteURLString, let url = URL(string: remote) {
            return url
        }
        if let data = item.bookmarkData {
            var isStale = false
            if let resolved = try? URL(
                resolvingBookmarkData: data,
                options: [],
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            ) {
                if isStale {
                    let scoped = resolved.startAccessingSecurityScopedResource()
                    defer {
                        if scoped { resolved.stopAccessingSecurityScopedResource() }
                    }
                    if let refreshed = try? resolved.bookmarkData(
                        options: [],
                        includingResourceValuesForKeys: nil,
                        relativeTo: nil
                    ) {
                        if let idx = items.firstIndex(where: { $0.id == item.id }) {
                            items[idx].bookmarkData = refreshed
                            save()
                        }
                    }
                }
                return resolved
            }
        }
        if let path = item.filePathFallback {
            if FileManager.default.fileExists(atPath: path) {
                return URL(fileURLWithPath: path)
            }
            if let relName = Self.documentsRelativeName(for: path) {
                let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                let candidate = docs.appendingPathComponent(relName)
                if FileManager.default.fileExists(atPath: candidate.path) {
                    return candidate
                }
            }
        }
        return nil
    }

    func remove(at offsets: IndexSet) {
        items.remove(atOffsets: offsets)
        save()
    }

    func remove(id: UUID) {
        items.removeAll { $0.id == id }
        save()
    }

    private func load() {
        guard let data = userDefaults.data(forKey: Self.storageKey),
              let decoded = try? JSONDecoder().decode([VideoHistoryItem].self, from: data) else {
            return
        }
        items = decoded
    }

    private func save() {
        if let data = try? JSONEncoder().encode(items) {
            userDefaults.set(data, forKey: Self.storageKey)
        }
    }
}
