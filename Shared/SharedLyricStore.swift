import Foundation

/// 主 App 与 Widget Extension 之间的实时歌词快照（含完整时间轴用于小组件按秒精准推进）
public struct SharedLyricSnapshot: Codable, Hashable, Sendable {
    /// WidgetKit 默认渲染换帧提前补偿量（秒），抵消系统 1 秒级时间轴量化与换帧延迟
    public static let defaultWidgetLeadTime: TimeInterval = 0.80

    public var songTitle: String
    public var artist: String
    public var currentLine: String
    public var nextLine: String
    public var isPlaying: Bool
    public var progress: Double
    public var duration: TimeInterval
    public var playbackStartDate: Date?
    public var lines: [LyricLine]
    public var accentColorHex: String
    public var lyricOffset: Double
    public var updatedAt: Date
    public var lyricsReady: Bool

    public init(
        songTitle: String = "灵动歌词",
        artist: String = "等待播放音乐",
        currentLine: String = "打开 App 播放音乐以同步歌词",
        nextLine: String = "支持 Apple Music 与本地 MP3",
        isPlaying: Bool = false,
        progress: Double = 0.0,
        duration: TimeInterval = 180.0,
        playbackStartDate: Date? = nil,
        lines: [LyricLine] = [],
        accentColorHex: String = "#38BDF8",
        lyricOffset: Double = 0.0,
        updatedAt: Date = Date(),
        lyricsReady: Bool = true
    ) {
        self.songTitle = songTitle
        self.artist = artist
        self.currentLine = currentLine
        self.nextLine = nextLine
        self.isPlaying = isPlaying
        self.progress = progress.isFinite ? min(max(progress, 0.0), 1.0) : 0.0
        self.duration = (duration.isFinite && duration > 0) ? duration : 180.0
        self.playbackStartDate = playbackStartDate
        self.lines = lines
        self.accentColorHex = accentColorHex
        self.lyricOffset = lyricOffset.isFinite ? lyricOffset : 0.0
        self.updatedAt = updatedAt
        self.lyricsReady = lyricsReady
    }

    private enum CodingKeys: String, CodingKey {
        case songTitle, artist, currentLine, nextLine, isPlaying, progress, duration
        case playbackStartDate, lines, accentColorHex, lyricOffset, updatedAt, lyricsReady
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.songTitle = try c.decodeIfPresent(String.self, forKey: .songTitle) ?? "灵动歌词"
        self.artist = try c.decodeIfPresent(String.self, forKey: .artist) ?? ""
        self.currentLine = try c.decodeIfPresent(String.self, forKey: .currentLine) ?? ""
        self.nextLine = try c.decodeIfPresent(String.self, forKey: .nextLine) ?? ""
        self.isPlaying = try c.decodeIfPresent(Bool.self, forKey: .isPlaying) ?? false
        let rawProg = try c.decodeIfPresent(Double.self, forKey: .progress) ?? 0
        self.progress = rawProg.isFinite ? min(max(rawProg, 0), 1) : 0
        let rawDur = try c.decodeIfPresent(TimeInterval.self, forKey: .duration) ?? 180
        self.duration = (rawDur.isFinite && rawDur > 0) ? rawDur : 180
        self.playbackStartDate = try c.decodeIfPresent(Date.self, forKey: .playbackStartDate)
        self.lines = try c.decodeIfPresent([LyricLine].self, forKey: .lines) ?? []
        self.accentColorHex = try c.decodeIfPresent(String.self, forKey: .accentColorHex) ?? "#38BDF8"
        let rawOff = try c.decodeIfPresent(Double.self, forKey: .lyricOffset) ?? 0
        self.lyricOffset = rawOff.isFinite ? rawOff : 0
        self.updatedAt = try c.decodeIfPresent(Date.self, forKey: .updatedAt) ?? Date()
        self.lyricsReady = try c.decodeIfPresent(Bool.self, forKey: .lyricsReady) ?? true
    }

    /// 根据指定时刻、playbackStartDate 与提前补偿量推算该时刻对应的歌词、下一句与进度
    public func resolved(
        at date: Date,
        leadTime: TimeInterval = SharedLyricSnapshot.defaultWidgetLeadTime,
        strippingLines: Bool = false
    ) -> SharedLyricSnapshot {
        var copy = self
        if strippingLines {
            copy.lines = []
        }

        guard isPlaying, let startDate = playbackStartDate else {
            return copy
        }

        let safeDuration = (duration.isFinite && duration > 0) ? duration : 180.0
        let rawElapsed = max(0, date.timeIntervalSince(startDate))
        copy.progress = min(max(rawElapsed / safeDuration, 0.0), 1.0)

        // 搜索中或单行占位（未匹配到歌词 / 纯音乐）时保留当前提示文案，不抹掉 nextLine
        guard lyricsReady, lines.count > 1 else {
            return copy
        }

        let lyricElapsed = max(0, rawElapsed + lyricOffset + leadTime)

        var matchedIndex = 0
        for (idx, line) in lines.enumerated() {
            if line.timestamp <= lyricElapsed {
                matchedIndex = idx
            } else {
                break
            }
        }

        copy.currentLine = lines[matchedIndex].text
        copy.nextLine = (matchedIndex + 1 < lines.count) ? lines[matchedIndex + 1].text : ""
        return copy
    }
}

/// 基于 App Group 的跨进程存储（支持标准签名、企业证书重签及自签工具自动发现共享容器）
public enum SharedLyricStore {
    public static let fallbackAppGroupID = "group.com.lyricisland.shared"
    private static let darwinCommandNotificationName = "com.lyricisland.shared.widgetCommand" as CFString

    public static let resolvedAppGroupID: String? = {
        if let discovered = discoverProvisionedAppGroup() {
            return discovered
        }
        if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: fallbackAppGroupID) != nil {
            return fallbackAppGroupID
        }
        if let derived = derivedBundleAppGroupID(),
           FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: derived) != nil {
            return derived
        }
        return nil
    }()

    public static var isAppGroupAvailable: Bool {
        resolvedAppGroupID != nil
    }

    private static let snapshotKey = "lyric_island_snapshot_v4"
    private static let commandKey = "lyric_island_widget_command_v4"

    private static var defaults: UserDefaults {
        if let gid = resolvedAppGroupID, let suite = UserDefaults(suiteName: gid) {
            return suite
        }
        return .standard
    }

    private static var sharedContainerURL: URL? {
        guard let gid = resolvedAppGroupID else { return nil }
        return FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: gid)
    }

    private static var sharedFileURL: URL? {
        sharedContainerURL?.appendingPathComponent("lyric_snapshot_v4.json")
    }

    private static var commandFileURL: URL? {
        sharedContainerURL?.appendingPathComponent("widget_command_v4.txt")
    }

    public static func save(_ snapshot: SharedLyricSnapshot) {
        var sanitized = snapshot
        sanitized.progress = sanitized.progress.isFinite ? min(max(sanitized.progress, 0.0), 1.0) : 0.0
        sanitized.duration = (sanitized.duration.isFinite && sanitized.duration > 0) ? sanitized.duration : 180.0
        sanitized.lyricOffset = sanitized.lyricOffset.isFinite ? sanitized.lyricOffset : 0.0
        if let start = sanitized.playbackStartDate, !start.timeIntervalSinceReferenceDate.isFinite {
            sanitized.playbackStartDate = nil
        }

        guard let data = try? JSONEncoder().encode(sanitized) else { return }

        if let fileURL = sharedFileURL {
            try? data.write(to: fileURL, options: .atomic)
        }
        defaults.set(data, forKey: snapshotKey)
    }

    public static func load() -> SharedLyricSnapshot {
        var fileSnapshot: SharedLyricSnapshot?
        if let fileURL = sharedFileURL,
           let data = try? Data(contentsOf: fileURL),
           let decoded = try? JSONDecoder().decode(SharedLyricSnapshot.self, from: data) {
            fileSnapshot = decoded
        }

        var defaultsSnapshot: SharedLyricSnapshot?
        if let data = defaults.data(forKey: snapshotKey),
           let decoded = try? JSONDecoder().decode(SharedLyricSnapshot.self, from: data) {
            defaultsSnapshot = decoded
        }

        switch (fileSnapshot, defaultsSnapshot) {
        case let (f?, d?):
            return f.updatedAt >= d.updatedAt ? f : d
        case let (f?, nil):
            return f
        case let (nil, d?):
            return d
        case (nil, nil):
            return SharedLyricSnapshot()
        }
    }

    public static func postCommand(_ command: String) {
        let payload = "\(command):\(Date().timeIntervalSince1970)"
        if let url = commandFileURL {
            try? payload.data(using: .utf8)?.write(to: url, options: .atomic)
        }
        defaults.set(payload, forKey: commandKey)

        CFNotificationCenterPostNotification(
            CFNotificationCenterGetDarwinNotifyCenter(),
            CFNotificationName(darwinCommandNotificationName),
            nil,
            nil,
            true
        )
    }

    public static func consumeCommand() -> String? {
        var raw: String?
        if let url = commandFileURL,
           let data = try? Data(contentsOf: url),
           let str = String(data: data, encoding: .utf8),
           !str.isEmpty {
            raw = str
            try? FileManager.default.removeItem(at: url)
        }
        if raw == nil {
            raw = defaults.string(forKey: commandKey)
        }
        defaults.removeObject(forKey: commandKey)

        guard let raw, !raw.isEmpty else { return nil }
        let parts = raw.components(separatedBy: ":")
        if parts.count >= 2, let ts = Double(parts[1]), Date().timeIntervalSince1970 - ts > 15 {
            return nil
        }
        return parts.first
    }

    public static func startObservingCommands(observer: UnsafeRawPointer, callback: @escaping CFNotificationCallback) {
        CFNotificationCenterAddObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            observer,
            callback,
            darwinCommandNotificationName,
            nil,
            .deliverImmediately
        )
    }

    public static func stopObservingCommands(observer: UnsafeRawPointer) {
        CFNotificationCenterRemoveObserver(
            CFNotificationCenterGetDarwinNotifyCenter(),
            observer,
            CFNotificationName(darwinCommandNotificationName),
            nil
        )
    }

    private static func derivedBundleAppGroupID() -> String? {
        guard var bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty else { return nil }
        if bundleID.hasSuffix(".widget") {
            bundleID = String(bundleID.dropLast(".widget".count))
        }
        return "group.\(bundleID)"
    }

    private static func discoverProvisionedAppGroup() -> String? {
        guard let provURL = Bundle.main.url(forResource: "embedded", withExtension: "mobileprovision"),
              let raw = try? Data(contentsOf: provURL),
              let text = String(data: raw, encoding: .isoLatin1) else {
            return nil
        }
        guard let plistStart = text.range(of: "<?xml"),
              let plistEnd = text.range(of: "</plist>") else {
            return nil
        }
        let xmlStr = String(text[plistStart.lowerBound..<plistEnd.upperBound])
        guard let xmlData = xmlStr.data(using: .utf8),
              let plist = try? PropertyListSerialization.propertyList(from: xmlData, format: nil) as? [String: Any],
              let entitlements = plist["Entitlements"] as? [String: Any],
              let groups = entitlements["com.apple.security.application-groups"] as? [String] else {
            return nil
        }

        let concreteGroups = groups
            .filter { !$0.contains("*") }
            .sorted { lhs, rhs in
                let lhsPreferred = lhs.lowercased().contains("lyricisland")
                let rhsPreferred = rhs.lowercased().contains("lyricisland")
                if lhsPreferred != rhsPreferred { return lhsPreferred }
                return lhs < rhs
            }

        for group in concreteGroups {
            if FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: group) != nil {
                return group
            }
        }
        return nil
    }
}
