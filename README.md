# VRPlayer2 — Native iOS VR 360° / VR180 Player

Ứng dụng iOS Native viết bằng **SwiftUI + Metal + CoreMotion + AVFoundation + FFmpeg/dav1d (MPVKit)**, hỗ trợ phát mượt video VR 360° / 180° 4K–8K (8-bit & 10-bit HDR P010) từ **Tệp (Files)**, **Ảnh (Photos)** và **link HTTP / LAN**.

---

## Tính năng nổi bật

- **Hybrid Video Engine (Zero-Copy Metal):**
  - **VideoToolbox (AVFoundation):** Tự động phát `.mp4`, `.mov`, `.m4v` (H.264 / HEVC 8-bit & 10-bit P010 zero-copy trên GPU Metal, không ép chuyển đổi 8-bit, hỗ trợ BT.601 / BT.709 / BT.2020).
  - **FFmpeg / libdav1d (MPVKit):** Hỗ trợ `.mkv`, `.avi`, `.webm`, `.ts`, AV1, VP9, `hev1` và âm thanh đa kênh (5.1 / 7.1), kèm **10-bit YUV420P10LE → P010** trực tiếp không qua `sws_scale`, đồng bộ theo audio clock và bỏ B-frame thích ứng (`AVDISCARD_NONREF`).
  - **Phát hiện codec MP4 chuẩn:** Duyệt trực tiếp cấu trúc ISO-BMFF (`moov` / `stsd`, hỗ trợ file > 4 GB 64-bit `largesize`) để chọn đúng engine.
  - **Chuyển đổi & chẩn đoán trực tiếp:** Cho phép chọn **`Tự động` / `VideoToolbox` / `FFmpeg / dav1d`** trong Cài đặt kính và hiển thị **`Backend • Codec • Độ phân giải • FPS`** ngay trên HUD.
- **Tự động nhận diện 180° / 360° & Rút gọn giao diện:**
  - Tự động nhận diện `180° / 360°` và `2D / 3D SBS / 3D OU` từ tên file hoặc phân tích khung hình chạy nền (`AutoStereoDetector`, hỗ trợ NV12, YUV420P và 10-bit P010).
  - Màn hình phát chính chỉ chuyển nhanh giữa **Xem thường** và **Kính VR**; phần **Cài đặt kính** giữ 4 chế độ chỉnh tay cơ bản (`VR180 3D SBS`, `360° 2D`, `360° 3D OU`, `360° 3D SBS`) cùng nút **Tự nhận diện** *(vẫn tương thích đầy đủ 9 chế độ chiếu cũ trong lịch sử, gồm Fisheye 180°/190°/200°)*.
- **Điều khiển bằng mắt (Gaze) qua nút cơ kính VR:**
  - Bật/tắt thanh điều khiển **ngay chính giữa tầm mắt (~45% từ mép dưới)** bằng **nút nhấn cơ phía trên-giữa của kính VR** (không tự mở khi cúi đầu).
  - Bao gồm **Thanh tua (Seek Bar)** ở hàng trên và **5 nút** ở hàng dưới: **`-10s`**, **`Phát/Dừng`**, **`+10s`**, **`Âm -`**, **`Âm +`** (nhìn giữ 1.2s, điều chỉnh âm lượng hệ thống/Bluetooth trực tiếp).
  - Chạm vào nửa dưới màn hình (khi tháo máy khỏi kính) vẫn mở/tắt HUD 2D bình thường.
- **Hiệu chỉnh quang học kính VR trực tiếp (Live Preview):**
  - **8 Preset kính VR:** Mặc định, iPhone 6.1", iPhone Pro Max 6.7", VR Box 2.0, Cardboard v2, VR Shinecon, BoboVR Z4/Z6, Không méo.
  - Tự căn tâm IPD ~63mm theo kích thước màn hình, Zoom khung mắt, Dịch tâm dọc, Méo thấu kính K1 & K2, FOV, Vignette, Độ sâu 3D (hội tụ), Làm nét GPU **CAS Sharpen**, Tương phản / Bão hòa / Độ sáng, Đảo mắt Trái ↔ Phải, Vạch căn giữa.
- **Trải nghiệm VR & Lưu trữ:**
  - Cảm biến CoreMotion 100Hz (`.xArbitraryZVertical`, không trôi do nam châm kính), nút **Đặt lại** (ngang) & **Nằm** (3D), đếm ngược **`⏱ 5s`** lắp máy vào kính.
  - Hỗ trợ điều khiển **Bluetooth / Remote VR** (`Now Playing`, phím mũi tên / Space / Enter).
  - Mở file từ **Tệp (Files)** không cần copy (sửa chuẩn security-scoped bookmark để mở lại sau khi tắt app).
  - Video chọn từ **Ảnh (Photos)** được lưu cố định vào thư mục `Documents` của app (giữ tên gốc, tự thêm ` (2)` nếu trùng) để xem lại lâu dài và tự quản lý/xóa trong ứng dụng Tệp.
  - Tự động tạm dừng Metal (`MTKView`), dừng Gyro và lưu tiến độ xem khi thoát ra nền / khóa màn hình.

---

## Cách build file `.ipa` tự động trên GitHub Actions (không cần máy Mac)

1. Push toàn bộ mã nguồn lên repository GitHub (giữ nguyên `.github/workflows/build-ios-ipa.yml`).
2. Mở tab **Actions** → chọn workflow **Build iOS Unsigned IPA** (tự chạy khi push, hoặc bấm **Run workflow**).
3. Chờ job hoàn tất → tải **`VRPlayer2-unsigned.ipa`** ở mục **Artifacts** hoặc **Releases** (`latest`).

---

## Cách cài file `.ipa` lên iPhone từ Windows

- Dùng **Sideloadly**, **AltStore**, hoặc **SideStore** để cài `VRPlayer2-unsigned.ipa`, sau đó vào **Cài đặt → Cài đặt chung → Quản lý VPN & Thiết bị** để **Tin cậy (Trust)** Apple ID.

---

## Mẹo sử dụng với kính VR

1. Mở app → bấm **Cân chỉnh kính VR (Lưới 360°)** để chọn **Preset kính**, **Tự căn IPD 63mm** và chỉnh Zoom / méo thấu kính.
2. Khi mở video, bấm **`⏱ 5s`** để có 5 giây lắp iPhone vào kính; hết 5 giây app tự khóa ngang, căn tâm hướng nhìn, ẩn HUD và phát video.
3. Trong kính VR, **nhấn nút cơ trên-giữa kính 1 lần** để mở thanh điều khiển mắt chính giữa tầm nhìn (nhìn thanh tua hoặc 5 nút `-10s / Phát-Dừng / +10s / Âm - / Âm +` giữ 1.2s); **nhấn thêm 1 lần** để đóng.
4. Nếu gặp video bị giật/tụt FPS, mở **Cài đặt → Bộ giải mã video** để xem **`Backend • Codec • Độ phân giải • FPS`** và thử chuyển giữa **`Tự động`**, **`VideoToolbox`** và **`FFmpeg / dav1d`**.
