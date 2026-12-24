import AppIntents
import SwiftUI
import WidgetKit

// MARK: - iOS 17 小组件交互指令

struct TogglePlaybackIntent: AppIntent {
    static var title: LocalizedStringResource = "播放/暂停音乐"

    func perform() async throws -> some IntentResult {
        SharedLyricStore.postCommand("togglePlay")
        try? await Task.sleep(nanoseconds: 180_000_000)
        return .result()
    }
}

struct NextLyricLineIntent: AppIntent {
    static var title: LocalizedStringResource = "切换下一首"

    func perform() async throws -> some IntentResult {
        SharedLyricStore.postCommand("nextTrack")
        try? await Task.sleep(nanoseconds: 500_000_000)
        return .result()
    }
}

// MARK: - Timeline Provider

struct LyricWidgetEntry: TimelineEntry {
    let date: Date
    let snapshot: SharedLyricSnapshot
}

struct LyricWidgetProvider: TimelineProvider {
    func placeholder(in context: Context) -> LyricWidgetEntry {
        LyricWidgetEntry(date: Date(), snapshot: SharedLyricSnapshot())
    }

    func getSnapshot(in context: Context, completion: @escaping (LyricWidgetEntry) -> Void) {
        let now = Date()
        let resolved = SharedLyricStore.load().resolved(at: now, strippingLines: true)
        completion(LyricWidgetEntry(date: now, snapshot: resolved))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<LyricWidgetEntry>) -> Void) {
        let now = Date()
        let base = SharedLyricStore.load()
        let leadTime = SharedLyricSnapshot.defaultWidgetLeadTime
        let currentEntrySnapshot = base.resolved(at: now, leadTime: leadTime, strippingLines: true)

        // 切歌瞬间歌词尚在异步搜索：设置短周期自刷新兜底，避免停留在“正在匹配”直到曲末
        if !base.lyricsReady {
            let entry = LyricWidgetEntry(date: now, snapshot: currentEntrySnapshot)
            let retryInterval: TimeInterval = now.timeIntervalSince(base.updatedAt) < 30 ? 3.5 : 900
            completion(Timeline(entries: [entry], policy: .after(now.addingTimeInterval(retryInterval))))
            return
        }

        guard base.isPlaying, let startDate = base.playbackStartDate, !base.lines.isEmpty else {
            let entry = LyricWidgetEntry(date: now, snapshot: currentEntrySnapshot)
            completion(Timeline(entries: [entry], policy: .after(now.addingTimeInterval(900))))
            return
        }

        let dur = (base.duration.isFinite && base.duration > 1.0) ? base.duration : 180.0
        let songEndDate = startDate.addingTimeInterval(dur)

        // 单行占位（未匹配到歌词 / 纯音乐）：无需生成逐句节点，曲末自动刷新衔接下一首
        if base.lines.count <= 1 {
            let entry = LyricWidgetEntry(date: now, snapshot: currentEntrySnapshot)
            let nextDate: Date
            if songEndDate > now.addingTimeInterval(0.5) {
                nextDate = songEndDate.addingTimeInterval(0.8)
            } else if now.timeIntervalSince(songEndDate) < 15 {
                nextDate = now.addingTimeInterval(4)
            } else {
                nextDate = now.addingTimeInterval(30)
            }
            completion(Timeline(entries: [entry], policy: .after(nextDate)))
            return
        }

        var entries: [LyricWidgetEntry] = [
            LyricWidgetEntry(date: now, snapshot: currentEntrySnapshot)
        ]

        // 单次时间轴最多容纳 100 句（绝大部分歌曲整首一次跑完，避免曲中刷新消耗系统配额）
        let maxEntries = 100
        var hasMoreFutureLines = false

        // 提前 leadTime + lyricOffset 触发每个时间节点，抵消 iOS WidgetKit 换帧与 1 秒边界量化延迟
        let totalLead = leadTime + base.lyricOffset
        var lastFireDate = now

        for (idx, line) in base.lines.enumerated() {
            let rawFireDate = startDate.addingTimeInterval(line.timestamp - totalLead)
            // 不能跳过 (now, now+0.15] 区间内的即将播放行，否则整句会被直接漏掉
            guard rawFireDate > now else { continue }

            // 合并间距 < 0.35s 的词曲元数据连发节点，避免触发 chronod 合并丢帧
            if rawFireDate.timeIntervalSince(lastFireDate) < 0.35 && entries.count > 1 {
                var updated = entries[entries.count - 1].snapshot
                updated.currentLine = line.text
                updated.nextLine = (idx + 1 < base.lines.count) ? base.lines[idx + 1].text : ""
                updated.progress = min(max(line.timestamp / dur, 0.0), 1.0)
                entries[entries.count - 1] = LyricWidgetEntry(date: entries[entries.count - 1].date, snapshot: updated)
                continue
            }

            if entries.count >= maxEntries {
                hasMoreFutureLines = true
                break
            }

            let fireDate = max(rawFireDate, lastFireDate.addingTimeInterval(0.05))
            var step = base
            step.currentLine = line.text
            step.nextLine = (idx + 1 < base.lines.count) ? base.lines[idx + 1].text : ""
            step.progress = min(max(line.timestamp / dur, 0.0), 1.0)
            step.lines = []

            entries.append(LyricWidgetEntry(date: fireDate, snapshot: step))
            lastFireDate = fireDate
        }

        if hasMoreFutureLines {
            completion(Timeline(entries: entries, policy: .atEnd))
        } else {
            // 歌曲结束瞬间立即请求刷新时间轴，无缝衔接自动切歌后的下一首歌词
            if songEndDate > now.addingTimeInterval(0.5) {
                completion(Timeline(entries: entries, policy: .after(songEndDate.addingTimeInterval(0.8))))
            } else if now.timeIntervalSince(songEndDate) < 15 {
                completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(4))))
            } else {
                completion(Timeline(entries: entries, policy: .after(now.addingTimeInterval(15))))
            }
        }
    }
}

// MARK: - 小组件 UI（桌面小号、中号 + 锁屏矩形）

struct LyricHomeWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: LyricWidgetEntry

    private var accent: Color {
        Color(hex: entry.snapshot.accentColorHex)
    }

    var body: some View {
        switch family {
        case .accessoryRectangular:
            lockScreenRectangularView
        case .systemSmall:
            smallWidgetView
        default:
            mediumWidgetView
        }
    }

    @ViewBuilder
    private var widgetProgressBar: some View {
        let clamped = entry.snapshot.progress.isFinite ? min(max(entry.snapshot.progress, 0.0), 1.0) : 0.0
        if entry.snapshot.isPlaying,
           let start = entry.snapshot.playbackStartDate,
           entry.snapshot.duration.isFinite,
           entry.snapshot.duration > 1.0 {
            let end = start.addingTimeInterval(entry.snapshot.duration)
            if end > start && end > entry.date {
                ProgressView(timerInterval: start...end, countsDown: false) {
                    EmptyView()
                } currentValueLabel: {
                    EmptyView()
                }
                .tint(accent)
            } else {
                ProgressView(value: clamped)
                    .tint(accent)
            }
        } else {
            ProgressView(value: clamped)
                .tint(accent)
        }
    }

    private var lockScreenRectangularView: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(entry.snapshot.songTitle)
                .font(.caption2.bold())
                .lineLimit(1)
            Text(entry.snapshot.currentLine)
                .font(.caption.bold())
                .lineLimit(2)
                .contentTransition(.identity)
        }
        .containerBackground(for: .widget) { Color.clear }
    }

    private var smallWidgetView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: entry.snapshot.isPlaying ? "waveform" : "music.note")
                    .foregroundStyle(accent)
                Text(entry.snapshot.songTitle)
                    .font(.caption.bold())
                    .foregroundStyle(.white.opacity(0.85))
                    .lineLimit(1)
            }

            Spacer()

            Text(entry.snapshot.currentLine)
                .font(.subheadline.bold())
                .foregroundStyle(.white)
                .lineLimit(3)
                .contentTransition(.identity)

            widgetProgressBar
        }
        .padding(4)
        .containerBackground(for: .widget) {
            LinearGradient(
                colors: [Color(hex: "#0F172A"), Color.black],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }

    private var mediumWidgetView: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Image(systemName: entry.snapshot.isPlaying ? "waveform" : "music.note")
                    .foregroundStyle(accent)
                VStack(alignment: .leading, spacing: 1) {
                    Text(entry.snapshot.songTitle)
                        .font(.caption.bold())
                        .foregroundStyle(.white)
                        .lineLimit(1)
                    Text(entry.snapshot.artist)
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
                Spacer()

                HStack(spacing: 10) {
                    Button(intent: TogglePlaybackIntent()) {
                        Image(systemName: entry.snapshot.isPlaying ? "pause.fill" : "play.fill")
                            .font(.caption.bold())
                            .foregroundStyle(.black)
                            .frame(width: 28, height: 28)
                            .background(accent, in: Circle())
                    }
                    .buttonStyle(.plain)

                    Button(intent: NextLyricLineIntent()) {
                        Image(systemName: "forward.fill")
                            .font(.caption)
                            .foregroundStyle(.white)
                            .frame(width: 28, height: 28)
                            .background(Color.white.opacity(0.14), in: Circle())
                    }
                    .buttonStyle(.plain)
                }
            }

            Spacer(minLength: 2)

            Text(entry.snapshot.currentLine)
                .font(.headline)
                .foregroundStyle(.white)
                .lineLimit(2)
                .contentTransition(.identity)

            Text(entry.snapshot.nextLine.isEmpty ? " " : entry.snapshot.nextLine)
                .font(.caption)
                .foregroundStyle(accent.opacity(0.9))
                .lineLimit(1)
                .contentTransition(.identity)

            widgetProgressBar
        }
        .padding(4)
        .containerBackground(for: .widget) {
            LinearGradient(
                colors: [Color(hex: "#0F172A"), Color.black],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
        }
    }
}

struct LyricHomeWidget: Widget {
    let kind: String = "LyricHomeWidget"

    var body: some WidgetConfiguration {
        StaticConfiguration(kind: kind, provider: LyricWidgetProvider()) { entry in
            LyricHomeWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("灵动歌词")
        .description("在桌面或锁屏实时展示当前播放歌曲的同步歌词。")
        .supportedFamilies([.systemSmall, .systemMedium, .accessoryRectangular])
    }
}
