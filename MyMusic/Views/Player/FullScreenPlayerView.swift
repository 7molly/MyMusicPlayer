import SwiftUI
import MediaPlayer
import AVKit
import UIKit

/// Калькулятор эталонных координат и пропорций экрана (база: Apple Music на iPhone 8 Plus, 414×736 pt)
struct PlayerLayoutCalculator: Equatable {
    let screenW: CGFloat
    let screenH: CGFloat
    let topInset: CGFloat
    let bottomInset: CGFloat

    let scale: CGFloat
    let vScale: CGFloat
    let hasNotch: Bool

    /// Актуальная системная раскладка экрана
    static var standard: PlayerLayoutCalculator {
        let windowScene = UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .first
        let keyWindow = windowScene?.windows.first(where: { $0.isKeyWindow }) ?? windowScene?.windows.first
        let screenSize = keyWindow?.bounds.size ?? UIScreen.main.bounds.size
        let insets = keyWindow?.safeAreaInsets ?? .zero
        return PlayerLayoutCalculator(screenSize: screenSize, safeAreaInsets: insets)
    }

    init(screenSize: CGSize, safeAreaInsets: UIEdgeInsets) {
        self.screenW = max(1.0, screenSize.width)
        self.screenH = max(1.0, screenSize.height)
        self.topInset = safeAreaInsets.top
        self.bottomInset = safeAreaInsets.bottom
        self.hasNotch = safeAreaInsets.top > 24.0

        // Масштаб ширины от эталона 414 pt
        self.scale = self.screenW / 414.0

        if hasNotch {
            let availableH = self.screenH - topInset - bottomInset
            let refAvailableH: CGFloat = 716.0
            self.vScale = max(0.95, availableH / refAvailableH)
        } else {
            self.vScale = self.screenH / 736.0
        }
    }

    func s(_ val: CGFloat) -> CGFloat { val * scale }
    func x(_ val: CGFloat) -> CGFloat { (val / 414.0) * screenW }

    func y(_ refY: CGFloat) -> CGFloat {
        if hasNotch {
            return topInset + (refY - 20.0) * vScale
        } else {
            return (refY / 736.0) * screenH
        }
    }

    var textMaxWidth: CGFloat {
        x(368) - s(14) - s(12) - x(32)
    }

    var artworkSize: CGFloat {
        s(362)
    }

    // MARK: - Геометрия дока и смещения карточки
    var miniPlayerH: CGFloat { 60.0 }
    var tabBarH: CGFloat { 56.0 }
    var dockBottomPadding: CGFloat { max(10.0, bottomInset) }

    /// Прямоугольник плавающего TabBar на экране
    var tabBarRect: CGRect {
        let w = screenW - 32.0
        return CGRect(
            x: 16.0,
            y: screenH - dockBottomPadding - tabBarH,
            width: w,
            height: tabBarH
        )
    }

    /// Прямоугольник плавающего мини-плеера на экране
    var miniPlayerRect: CGRect {
        let horizontalInset: CGFloat = 26.0
        return CGRect(
            x: horizontalInset,
            y: tabBarRect.minY - 8.0 - miniPlayerH,
            width: screenW - horizontalInset * 2.0,
            height: miniPlayerH
        )
    }

    /// Прямоугольник обложки мини-плеера в глобальных координатах экрана
    var miniArtworkScreenFrame: CGRect {
        let mini = miniPlayerRect
        return CGRect(x: mini.minX + 14.0, y: mini.minY + 8.0, width: 44.0, height: 44.0)
    }

    /// Прямоугольник обложки полноэкранного плеера в глобальных координатах экрана
    var fullArtworkScreenFrame: CGRect {
        let size = artworkSize
        return CGRect(
            x: x(207) - size / 2.0,
            y: y(249) - size / 2.0,
            width: size,
            height: size
        )
    }
}

// MARK: - Математические утилиты интерполяции
@inline(__always)
func lerp(_ a: CGFloat, _ b: CGFloat, _ t: CGFloat) -> CGFloat {
    a + (b - a) * t
}

@inline(__always)
func clamp(_ value: CGFloat, _ minVal: CGFloat = 0.0, _ maxVal: CGFloat = 1.0) -> CGFloat {
    min(max(value, minVal), maxVal)
}

@inline(__always)
func smoothstep(_ edge0: CGFloat, _ edge1: CGFloat, _ x: CGFloat) -> CGFloat {
    let p = clamp((x - edge0) / (edge1 - edge0))
    return p * p * (3.0 - 2.0 * p)
}

@inline(__always)
func lerpRect(_ r1: CGRect, _ r2: CGRect, _ t: CGFloat) -> CGRect {
    CGRect(
        x: lerp(r1.origin.x, r2.origin.x, t),
        y: lerp(r1.origin.y, r2.origin.y, t),
        width: lerp(r1.size.width, r2.size.width, t),
        height: lerp(r1.size.height, r2.size.height, t)
    )
}

/// Плавное скругление карточки без изломов (14 pt в мини-плеере -> 28..40 pt при движении -> 0/40 pt у края)
@inline(__always)
func calculateCardCornerRadius(t: CGFloat, hasNotch: Bool) -> CGFloat {
    if hasNotch {
        return lerp(14.0, 40.0, t)
    } else {
        let midRadius = lerp(14.0, 28.0, smoothstep(0.0, 0.88, t))
        let dockBlend = smoothstep(0.88, 1.0, t)
        return lerp(midRadius, 0.0, dockBlend)
    }
}

// MARK: - Координатор состояния полноэкранного плеера
/// Лёгкий координатор, связывающий SwiftUI-интерфейс и нативный 60/120 FPS контроллер перехода.
/// Не публикует покадровые значения t, благодаря чему SwiftUI не перерисовывается во время анимации.
@MainActor
final class PlayerSheetState: ObservableObject {
    static let shared = PlayerSheetState()

    /// Логическое состояние: плеер полностью открыт и зафиксирован
    @Published fileprivate(set) var isExpanded: Bool = false

    /// Идёт ли интерактивный жест или анимация пружины (блокирует тяжелую фоновую видеообложку/дрейф)
    @Published fileprivate(set) var isTransitioning: Bool = false

    /// Актуальная раскладка контейнера (обновляется из viewDidLayoutSubviews UIKit-контейнера)
    @Published var layout: PlayerLayoutCalculator = .standard

    /// Непубликуемый флаг удержания скруббера/громкости для защиты от случайного перехвата панорамированием
    var isSliderInteracting: Bool = false

    /// Коллбэки в нативный UIKit-контроллер
    var onAnimateRequest: ((_ target: CGFloat, _ initialVelocity: CGFloat?) -> Void)?
    var onSettleRequest: (() -> Void)?

    private init() {}

    func animate(to target: CGFloat, initialVelocity: CGFloat? = nil) {
        onAnimateRequest?(clamp(target), initialVelocity)
    }

    func open() {
        animate(to: 1.0, initialVelocity: 0.0)
    }

    func close() {
        animate(to: 0.0, initialVelocity: 0.0)
    }

    func settleIfNeeded() {
        onSettleRequest?()
    }

    func updateTransitionState(expanded: Bool, transitioning: Bool) {
        if self.isExpanded != expanded {
            self.isExpanded = expanded
        }
        if self.isTransitioning != transitioning {
            self.isTransitioning = transitioning
        }
        AudioEngineManager.shared.isTransitioning = transitioning
        if !transitioning {
            AudioEngineManager.shared.updateCurrentTime()
            if PlayerViewModel.shared.showFullScreenPlayer != expanded {
                PlayerViewModel.shared.showFullScreenPlayer = expanded
            }
        }
    }
}

// MARK: - Хост фона и заголовка карточки для нативного контейнера перехода
struct PlayerBackdropHostView: View {
    @ObservedObject private var playerVM = PlayerViewModel.shared
    @ObservedObject private var sheetState = PlayerSheetState.shared
    @EnvironmentObject private var libraryStore: LibraryStore

    var body: some View {
        BlurredArtworkBackground(
            trackId: playerVM.currentTrack?.id,
            artworkData: playerVM.currentArtworkData ?? playerVM.currentTrack?.resolvedArtworkData(in: libraryStore),
            isMoving: sheetState.isExpanded && !sheetState.isTransitioning
        )
        .ignoresSafeArea()
    }
}

struct PlayerMiniHeaderHostView: View {
    @ObservedObject private var playerVM = PlayerViewModel.shared
    @EnvironmentObject private var libraryStore: LibraryStore

    var body: some View {
        if let track = playerVM.currentTrack {
            MiniPlayerHeaderContent(
                track: track,
                artworkImage: playerVM.currentMiniArtworkImage,
                artworkData: playerVM.currentArtworkData ?? track.resolvedArtworkData(in: libraryStore),
                isPlaying: playerVM.isPlaying,
                showArtwork: false,
                isInteractive: false,
                onTogglePlayPause: {},
                onPlayNext: {}
            )
            .background(Color.clear)
            .ignoresSafeArea()
        }
    }
}

// MARK: - Контент управления полноэкранного плеера (размещается в нативном контейнере с нулевыми перерисовками при жесте)
struct FullScreenPlayerView: View {
    @ObservedObject var playerVM = PlayerViewModel.shared
    @ObservedObject var sheetState = PlayerSheetState.shared
    @ObservedObject private var themeManager = ThemeManager.shared
    @EnvironmentObject private var libraryStore: LibraryStore

    var onClose: () -> Void

    // Модальные экраны
    @State private var showEditTrackSheet: Bool = false
    @State private var showQueueSheet: Bool = false
    @State private var showDeleteConfirmation: Bool = false
    @State private var showAddToPlaylistSheet: Bool = false
    @State private var showSpeedAndPitchSheet: Bool = false
    @State private var showGradientSheet: Bool = false
    @State private var showFullScreenVideo: Bool = false
    @State private var targetAlbum: Album? = nil

    var body: some View {
        let layout = sheetState.layout

        ZStack(alignment: .topLeading) {
            // 1. Верхний захватчик (pill/capsule 36×5 pt с удобной зоной нажатия)
            grabberCapsule(layout: layout)

            // 2. Название, исполнитель и круглая кнопка меню «•••»
            trackMetadataSection(layout: layout)

            // 3. Прогресс-бар и метки времени (изолирован от перерисовок)
            IsolatedScrubberSection(layout: layout)

            // 4. Кнопки воспроизведения: назад, play/pause, вперёд
            controlsSection(layout: layout)

            // 5. Ползунок громкости со значками динамиков
            volumeSection(layout: layout)

            // 6. Нижний ряд: избранное, AirPlay, очередь
            bottomRowSection(layout: layout)
        }
        .frame(width: layout.screenW, height: layout.screenH, alignment: .topLeading)
        .ignoresSafeArea()
        .environment(\.colorScheme, .dark)
        // Модальное окно редактирования трека
        .sheet(isPresented: $showEditTrackSheet) {
            if let track = playerVM.currentTrack {
                EditTrackView(track: track)
                    .environmentObject(libraryStore)
            }
        }
        // Модальное окно очереди «Далее»
        .sheet(isPresented: $showQueueSheet) {
            QueueView()
        }
        // Модальное окно перехода к альбому
        .sheet(item: $targetAlbum) { album in
            NavigationStack {
                AlbumDetailView(album: album, isPresentedInSheet: true)
                    .toolbar {
                        ToolbarItem(placement: .cancellationAction) {
                            Button("Закрыть") {
                                targetAlbum = nil
                            }
                        }
                    }
            }
        }
        // Подтверждение удаления трека / видео
        .alert(playerVM.currentTrack?.isVideo == true ? "Удалить видео?" : "Удалить из медиатеки?", isPresented: $showDeleteConfirmation) {
            Button("Удалить", role: .destructive) {
                if let track = playerVM.currentTrack {
                    let willBecomeEmpty = playerVM.queue.filter { $0.id != track.id }.isEmpty
                    if willBecomeEmpty {
                        dismissPlayer()
                    }
                    libraryStore.deleteTrack(track)
                }
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text(playerVM.currentTrack?.isVideo == true
                 ? "Видео «\(playerVM.currentTrack?.title ?? "")» будет удалено с устройства."
                 : "Песня «\(playerVM.currentTrack?.title ?? "")» будет удалена из медиатеки приложения.")
        }
        // Полноэкранный режим просмотра видео (по кнопке «На весь экран»)
        .fullScreenCover(isPresented: $showFullScreenVideo) {
            FullScreenVideoPlayerSheet()
        }
        // Модальное окно добавления в плейлист
        .sheet(isPresented: $showAddToPlaylistSheet) {
            if let track = playerVM.currentTrack {
                AddToPlaylistSheet(track: track)
                    .environmentObject(libraryStore)
            }
        }
        // Модальное окно тональности и скорости
        .sheet(isPresented: $showSpeedAndPitchSheet) {
            SpeedAndPitchSheet()
        }
        // Компактная шторка настройки градиента фона плеера
        .sheet(isPresented: $showGradientSheet) {
            PlayerGradientSettingsSheet()
        }
    }

    // MARK: - Подкомпоненты раскладки

    /// Захватчик (capsule): ширина 36, высота 5, центр x=207, y=34.5, белый 35%
    private func grabberCapsule(layout: PlayerLayoutCalculator) -> some View {
        Capsule()
            .fill(Color.white.opacity(0.35))
            .frame(width: layout.s(36), height: layout.s(5))
            .frame(width: layout.s(76), height: layout.s(32))
            .contentShape(Rectangle())
            .onTapGesture {
                onClose()
            }
            .position(x: layout.x(207), y: layout.y(34.5))
    }

    /// Название трека, исполнитель и кнопка «•••»
    @ViewBuilder
    private func trackMetadataSection(layout: PlayerLayoutCalculator) -> some View {
        let maxW = layout.textMaxWidth

        // Название: x=32, Y центра ≈ 466, 22 pt bold, белый 100%
        MarqueeText(
            text: playerVM.currentTrack?.title ?? "Нет трека",
            font: .system(size: layout.s(22), weight: .bold),
            color: .white,
            maxWidth: maxW
        )
        .frame(width: maxW, height: layout.s(28), alignment: .leading)
        .position(x: layout.x(32) + maxW / 2.0, y: layout.y(466))

        // Исполнитель: x=32, Y центра ≈ 492, 20 pt regular, белый 60%
        Text(playerVM.currentTrack?.artist ?? "Неизвестный исполнитель")
            .font(.system(size: layout.s(20), weight: .regular))
            .foregroundStyle(Color.white.opacity(0.60))
            .lineLimit(1)
            .truncationMode(.tail)
            .frame(width: maxW, height: layout.s(26), alignment: .leading)
            .position(x: layout.x(32) + maxW / 2.0, y: layout.y(492))

        // Кнопка «•••»: диаметр 28, центр x=368, y=478, полупрозрачный фон белый 20%
        Menu {
            if let track = playerVM.currentTrack {
                if track.isVideo {
                    Button {
                        showFullScreenVideo = true
                    } label: {
                        Label("На весь экран", systemImage: "arrow.up.left.and.arrow.down.right")
                    }

                    Divider()
                } else {
                    Button(action: { showAddToPlaylistSheet = true }) {
                        Label("Добавить в плейлист…", systemImage: "music.note.list")
                    }
                }

                Button(action: { playerVM.addToQueue(track) }) {
                    Label("Добавить в очередь", systemImage: "text.badge.plus")
                }

                if !track.isVideo {
                    Button(action: { openCurrentAlbum() }) {
                        Label("Перейти к альбому", systemImage: "square.stack")
                    }
                }

                Button(action: { showSpeedAndPitchSheet = true }) {
                    Label(
                        track.isVideo ? "Скорость воспроизведения" : "Тональность и скорость",
                        systemImage: "slider.horizontal.2.square"
                    )
                }

                Menu {
                    Section("Фон плеера") {
                        Button {
                            withAnimation(.easeInOut(duration: 0.25)) {
                                themeManager.isPlayerGradientEnabled.toggle()
                            }
                        } label: {
                            Label(
                                themeManager.isPlayerGradientEnabled ? "Отключить градиент" : "Включить градиент",
                                systemImage: themeManager.isPlayerGradientEnabled ? "eye.slash" : "sparkles"
                            )
                        }

                        if themeManager.isPlayerGradientEnabled {
                            Button {
                                withAnimation(.easeInOut(duration: 0.25)) {
                                    themeManager.isPlayerGradientMotionEnabled.toggle()
                                }
                            } label: {
                                Label(
                                    themeManager.isPlayerGradientMotionEnabled ? "Остановить переливание" : "Включить переливание",
                                    systemImage: "waveform.path"
                                )
                            }
                        }

                        Button {
                            showGradientSheet = true
                        } label: {
                            Label("Настроить градиент…", systemImage: "slider.horizontal.3")
                        }
                    }

                    if !track.isVideo {
                        Menu {
                            let currentFade = AudioEngineManager.shared.crossfadeDuration
                            Button {
                                AudioEngineManager.shared.crossfadeDuration = 0.0
                            } label: {
                                if currentFade <= 0.1 {
                                    Label("Выкл", systemImage: "checkmark")
                                } else {
                                    Text("Выкл")
                                }
                            }

                            Divider()

                            ForEach([0.5, 0.6, 0.7, 0.8, 0.9, 1.5, 2.0, 4.0, 6.0, 8.0, 12.0], id: \.self) { sec in
                                let labelTitle = sec < 2.0 && sec != floor(sec)
                                    ? String(format: "%.1f сек", sec)
                                    : "\(Int(sec)) сек"
                                Button {
                                    AudioEngineManager.shared.crossfadeDuration = sec
                                } label: {
                                    if abs(currentFade - sec) < 0.04 {
                                        Label(labelTitle, systemImage: "checkmark")
                                    } else {
                                        Text(labelTitle)
                                    }
                                }
                            }
                        } label: {
                            let currentFade = AudioEngineManager.shared.crossfadeDuration
                            Label(
                                currentFade > 0.45
                                    ? String(format: "Плавный переход (%.1f с)", currentFade)
                                    : "Плавный переход (Выкл)",
                                systemImage: "waveform.path.ecg"
                            )
                        }
                    }
                } label: {
                    Label("Фон и переход", systemImage: "paintpalette")
                }

                Button(action: { showEditTrackSheet = true }) {
                    Label("Изменить информацию", systemImage: "pencil")
                }

                Divider()

                Button(role: .destructive, action: { showDeleteConfirmation = true }) {
                    Label(track.isVideo ? "Удалить видео" : "Удалить из медиатеки", systemImage: "trash")
                }
            }
        } label: {
            ZStack {
                Circle()
                    .fill(Color.white.opacity(0.20))
                    .frame(width: layout.s(28), height: layout.s(28))

                Image(systemName: "ellipsis")
                    .font(.system(size: layout.s(13), weight: .bold))
                    .foregroundStyle(.white)
            }
            .frame(width: layout.s(44), height: layout.s(44))
            .contentShape(Rectangle())
        }
        .frame(width: layout.s(44), height: layout.s(44))
        .position(x: layout.x(368), y: layout.y(478))
    }

    /// Кнопки управления (центры Y ≈ 582)
    @ViewBuilder
    private func controlsSection(layout: PlayerLayoutCalculator) -> some View {
        // Назад (x ≈ 108, 32 pt)
        HoldableSeekButton(
            iconName: "backward.fill",
            fontSize: layout.s(32),
            circleSize: layout.s(56),
            isForward: false,
            onTap: { playerVM.playPrevious() }
        )
        .position(x: layout.x(108), y: layout.y(582))

        // Play / Pause (x ≈ 207, 40 pt)
        Button(action: { playerVM.togglePlayPause() }) {
            Image(systemName: playerVM.isPlaying ? "pause.fill" : "play.fill")
                .font(.system(size: layout.s(40), weight: .bold))
                .foregroundStyle(.white)
                .frame(width: layout.s(68), height: layout.s(68))
        }
        .buttonStyle(AppleMusicTransportButtonStyle(size: layout.s(68)))
        .position(x: layout.x(207), y: layout.y(582))

        // Вперёд (x ≈ 306, 32 pt)
        HoldableSeekButton(
            iconName: "forward.fill",
            fontSize: layout.s(32),
            circleSize: layout.s(56),
            isForward: true,
            onTap: { playerVM.playNext() }
        )
        .position(x: layout.x(306), y: layout.y(582))
    }

    /// Громкость, Y центра ≈ 644
    @ViewBuilder
    private func volumeSection(layout: PlayerLayoutCalculator) -> some View {
        Image(systemName: "speaker.fill")
            .font(.system(size: layout.s(16)))
            .foregroundStyle(Color.white.opacity(0.50))
            .frame(width: layout.s(24), height: layout.s(24))
            .position(x: layout.x(39), y: layout.y(644))

        AppleMusicVolumeSlider(
            height: layout.s(7),
            expandedHeight: layout.s(11)
        )
        .frame(width: layout.s(285), height: layout.s(28))
        .position(x: layout.x(205.5), y: layout.y(644))

        Image(systemName: "speaker.wave.3.fill")
            .font(.system(size: layout.s(16)))
            .foregroundStyle(Color.white.opacity(0.50))
            .frame(width: layout.s(24), height: layout.s(24))
            .position(x: layout.x(369), y: layout.y(644))
    }

    /// Нижний ряд иконок, Y центра ≈ 692, белый 50%
    @ViewBuilder
    private func bottomRowSection(layout: PlayerLayoutCalculator) -> some View {
        let isFavorite = playerVM.currentTrack.map { libraryStore.isTrackFavorite($0) } ?? false
        Button(action: {
            guard let track = playerVM.currentTrack else { return }
            let isNowLiked = libraryStore.toggleFavorite(for: track)
            UIImpactFeedbackGenerator(style: isNowLiked ? .medium : .light).impactOccurred()
        }) {
            Image(systemName: isFavorite ? "heart.fill" : "heart")
                .font(.system(size: layout.s(22), weight: .semibold))
                .foregroundStyle(isFavorite ? Color.red : Color.white.opacity(0.50))
                .frame(width: layout.s(44), height: layout.s(44))
                .scaleEffect(isFavorite ? 1.05 : 1.0)
                .animation(.spring(response: 0.25, dampingFraction: 0.6), value: isFavorite)
        }
        .position(x: layout.x(105), y: layout.y(692))

        AirPlayButtonView(
            tintColor: UIColor.white.withAlphaComponent(0.50),
            activeTintColor: .white
        )
        .frame(width: layout.s(44), height: layout.s(44))
        .position(x: layout.x(207), y: layout.y(692))

        Button(action: {
            UIImpactFeedbackGenerator(style: .light).impactOccurred()
            showQueueSheet = true
        }) {
            Image(systemName: "list.bullet")
                .font(.system(size: layout.s(24), weight: .medium))
                .foregroundStyle(Color.white.opacity(0.50))
                .frame(width: layout.s(44), height: layout.s(44))
        }
        .position(x: layout.x(309), y: layout.y(692))
    }

    private func dismissPlayer() {
        onClose()
    }

    private func openCurrentAlbum() {
        guard let current = playerVM.currentTrack else { return }
        if let found = libraryStore.albums.first(where: {
            $0.title.caseInsensitiveCompare(current.albumName) == .orderedSame
        }) {
            targetAlbum = found
        }
    }
}

// MARK: - Изолированная секция скруббера (100% плавная, без задержек и лагов)
struct IsolatedScrubberSection: View {
    @ObservedObject private var progress = PlaybackProgress.shared
    let layout: PlayerLayoutCalculator

    var body: some View {
        AppleMusicScrubber(
            currentTime: progress.currentTime,
            duration: max(1.0, progress.duration),
            barHeight: layout.s(7),
            expandedBarHeight: layout.s(11),
            width: layout.s(350),
            onSeek: { targetTime in
                progress.isScrubbing = false
                progress.currentTime = targetTime
                PlayerViewModel.shared.seek(to: targetTime)
            }
        )
        .frame(width: layout.s(350), height: layout.s(42))
        .position(x: layout.x(207), y: layout.y(525))
    }
}

// MARK: - Бегущая строка (MarqueeText)
struct MarqueeText: View {
    let text: String
    let font: Font
    let color: Color
    let maxWidth: CGFloat

    @State private var textWidth: CGFloat = 0
    @State private var offset: CGFloat = 0
    @State private var timer: Timer? = nil

    var body: some View {
        ZStack(alignment: .leading) {
            Text(text)
                .font(font)
                .lineLimit(1)
                .fixedSize()
                .background(
                    GeometryReader { geo in
                        Color.clear.preference(key: MarqueeTextWidthKey.self, value: geo.size.width)
                    }
                )
                .hidden()

            if textWidth > maxWidth && maxWidth > 0 {
                HStack(spacing: 48) {
                    Text(text)
                        .font(font)
                        .foregroundStyle(color)
                        .lineLimit(1)
                        .fixedSize()

                    Text(text)
                        .font(font)
                        .foregroundStyle(color)
                        .lineLimit(1)
                        .fixedSize()
                }
                .offset(x: offset)
                .id(text)
            } else {
                Text(text)
                    .font(font)
                    .foregroundStyle(color)
                    .lineLimit(1)
                    .frame(width: maxWidth, alignment: .leading)
            }
        }
        .frame(width: maxWidth, alignment: .leading)
        .clipped()
        .onPreferenceChange(MarqueeTextWidthKey.self) { newWidth in
            textWidth = newWidth
            restartMarquee()
        }
        .onChange(of: text) { _ in
            restartMarquee()
        }
        .onDisappear {
            timer?.invalidate()
            timer = nil
        }
    }

    private func restartMarquee() {
        timer?.invalidate()
        timer = nil
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            offset = 0
        }

        guard textWidth > maxWidth && maxWidth > 0 else { return }

        let distance = textWidth + 48
        let duration = Double(distance) / 28.0

        timer = Timer.scheduledTimer(withTimeInterval: 2.0, repeats: false) { _ in
            withAnimation(.linear(duration: duration).repeatForever(autoreverses: false)) {
                offset = -distance
            }
        }
    }
}

private struct MarqueeTextWidthKey: PreferenceKey {
    static var defaultValue: CGFloat = 0
    static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = nextValue()
    }
}

// MARK: - Прогресс-бар в стиле Apple Music (capsule, 7 pt -> 11 pt при касании)
struct AppleMusicScrubber: View {
    let currentTime: TimeInterval
    let duration: TimeInterval
    let barHeight: CGFloat
    let expandedBarHeight: CGFloat
    let width: CGFloat
    let onSeek: (TimeInterval) -> Void

    @GestureState private var isTouchActive: Bool = false
    @State private var dragProgress: Double? = nil
    @State private var dragTime: TimeInterval? = nil

    var body: some View {
        let isDragging = isTouchActive
        let activeProgress = dragProgress ?? (duration > 0 ? max(0.0, min(1.0, currentTime / duration)) : 0.0)
        let displayTime = dragTime ?? currentTime
        let currentBarHeight: CGFloat = isDragging ? expandedBarHeight : barHeight

        VStack(spacing: 6) {
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.white.opacity(0.25))
                    .frame(width: width, height: currentBarHeight)

                let fillWidth = max(0.0, min(width, width * CGFloat(activeProgress)))
                Capsule()
                    .fill(Color.white.opacity(isDragging ? 1.0 : 0.70))
                    .frame(width: max(currentBarHeight, fillWidth), height: currentBarHeight)
                    .opacity(fillWidth > 0 ? 1.0 : 0.0)
                    .animation(nil, value: fillWidth)
            }
            .frame(width: width, height: expandedBarHeight)
            .animation(.spring(response: 0.20, dampingFraction: 0.75), value: isDragging)
            .contentShape(Rectangle().inset(by: -12))
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .updating($isTouchActive) { _, state, _ in
                        state = true
                    }
                    .onChanged { gesture in
                        if !PlaybackProgress.shared.isScrubbing {
                            PlaybackProgress.shared.isScrubbing = true
                            UIImpactFeedbackGenerator(style: .light).impactOccurred()
                        }
                        PlayerSheetState.shared.isSliderInteracting = true
                        let clampedX = max(0.0, min(width, gesture.location.x))
                        let percent = Double(clampedX / width)
                        dragProgress = percent
                        dragTime = percent * max(1.0, duration)
                    }
                    .onEnded { gesture in
                        let clampedX = max(0.0, min(width, gesture.location.x))
                        let percent = Double(clampedX / width)
                        let finalTime = percent * max(1.0, duration)

                        dragProgress = nil
                        dragTime = nil
                        PlayerSheetState.shared.isSliderInteracting = false
                        onSeek(finalTime)
                    }
            )
            .onChange(of: isTouchActive) { active in
                if !active {
                    PlayerSheetState.shared.isSliderInteracting = false
                    PlaybackProgress.shared.isScrubbing = false
                    dragProgress = nil
                    dragTime = nil
                }
            }

            HStack {
                Text(PlaybackProgress.formatTime(displayTime))
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Color.white.opacity(0.50))

                Spacer()

                let rem = max(0, duration - displayTime)
                Text("−" + PlaybackProgress.formatTime(rem))
                    .font(.system(size: 12, weight: .semibold))
                    .monospacedDigit()
                    .foregroundStyle(Color.white.opacity(0.50))
            }
            .frame(width: width, height: 16)
        }
        .frame(width: width, height: 42)
    }
}

// MARK: - Ползунок громкости в стиле Apple Music (только аппаратный уровень без двойного затухания)
struct AppleMusicVolumeSlider: View {
    let height: CGFloat
    let expandedHeight: CGFloat

    @GestureState private var isTouchActive: Bool = false
    @State private var displayVolume: Double = Double(AVAudioSession.sharedInstance().outputVolume)
    @State private var volumeSlider: UISlider?
    @State private var audioSessionObserver: NSKeyValueObservation?

    var body: some View {
        GeometryReader { geo in
            let width = max(1.0, geo.size.width)
            let isInteracting = isTouchActive
            let clamped = max(0.0, min(1.0, displayVolume))
            let currentBarHeight = isInteracting ? expandedHeight : height

            ZStack(alignment: .leading) {
                HiddenSystemVolumeView(volumeSlider: $volumeSlider)
                    .frame(width: 1, height: 1)
                    .opacity(0.0001)

                Capsule()
                    .fill(Color.white.opacity(0.25))
                    .frame(height: currentBarHeight)

                let fillWidth = max(0.0, min(width, width * CGFloat(clamped)))
                if fillWidth > 0 {
                    Capsule()
                        .fill(Color.white.opacity(isInteracting ? 1.0 : 0.70))
                        .frame(width: max(currentBarHeight, fillWidth), height: currentBarHeight)
                }
            }
            .frame(height: currentBarHeight)
            .clipShape(Capsule())
            .frame(maxHeight: .infinity)
            .contentShape(Rectangle().inset(by: -10))
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .updating($isTouchActive) { _, state, _ in
                        state = true
                    }
                    .onChanged { gesture in
                        PlayerSheetState.shared.isSliderInteracting = true
                        let percent = max(0.0, min(1.0, gesture.location.x / width))
                        displayVolume = Double(percent)
                        if let slider = volumeSlider {
                            slider.setValue(Float(percent), animated: false)
                        } else {
                            PlayerViewModel.shared.applySoftwareVolumeFallback(Float(percent))
                        }
                    }
                    .onEnded { _ in
                        PlayerSheetState.shared.isSliderInteracting = false
                    }
            )
            .onChange(of: isTouchActive) { active in
                if !active {
                    PlayerSheetState.shared.isSliderInteracting = false
                }
            }
            .animation(.spring(response: 0.25, dampingFraction: 0.8), value: isInteracting)
        }
        .onAppear {
            displayVolume = Double(AVAudioSession.sharedInstance().outputVolume)
            audioSessionObserver = AVAudioSession.sharedInstance().observe(\.outputVolume, options: [.new]) { _, change in
                guard let newVol = change.newValue else { return }
                DispatchQueue.main.async {
                    if !isTouchActive {
                        displayVolume = Double(newVol)
                    }
                }
            }
        }
        .onDisappear {
            audioSessionObserver?.invalidate()
            audioSessionObserver = nil
        }
    }
}

// MARK: - Скрытый MPVolumeView для получения ссылки на системный UISlider
private struct HiddenSystemVolumeView: UIViewRepresentable {
    @Binding var volumeSlider: UISlider?

    func makeUIView(context: Context) -> MPVolumeView {
        let volumeView = MPVolumeView(frame: CGRect(x: -200, y: -200, width: 1, height: 1))
        volumeView.clipsToBounds = true
        volumeView.alpha = 0.0001
        DispatchQueue.main.async {
            for subview in volumeView.subviews {
                if let slider = subview as? UISlider {
                    self.volumeSlider = slider
                    break
                }
            }
        }
        return volumeView
    }

    func updateUIView(_ uiView: MPVolumeView, context: Context) {}
}

// MARK: - ButtonStyle кнопок воспроизведения (scale 0.88 и круг-подсветка 15%)
struct AppleMusicTransportButtonStyle: ButtonStyle {
    var size: CGFloat = 64

    func makeBody(configuration: Configuration) -> some View {
        ZStack {
            Circle()
                .fill(Color.white.opacity(0.15))
                .frame(width: size, height: size)
                .scaleEffect(configuration.isPressed ? 1.0 : 0.6)
                .opacity(configuration.isPressed ? 1.0 : 0.0)

            configuration.label
                .scaleEffect(configuration.isPressed ? 0.88 : 1.0)
        }
        .animation(.easeOut(duration: 0.15), value: configuration.isPressed)
    }
}

// MARK: - Кнопка с поддержкой перемотки при удержании (с безопасной отменой жеста)
struct HoldableSeekButton: View {
    let iconName: String
    let fontSize: CGFloat
    let circleSize: CGFloat
    let isForward: Bool
    let onTap: () -> Void

    @GestureState private var isPressing: Bool = false
    @State private var isHolding: Bool = false
    @State private var holdTimer: Timer? = nil

    var body: some View {
        Button(action: {
            if !isHolding {
                onTap()
            }
        }) {
            Image(systemName: iconName)
                .font(.system(size: fontSize, weight: .semibold))
                .foregroundStyle(.white)
                .frame(width: circleSize, height: circleSize)
        }
        .buttonStyle(AppleMusicTransportButtonStyle(size: circleSize))
        .simultaneousGesture(
            DragGesture(minimumDistance: 0)
                .updating($isPressing) { _, state, _ in
                    state = true
                }
                .onChanged { _ in
                    if holdTimer == nil && !isHolding {
                        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.40, repeats: false) { _ in
                            DispatchQueue.main.async {
                                self.isHolding = true
                                self.startContinuousSeeking()
                            }
                        }
                    }
                }
                .onEnded { _ in
                    stopSeeking()
                }
        )
        .onChange(of: isPressing) { pressing in
            if !pressing {
                stopSeeking()
            }
        }
        .onDisappear {
            holdTimer?.invalidate()
            holdTimer = nil
            isHolding = false
        }
    }

    private func startContinuousSeeking() {
        holdTimer?.invalidate()
        holdTimer = Timer.scheduledTimer(withTimeInterval: 0.15, repeats: true) { _ in
            DispatchQueue.main.async {
                let step: TimeInterval = self.isForward ? 1.5 : -1.5
                let newTime = max(0, min(PlaybackProgress.shared.duration, PlaybackProgress.shared.currentTime + step))
                PlayerViewModel.shared.seek(to: newTime)
            }
        }
    }

    private func stopSeeking() {
        holdTimer?.invalidate()
        holdTimer = nil
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.10) {
            self.isHolding = false
        }
    }
}

// MARK: - Компактная шторка настройки градиента фона в плеере
struct PlayerGradientSettingsSheet: View {
    @ObservedObject private var themeManager = ThemeManager.shared
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        NavigationStack {
            List {
                Section {
                    Toggle("Градиент от обложки", isOn: $themeManager.isPlayerGradientEnabled)

                    if themeManager.isPlayerGradientEnabled {
                        VStack(alignment: .leading, spacing: 8) {
                            HStack {
                                Text("Насыщенность градиента")
                                Spacer()
                                Text("\(Int(round(themeManager.playerGradientIntensity * 100)))%")
                                    .foregroundStyle(.secondary)
                                    .monospacedDigit()
                            }

                            Slider(
                                value: $themeManager.playerGradientIntensity,
                                in: 0.20...1.40,
                                step: 0.05
                            )
                            .tint(themeManager.accentColor)
                        }
                        .padding(.vertical, 4)

                        Toggle("Плавное переливание фона", isOn: $themeManager.isPlayerGradientMotionEnabled)
                    }
                } footer: {
                    Text("Настройки применяются мгновенно и сохраняются автоматически.")
                }
            }
            .navigationTitle("Фон плеера")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button("Готово") { dismiss() }
                }
            }
        }
        .presentationDetents([.height(270), .medium])
    }
}
