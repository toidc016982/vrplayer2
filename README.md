# VRPlayer2 — Native iOS VR 360° Player (Clone rPlayer)

Ứng dụng iOS Native viết bằng **SwiftUI + Metal + CoreMotion + AVFoundation**, hỗ trợ xem video VR 360° / 180° từ **Tệp (Files)** và **Ảnh (Photos)** trên iPhone với kính VR (VR Box, Google Cardboard, Shinecon, BoboVR…).

---

## Tính năng nổi bật

- **Giải mã phần cứng 4K/8K mượt (VideoToolbox):** Mở trực tiếp file `.mp4`, `.mov`, `.m4v` dung lượng lớn từ ứng dụng **Tệp (Files)** không cần copy.
- **6 chế độ chiếu VR:**
  - `360° Thường (2D Mono)`
  - `360° 3D Trên-Dưới (OU)`
  - `360° 3D Trái-Phải (SBS)`
  - `180° 3D Trái-Phải (VR180)`
  - `180° 3D Trên-Dưới (180 OU)`
  - `180° Thường (2D)`
  - Tự động nhận diện định dạng từ tên file (`_VR180`, `_SBS`, `_OU`, `_TB`…).
- **Hiệu chỉnh quang học kính VR trực tiếp (Live Preview):**
  - **6 Preset kính VR có sẵn:** Mặc định, VR Box 2.0, Cardboard v2, VR Shinecon, BoboVR Z4/Z6, Không méo.
  - **Thu phóng khung mắt (Zoom/Scale)**, **Khoảng cách 2 mắt (IPD)**, **Dịch tâm dọc** (bù lệch khay kính/Dynamic Island), **Méo thấu kính K1 & K2**, **FOV**, **Vignette**, **Đảo mắt Trái ↔ Phải**, **Vạch căn giữa**.
- **Cảm biến CoreMotion 100Hz + Khóa xoay ngang:** Xoay đầu mượt ở cả 2 chiều ngang, không bị trôi do nam châm trên kính VR, kèm nút **Đặt lại góc** và **⏱ 5s** đếm ngược lắp máy vào kính.
- **Lưu lịch sử & vị trí xem dở:** Tự động ghi nhớ thời điểm đang xem và chế độ chiếu của từng video.

---

## Cách build file `.ipa` tự động trên GitHub Actions (không cần máy Mac)

1. Tạo một repository mới trên GitHub (ví dụ: `vrplayer2`).
2. Upload toàn bộ nội dung trong thư mục `vrplayer2/` lên repository đó (đảm bảo giữ nguyên thư mục `.github/workflows/build-ios-ipa.yml`).
3. Trên GitHub, mở tab **Actions** → chọn workflow **Build iOS Unsigned IPA** (workflow sẽ tự chạy khi push, hoặc bấm **Run workflow**).
4. Chờ khoảng 1–2 phút cho đến khi job hiện dấu tích xanh → kéo xuống mục **Artifacts** → tải **`VRPlayer2-unsigned-ipa.zip`** về máy Windows và giải nén để lấy file **`VRPlayer2-unsigned.ipa`**.

---

## Cách cài file `.ipa` lên iPhone từ Windows

### Cách 1: Dùng Sideloadly (Apple ID miễn phí — phổ biến nhất)
1. Tải và cài **Sideloadly** trên Windows (cài thêm iTunes bản web của Apple nếu máy chưa có driver iPhone).
2. Cắm iPhone vào máy tính bằng cáp USB và bấm **Tin cậy (Trust)** trên iPhone.
3. Mở Sideloadly, kéo file `VRPlayer2-unsigned.ipa` vào ô IPA, nhập Apple ID của bạn → bấm **Start**.
4. Sau khi cài xong, trên iPhone vào **Cài đặt → Cài đặt chung → Quản lý VPN & Thiết bị** → chọn tài khoản Apple ID của bạn → bấm **Tin cậy (Trust)**.

*(Gợi ý: Nếu dùng **AltStore** hoặc **SideStore**, bạn có thể tự gia hạn app sau mỗi 7 ngày qua Wi-Fi mà không cần cắm cáp lại. Nếu máy hỗ trợ **TrollStore**, cài trực tiếp không bị giới hạn 7 ngày.)*

---

## Mẹo sử dụng với kính VR

1. Mở app → bấm **Cân chỉnh kính VR (Lưới 360°)** → lắp iPhone vào kính để chọn **Preset kính** và chỉnh **Zoom / IPD / Méo thấu kính** cho hình ảnh chập thành 1 khối rõ nét.
2. Khi mở video, bấm nút **`⏱ 5s`** để có 5 giây lắp iPhone vào kính; hết 5 giây app sẽ tự khóa màn hình ngang, căn lại hướng nhìn phía trước, ẩn thanh điều khiển và phát video.
3. Khuyên dùng file `.mp4` / `.mov` mã hóa **H.264** hoặc **HEVC (`hvc1`)** để đạt hiệu năng giải mã phần cứng tốt nhất trên iPhone.
