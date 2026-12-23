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
    let onBeginImport: () -> Void
    let onPick: (Result<URL, Error>) -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onBeginImport: onBeginImport, onPick: onPick)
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
        let onBeginImport: () -> Void
        let onPick: (Result<URL, Error>) -> Void

        init(onBeginImport: @escaping () -> Void, onPick: @escaping (Result<URL, Error>) -> Void) {
            self.onBeginImport = onBeginImport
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

            DispatchQueue.main.async { self.onBeginImport() }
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

                let docsDir = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
                try? FileManager.default.createDirectory(at: docsDir, withIntermediateDirectories: true)

                let rawName = provider.suggestedName?.trimmingCharacters(in: .whitespacesAndNewlines)
                let fallbackName = tempURL.deletingPathExtension().lastPathComponent
                let chosenBase = (rawName?.isEmpty == false ? rawName! : (fallbackName.isEmpty ? "VR_Video" : fallbackName))
                let invalidChars = CharacterSet(charactersIn: "/:\\")
                let sanitizedBase = chosenBase.components(separatedBy: invalidChars).joined(separator: "_")
                let ext = tempURL.pathExtension.isEmpty ? "mp4" : tempURL.pathExtension
                let baseWithoutExt: String
                if sanitizedBase.lowercased().hasSuffix(".\(ext.lowercased())") {
                    baseWithoutExt = String(sanitizedBase.dropLast(ext.count + 1))
                } else {
                    baseWithoutExt = sanitizedBase
                }

                var destURL = docsDir.appendingPathComponent("\(baseWithoutExt).\(ext)")
                var counter = 2
                while FileManager.default.fileExists(atPath: destURL.path) {
                    destURL = docsDir.appendingPathComponent("\(baseWithoutExt) (\(counter)).\(ext)")
                    counter += 1
                }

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

    static func formattedFileSize(for url: URL) -> String? {
        guard let values = try? url.resourceValues(forKeys: [.fileSizeKey]),
              let bytes = values.fileSize,
              bytes > 0 else {
            return nil
        }
        return ByteCountFormatter.string(fromByteCount: Int64(bytes), countStyle: .file)
    }
}
