import ActivityKit
import Foundation

/// ActivityKit 灵动岛与锁屏实时活动数据结构（保持极简扁平基础类型，避免 XPC 编码开销与展开态抖动）
public struct LyricActivityAttributes: ActivityAttributes {
    public struct ContentState: Codable, Hashable {
        public var songTitle: String
        public var artist: String
        public var currentLine: String
        public var nextLine: String
        public var isPlaying: Bool
        public var progress: Double // 0.0 ... 1.0
        public var accentColorHex: String
        public var revision: UInt64

        public init(
            songTitle: String,
            artist: String,
            currentLine: String,
            nextLine: String,
            isPlaying: Bool,
            progress: Double,
            accentColorHex: String = "#38BDF8",
            revision: UInt64 = 0
        ) {
            self.songTitle = songTitle
            self.artist = artist
            self.currentLine = currentLine
            self.nextLine = nextLine
            self.isPlaying = isPlaying
            self.progress = progress.isFinite ? min(max(progress, 0.0), 1.0) : 0.0
            self.accentColorHex = accentColorHex
            self.revision = revision
        }
    }

    public var sessionId: String

    public init(sessionId: String = "lyric-island-session") {
        self.sessionId = sessionId
    }
}
