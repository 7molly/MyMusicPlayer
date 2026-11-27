import SwiftUI
import UIKit
import Combine
import os

private let playerSignpostLog = OSLog(subsystem: Bundle.main.bundleIdentifier ?? "com.timuraliev.mymusic", category: "PlayerAnimation")

// MARK: - Содержимое вкладок с Equatable-блокировкой лишних обновлений
struct TabsContentContainer: View, Equatable {
    let selectedTab: Int
    let isFrozen: Bool

    static func == (lhs: TabsContentContainer, rhs: TabsContentContainer) -> Bool {
        lhs.selectedTab == rhs.selectedTab && lhs.isFrozen == rhs.isFrozen
    }

    var body: some View {
        ZStack {
            LibraryView()
                .opacity(selectedTab == 0 ? 1 : 0)
                .allowsHitTesting(selectedTab == 0 && !isFrozen)

            AlbumsView()
                .opacity(selectedTab == 1 ? 1 : 0)
                .allowsHitTesting(selectedTab == 1 && !isFrozen)

            VideosView()
                .opacity(selectedTab == 2 ? 1 : 0)
                .allowsHitTesting(selectedTab == 2 && !isFrozen)

            EqualizerView()
                .opacity(selectedTab == 3 ? 1 : 0)
                .allowsHitTesting(selectedTab == 3 && !isFrozen)

            SettingsView()
                .opacity(selectedTab == 4 ? 1 : 0)
                .allowsHitTesting(selectedTab == 4 && !isFrozen)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}

/// Глобальное реактивное состояние выбранной вкладки (обеспечивает мгновенный отклик между разделёнными UIHostingController)
@MainActor
final class NavigationTabState: ObservableObject {
    static let shared = NavigationTabState()
    @Published var selectedTab: Int = 0
    private init() {}
}

/// Корневой SwiftUI-контейнер вкладок внутри UIHostingController (наследует глобальную тему и акцент)
private struct HostedTabsRootView: View {
    @ObservedObject var tabState = NavigationTabState.shared
    @ObservedObject var sheetState = PlayerSheetState.shared
    @ObservedObject var themeManager = ThemeManager.shared

    var body: some View {
        TabsContentContainer(selectedTab: tabState.selectedTab, isFrozen: sheetState.isExpanded || sheetState.isTransitioning)
            .equatable()
            .ignoresSafeArea()
            .preferredColorScheme(themeManager.colorScheme)
            .tint(themeManager.accentColor)
    }
}

private struct HostedMiniPlayerRootView: View {
    @ObservedObject var themeManager = ThemeManager.shared
    var onTap: () -> Void

    var body: some View {
        MiniPlayerView(onTap: onTap)
            .ignoresSafeArea()
            .preferredColorScheme(themeManager.colorScheme)
            .tint(themeManager.accentColor)
    }
}

private struct HostedTabBarRootView: View {
    @ObservedObject var themeManager = ThemeManager.shared

    var body: some View {
        CustomFloatingTabBar()
            .ignoresSafeArea()
            .preferredColorScheme(themeManager.colorScheme)
            .tint(themeManager.accentColor)
    }
}

// MARK: - Прозрачный контейнер, пропускающий касания сквозь пустые области к вкладкам ниже
private final class PassThroughView: UIView {
    override func hitTest(_ point: CGPoint, with event: UIEvent?) -> UIView? {
        let hit = super.hitTest(point, with: event)
        return hit === self ? nil : hit
    }
}

// MARK: - Прокси для CADisplayLink без циклических ссылок
private final class TransitionDisplayLinkProxy {
    weak var target: AppleMusicPlayerHostController?

    init(target: AppleMusicPlayerHostController) {
        self.target = target
    }

    @objc func tick(_ link: CADisplayLink) {
        target?.handleDisplayLinkTick(link)
    }
}

// MARK: - Нативный 60/120 FPS контроллер перехода плеера (архитектура Apple Music)
/// Изолирует анимацию раскрытия/закрытия на уровне UIView/CALayer в Core Animation,
/// полностью исключая перерисовки SwiftUI-деревьев во время жестов и переходов.
final class AppleMusicPlayerHostController: UIViewController, UIGestureRecognizerDelegate {
    // Дочерние UIHostingController'ы (SwiftUI внутри UIKit)
    private lazy var tabsHost = UIHostingController<AnyView>(
        rootView: AnyView(
            HostedTabsRootView()
                .environmentObject(LibraryStore.shared)
                .environmentObject(ThemeManager.shared)
                .environmentObject(PlayerViewModel.shared)
        )
    )

    private lazy var tabBarHost = UIHostingController<AnyView>(
        rootView: AnyView(
            HostedTabBarRootView()
                .environmentObject(ThemeManager.shared)
        )
    )

    private lazy var miniHost = UIHostingController<AnyView>(
        rootView: AnyView(
            HostedMiniPlayerRootView { [weak self] in
                self?.animate(to: 1.0, initialVelocity: 0.0)
            }
            .environmentObject(LibraryStore.shared)
            .environmentObject(ThemeManager.shared)
            .environmentObject(PlayerViewModel.shared)
        )
    )

    private lazy var backdropHost = UIHostingController<AnyView>(
        rootView: AnyView(
            PlayerBackdropHostView()
                .environmentObject(LibraryStore.shared)
                .environmentObject(PlayerViewModel.shared)
        )
    )

    private lazy var miniHeaderHost = UIHostingController<AnyView>(
        rootView: AnyView(
            PlayerMiniHeaderHostView()
                .environmentObject(LibraryStore.shared)
                .environmentObject(PlayerViewModel.shared)
        )
    )

    private lazy var fullControlsHost = UIHostingController<AnyView>(
        rootView: AnyView(
            FullScreenPlayerView(onClose: { [weak self] in
                self?.animate(to: 0.0, initialVelocity: 0.0)
            })
            .environmentObject(LibraryStore.shared)
            .environmentObject(ThemeManager.shared)
            .environmentObject(PlayerViewModel.shared)
        )
    )

    // Слой затемнения библиотеки и прозрачный контейнер дока
    private let dimmingView = UIView()
    private let dockContainerView = PassThroughView()

    // Слой тени карточки (отдельный CALayer со строгим shadowPath — ноль offscreen-масок)
    private let cardShadowView = UIView()

    // Морфирующая карточка плеера
    private let playerCardView = UIView()
    private let miniBackdropEffectView = UIVisualEffectView(effect: UIBlurEffect(style: .systemChromeMaterial))
    private let cardDarkBaseView = UIView()

    // Единая «летящая» обложка с собственной тенью и видео-слоем
    private let artworkShadowView = UIView()
    private let artworkClipView = UIView()
    private let artworkPlaceholderView = UIView()
    private let artworkPlaceholderIcon = UIImageView()
    private let artworkImageView = UIImageView()
    private let videoPlayerView = VideoPlayerLayerUIView(frame: .zero)
    private let animatedCoverView = AnimatedCoverPlayerUIView(frame: .zero)

    // Состояние перехода (0.0 = свёрнут, 1.0 = развёрнут)
    private var currentT: CGFloat = 0.0
    private var targetT: CGFloat = 0.0
    private var startT: CGFloat = 0.0
    private var isAnimating: Bool = false
    private var isDragging: Bool = false
    private var dragStartT: CGFloat = 0.0
    private var lastAppliedLightStatusBar: Bool? = nil

    // Физика пружины CADisplayLink
    private var displayLink: CADisplayLink?
    private var animStartTime: CFTimeInterval = 0.0
    private var isCriticallyDamped: Bool = false
    private var omega: CGFloat = 0.0
    private var omegaD: CGFloat = 0.0
    private var gamma: CGFloat = 0.0
    private var c1: CGFloat = 0.0
    private var c2: CGFloat = 0.0
    private var maxAnimDuration: CGFloat = 0.38

    private var currentLayout: PlayerLayoutCalculator = .standard
    private var cancellables = Set<AnyCancellable>()
    private var currentVideoURL: URL? = nil
    private var isPauseScaleAnimating: Bool = false

    // Распознаватели жестов
    private var playerPanGesture: UIPanGestureRecognizer!
    private var miniPanGesture: UIPanGestureRecognizer!

    init() {
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        displayLink?.invalidate()
    }

    override var preferredStatusBarStyle: UIStatusBarStyle {
        if currentT > 0.5 {
            return .lightContent
        }
        switch ThemeManager.shared.colorSchemeOption {
        case .light:
            return .darkContent
        case .dark:
            return .lightContent
        case .system:
            return traitCollection.userInterfaceStyle == .dark ? .lightContent : .darkContent
        }
    }

    override func viewDidLoad() {
        super.viewDidLoad()
        view.backgroundColor = .black

        setupHierarchy()
        setupGestures()
        bindCoordinator()
        bindViewModels()
        applyProgress(0.0, forceSyncHiddenStates: true)
    }

    override func viewDidLayoutSubviews() {
        super.viewDidLayoutSubviews()
        let updatedLayout = PlayerLayoutCalculator(screenSize: view.bounds.size, safeAreaInsets: view.safeAreaInsets)
        if updatedLayout != currentLayout {
            currentLayout = updatedLayout
            if PlayerSheetState.shared.layout != updatedLayout {
                PlayerSheetState.shared.layout = updatedLayout
            }
        }
        layoutStaticContainers()
        applyProgress(currentT, forceSyncHiddenStates: true)
    }

    // MARK: - Настройка слоёв
    private func setupHierarchy() {
        // 1. Вкладки (Library, Albums, Equalizer, Settings)
        addChildHost(tabsHost, to: view)
        tabsHost.view.clipsToBounds = false

        // 2. Затемнение библиотеки при открытии карточки
        dimmingView.backgroundColor = .black
        dimmingView.alpha = 0.0
        dimmingView.isUserInteractionEnabled = false
        let dimTap = UITapGestureRecognizer(target: self, action: #selector(handleDimmingTap))
        dimmingView.addGestureRecognizer(dimTap)
        view.addSubview(dimmingView)

        // 3. Нижний док (TabBar + MiniPlayer)
        dockContainerView.backgroundColor = .clear
        view.addSubview(dockContainerView)
        addChildHost(tabBarHost, to: dockContainerView, clearBackground: true)
        addChildHost(miniHost, to: dockContainerView, clearBackground: true)

        // 4. Тень карточки плеера (без offscreen-маски благодаря явному shadowPath)
        cardShadowView.backgroundColor = .clear
        cardShadowView.isUserInteractionEnabled = false
        cardShadowView.layer.shadowColor = UIColor.black.cgColor
        cardShadowView.layer.shadowRadius = 14.0
        cardShadowView.layer.shadowOffset = CGSize(width: 0, height: 6)
        cardShadowView.layer.shadowOpacity = 0.0
        cardShadowView.isHidden = true
        view.addSubview(cardShadowView)

        // 5. Карточка полноэкранного плеера
        playerCardView.backgroundColor = .clear
        playerCardView.clipsToBounds = true
        playerCardView.layer.cornerCurve = .continuous
        playerCardView.isHidden = true
        view.addSubview(playerCardView)

        // 5a. Стеклянная подложка старта (идентична MiniPlayer)
        miniBackdropEffectView.isUserInteractionEnabled = false
        playerCardView.addSubview(miniBackdropEffectView)

        // 5b. Тёмная непрозрачная база под размытый фон
        cardDarkBaseView.backgroundColor = UIColor(red: 0.11, green: 0.11, blue: 0.13, alpha: 1.0)
        cardDarkBaseView.isUserInteractionEnabled = false
        playerCardView.addSubview(cardDarkBaseView)

        // 5c. Размытый динамический фон обложки
        addChildHost(backdropHost, to: playerCardView, clearBackground: true)
        backdropHost.view.isUserInteractionEnabled = false

        // 5d. Строка заголовка мини-плеера (гаснет в первые 28% хода)
        addChildHost(miniHeaderHost, to: playerCardView, clearBackground: true)
        miniHeaderHost.view.isUserInteractionEnabled = false

        // 5e. Элементы управления полноэкранного плеера
        addChildHost(fullControlsHost, to: playerCardView, clearBackground: true)

        // 5f. Единая «летящая» обложка с тенью (не создаёт чёрных квадратов при паузе)
        artworkShadowView.backgroundColor = .clear
        artworkShadowView.isUserInteractionEnabled = false
        artworkShadowView.layer.shadowColor = UIColor.black.cgColor
        artworkShadowView.layer.shadowRadius = 14.0
        artworkShadowView.layer.shadowOffset = CGSize(width: 0, height: 7)
        artworkShadowView.layer.shadowOpacity = 0.18
        playerCardView.addSubview(artworkShadowView)

        artworkClipView.clipsToBounds = true
        artworkClipView.layer.cornerCurve = .continuous
        artworkClipView.backgroundColor = .clear
        artworkShadowView.addSubview(artworkClipView)

        artworkPlaceholderView.backgroundColor = UIColor(white: 0.18, alpha: 1.0)
        artworkClipView.addSubview(artworkPlaceholderView)

        let noteConfig = UIImage.SymbolConfiguration(weight: .semibold)
        artworkPlaceholderIcon.image = UIImage(systemName: "music.note", withConfiguration: noteConfig)
        artworkPlaceholderIcon.tintColor = UIColor.white.withAlphaComponent(0.60)
        artworkPlaceholderIcon.contentMode = .scaleAspectFit
        artworkPlaceholderView.addSubview(artworkPlaceholderIcon)

        artworkImageView.contentMode = .scaleAspectFill
        artworkImageView.clipsToBounds = true
        artworkClipView.addSubview(artworkImageView)

        videoPlayerView.isHidden = true
        videoPlayerView.alpha = 0.0
        videoPlayerView.isUserInteractionEnabled = false
        artworkClipView.addSubview(videoPlayerView)

        animatedCoverView.isHidden = true
        animatedCoverView.alpha = 0.0
        animatedCoverView.isUserInteractionEnabled = false
        artworkClipView.addSubview(animatedCoverView)
    }

    private func addChildHost<Content: View>(_ host: UIHostingController<Content>, to parentView: UIView, clearBackground: Bool = false) {
        addChild(host)
        if clearBackground {
            host.view.backgroundColor = .clear
        }
        host.view.translatesAutoresizingMaskIntoConstraints = true
        parentView.addSubview(host.view)
        host.didMove(toParent: self)
    }

    private func layoutStaticContainers() {
        let bounds = view.bounds
        let layout = currentLayout

        tabsHost.view.bounds = bounds
        tabsHost.view.center = CGPoint(x: bounds.midX, y: bounds.midY)
        dimmingView.frame = bounds
        dockContainerView.frame = bounds

        tabBarHost.view.frame = layout.tabBarRect
        miniHost.view.frame = layout.miniPlayerRect

        backdropHost.view.frame = CGRect(x: 0, y: 0, width: layout.screenW, height: layout.screenH)
        fullControlsHost.view.bounds = CGRect(x: 0, y: 0, width: layout.screenW, height: layout.screenH)
    }

    // MARK: - Жесты и их приоритеты
    private func setupGestures() {
        playerPanGesture = UIPanGestureRecognizer(target: self, action: #selector(handlePlayerPan(_:)))
        playerPanGesture.delegate = self
        playerPanGesture.maximumNumberOfTouches = 1
        playerPanGesture.cancelsTouchesInView = true
        playerCardView.addGestureRecognizer(playerPanGesture)

        // Позволяет поймать или переоткрыть карточку тапом во время закрытия
        let catchTap = UITapGestureRecognizer(target: self, action: #selector(handleCardCatchTap))
        catchTap.delegate = self
        playerCardView.addGestureRecognizer(catchTap)

        miniPanGesture = UIPanGestureRecognizer(target: self, action: #selector(handleMiniPan(_:)))
        miniPanGesture.delegate = self
        miniPanGesture.maximumNumberOfTouches = 1
        miniPanGesture.cancelsTouchesInView = true
        view.addGestureRecognizer(miniPanGesture)
    }

    func gestureRecognizerShouldBegin(_ gestureRecognizer: UIGestureRecognizer) -> Bool {
        guard PlayerViewModel.shared.currentTrack != nil else { return false }

        if gestureRecognizer === playerPanGesture {
            guard !PlayerSheetState.shared.isSliderInteracting else { return false }
            let vel = playerPanGesture.velocity(in: playerCardView)
            guard abs(vel.y) > abs(vel.x) * 1.15 else { return false }
            if currentT > 0.92 {
                return vel.y > 0.0
            }
            return currentT > 0.03
        }

        if gestureRecognizer === miniPanGesture {
            guard currentT < 0.08 else { return false }
            let loc = miniPanGesture.location(in: view)
            let mini = currentLayout.miniPlayerRect
            let hitRect = CGRect(x: mini.minX - 6.0, y: mini.minY - 8.0, width: mini.width + 12.0, height: mini.height + 8.0)
            guard hitRect.contains(loc) else { return false }
            let vel = miniPanGesture.velocity(in: view)
            return vel.y < 0.0 && abs(vel.y) > abs(vel.x) * 1.15
        }

        // Catch tap активен только если карточка закрывается и находится в нижней части
        return isAnimating && targetT < 0.5 && currentT > 0.02
    }

    @objc private func handleDimmingTap() {
        guard currentT > 0.1 else { return }
        animate(to: 0.0, initialVelocity: 0.0)
    }

    @objc private func handleCardCatchTap() {
        guard isAnimating && targetT < 0.5 else { return }
        animate(to: 1.0, initialVelocity: 0.0)
    }

    @objc private func handlePlayerPan(_ gesture: UIPanGestureRecognizer) {
        let cardTravel = max(1.0, currentLayout.miniPlayerRect.minY)
        switch gesture.state {
        case .began:
            stopDisplayLink()
            isDragging = true
            isAnimating = false
            isPauseScaleAnimating = false
            dragStartT = currentT
            PlayerSheetState.shared.updateTransitionState(expanded: false, transitioning: true)
            updateAnimatedCoverState()
            updateVideoLayerState()

        case .changed:
            let translationY = gesture.translation(in: view).y
            let deltaT = -translationY / cardTravel
            let rawT = dragStartT + deltaT
            // Лёгкий rubber-band при попытке тянуть вверх из открытого состояния
            let mappedT: CGFloat = rawT > 1.0 ? (1.0 + (rawT - 1.0) * 0.10) : max(0.0, rawT)
            applyProgress(mappedT)

        case .ended:
            isDragging = false
            let velY = gesture.velocity(in: view).y
            let normalizedV0 = clamp(-velY / cardTravel, -5.5, 5.5)
            let clampedCurrent = clamp(currentT)
            currentT = clampedCurrent

            let projectedT = clampedCurrent + normalizedV0 * 0.16
            let shouldClose = (normalizedV0 < -0.75) || (clampedCurrent < 0.72 && normalizedV0 <= 0.15) || (projectedT < 0.45)
            animate(to: shouldClose ? 0.0 : 1.0, initialVelocity: normalizedV0)

        case .cancelled, .failed:
            isDragging = false
            currentT = clamp(currentT)
            settleIfNeeded()

        default:
            break
        }
    }

    @objc private func handleMiniPan(_ gesture: UIPanGestureRecognizer) {
        let cardTravel = max(1.0, currentLayout.miniPlayerRect.minY)
        switch gesture.state {
        case .began:
            stopDisplayLink()
            isDragging = true
            isAnimating = false
            isPauseScaleAnimating = false
            dragStartT = clamp(currentT)
            PlayerSheetState.shared.updateTransitionState(expanded: false, transitioning: true)
            updateAnimatedCoverState()
            updateVideoLayerState()
            applyProgress(dragStartT)

        case .changed:
            let translationY = gesture.translation(in: view).y
            let deltaT = -translationY / cardTravel
            let rawT = dragStartT + deltaT
            let mappedT: CGFloat = rawT > 1.0 ? (1.0 + (rawT - 1.0) * 0.10) : max(0.0, rawT)
            applyProgress(mappedT)

        case .ended:
            isDragging = false
            let velY = gesture.velocity(in: view).y
            let normalizedV0 = clamp(-velY / cardTravel, -5.5, 5.5)
            let clampedCurrent = clamp(currentT)
            currentT = clampedCurrent

            let projectedT = clampedCurrent + normalizedV0 * 0.16
            let shouldOpen = (normalizedV0 > 0.65) || (clampedCurrent > 0.25 && normalizedV0 >= -0.15) || (projectedT > 0.45)
            animate(to: shouldOpen ? 1.0 : 0.0, initialVelocity: normalizedV0)

        case .cancelled, .failed:
            isDragging = false
            currentT = clamp(currentT)
            settleIfNeeded()

        default:
            break
        }
    }

    // MARK: - Связывание с координаторами
    private func bindCoordinator() {
        let coordinator = PlayerSheetState.shared
        coordinator.onAnimateRequest = { [weak self] target, velocity in
            self?.animate(to: target, initialVelocity: velocity)
        }
        coordinator.onSettleRequest = { [weak self] in
            self?.settleIfNeeded()
        }
    }

    private func bindViewModels() {
        let playerVM = PlayerViewModel.shared

        playerVM.$currentTrack
            .receive(on: DispatchQueue.main)
            .sink { [weak self] track in
                guard let self = self else { return }
                if track == nil {
                    if self.currentT > 0.01 {
                        self.animate(to: 0.0, initialVelocity: 0.0)
                    } else {
                        self.stopDisplayLink()
                        self.isAnimating = false
                        self.isDragging = false
                        self.applyProgress(0.0, forceSyncHiddenStates: true)
                        PlayerSheetState.shared.updateTransitionState(expanded: false, transitioning: false)
                    }
                } else {
                    self.applyProgress(self.currentT, forceSyncHiddenStates: true)
                }
                self.updateAnimatedCoverState()
                self.updateVideoLayerState()
            }
            .store(in: &cancellables)

        VideoPlaybackCoordinator.shared.$player
            .combineLatest(
                VideoPlaybackCoordinator.shared.$isFullScreenPresented,
                VideoPlaybackCoordinator.shared.$isAppInBackground
            )
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _, _, _ in
                self?.updateVideoLayerState()
            }
            .store(in: &cancellables)

        playerVM.$currentArtworkImage
            .receive(on: DispatchQueue.main)
            .sink { [weak self] image in
                self?.updateArtworkImage(image)
            }
            .store(in: &cancellables)

        playerVM.$isPlaying
            .receive(on: DispatchQueue.main)
            .sink { [weak self] isPlaying in
                self?.handlePlayPauseChanged(isPlaying: isPlaying)
            }
            .store(in: &cancellables)

        playerVM.$showFullScreenPlayer
            .receive(on: DispatchQueue.main)
            .sink { [weak self] show in
                guard let self = self, !self.isAnimating, !self.isDragging else { return }
                if show && self.currentT < 0.99 {
                    self.animate(to: 1.0, initialVelocity: 0.0)
                } else if !show && self.currentT > 0.01 {
                    self.animate(to: 0.0, initialVelocity: 0.0)
                }
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .sink { [weak self] _ in
                self?.settleIfNeeded()
                AnimatedCoverPlaybackCoordinator.shared.stopAndRelease()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                // Отцепляем слой при уходе в фон, чтобы iOS продолжала воспроизводить звук видео без паузы
                self?.videoPlayerView.attachPlayer(nil)
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in
                self?.updateVideoLayerState()
                self?.updateAnimatedCoverState()
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                guard let self = self else { return }
                self.updateVideoLayerState()
                self.updateAnimatedCoverState()
                self.applyProgress(self.currentT, forceSyncHiddenStates: true)
            }
            .store(in: &cancellables)

        ThemeManager.shared.$colorSchemeOption
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                self?.setNeedsStatusBarAppearanceUpdate()
            }
            .store(in: &cancellables)
    }

    // MARK: - Аналитическая физика пружины CADisplayLink
    func animate(to target: CGFloat, initialVelocity: CGFloat? = nil) {
        let clampedTarget = clamp(target)
        guard PlayerViewModel.shared.currentTrack != nil || clampedTarget == 0.0 else { return }

        if isAnimating && abs(clampedTarget - targetT) < 0.001 {
            return
        }

        if abs(currentT - clampedTarget) < 0.001 && !isAnimating {
            finishAnimation(at: clampedTarget)
            return
        }

        stopDisplayLink()
        isPauseScaleAnimating = false

        let v0 = clamp(initialVelocity ?? 0.0, -5.5, 5.5)
        self.startT = clamp(self.currentT)
        self.targetT = clampedTarget
        self.animStartTime = CACurrentMediaTime()
        self.isAnimating = true

        PlayerSheetState.shared.updateTransitionState(expanded: false, transitioning: true)
        updateAnimatedCoverState()
        updateVideoLayerState()

        let isClosing = clampedTarget < 0.5
        if isClosing {
            // Критически демпфированная пружина (ζ = 1, 0.32 с): плавно и без отскока возвращается в мини-плеер
            self.isCriticallyDamped = true
            let response: CGFloat = 0.32
            let w = (2.0 * CGFloat.pi) / response
            self.omega = w
            self.maxAnimDuration = 0.44
            self.c1 = self.startT - clampedTarget
            self.c2 = v0 + w * self.c1
            os_signpost(.begin, log: playerSignpostLog, name: "PlayerClose")
        } else {
            // Быстрая отзывчивая пружина Apple Music (response 0.34, damping 0.88)
            self.isCriticallyDamped = false
            let response: CGFloat = 0.34
            let damping: CGFloat = 0.88
            self.maxAnimDuration = 0.42
            let wn = (2.0 * CGFloat.pi) / response
            self.omegaD = wn * sqrt(max(0.001, 1.0 - damping * damping))
            self.gamma = damping * wn
            self.c1 = self.startT - clampedTarget
            self.c2 = (v0 + self.gamma * self.c1) / self.omegaD
            os_signpost(.begin, log: playerSignpostLog, name: "PlayerOpen")
        }

        let proxy = TransitionDisplayLinkProxy(target: self)
        let link = CADisplayLink(target: proxy, selector: #selector(TransitionDisplayLinkProxy.tick(_:)))
        if #available(iOS 15.0, *) {
            link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        }
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    func handleDisplayLinkTick(_ link: CADisplayLink) {
        let now = CACurrentMediaTime()
        let elapsed = CGFloat(now - animStartTime)
        if elapsed < 0 { return }

        let currentX: CGFloat
        let velocity: CGFloat

        if isCriticallyDamped {
            let decay = exp(-omega * elapsed)
            let term = c1 + c2 * elapsed
            currentX = targetT + term * decay
            velocity = (c2 - omega * term) * decay
        } else {
            let decay = exp(-gamma * elapsed)
            let cosVal = cos(omegaD * elapsed)
            let sinVal = sin(omegaD * elapsed)
            let oscillation = c1 * cosVal + c2 * sinVal
            currentX = targetT + decay * oscillation
            let vOsc = -omegaD * c1 * sinVal + omegaD * c2 * cosVal
            velocity = -gamma * decay * oscillation + decay * vOsc
        }

        let hitBottomFloor = isCriticallyDamped && currentX <= 0.0015 && velocity <= 0.0
        let settled = (abs(currentX - targetT) < 0.0015 && abs(velocity) < 0.04) || elapsed >= maxAnimDuration || hitBottomFloor

        if settled {
            finishAnimation(at: targetT)
        } else {
            applyProgress(isCriticallyDamped ? max(0.0, currentX) : currentX)
        }
    }

    private func finishAnimation(at finalTarget: CGFloat) {
        stopDisplayLink()
        isAnimating = false
        isDragging = false
        targetT = finalTarget
        applyProgress(finalTarget, forceSyncHiddenStates: true)

        if finalTarget > 0.5 {
            os_signpost(.end, log: playerSignpostLog, name: "PlayerOpen")
        } else {
            os_signpost(.end, log: playerSignpostLog, name: "PlayerClose")
        }

        PlayerSheetState.shared.updateTransitionState(expanded: finalTarget > 0.5, transitioning: false)
        updateAnimatedCoverState()
        updateVideoLayerState()
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    func settleIfNeeded() {
        guard !isAnimating else { return }
        if currentT <= 0.005 {
            finishAnimation(at: 0.0)
        } else if currentT >= 0.995 {
            finishAnimation(at: 1.0)
        } else {
            animate(to: currentT > 0.5 ? 1.0 : 0.0, initialVelocity: 0.0)
        }
    }

    // MARK: - Покадровое применение геометрии исключительно на уровне Core Animation (0 перерисовок SwiftUI)
    private func applyProgress(_ rawT: CGFloat, forceSyncHiddenStates: Bool = false) {
        self.currentT = rawT
        let t = clamp(rawT)
        let rubberOver = max(0.0, rawT - 1.0)
        let layout = currentLayout
        let hasTrack = PlayerViewModel.shared.currentTrack != nil

        let isCardActive = hasTrack && (t > 0.0005 || isAnimating || isDragging)

        if forceSyncHiddenStates || miniHost.view.isHidden != (!hasTrack || isCardActive) {
            miniHost.view.isHidden = !hasTrack || isCardActive
        }

        if forceSyncHiddenStates || playerCardView.isHidden == isCardActive {
            playerCardView.isHidden = !isCardActive
            cardShadowView.isHidden = !isCardActive
        }

        // 1. Фон библиотеки + плавный push-back + затемнение
        let bgT = t
        let bgScale = lerp(1.0, 0.94, bgT)
        tabsHost.view.transform = bgT > 0.0005 ? CGAffineTransform(scaleX: bgScale, y: bgScale) : .identity
        tabsHost.view.layer.cornerCurve = .continuous
        tabsHost.view.layer.cornerRadius = bgT > 0.0005 ? lerp(0.0, layout.hasNotch ? 38.0 : 16.0, bgT) : 0.0
        tabsHost.view.layer.masksToBounds = bgT > 0.0005

        dimmingView.alpha = 0.45 * bgT
        dimmingView.isUserInteractionEnabled = (t > 0.15 && (!isAnimating || targetT < 0.5))

        // 2. Плавное исчезновение TabBar без рывков
        tabBarHost.view.alpha = 1.0 - smoothstep(0.0, 0.25, t)
        dockContainerView.isUserInteractionEnabled = (t < 0.05 && !isAnimating && !isDragging)

        // 3. Морфинг геометрии карточки от мини-плеера до полного экрана
        let miniFrame = layout.miniPlayerRect
        let fullFrame = CGRect(x: 0.0, y: 0.0, width: layout.screenW, height: layout.screenH)
        var cardFrame = lerpRect(miniFrame, fullFrame, t)
        if rubberOver > 0 {
            cardFrame.origin.y -= rubberOver * 60.0
        }

        let cardRadius = calculateCardCornerRadius(t: t, hasNotch: layout.hasNotch)

        playerCardView.frame = cardFrame
        playerCardView.layer.cornerRadius = cardRadius

        cardShadowView.frame = cardFrame
        cardShadowView.layer.shadowOpacity = isCardActive ? Float(lerp(0.0, 0.34, clamp(t * 2.5))) : 0.0
        if isCardActive {
            cardShadowView.layer.shadowPath = UIBezierPath(
                roundedRect: cardShadowView.bounds,
                cornerRadius: cardRadius
            ).cgPath
        }

        // 4. Слои внутри карточки (чистая интерполяция alpha / frame)
        let miniAlpha = clamp((0.28 - t) / 0.28)
        miniBackdropEffectView.frame = playerCardView.bounds
        miniBackdropEffectView.alpha = miniAlpha
        miniBackdropEffectView.isHidden = miniAlpha <= 0.005

        cardDarkBaseView.frame = playerCardView.bounds
        cardDarkBaseView.alpha = clamp(t / 0.22)

        backdropHost.view.alpha = clamp((t - 0.04) / 0.30)

        // Мини-заголовок удерживается на горизонтальной X-координате мини-плеера без скачков
        miniHeaderHost.view.frame = CGRect(
            x: miniFrame.minX - cardFrame.minX,
            y: 0.0,
            width: miniFrame.width,
            height: miniFrame.height
        )
        miniHeaderHost.view.alpha = miniAlpha
        miniHeaderHost.view.isHidden = miniAlpha <= 0.005

        // Полноэкранные контролы: центрированы по карточке с мягким проявлением и масштабом
        let controlsAlpha = clamp((t - 0.48) / 0.38)
        let controlsScale = lerp(0.95, 1.0, smoothstep(0.45, 1.0, t))
        fullControlsHost.view.center = CGPoint(x: cardFrame.width / 2.0, y: layout.screenH / 2.0)
        fullControlsHost.view.transform = CGAffineTransform(scaleX: controlsScale, y: controlsScale)
        fullControlsHost.view.alpha = controlsAlpha
        fullControlsHost.view.isHidden = controlsAlpha <= 0.005
        fullControlsHost.view.isUserInteractionEnabled = (t > 0.72)

        // 5. Единая «летящая» обложка (синхронизирована с карточкой без дрейфа и дублей)
        let miniArtScreen = layout.miniArtworkScreenFrame
        let fullArtScreen = layout.fullArtworkScreenFrame
        let artScreen = lerpRect(miniArtScreen, fullArtScreen, t)
        let artLocalFrame = CGRect(
            x: artScreen.minX - cardFrame.minX,
            y: artScreen.minY - cardFrame.minY,
            width: artScreen.width,
            height: artScreen.height
        )
        let artCornerRadius = lerp(6.0, 12.0, t)

        artworkShadowView.bounds = CGRect(origin: .zero, size: artLocalFrame.size)
        artworkShadowView.center = CGPoint(x: artLocalFrame.midX, y: artLocalFrame.midY)

        if !isPauseScaleAnimating {
            let isPaused = !PlayerViewModel.shared.isPlaying && (PlayerViewModel.shared.currentTrack?.isVideo != true)
            let pauseScale: CGFloat = isPaused ? lerp(1.0, 0.86, clamp((t - 0.85) / 0.13)) : 1.0
            artworkShadowView.transform = CGAffineTransform(scaleX: pauseScale, y: pauseScale)
        }

        artworkShadowView.layer.shadowOpacity = Float(lerp(0.14, 0.34, t))
        artworkShadowView.layer.shadowPath = UIBezierPath(
            roundedRect: artworkShadowView.bounds,
            cornerRadius: artCornerRadius
        ).cgPath

        artworkClipView.frame = artworkShadowView.bounds
        artworkClipView.layer.cornerRadius = artCornerRadius
        artworkPlaceholderView.frame = artworkClipView.bounds
        let iconSide = artworkClipView.bounds.width * 0.38
        artworkPlaceholderIcon.frame = CGRect(
            x: (artworkClipView.bounds.width - iconSide) / 2.0,
            y: (artworkClipView.bounds.height - iconSide) / 2.0,
            width: iconSide,
            height: iconSide
        )
        artworkImageView.frame = artworkClipView.bounds
        videoPlayerView.frame = artworkClipView.bounds
        animatedCoverView.frame = artworkClipView.bounds

        // 6. Системный Status Bar обновляется только при пересечении 0.5
        let wantsLightStatusBar = (t > 0.5)
        if lastAppliedLightStatusBar != wantsLightStatusBar {
            lastAppliedLightStatusBar = wantsLightStatusBar
            setNeedsStatusBarAppearanceUpdate()
        }
    }

    // MARK: - Управление обложкой, паузой и видеообложкой
    private func updateArtworkImage(_ image: UIImage?) {
        artworkImageView.image = image
        let hasImage = (image != nil)
        artworkImageView.isHidden = !hasImage
        artworkPlaceholderView.isHidden = hasImage
    }

    private func handlePlayPauseChanged(isPlaying: Bool) {
        if currentT > 0.94 && !isAnimating && !isDragging {
            if PlayerViewModel.shared.currentTrack?.isVideo == true {
                self.artworkShadowView.transform = .identity
            } else {
                isPauseScaleAnimating = true
                let targetScale: CGFloat = isPlaying ? 1.0 : 0.86
                UIView.animate(
                    withDuration: 0.42,
                    delay: 0.0,
                    usingSpringWithDamping: 0.82,
                    initialSpringVelocity: 0.0,
                    options: [.allowUserInteraction, .beginFromCurrentState]
                ) {
                    self.artworkShadowView.transform = CGAffineTransform(scaleX: targetScale, y: targetScale)
                } completion: { _ in
                    self.isPauseScaleAnimating = false
                }
            }
        }
        updateAnimatedCoverVideoPlayback(isPlaying: isPlaying)
    }

    private func updateVideoLayerState() {
        let coordinator = VideoPlaybackCoordinator.shared
        let isVideoTrack = PlayerViewModel.shared.currentTrack?.isVideo == true
        let isCardActive = currentT > 0.0005 || isAnimating || isDragging
        if isVideoTrack,
           isCardActive,
           let player = coordinator.player,
           !coordinator.isAppInBackground,
           !coordinator.isFullScreenPresented {
            videoPlayerView.attachPlayer(player)
            if videoPlayerView.isHidden {
                videoPlayerView.isHidden = false
                videoPlayerView.alpha = 1.0
            }
        } else if !videoPlayerView.isHidden || videoPlayerView.playerLayer.player != nil {
            videoPlayerView.attachPlayer(nil)
            videoPlayerView.alpha = 0.0
            videoPlayerView.isHidden = true
        }
    }

    private func updateAnimatedCoverState() {
        let playerVM = PlayerViewModel.shared
        let canShow = currentT >= 0.99 &&
                      !isAnimating &&
                      !isDragging &&
                      AnimatedCoverManager.shared.canPlayAnimation &&
                      playerVM.currentTrack != nil &&
                      playerVM.currentTrack?.isVideo != true
        let url = canShow ? playerVM.currentTrack?.resolvedAnimatedCoverURL(in: LibraryStore.shared) : nil

        if let url = url {
            if currentVideoURL != url || animatedCoverView.isHidden {
                currentVideoURL = url
                AnimatedCoverPlaybackCoordinator.shared.play(url: url)
                if !playerVM.isPlaying {
                    AnimatedCoverPlaybackCoordinator.shared.pause()
                }
                animatedCoverView.playerLayer.player = AnimatedCoverPlaybackCoordinator.shared.player
                animatedCoverView.isHidden = false
                UIView.animate(withDuration: 0.20) {
                    self.animatedCoverView.alpha = 1.0
                }
            }
        } else if !animatedCoverView.isHidden || currentVideoURL != nil {
            currentVideoURL = nil
            AnimatedCoverPlaybackCoordinator.shared.stopAndRelease()
            animatedCoverView.playerLayer.player = nil
            animatedCoverView.alpha = 0.0
            animatedCoverView.isHidden = true
        }
    }

    private func updateAnimatedCoverVideoPlayback(isPlaying: Bool) {
        guard !animatedCoverView.isHidden, let url = currentVideoURL else { return }
        if isPlaying {
            AnimatedCoverPlaybackCoordinator.shared.play(url: url)
        } else {
            AnimatedCoverPlaybackCoordinator.shared.pause()
        }
    }
}

// MARK: - SwiftUI обёртка над нативным контейнером
struct AppleMusicContainerRepresentable: UIViewControllerRepresentable {
    func makeUIViewController(context: Context) -> AppleMusicPlayerHostController {
        AppleMusicPlayerHostController()
    }

    func updateUIViewController(_ uiViewController: AppleMusicPlayerHostController, context: Context) {}
}

/// Главный экран приложения с 4 вкладками, плавающим TabBar и нативным переходом плеера
struct MainTabView: View {
    @ObservedObject private var themeManager = ThemeManager.shared

    var body: some View {
        AppleMusicContainerRepresentable()
            .ignoresSafeArea()
            .preferredColorScheme(themeManager.colorScheme)
            .tint(themeManager.accentColor)
    }
}

/// Фирменная плавающая нижняя панель («Нижняя панелька») с плавным перелистыванием свайпом
struct CustomFloatingTabBar: View {
    @ObservedObject private var tabState = NavigationTabState.shared
    @ObservedObject private var themeManager = ThemeManager.shared

    @GestureState private var isDragging: Bool = false
    @State private var dragX: CGFloat = 0
    @State private var didPrepareFeedback: Bool = false
    private let feedback = UISelectionFeedbackGenerator()

    private let tabs: [(icon: String, title: String)] = [
        ("music.note.house.fill", "Медиатека"),
        ("square.stack.fill", "Альбомы"),
        ("play.rectangle.fill", "Видео"),
        ("slider.vertical.3", "Эквалайзер"),
        ("gearshape.fill", "Настройки")
    ]

    var body: some View {
        GeometryReader { geo in
            let width = max(1.0, geo.size.width)
            let segmentW = max(1.0, (width - 12.0) / CGFloat(tabs.count))
            let minCenterX = 6.0 + segmentW / 2.0
            let maxCenterX = width - 6.0 - segmentW / 2.0
            let idleCenterX = 6.0 + (CGFloat(tabState.selectedTab) + 0.5) * segmentW
            let bubbleCenterX = isDragging ? min(max(dragX, minCenterX), maxCenterX) : idleCenterX

            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.11))
                    .frame(width: segmentW, height: 48)
                    .scaleEffect(isDragging ? 1.06 : 1.0)
                    .position(x: bubbleCenterX, y: 28)
                    .animation(isDragging ? nil : .spring(response: 0.28, dampingFraction: 0.82), value: bubbleCenterX)
                    .animation(.spring(response: 0.28, dampingFraction: 0.82), value: isDragging)

                HStack(spacing: 0) {
                    ForEach(0..<tabs.count, id: \.self) { index in
                        let tab = tabs[index]
                        let isSelected = tabState.selectedTab == index

                        VStack(spacing: 3) {
                            Image(systemName: tab.icon)
                                .font(.system(size: 19, weight: isSelected ? .bold : .medium))
                            Text(tab.title)
                                .font(.system(size: 10, weight: isSelected ? .bold : .medium))
                                .lineLimit(1)
                                .minimumScaleFactor(0.75)
                        }
                        .foregroundStyle(isSelected ? themeManager.accentColor : Color.secondary)
                        .frame(maxWidth: .infinity)
                        .frame(height: 48)
                        .contentShape(Rectangle())
                        .accessibilityLabel(tab.title)
                        .accessibilityAddTraits(.isButton)
                        .accessibilityAction {
                            tabState.selectedTab = index
                        }
                    }
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 4)
            }
            .frame(width: width, height: 56)
            .contentShape(Rectangle())
            .highPriorityGesture(
                DragGesture(minimumDistance: 0)
                    .updating($isDragging) { _, state, _ in
                        state = true
                    }
                    .onChanged { gesture in
                        if !didPrepareFeedback {
                            didPrepareFeedback = true
                            feedback.prepare()
                        }
                        dragX = gesture.location.x
                        let rawIdx = Int(floor((gesture.location.x - 6.0) / segmentW))
                        let clampedIdx = min(max(rawIdx, 0), tabs.count - 1)
                        if clampedIdx != tabState.selectedTab {
                            tabState.selectedTab = clampedIdx
                            feedback.selectionChanged()
                        }
                    }
                    .onEnded { gesture in
                        didPrepareFeedback = false
                        let rawIdx = Int(floor((gesture.location.x - 6.0) / segmentW))
                        let clampedIdx = min(max(rawIdx, 0), tabs.count - 1)
                        if clampedIdx != tabState.selectedTab {
                            tabState.selectedTab = clampedIdx
                            feedback.selectionChanged()
                        }
                    }
            )
            .onChange(of: isDragging) { dragging in
                if !dragging {
                    didPrepareFeedback = false
                }
            }
        }
        .frame(height: 56)
        .background(
            NativeMaterialSurface(style: .systemChromeMaterial)
                .clipShape(Capsule())
                .overlay(
                    Capsule()
                        .strokeBorder(Color.primary.opacity(0.12), lineWidth: 0.5)
                )
        )
        .shadow(color: .black.opacity(0.30), radius: 14, x: 0, y: 6)
    }
}
