import SwiftUI

/// Main library home screen for picking iPhone videos, resuming history, or calibrating VR headsets.
struct HomeLibraryView: View {
    @ObservedObject var settingsStore: VROpticalSettingsStore
    @ObservedObject var historyStore: VideoHistoryStore

    let onOpenURL: (URL) -> Void
    let onOpenHistoryItem: (VideoHistoryItem, URL) -> Void
    let onOpenCalibration: () -> Void

    @State private var showDocumentPicker = false
    @State private var showPhotoPicker = false
    @State private var showURLSheet = false
    @State private var isImportingPhotoVideo = false
    @State private var urlInputText = ""
    @State private var documentsVideos: [URL] = []
    @State private var alertMessage: String?

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [Color(red: 0.03, green: 0.05, blue: 0.11), Color.black],
                    startPoint: .top,
                    endPoint: .bottom
                )
                .ignoresSafeArea()

                ScrollView {
                    VStack(alignment: .leading, spacing: 20) {
                        headerCard
                        actionButtons
                        if !documentsVideos.isEmpty {
                            documentsSection
                        }
                        if !historyStore.items.isEmpty {
                            historySection
                        }
                    }
                    .padding(16)
                }

                if isImportingPhotoVideo {
                    ZStack {
                        Color.black.opacity(0.65).ignoresSafeArea()
                        VStack(spacing: 14) {
                            ProgressView()
                                .progressViewStyle(.circular)
                                .tint(.cyan)
                                .scaleEffect(1.3)
                            Text("Đang nhập video từ Ảnh vào thư mục VRPlayer2...")
                                .font(.subheadline.weight(.semibold))
                                .multilineTextAlignment(.center)
                                .foregroundColor(.white)
                            Text("Video lớn (4–8 GB) có thể mất vài chục giây.")
                                .font(.caption)
                                .foregroundColor(.white.opacity(0.72))
                        }
                        .padding(24)
                        .background(.ultraThinMaterial)
                        .background(Color.black.opacity(0.6))
                        .clipShape(RoundedRectangle(cornerRadius: 18))
                        .overlay(
                            RoundedRectangle(cornerRadius: 18)
                                .stroke(Color.white.opacity(0.18), lineWidth: 1)
                        )
                        .padding(.horizontal, 28)
                    }
                }
            }
            .navigationBarHidden(true)
            .onAppear(perform: refreshDocuments)
            .sheet(isPresented: $showDocumentPicker) {
                DocumentVideoPicker { url in
                    onOpenURL(url)
                }
            }
            .sheet(isPresented: $showPhotoPicker) {
                PhotoLibraryVideoPicker(
                    onBeginImport: {
                        isImportingPhotoVideo = true
                    },
                    onPick: { result in
                        isImportingPhotoVideo = false
                        switch result {
                        case .success(let url):
                            refreshDocuments()
                            onOpenURL(url)
                        case .failure(let err):
                            alertMessage = err.localizedDescription
                        }
                    }
                )
            }
            .sheet(isPresented: $showURLSheet) {
                urlInputSheet
            }
            .alert("Thông báo", isPresented: Binding(
                get: { alertMessage != nil },
                set: { if !$0 { alertMessage = nil } }
            )) {
                Button("Đóng", role: .cancel) { alertMessage = nil }
            } message: {
                Text(alertMessage ?? "")
            }
        }
    }

    private var headerCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("NATIVE iOS • METAL VR")
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 4)
                    .background(Color.cyan.opacity(0.18))
                    .foregroundColor(.cyan)
                    .clipShape(Capsule())
                Spacer()
                Text(settingsStore.settings.projection.shortBadge)
                    .font(.caption2.weight(.semibold))
                    .foregroundColor(.white.opacity(0.7))
            }

            Text("VRPlayer2")
                .font(.largeTitle.bold())
                .foregroundColor(.white)

            Text("Phát video VR 360° / 180° 4K trực tiếp từ Tệp (Files) hoặc Ảnh (Photos) trên iPhone với kính VR Box, Cardboard, Shinecon, BoboVR.")
                .font(.subheadline)
                .foregroundColor(.white.opacity(0.75))
        }
        .padding(18)
        .background(Color.white.opacity(0.06))
        .clipShape(RoundedRectangle(cornerRadius: 20))
        .overlay(
            RoundedRectangle(cornerRadius: 20)
                .stroke(Color.white.opacity(0.12), lineWidth: 1)
        )
    }

    private var actionButtons: some View {
        VStack(spacing: 12) {
            HStack(spacing: 12) {
                Button {
                    showDocumentPicker = true
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: "folder.fill")
                            .font(.title2)
                        Text("Chọn từ Tệp (Files)")
                            .font(.subheadline.weight(.bold))
                        Text("Mở trực tiếp, không copy")
                            .font(.caption2)
                            .opacity(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                    .background(LinearGradient(colors: [.cyan, .blue], startPoint: .topLeading, endPoint: .bottomTrailing))
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                }

                Button {
                    showPhotoPicker = true
                } label: {
                    VStack(spacing: 8) {
                        Image(systemName: "photo.on.rectangle.angled")
                            .font(.title2)
                        Text("Chọn từ Ảnh (Photos)")
                            .font(.subheadline.weight(.bold))
                        Text("Thư viện ảnh iPhone")
                            .font(.caption2)
                            .opacity(0.8)
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 18)
                    .background(Color.white.opacity(0.10))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(Color.white.opacity(0.16), lineWidth: 1)
                    )
                    .foregroundColor(.white)
                    .clipShape(RoundedRectangle(cornerRadius: 16))
                }
                .disabled(isImportingPhotoVideo)
            }

            Button {
                showURLSheet = true
            } label: {
                HStack(spacing: 10) {
                    Image(systemName: "link.circle.fill")
                        .font(.title3)
                        .foregroundColor(.cyan)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Mở link URL (Web / LAN HTTP)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                        Text("Dán đường dẫn video MP4 / MKV / M3U8 trực tiếp")
                            .font(.caption2)
                            .foregroundColor(.white.opacity(0.68))
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.bold())
                        .foregroundColor(.white.opacity(0.5))
                }
                .padding(14)
                .background(Color.white.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.white.opacity(0.14), lineWidth: 1)
                )
            }

            Button(action: onOpenCalibration) {
                HStack(spacing: 10) {
                    Image(systemName: "eyeglasses")
                        .font(.title3)
                        .foregroundColor(.cyan)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Cân chỉnh kính VR (Lưới 360°)")
                            .font(.subheadline.weight(.semibold))
                            .foregroundColor(.white)
                        Text("Chỉnh IPD, Zoom khung mắt, méo thấu kính & chọn Preset kính")
                            .font(.caption2)
                            .foregroundColor(.white.opacity(0.68))
                    }
                    Spacer()
                    Image(systemName: "chevron.right")
                        .font(.caption.bold())
                        .foregroundColor(.white.opacity(0.5))
                }
                .padding(14)
                .background(Color.white.opacity(0.07))
                .clipShape(RoundedRectangle(cornerRadius: 14))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(Color.cyan.opacity(0.35), lineWidth: 1)
                )
            }
        }
    }

    private var documentsSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("Thư mục VRPlayer2 (Trên iPhone)")
                    .font(.headline)
                    .foregroundColor(.white)
                Spacer()
                Button("Làm mới", action: refreshDocuments)
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.cyan)
            }

            ForEach(documentsVideos, id: \.self) { url in
                Button {
                    onOpenURL(url)
                } label: {
                    HStack(spacing: 12) {
                        Image(systemName: "film")
                            .foregroundColor(.cyan)
                        VStack(alignment: .leading, spacing: 2) {
                            Text(url.lastPathComponent)
                                .font(.subheadline.weight(.medium))
                                .lineLimit(1)
                                .foregroundColor(.white)
                            if let sizeText = LocalDocumentsScanner.formattedFileSize(for: url) {
                                Text(sizeText)
                                    .font(.caption2.monospacedDigit())
                                    .foregroundColor(.white.opacity(0.6))
                            }
                        }
                        Spacer()
                        Image(systemName: "play.circle.fill")
                            .font(.title3)
                            .foregroundColor(.cyan)
                    }
                    .padding(12)
                    .background(Color.white.opacity(0.07))
                    .clipShape(RoundedRectangle(cornerRadius: 12))
                }
            }
        }
    }

    private var historySection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("Video xem gần đây")
                .font(.headline)
                .foregroundColor(.white)

            ForEach(historyStore.items) { item in
                HStack(spacing: 12) {
                    Button {
                        if let resolvedURL = historyStore.resolveURL(for: item) {
                            onOpenHistoryItem(item, resolvedURL)
                        } else {
                            alertMessage = "Không tìm thấy tệp \"\(item.title)\". Tệp có thể đã bị di chuyển hoặc xóa khỏi thiết bị."
                        }
                    } label: {
                        HStack(spacing: 12) {
                            Image(systemName: "play.rectangle.fill")
                                .font(.title2)
                                .foregroundColor(.cyan)

                            VStack(alignment: .leading, spacing: 4) {
                                Text(item.title)
                                    .font(.subheadline.weight(.semibold))
                                    .lineLimit(1)
                                    .foregroundColor(.white)

                                HStack(spacing: 8) {
                                    Text(item.projectionMode.shortBadge)
                                        .font(.caption2.weight(.bold))
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.cyan.opacity(0.2))
                                        .foregroundColor(.cyan)
                                        .clipShape(Capsule())

                                    if item.duration > 0 {
                                        Text("\(formatTime(item.lastPosition)) / \(formatTime(item.duration))")
                                            .font(.caption2.monospacedDigit())
                                            .foregroundColor(.white.opacity(0.65))
                                    }
                                }
                            }
                            Spacer()
                        }
                    }

                    Button {
                        historyStore.remove(id: item.id)
                    } label: {
                        Image(systemName: "trash")
                            .font(.caption)
                            .foregroundColor(.white.opacity(0.45))
                            .padding(6)
                    }
                }
                .padding(12)
                .background(Color.white.opacity(0.06))
                .clipShape(RoundedRectangle(cornerRadius: 12))
            }
        }
    }

    private var urlInputSheet: some View {
        NavigationStack {
            VStack(alignment: .leading, spacing: 16) {
                Text("Nhập đường dẫn video HTTP / HTTPS (ví dụ: link MP4 hoặc máy chủ LAN).")
                    .font(.subheadline)
                    .foregroundColor(.secondary)

                TextField("https://... hoặc http://192.168.1.x:8080/video.mp4", text: $urlInputText)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled(true)
                    .keyboardType(.URL)
                    .padding(12)
                    .background(Color.white.opacity(0.08))
                    .clipShape(RoundedRectangle(cornerRadius: 10))

                HStack(spacing: 10) {
                    Button {
                        if let clip = UIPasteboard.general.string {
                            urlInputText = clip.trimmingCharacters(in: .whitespacesAndNewlines)
                        }
                    } label: {
                        Label("Dán từ bộ nhớ tạm", systemImage: "doc.on.clipboard")
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Color.white.opacity(0.12))
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }

                    Button {
                        openEnteredURL()
                    } label: {
                        Text("Phát ngay")
                            .fontWeight(.bold)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 10)
                            .background(Color.cyan)
                            .foregroundColor(.black)
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                    }
                }

                Spacer()
            }
            .padding()
            .navigationTitle("Mở link URL")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Đóng") { showURLSheet = false }
                }
            }
        }
        .preferredColorScheme(.dark)
    }

    private func openEnteredURL() {
        let trimmed = urlInputText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed),
              let scheme = url.scheme?.lowercased(),
              scheme == "http" || scheme == "https" else {
            alertMessage = "Đường dẫn không hợp lệ. Hãy nhập URL bắt đầu bằng http:// hoặc https://"
            return
        }
        showURLSheet = false
        onOpenURL(url)
    }

    private func refreshDocuments() {
        documentsVideos = LocalDocumentsScanner.scanDocumentsVideos()
    }

    private func formatTime(_ seconds: Double) -> String {
        guard seconds.isFinite && seconds >= 0 else { return "00:00" }
        let total = Int(seconds)
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
