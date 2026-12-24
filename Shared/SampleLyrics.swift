import Foundation

/// 内置演示歌词，方便首次打开无需配置即可体验灵动岛、小组件与悬浮窗
public enum SampleLyrics {
    public static let demoSong = SongMetadata(
        title: "星海漫游 (Demo)",
        artist: "LyricIsland",
        duration: 60.0
    )

    public static let demoLRC = """
    [00:00.00]星海漫游 — LyricIsland 实时歌词演示
    [00:04.00]戴上耳机，让旋律点亮灵动岛
    [00:08.50]晚风穿过城市霓虹的街角
    [00:13.00]星光落在屏幕顶端轻轻闪耀
    [00:17.50]每一句歌词都在指尖同步跳动
    [00:22.00]切回桌面，悬浮窗依然伴你同行
    [00:26.50]把喜欢的 LRC 歌词导入这里
    [00:31.00]或者打开 Apple Music 自动联动
    [00:36.00]小组件里也能看见此刻的心情
    [00:41.00]夜色温柔，音乐永不停歇
    [00:46.50]愿每一首歌都有最好的陪伴
    [00:52.00]感谢使用 LyricIsland 灵动歌词
    """
}
