import SwiftUI
import UniformTypeIdentifiers

struct ContentView: View {
    @EnvironmentObject private var engine: LyricEngine
    @EnvironmentObject private var pipController: PiPLyricController
    @EnvironmentObject private var locationService: BackgroundLocationService

    @State private var showAudioImporter = false
    @State private var showLRCImporter = false
    @State private var showAppearanceSheet = false
    @State private var showManualSearchSheet = false
    @State private var showLocationSheet = false
    @State private var searchTitleInput = ""
    @State private var searchArtistInput = ""
    @State private var isScrubbing = false
    @State private var scrubTime: TimeInterval = 0

    private var accentColor: Color {
        Color(hex: engine.appearance.accentColorHex)
    }

    var body: some View {
        NavigationStack {
            ZStack {
                LinearGradient(
                    colors: [Color(hex: "#0F172A"), Color.black],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
                .ignoresSafeArea()

                VStack(spacing: 12) {
                    // 音源模式切换：Apple Music / 本地音乐 (MP3)
                    Picker("音源模式", selection: Binding(
                        get: { engine.sourceMode },
                        set: { engine.switchMode($0) }
                    )) {
                        ForEach(LyricSourceMode.allCases) { mode in
                            Text(mode.rawValue).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .padding(.horizontal)

                    if !engine.statusBanner.isEmpty {
                        Text(engine.statusBanner)
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .padding(.horizontal)
                    }

                    // 灵动岛与桌面悬浮窗快捷开关
                    HStack(spacing: 12) {
                        featureCardButton(
                            title: "灵动岛歌词",
                            subtitle: engine.liveActivityManager.isActive ? "运行中" : "点击开启",
                            systemImage: "waveform.circle.fill",
                            isActive: engine.liveActivityManager.isActive
                        ) {
                            engine.toggleLiveActivity()
                        }

                        featureCardButton(
                            title: "桌面悬浮窗",
                            subtitle: pipController.statusText,
                            systemImage: "pip.enter",
                            isActive: pipController.isPiPActive
                        ) {
                            engine.ensureBackgroundActive()
                            pipController.togglePiP(
                                currentLine: engine.currentLineText,
                                nextLine: engine.nextLineText,
                                appearance: engine.appearance
                            )
                        }
                    }
                    .padding(.horizontal)

                    // 真实尺寸的画中画内联承载条（保证真机稳定拉起系统悬浮窗，同时可预览悬浮样式）
                    PiPHostView(displayLayer: pipController.displayLayer) {
                        pipController.prepareIfNeeded()
                        pipController.updateLyric(
                            currentLine: engine.currentLineText,
                            nextLine: engine.nextLineText,
                            isPlaying: engine.isPlaying,
                            appearance: engine.appearance
                        )
                    }
                    .frame(height: 54)
                    .padding(.horizontal)

                    // 后台实时定位状态条（仅 App 内展示，不显示在灵动岛上）
                    liveLocationCard
                        .padding(.horizontal)

                    // 当前歌曲标题与歌手
                    HStack {
                        VStack(alignment: .leading, spacing: 2) {
                            Text(engine.currentSong.title)
                                .font(.headline)
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            Text(engine.currentSong.artist)
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                        }
                        Spacer()
                        Button {
                            searchTitleInput = engine.currentSong.title
                            searchArtistInput = engine.currentSong.artist == "本地音乐" ? "" : engine.currentSong.artist
                            showManualSearchSheet = true
                        } label: {
                            Label("换词", systemImage: "magnifyingglass")
                                .font(.caption.bold())
                                .padding(.horizontal, 10)
                                .padding(.vertical, 6)
                                .background(Color.white.opacity(0.1), in: Capsule())
                        }
                        .foregroundStyle(accentColor)
                    }
                    .padding(.horizontal, 20)

                    // 本地音乐模式下的曲库列表（支持点选播放与导入 MP3/M4A）
                    if engine.sourceMode == .localMusic {
                        localTrackStrip
                    }

                    // 实时滚动歌词区
                    ScrollViewReader { proxy in
                        ScrollView(showsIndicators: false) {
                            LazyVStack(spacing: 14) {
                                ForEach(Array(engine.lines.enumerated()), id: \.element.id) { index, line in
                                    let isCurrent = (index == engine.currentLineIndex)
                                    Text(line.text)
                                        .font(isCurrent ? .title3.bold() : .body)
                                        .foregroundStyle(isCurrent ? accentColor : .white.opacity(0.45))
                                        .multilineTextAlignment(.center)
                                        .padding(.horizontal, 18)
                                        .scaleEffect(isCurrent ? 1.03 : 1.0)
                                        .animation(.easeInOut(duration: 0.2), value: engine.currentLineIndex)
                                        .id(index)
                                        .onTapGesture {
                                            engine.jumpToLine(index: index)
                                        }
                                }
                            }
                            .padding(.vertical, 20)
                            .id("\(engine.currentSong.title)-\(engine.currentSong.artist)-\(engine.lines.count)")
                        }
                        .onChange(of: engine.currentLineIndex) { _, newIndex in
                            withAnimation(.easeInOut(duration: 0.3)) {
                                proxy.scrollTo(newIndex, anchor: .center)
                            }
                        }
                    }
                    .frame(maxHeight: .infinity)
                    .background(Color.white.opacity(0.05), in: RoundedRectangle(cornerRadius: 18))
                    .padding(.horizontal)

                    // 进度条与播控栏
                    VStack(spacing: 8) {
                        Slider(
                            value: Binding(
                                get: { isScrubbing ? scrubTime : engine.currentTime },
                                set: { newVal in
                                    scrubTime = newVal
                                    if !isScrubbing {
                                        engine.seek(to: newVal)
                                    }
                                }
                            ),
                            in: 0...max(engine.currentSong.duration, 1),
                            onEditingChanged: { editing in
                                isScrubbing = editing
                                if editing {
                                    scrubTime = engine.currentTime
                                } else {
                                    engine.seek(to: scrubTime)
                                }
                            }
                        )
                        .tint(accentColor)

                        HStack {
                            Text(formatTime(isScrubbing ? scrubTime : engine.currentTime))
                            Spacer()
                            Text(formatTime(engine.currentSong.duration))
                        }
                        .font(.caption.monospacedDigit())
                        .foregroundStyle(.secondary)

                        HStack(spacing: 26) {
                            Button {
                                engine.playPreviousTrack()
                            } label: {
                                Image(systemName: "backward.end.fill")
                                    .font(.title3)
                            }

                            Button {
                                engine.seek(to: engine.currentTime - 10)
                            } label: {
                                Image(systemName: "gobackward.10")
                                    .font(.title2)
                            }

                            Button {
                                engine.togglePlay()
                            } label: {
                                Image(systemName: engine.isPlaying ? "pause.circle.fill" : "play.circle.fill")
                                    .font(.system(size: 52))
                                    .foregroundStyle(accentColor)
                            }

                            Button {
                                engine.seek(to: engine.currentTime + 10)
                            } label: {
                                Image(systemName: "goforward.10")
                                    .font(.title2)
                            }

                            Button {
                                engine.playNextTrack()
                            } label: {
                                Image(systemName: "forward.end.fill")
                                    .font(.title3)
                            }
                        }
                        .foregroundStyle(.white)
                    }
                    .padding(.horizontal, 24)
                    .padding(.bottom, 10)
                }
                .padding(.top, 4)
            }
            .navigationTitle("灵动歌词")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        showAppearanceSheet = true
                    } label: {
                        Image(systemName: "paintbrush")
                    }
                }
                ToolbarItem(placement: .topBarTrailing) {
                    Menu {
                        Button {
                            showAudioImporter = true
                        } label: {
                            Label("导入本地 MP3 / M4A", systemImage: "music.note.list")
                        }
                        Button {
                            showLRCImporter = true
                        } label: {
                            Label("手动导入 LRC 歌词", systemImage: "doc.text")
                        }
                    } label: {
                        Label("导入", systemImage: "plus.circle")
                    }
                }
            }
            .sheet(isPresented: $showAppearanceSheet) {
                LyricAppearanceSheet(appearance: $engine.appearance) {
                    engine.pushUpdate(force: true)
                }
                .presentationDetents([.medium])
            }
            .sheet(isPresented: $showLocationSheet) {
                locationDetailSheet
                    .presentationDetents([.medium, .large])
            }
            .sheet(isPresented: $showManualSearchSheet) {
                NavigationStack {
                    Form {
                        Section("输入准确的歌名与歌手重新匹配") {
                            TextField("歌名（例如：爱）", text: $searchTitleInput)
                            TextField("歌手（例如：小虎队）", text: $searchArtistInput)
                        }
                        Section {
                            Button("立即重新搜词") {
                                engine.manualSearchLyrics(title: searchTitleInput, artist: searchArtistInput)
                                showManualSearchSheet = false
                            }
                            .frame(maxWidth: .infinity, alignment: .center)
                        }
                    }
                    .navigationTitle("手动搜词 / 换一版")
                    .navigationBarTitleDisplayMode(.inline)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("取消") { showManualSearchSheet = false }
                        }
                    }
                }
                .presentationDetents([.medium])
            }
            .fileImporter(
                isPresented: $showAudioImporter,
                allowedContentTypes: [.audio, .mp3, .mpeg4Audio],
                allowsMultipleSelection: true
            ) { result in
                if case .success(let urls) = result {
                    engine.importLocalAudioFiles(urls: urls)
                }
            }
            .fileImporter(
                isPresented: $showLRCImporter,
                allowedContentTypes: [.plainText, UTType(filenameExtension: "lrc") ?? .plainText]
            ) { result in
                if case .success(let url) = result {
                    let granted = url.startAccessingSecurityScopedResource()
                    defer { if granted { url.stopAccessingSecurityScopedResource() } }
                    if let content = try? String(contentsOf: url, encoding: .utf8) {
                        engine.importManualLRC(text: content)
                    }
                }
            }
            .onAppear {
                engine.onLyricChanged = { current, next, playing, appearance in
                    pipController.updateLyric(
                        currentLine: current,
                        nextLine: next,
                        isPlaying: playing,
                        appearance: appearance
                    )
                }
                pipController.onTogglePlayback = {
                    engine.togglePlay()
                }
                if engine.sourceMode == .appleMusic {
                    engine.requestAppleMusicPermissionAndSync()
                }
            }
        }
    }

    private var localTrackStrip: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text("本地曲库 (\(engine.localTracks.count))")
                    .font(.caption.bold())
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    showAudioImporter = true
                } label: {
                    Label("添加 MP3", systemImage: "plus")
                        .font(.caption.bold())
                }
                .foregroundStyle(accentColor)
            }
            .padding(.horizontal, 20)

            if engine.localTracks.isEmpty {
                Button {
                    showAudioImporter = true
                } label: {
                    HStack {
                        Image(systemName: "folder.badge.plus")
                        Text("点击从「文件」App 导入手机里下载的 MP3 / M4A")
                            .font(.caption)
                    }
                    .foregroundStyle(.white.opacity(0.8))
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 12)
                    .background(Color.white.opacity(0.08), in: RoundedRectangle(cornerRadius: 12))
                }
                .padding(.horizontal)
            } else {
                ScrollView(.horizontal, showsIndicators: false) {
                    HStack(spacing: 10) {
                        ForEach(engine.localTracks) { track in
                            let selected = (engine.activeLocalTrack == track)
                            Button {
                                engine.playLocalTrack(track, autoPlay: true)
                            } label: {
                                HStack(spacing: 6) {
                                    Image(systemName: selected && engine.isPlaying ? "waveform" : "music.note")
                                        .font(.caption)
                                    Text(track.title)
                                        .font(.caption.bold())
                                        .lineLimit(1)
                                }
                                .padding(.horizontal, 12)
                                .padding(.vertical, 8)
                                .background(
                                    Capsule().fill(selected ? accentColor.opacity(0.28) : Color.white.opacity(0.09))
                                )
                                .foregroundStyle(selected ? accentColor : .white)
                            }
                            .buttonStyle(.plain)
                            .contextMenu {
                                Button(role: .destructive) {
                                    engine.deleteLocalTrack(track)
                                } label: {
                                    Label("删除歌曲", systemImage: "trash")
                                }
                            }
                        }
                    }
                    .padding(.horizontal)
                }
            }
        }
    }

    private func featureCardButton(
        title: String,
        subtitle: String,
        systemImage: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            HStack(spacing: 10) {
                Image(systemName: systemImage)
                    .font(.title2)
                    .foregroundStyle(isActive ? accentColor : .white)
                VStack(alignment: .leading, spacing: 2) {
                    Text(title)
                        .font(.subheadline.bold())
                        .foregroundStyle(.white)
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(isActive ? accentColor : .secondary)
                        .lineLimit(1)
                }
                Spacer()
            }
            .padding(12)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(isActive ? accentColor.opacity(0.18) : Color.white.opacity(0.08))
                    .overlay(
                        RoundedRectangle(cornerRadius: 16)
                            .stroke(isActive ? accentColor.opacity(0.6) : .clear, lineWidth: 1)
                    )
            )
        }
        .buttonStyle(.plain)
    }

    private var liveLocationCard: some View {
        HStack(spacing: 10) {
            Button {
                showLocationSheet = true
            } label: {
                HStack(spacing: 10) {
                    ZStack {
                        Circle()
                            .fill(locationService.isTrackingEnabled ? accentColor.opacity(0.22) : Color.white.opacity(0.08))
                            .frame(width: 34, height: 34)
                        Image(systemName: locationService.isTrackingEnabled ? "location.fill" : "location.slash")
                            .font(.subheadline)
                            .foregroundStyle(locationService.isTrackingEnabled ? accentColor : .secondary)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(locationService.snapshot?.displayTitle ?? "实时定位")
                                .font(.caption.bold())
                                .foregroundStyle(.white)
                                .lineLimit(1)
                            if locationService.isTrackingEnabled && locationService.isAnyAuthorized {
                                Circle()
                                    .fill(locationService.isAlwaysAuthorized ? Color.green : Color.orange)
                                    .frame(width: 6, height: 6)
                            }
                        }
                        Text(locationSubtitleText)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }
                    Spacer()
                }
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                if locationService.status == .denied {
                    locationService.openAppSettings()
                } else {
                    locationService.toggleTracking()
                }
            } label: {
                Text(locationActionTitle)
                    .font(.caption2.bold())
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(
                        Capsule().fill(
                            locationService.isTrackingEnabled
                                ? accentColor.opacity(0.24)
                                : Color.white.opacity(0.1)
                        )
                    )
                    .foregroundStyle(locationService.isTrackingEnabled ? accentColor : .white)
            }
            .buttonStyle(.plain)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 14)
                .fill(Color.white.opacity(0.06))
                .overlay(
                    RoundedRectangle(cornerRadius: 14)
                        .stroke(
                            locationService.isTrackingEnabled ? accentColor.opacity(0.35) : .clear,
                            lineWidth: 1
                        )
                )
        )
    }

    private var locationSubtitleText: String {
        if let snap = locationService.snapshot {
            let timeStr = snap.timestamp.formatted(date: .omitted, time: .standard)
            return "\(locationService.status.label) · \(timeStr)"
        }
        return locationService.status.label
    }

    private var locationActionTitle: String {
        if locationService.status == .denied {
            return "去设置"
        }
        return locationService.isTrackingEnabled ? "关闭" : "开启"
    }

    private var locationDetailSheet: some View {
        NavigationStack {
            List {
                Section("状态") {
                    LabeledContent("定位状态", value: locationService.status.label)
                    LabeledContent("后台持续权限", value: locationService.isAlwaysAuthorized ? "已开启（始终允许）" : "未开启")
                    LabeledContent("本次更新次数", value: "\(locationService.updateCount)")
                    Toggle("启用后台实时定位", isOn: Binding(
                        get: { locationService.isTrackingEnabled },
                        set: { enabled in
                            if enabled {
                                locationService.startTracking()
                            } else {
                                locationService.stopTracking()
                            }
                        }
                    ))
                    .tint(accentColor)
                }

                if locationService.needsAlwaysUpgrade {
                    Section {
                        Button("升级为「始终允许」后台定位") {
                            locationService.requestAlwaysAuthorizationUpgrade()
                        }
                        .foregroundStyle(accentColor)
                    } footer: {
                        Text("当前仅授权了前台/使用期间定位。如需切到后台后持续稳定更新，请在系统弹窗或设置中选择「始终」。")
                    }
                } else if locationService.status == .denied {
                    Section {
                        Button("前往系统设置开启定位权限") {
                            locationService.openAppSettings()
                        }
                        .foregroundStyle(accentColor)
                    }
                }

                if let snap = locationService.snapshot {
                    Section("当前位置") {
                        if !snap.fullAddress.isEmpty {
                            LabeledContent("详细地址") {
                                Text(snap.fullAddress)
                                    .multilineTextAlignment(.trailing)
                            }
                        }
                        if !snap.cityDistrict.isEmpty {
                            LabeledContent("区域", value: snap.cityDistrict)
                        }
                        LabeledContent("经纬度", value: snap.coordinateText)
                        LabeledContent("海拔高度", value: snap.altitudeText)
                        LabeledContent("当前速度", value: snap.speedKmhText)
                        LabeledContent("定位精度", value: snap.accuracyText)
                        LabeledContent("更新时间", value: snap.timestamp.formatted(date: .numeric, time: .standard))
                        Button("刷新地址解析") {
                            locationService.refreshAddressNow()
                        }
                        .foregroundStyle(accentColor)
                    }
                } else {
                    Section("当前位置") {
                        Text("暂无定位数据，开启后台实时定位后将自动获取。")
                            .foregroundStyle(.secondary)
                    }
                }

                Section {
                    Text("说明：此定位功能仅在 App 内实时显示当前位置，不会显示在灵动岛或桌面小组件上。")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .navigationTitle("实时后台定位")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("完成") {
                        showLocationSheet = false
                    }
                }
            }
        }
    }

    private func formatTime(_ seconds: TimeInterval) -> String {
        let total = max(0, Int(seconds))
        return String(format: "%02d:%02d", total / 60, total % 60)
    }
}
