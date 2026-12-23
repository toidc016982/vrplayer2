import SwiftUI

/// Translucent floating drawer for live optical calibration while watching VR output.
struct OpticalSettingsSheet: View {
    @ObservedObject var settingsStore: VROpticalSettingsStore
    let backendName: String
    let codecInfo: String
    let resolution: CGSize
    let currentFPS: Int
    let hasVideo: Bool
    let onRedetectProjection: () -> Void
    let onClose: () -> Void

    var body: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Cài đặt kính VR")
                    .font(.headline)
                    .foregroundColor(.white)
                Spacer()
                Button("Đóng", action: onClose)
                    .font(.subheadline.weight(.semibold))
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.14))
                    .clipShape(Capsule())
                    .foregroundColor(.white)
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 12)

            Divider().background(Color.white.opacity(0.16))

            ScrollView(showsIndicators: true) {
                VStack(alignment: .leading, spacing: 14) {
                    presetAndProjectionSection
                    opticalSlidersSection
                    imageAndDepthSection
                    togglesAndResetSection
                }
                .padding(14)
            }
        }
        .frame(width: 320)
        .frame(maxHeight: .infinity)
        .background(.ultraThinMaterial)
        .background(Color.black.opacity(0.55))
        .clipShape(RoundedRectangle(cornerRadius: 18))
        .overlay(
            RoundedRectangle(cornerRadius: 18)
                .stroke(Color.white.opacity(0.18), lineWidth: 1)
        )
    }

    @ViewBuilder
    private var presetAndProjectionSection: some View {
        // Headset Presets
        VStack(alignment: .leading, spacing: 6) {
            Text("Preset kính VR")
                .font(.caption.weight(.semibold))
                .foregroundColor(.cyan)

            ScrollView(.horizontal, showsIndicators: false) {
                HStack(spacing: 8) {
                    ForEach(VRHeadsetPreset.allPresets) { preset in
                        let selected = settingsStore.settings.activePresetId == preset.id
                        Button {
                            settingsStore.applyPreset(preset)
                        } label: {
                            VStack(alignment: .leading, spacing: 2) {
                                Text(preset.name)
                                    .font(.caption.weight(.bold))
                                Text(preset.subtitle)
                                    .font(.caption2)
                                    .lineLimit(1)
                                    .opacity(0.8)
                            }
                            .padding(.horizontal, 10)
                            .padding(.vertical, 7)
                            .background(selected ? Color.cyan.opacity(0.28) : Color.white.opacity(0.09))
                            .overlay(
                                RoundedRectangle(cornerRadius: 10)
                                    .stroke(selected ? Color.cyan : Color.white.opacity(0.15), lineWidth: 1)
                            )
                            .clipShape(RoundedRectangle(cornerRadius: 10))
                            .foregroundColor(.white)
                        }
                    }
                }
            }
        }

        // Projection Mode (simplified to 4 core modes + Auto-detect button)
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("Định dạng video")
                    .font(.caption.weight(.semibold))
                    .foregroundColor(.cyan)
                Spacer()
                if hasVideo {
                    Button {
                        onRedetectProjection()
                    } label: {
                        HStack(spacing: 3) {
                            Image(systemName: "wand.and.stars")
                            Text("Tự nhận diện")
                        }
                        .font(.caption2.weight(.semibold))
                        .foregroundColor(.cyan)
                    }
                }
            }

            let modes = VRProjectionMode.quickModes.contains(settingsStore.settings.projection)
                ? VRProjectionMode.quickModes
                : (VRProjectionMode.quickModes + [settingsStore.settings.projection])

            Picker("Định dạng video", selection: $settingsStore.settings.projection) {
                ForEach(modes) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.menu)
            .tint(.white)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(Color.white.opacity(0.10))
            .clipShape(RoundedRectangle(cornerRadius: 10))
        }

        // Decoder Backend Preference & Diagnostics
        VStack(alignment: .leading, spacing: 6) {
            Text("Bộ giải mã video")
                .font(.caption.weight(.semibold))
                .foregroundColor(.cyan)

            Picker("Bộ giải mã", selection: $settingsStore.settings.backendPreference) {
                ForEach(VRBackendPreference.allCases) { pref in
                    Text(pref.title).tag(pref)
                }
            }
            .pickerStyle(.segmented)

            if hasVideo {
                let resPart = (resolution.width > 0 && resolution.height > 0)
                    ? " • \(Int(resolution.width))×\(Int(resolution.height))"
                    : ""
                let codecPart = codecInfo.isEmpty ? "" : " • \(codecInfo)"
                let fpsPart = currentFPS > 0 ? " • \(currentFPS) fps" : ""
                Text("\(backendName)\(codecPart)\(resPart)\(fpsPart)")
                    .font(.caption2.monospacedDigit())
                    .foregroundColor(.white.opacity(0.75))
            }
        }

        Button {
            settingsStore.applyAutoIPDCalibration()
        } label: {
            HStack(spacing: 6) {
                Image(systemName: "viewfinder")
                Text("Tự căn IPD cho iPhone này (63mm)")
            }
            .font(.caption.weight(.semibold))
            .frame(maxWidth: .infinity)
            .padding(.vertical, 8)
            .background(Color.cyan.opacity(0.22))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .stroke(Color.cyan.opacity(0.6), lineWidth: 1)
            )
            .clipShape(RoundedRectangle(cornerRadius: 10))
            .foregroundColor(.cyan)
        }
    }

    @ViewBuilder
    private var opticalSlidersSection: some View {
        OpticalSliderRow(
            title: "Thu phóng khung mắt (Zoom)",
            valueText: String(format: "%.2fx", settingsStore.settings.eyeScale),
            value: $settingsStore.settings.eyeScale,
            range: 0.60...1.35,
            step: 0.01
        )

        OpticalSliderRow(
            title: "Khoảng cách 2 mắt (IPD)",
            valueText: String(format: "%+.3f", settingsStore.settings.ipdShift),
            value: $settingsStore.settings.ipdShift,
            range: -0.20...0.20,
            step: 0.005
        )

        OpticalSliderRow(
            title: "Dịch tâm dọc (Vertical)",
            valueText: String(format: "%+.3f", settingsStore.settings.verticalOffset),
            value: $settingsStore.settings.verticalOffset,
            range: -0.20...0.20,
            step: 0.005
        )

        OpticalSliderRow(
            title: "Méo thấu kính chính (K1)",
            valueText: String(format: "%.2f", settingsStore.settings.distortionK1),
            value: $settingsStore.settings.distortionK1,
            range: 0.00...0.50,
            step: 0.01
        )

        OpticalSliderRow(
            title: "Méo viền ống kính (K2)",
            valueText: String(format: "%.2f", settingsStore.settings.distortionK2),
            value: $settingsStore.settings.distortionK2,
            range: 0.00...0.30,
            step: 0.01
        )

        OpticalSliderRow(
            title: "Góc nhìn (FOV)",
            valueText: "\(Int(round(settingsStore.settings.fovDegrees)))°",
            value: $settingsStore.settings.fovDegrees,
            range: 60...120,
            step: 1
        )

        OpticalSliderRow(
            title: "Làm mềm viền (Vignette)",
            valueText: String(format: "%.2f", settingsStore.settings.vignetteStrength),
            value: $settingsStore.settings.vignetteStrength,
            range: 0.00...1.00,
            step: 0.05
        )

        OpticalSliderRow(
            title: "Độ nhạy vuốt tay",
            valueText: String(format: "%.1fx", settingsStore.settings.touchSensitivity),
            value: $settingsStore.settings.touchSensitivity,
            range: 0.30...2.50,
            step: 0.10
        )
    }

    @ViewBuilder
    private var imageAndDepthSection: some View {
        Divider().background(Color.white.opacity(0.16))

        Text("Hình ảnh & Chiều sâu 3D")
            .font(.caption.weight(.semibold))
            .foregroundColor(.cyan)

        OpticalSliderRow(
            title: "Làm nét GPU (CAS)",
            valueText: String(format: "%.0f%%", settingsStore.settings.sharpness * 100),
            value: $settingsStore.settings.sharpness,
            range: 0.00...1.00,
            step: 0.05
        )

        OpticalSliderRow(
            title: "Độ sâu 3D (Hội tụ)",
            valueText: String(format: "%+.3f", settingsStore.settings.stereoConvergence),
            value: $settingsStore.settings.stereoConvergence,
            range: -0.08...0.08,
            step: 0.005
        )

        OpticalSliderRow(
            title: "Độ tương phản",
            valueText: String(format: "%.2fx", settingsStore.settings.contrast),
            value: $settingsStore.settings.contrast,
            range: 0.70...1.40,
            step: 0.02
        )

        OpticalSliderRow(
            title: "Độ bão hòa màu",
            valueText: String(format: "%.2fx", settingsStore.settings.saturation),
            value: $settingsStore.settings.saturation,
            range: 0.50...1.50,
            step: 0.02
        )

        OpticalSliderRow(
            title: "Độ sáng",
            valueText: String(format: "%+.2f", settingsStore.settings.brightness),
            value: $settingsStore.settings.brightness,
            range: -0.25...0.25,
            step: 0.02
        )
    }

    @ViewBuilder
    private var togglesAndResetSection: some View {
        VStack(spacing: 8) {
            Toggle("Đảo mắt Trái ↔ Phải", isOn: $settingsStore.settings.swapEyes)
            Toggle("Hiện vạch căn giữa kính", isOn: $settingsStore.settings.showCenterLine)
            Toggle("Tự khóa ngang khi bật VR", isOn: $settingsStore.settings.lockLandscapeInVR)
            Toggle("Điều khiển ánh mắt (Gaze)", isOn: $settingsStore.settings.gazeEnabled)
            Toggle("Tần số quét cao 120 Hz (ProMotion)", isOn: $settingsStore.settings.highRefreshRateEnabled)
        }
        .font(.caption.weight(.medium))
        .tint(.cyan)
        .foregroundColor(.white)

        Button {
            settingsStore.resetToDefault()
        } label: {
            Text("Khôi phục mặc định")
                .font(.caption.weight(.semibold))
                .frame(maxWidth: .infinity)
                .padding(.vertical, 9)
                .background(Color.white.opacity(0.12))
                .clipShape(RoundedRectangle(cornerRadius: 10))
                .foregroundColor(.white)
        }
        .padding(.top, 4)
    }
}

private struct OpticalSliderRow: View {
    let title: String
    let valueText: String
    @Binding var value: Float
    let range: ClosedRange<Float>
    let step: Float

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title)
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.9))
                Spacer()
                Text(valueText)
                    .font(.caption.monospacedDigit().weight(.bold))
                    .foregroundColor(.cyan)
            }

            HStack(spacing: 8) {
                Button {
                    value = max(range.lowerBound, value - step)
                } label: {
                    Image(systemName: "minus")
                        .font(.caption2.bold())
                        .frame(width: 26, height: 26)
                        .background(Color.white.opacity(0.12))
                        .clipShape(Circle())
                        .foregroundColor(.white)
                }

                Slider(
                    value: Binding(
                        get: { Double(value) },
                        set: { value = Float($0) }
                    ),
                    in: Double(range.lowerBound)...Double(range.upperBound)
                )
                .tint(.cyan)

                Button {
                    value = min(range.upperBound, value + step)
                } label: {
                    Image(systemName: "plus")
                        .font(.caption2.bold())
                        .frame(width: 26, height: 26)
                        .background(Color.white.opacity(0.12))
                        .clipShape(Circle())
                        .foregroundColor(.white)
                }
            }
        }
    }
}
