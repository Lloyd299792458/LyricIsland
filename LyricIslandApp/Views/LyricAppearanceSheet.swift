import SwiftUI

struct LyricAppearanceSheet: View {
    @Binding var appearance: LyricAppearance
    let onApply: () -> Void
    @Environment(\.dismiss) private var dismiss

    private let presetColors: [(String, String)] = [
        ("天蓝", "#38BDF8"),
        ("紫罗兰", "#A78BFA"),
        ("薄荷绿", "#34D399"),
        ("珊瑚橙", "#FB7185"),
        ("琥珀金", "#FBBF24")
    ]

    private var offsetLabel: String {
        let v = appearance.lyricOffset
        if abs(v) < 0.05 { return "默认 (0.0s)" }
        return v > 0 ? String(format: "提前 %.1fs", v) : String(format: "延后 %.1fs", -v)
    }

    var body: some View {
        NavigationStack {
            Form {
                Section("主题高亮色") {
                    HStack(spacing: 14) {
                        ForEach(presetColors, id: \.1) { item in
                            Button {
                                appearance.accentColorHex = item.1
                                onApply()
                            } label: {
                                Circle()
                                    .fill(Color(hex: item.1))
                                    .frame(width: 32, height: 32)
                                    .overlay(
                                        Circle()
                                            .stroke(Color.white, lineWidth: appearance.accentColorHex == item.1 ? 3 : 0)
                                    )
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 6)
                }

                Section {
                    Slider(value: $appearance.lyricOffset, in: -2.0...2.0, step: 0.1) { editing in
                        if !editing {
                            onApply()
                        }
                    }
                    if abs(appearance.lyricOffset) >= 0.05 {
                        Button("重置为默认同步") {
                            appearance.lyricOffset = 0.0
                            onApply()
                        }
                        .font(.caption)
                    }
                } header: {
                    Text("歌词同步微调：\(offsetLabel)")
                } footer: {
                    Text("底层已内置平滑时钟与系统渲染延迟自动补偿；如使用蓝牙耳机仍感偏慢可向右微调。")
                }

                Section("悬浮窗歌词字号: \(Int(appearance.fontSize)) pt") {
                    Slider(value: $appearance.fontSize, in: 22...46, step: 2) { _ in
                        onApply()
                    }
                }

                Section("悬浮窗背景透明度: \(Int(appearance.pipOpacity * 100))%") {
                    Slider(value: $appearance.pipOpacity, in: 0.45...1.0, step: 0.05) { _ in
                        onApply()
                    }
                }

                Section("歌词显示") {
                    Toggle("同时显示下一句预告", isOn: $appearance.showNextLine)
                        .onChange(of: appearance.showNextLine) { _, _ in
                            onApply()
                        }
                }

                Section("小组件通信状态") {
                    HStack {
                        Label(
                            SharedLyricStore.isAppGroupAvailable ? "App Group 共享正常" : "未检测到 App Group",
                            systemImage: SharedLyricStore.isAppGroupAvailable ? "checkmark.circle.fill" : "exclamationmark.triangle.fill"
                        )
                        .foregroundStyle(SharedLyricStore.isAppGroupAvailable ? .green : .orange)
                        Spacer()
                        if let gid = SharedLyricStore.resolvedAppGroupID {
                            Text(gid)
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                    }
                }
            }
            .navigationTitle("外观与同步设置")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        onApply()
                        dismiss()
                    }
                }
            }
        }
    }
}
