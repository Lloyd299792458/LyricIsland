import Foundation
import SwiftUI

/// 单行带时间戳的歌词
public struct LyricLine: Identifiable, Codable, Hashable, Sendable {
    public let id: UUID
    public let timestamp: TimeInterval
    public let text: String

    public init(id: UUID = UUID(), timestamp: TimeInterval, text: String) {
        self.id = id
        self.timestamp = timestamp
        self.text = text
    }
}

/// 当前播放曲目元数据
public struct SongMetadata: Codable, Hashable {
    public var title: String
    public var artist: String
    public var duration: TimeInterval

    public init(title: String, artist: String, duration: TimeInterval) {
        self.title = title
        self.artist = artist
        self.duration = duration
    }
}

/// 灵动岛与悬浮窗外观及时间同步配置
public struct LyricAppearance: Codable, Hashable {
    public var accentColorHex: String
    public var fontSize: Double
    public var pipOpacity: Double
    public var showNextLine: Bool
    /// 歌词同步微调偏移（秒）：正值提前，负值延后，默认 0.0（已在底层自动补偿约 0.65s 系统渲染延迟）
    public var lyricOffset: Double

    public init(
        accentColorHex: String = "#38BDF8",
        fontSize: Double = 34,
        pipOpacity: Double = 0.88,
        showNextLine: Bool = true,
        lyricOffset: Double = 0.0
    ) {
        self.accentColorHex = accentColorHex
        self.fontSize = fontSize
        self.pipOpacity = pipOpacity
        self.showNextLine = showNextLine
        self.lyricOffset = lyricOffset
    }

    private enum CodingKeys: String, CodingKey {
        case accentColorHex, fontSize, pipOpacity, showNextLine, lyricOffset
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.accentColorHex = try c.decodeIfPresent(String.self, forKey: .accentColorHex) ?? "#38BDF8"
        self.fontSize = try c.decodeIfPresent(Double.self, forKey: .fontSize) ?? 34
        self.pipOpacity = try c.decodeIfPresent(Double.self, forKey: .pipOpacity) ?? 0.88
        self.showNextLine = try c.decodeIfPresent(Bool.self, forKey: .showNextLine) ?? true
        self.lyricOffset = try c.decodeIfPresent(Double.self, forKey: .lyricOffset) ?? 0.0
    }
}

/// 标准 LRC 歌词解析器（支持 [mm:ss.xx] 与 [mm:ss.xxx] 及同行多时间标签）
public enum LRCParser {
    private static let tagRegex = try? NSRegularExpression(
        pattern: #"\[(\d{1,2}):(\d{2})(?:\.(\d{1,3}))?\]"#,
        options: []
    )

    public static func parse(_ rawText: String) -> [LyricLine] {
        guard let regex = tagRegex else { return [] }
        var result: [LyricLine] = []
        let rawLines = rawText.components(separatedBy: .newlines)

        for rawLine in rawLines {
            let nsLine = rawLine as NSString
            let matches = regex.matches(in: rawLine, options: [], range: NSRange(location: 0, length: nsLine.length))
            guard !matches.isEmpty else { continue }

            let lyricText = regex.stringByReplacingMatches(
                in: rawLine,
                options: [],
                range: NSRange(location: 0, length: nsLine.length),
                withTemplate: ""
            ).trimmingCharacters(in: .whitespacesAndNewlines)

            guard !lyricText.isEmpty else { continue }

            for match in matches {
                let minStr = nsLine.substring(with: match.range(at: 1))
                let secStr = nsLine.substring(with: match.range(at: 2))
                var fracSeconds: TimeInterval = 0

                if match.range(at: 3).location != NSNotFound {
                    let fracStr = nsLine.substring(with: match.range(at: 3))
                    if let fracVal = Double(fracStr) {
                        let divisor = pow(10.0, Double(fracStr.count))
                        fracSeconds = fracVal / divisor
                    }
                }

                let minutes = Double(minStr) ?? 0
                let seconds = Double(secStr) ?? 0
                let timestamp = minutes * 60.0 + seconds + fracSeconds
                result.append(LyricLine(timestamp: timestamp, text: lyricText))
            }
        }

        return result.sorted { $0.timestamp < $1.timestamp }
    }
}

/// Hex 颜色扩展（主 App 与小组件共用）
public extension Color {
    init(hex: String) {
        let cleaned = hex.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
        var int: UInt64 = 0
        Scanner(string: cleaned).scanHexInt64(&int)
        let r, g, b: UInt64
        switch cleaned.count {
        case 6:
            (r, g, b) = ((int >> 16) & 0xFF, (int >> 8) & 0xFF, int & 0xFF)
        default:
            (r, g, b) = (56, 189, 248)
        }
        self.init(
            .sRGB,
            red: Double(r) / 255.0,
            green: Double(g) / 255.0,
            blue: Double(b) / 255.0,
            opacity: 1.0
        )
    }
}
