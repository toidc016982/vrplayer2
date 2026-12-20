import Foundation
import PhotosUI
import SwiftUI
import UniformTypeIdentifiers

/// Zero-copy document picker for opening videos from iOS Files / iCloud Drive / USB drives.
struct DocumentVideoPicker: UIViewControllerRepresentable {
    let onPick: (URL) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> UIDocumentPickerViewController {
        let types: [UTType] = [.movie, .mpeg4Movie, .quickTimeMovie, .avi, .item]
        let picker = UIDocumentPickerViewController(forOpeningContentTypes: types, asCopy: false)
        picker.allowsMultipleSelection = false
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: UIDocumentPickerViewController, context: Context) {}

    final class Coordinator: NSObject, UIDocumentPickerDelegate {
        let onPick: (URL) -> Void

        init(onPick: @escaping (URL) -> Void) {
            self.onPick = onPick
        }

        func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
            guard let url = urls.first else { return }
            onPick(url)
        }
    }
}

/// Photos library video picker using PHPickerViewController.
struct PhotoLibraryVideoPicker: UIViewControllerRepresentable {
    let onPick: (Result<URL, Error>) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onPick: onPick)
    }

    func makeUIViewController(context: Context) -> PHPickerViewController {
        var config = PHPickerConfiguration(photoLibrary: .shared())
        config.filter = .videos
        config.selectionLimit = 1
        config.preferredAssetRepresentationMode = .current
        let picker = PHPickerViewController(configuration: config)
        picker.delegate = context.coordinator
        return picker
    }

    func updateUIViewController(_ uiViewController: PHPickerViewController, context: Context) {}

    final class Coordinator: NSObject, PHPickerViewControllerDelegate {
        let onPick: (Result<URL, Error>) -> Void

        init(onPick: @escaping (Result<URL, Error>) -> Void) {
            self.onPick = onPick
        }

        func picker(_ picker: PHPickerViewController, didFinishPicking results: [PHPickerResult]) {
            picker.dismiss(animated: true)
            guard let provider = results.first?.itemProvider else { return }

            guard provider.hasItemConformingToTypeIdentifier(UTType.movie.identifier) else {
                onPick(.failure(NSError(
                    domain: "VRPlayer2",
                    code: -1,
                    userInfo: [NSLocalizedDescriptionKey: "Tệp đã chọn không phải là video hợp lệ."]
                )))
                return
            }

            provider.loadFileRepresentation(forTypeIdentifier: UTType.movie.identifier) { tempURL, error in
                if let error {
                    DispatchQueue.main.async { self.onPick(.failure(error)) }
                    return
                }
                guard let tempURL else {
                    DispatchQueue.main.async {
                        self.onPick(.failure(NSError(
                            domain: "VRPlayer2",
                            code: -2,
                            userInfo: [NSLocalizedDescriptionKey: "Không đọc được tệp video từ thư viện Ảnh."]
                        )))
                    }
                    return
                }

                let cacheDir = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
                    .appendingPathComponent("PickedVideos", isDirectory: true)
                try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)

                // Clean older cached picks so storage stays bounded.
                if let oldFiles = try? FileManager.default.contentsOfDirectory(at: cacheDir, includingPropertiesForKeys: nil) {
                    for old in oldFiles {
                        try? FileManager.default.removeItem(at: old)
                    }
                }

                let ext = tempURL.pathExtension.isEmpty ? "mp4" : tempURL.pathExtension
                let destURL = cacheDir.appendingPathComponent("\(UUID().uuidString).\(ext)")
                do {
                    try FileManager.default.copyItem(at: tempURL, to: destURL)
                    DispatchQueue.main.async { self.onPick(.success(destURL)) }
                } catch {
                    DispatchQueue.main.async { self.onPick(.failure(error)) }
                }
            }
        }
    }
}

/// Scans the app's public Documents directory (accessible via Finder / iTunes USB / Files app).
enum LocalDocumentsScanner {
    static let videoExtensions: Set<String> = ["mp4", "mov", "m4v", "mkv", "avi", "wmv", "flv", "webm"]

    static func scanDocumentsVideos() -> [URL] {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        guard let urls = try? FileManager.default.contentsOfDirectory(
            at: docs,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }
        return urls
            .filter { videoExtensions.contains($0.pathExtension.lowercased()) }
            .sorted { $0.lastPathComponent.localizedCaseInsensitiveCompare($1.lastPathComponent) == .orderedAscending }
    }
}
