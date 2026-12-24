import ActivityKit
import SwiftUI
import WidgetKit

/// 灵动岛 (Dynamic Island) 与锁屏实时活动视图
/// 1) 整个 DynamicIsland 零 `.id(...)` 销毁重建、零 `if/else` 结构分支切换，确保展开/收起流畅不掉线。
/// 2) 极简态 (minimal) 在开热点或双实时活动共存时优先显示 2 字实时歌词片段，不再只显示静态图标。
struct LyricLiveActivityView: Widget {
    var body: some WidgetConfiguration {
        ActivityConfiguration(for: LyricActivityAttributes.self) { context in
            lockScreenView(context: context)
                .activityBackgroundTint(Color.black.opacity(0.84))
                .activitySystemActionForegroundColor(.white)
        } dynamicIsland: { context in
            let accent = Color(hex: context.state.accentColorHex)
            let parts = Self.splitCompactLyric(context.state.currentLine)
            let minimalText = Self.minimalLyricSnippet(context.state.currentLine, isPlaying: context.state.isPlaying)
            let clampedProgress = context.state.progress.isFinite ? min(max(context.state.progress, 0.0), 1.0) : 0.0

            return DynamicIsland {
                DynamicIslandExpandedRegion(.leading) {
                    HStack(spacing: 6) {
                        Image(systemName: context.state.isPlaying ? "waveform" : "music.note")
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(accent)
                        Text(context.state.songTitle)
                            .font(.caption.bold())
                            .foregroundStyle(.white)
                            .lineLimit(1)
                            .contentTransition(.identity)
                    }
                    .padding(.leading, 4)
                }

                DynamicIslandExpandedRegion(.trailing) {
                    Text(context.state.artist)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .contentTransition(.identity)
                        .padding(.trailing, 4)
                }

                DynamicIslandExpandedRegion(.bottom) {
                    VStack(spacing: 6) {
                        Text(context.state.currentLine)
                            .font(.headline)
                            .foregroundStyle(.white)
                            .lineLimit(2)
                            .multilineTextAlignment(.center)
                            .minimumScaleFactor(0.78)
                            .contentTransition(.identity)

                        Text(context.state.nextLine.isEmpty ? " " : context.state.nextLine)
                            .font(.caption)
                            .foregroundStyle(accent.opacity(0.9))
                            .lineLimit(1)
                            .contentTransition(.identity)

                        ProgressView(value: clampedProgress)
                            .tint(accent)
                            .padding(.top, 2)
                    }
                    .padding(.horizontal, 8)
                }
            } compactLeading: {
                Text(parts.leading)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .allowsTightening(true)
                    .contentTransition(.identity)
                    .padding(.leading, 4)
            } compactTrailing: {
                Text(parts.trailing)
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .minimumScaleFactor(0.72)
                    .allowsTightening(true)
                    .contentTransition(.identity)
                    .padding(.trailing, 4)
            } minimal: {
                // 双岛共存（如开启个人热点）进入极简小圆岛时，仍展示 2 字实时歌词片段
                Text(minimalText)
                    .font(.system(size: 10.5, weight: .bold))
                    .foregroundStyle(accent)
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)
                    .allowsTightening(true)
                    .contentTransition(.identity)
            }
        }
    }

    private static func minimalLyricSnippet(_ raw: String, isPlaying: Bool) -> String {
        let cleaned = raw
            .trimmingCharacters(in: CharacterSet.whitespacesAndNewlines.union(CharacterSet(charactersIn: "，,。！？·-—")))
        guard isPlaying, !cleaned.isEmpty else { return "♪" }
        let chars = Array(cleaned)
        if chars.count <= 2 { return cleaned }
        return String(chars.prefix(2))
    }

    /// 将当前歌词均匀拆分到灵动岛左右两侧（短句左侧固定显示 "♪"，始终维持 Text 类型不变）
    private static func splitCompactLyric(_ raw: String) -> (leading: String, trailing: String) {
        let text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else { return ("♪", "灵动歌词") }

        let chars = Array(text)
        if chars.count < 4 {
            return ("♪", text)
        }

        let targetMid = min(chars.count / 2, 6)
        let searchStart = max(2, targetMid - 2)
        let searchEnd = min(chars.count - 2, targetMid + 2)
        let separators: Set<Character> = [" ", "，", ",", "、", "。", "！", "？", "·", "-"]
        var splitIndex = targetMid

        if searchStart <= searchEnd {
            for idx in searchStart...searchEnd {
                if separators.contains(chars[idx]) {
                    splitIndex = idx
                    break
                }
            }
        }

        let left = String(chars[0..<splitIndex]).trimmingCharacters(in: .whitespaces)
        let rightRaw = String(chars[splitIndex..<chars.count])
            .trimmingCharacters(in: CharacterSet(charactersIn: " ，,、。·-"))
        let right = rightRaw.isEmpty ? String(chars[splitIndex..<chars.count]) : rightRaw

        let safeLeft = String(left.prefix(6))
        let safeRight = String(right.prefix(6))
        return (safeLeft.isEmpty ? "♪" : safeLeft, safeRight.isEmpty ? "♪" : safeRight)
    }

    @ViewBuilder
    private func lockScreenView(context: ActivityViewContext<LyricActivityAttributes>) -> some View {
        let accent = Color(hex: context.state.accentColorHex)
        let clampedProgress = context.state.progress.isFinite ? min(max(context.state.progress, 0.0), 1.0) : 0.0
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: context.state.isPlaying ? "waveform" : "music.note")
                    .foregroundStyle(accent)
                Text(context.state.songTitle)
                    .font(.caption.bold())
                    .foregroundStyle(.white)
                    .lineLimit(1)
                    .contentTransition(.identity)
                Text("· \(context.state.artist)")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .contentTransition(.identity)
                Spacer()
            }

            Text(context.state.currentLine)
                .font(.headline)
                .foregroundStyle(.white)
                .lineLimit(2)
                .contentTransition(.identity)

            Text(context.state.nextLine.isEmpty ? " " : context.state.nextLine)
                .font(.subheadline)
                .foregroundStyle(accent.opacity(0.9))
                .lineLimit(1)
                .contentTransition(.identity)

            ProgressView(value: clampedProgress)
                .tint(accent)
        }
        .padding(16)
    }
}
