import Foundation
import AVFoundation
import AVKit
import UIKit
import SwiftUI
import Combine
import os

/// Координатор воспроизведения видеофайлов (единый AVPlayer для мини-плеера, полноэкранного плеера и AVPlayerViewController).
/// Обеспечивает идеальную синхронизацию звука и картинки без дублирования слоёв.
@MainActor
final class VideoPlaybackCoordinator: NSObject, ObservableObject {
    static let shared = VideoPlaybackCoordinator()

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.timuraliev.mymusic", category: "VideoPlayback")

    @Published private(set) var player: AVPlayer? = nil
    @Published private(set) var currentURL: URL? = nil
    @Published private(set) var hasActiveVideo: Bool = false
    @Published private(set) var isAppInBackground: Bool = false
    @Published var isFullScreenPresented: Bool = false {
        didSet {
            guard oldValue != isFullScreenPresented else { return }
            updateSupportedInterfaceOrientations()
        }
    }

    var onPlaybackEnded: (() -> Void)?
    var onPlayingStateChanged: ((Bool) -> Void)?
    var onDurationUpdated: ((TimeInterval) -> Void)?

    private var timeObserverToken: Any?
    private var endObserver: NSObjectProtocol?
    private var rateStatusObservation: NSKeyValueObservation?
    private var itemDurationObservation: NSKeyValueObservation?
    private var targetPlaybackRate: Float = 1.0
    private var targetVolume: Float = 1.0
    private var lifecycleCancellables = Set<AnyCancellable>()

    private override init() {
        super.init()
        self.isAppInBackground = UIApplication.shared.applicationState == .background

        NotificationCenter.default.addObserver(
            forName: UIApplication.didEnterBackgroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isAppInBackground = true
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.willEnterForegroundNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isAppInBackground = false
            }
        }

        NotificationCenter.default.addObserver(
            forName: UIApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.isAppInBackground = false
            }
        }

        NotificationCenter.default.addObserver(
            forName: AVAudioSession.mediaServicesWereResetNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.recoverAfterMediaServicesReset()
            }
        }
    }

    private func recoverAfterMediaServicesReset() {
        guard hasActiveVideo, let url = currentURL else { return }
        let savedTime = PlaybackProgress.shared.currentTime
        let shouldAutoPlay = (player?.rate ?? 0) > 0
        stopAndRelease()
        prepare(url: url, startPosition: savedTime, autoPlay: shouldAutoPlay, rate: targetPlaybackRate, volume: targetVolume)
    }

    func prepare(
        url: URL,
        startPosition: TimeInterval = 0.0,
        autoPlay: Bool = true,
        rate: Float = 1.0,
        volume: Float = 1.0
    ) {
        if autoPlay {
            configureVideoAudioSession()
        }

        self.targetPlaybackRate = max(0.25, min(rate, 2.0))
        self.targetVolume = volume

        let avPlayer: AVPlayer
        if let existing = self.player {
            clearItemObservers()
            avPlayer = existing
        } else {
            avPlayer = AVPlayer()
            avPlayer.allowsExternalPlayback = true
            avPlayer.audiovisualBackgroundPlaybackPolicy = .continuesIfPossible
            self.player = avPlayer
            attachPlayerObservers(to: avPlayer)
        }

        let item = AVPlayerItem(url: url)
        self.currentURL = url
        self.hasActiveVideo = true
        avPlayer.volume = targetVolume
        avPlayer.replaceCurrentItem(with: item)

        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self = self, self.hasActiveVideo else { return }
                self.logger.info("[VideoPlayback] Видео завершено -> переход к следующему")
                self.onPlaybackEnded?()
            }
        }

        itemDurationObservation = item.observe(\.duration, options: [.new]) { [weak self] playerItem, _ in
            let secs = playerItem.duration.seconds
            guard secs.isFinite && secs > 0 else { return }
            Task { @MainActor [weak self] in
                guard let self = self, self.hasActiveVideo else { return }
                PlaybackProgress.shared.duration = secs
                self.onDurationUpdated?(secs)
            }
        }

        if startPosition > 0.05 {
            let cmTime = CMTime(seconds: startPosition, preferredTimescale: 600)
            avPlayer.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero) { [weak self] _ in
                Task { @MainActor [weak self] in
                    guard let self = self, self.hasActiveVideo else { return }
                    if autoPlay {
                        self.play()
                    }
                }
            }
        } else if autoPlay {
            play()
        } else {
            avPlayer.pause()
        }
    }

    func play() {
        guard let player = player, hasActiveVideo else { return }
        configureVideoAudioSession()
        player.playImmediately(atRate: targetPlaybackRate)
    }

    func pause() {
        player?.pause()
    }

    func seek(to time: TimeInterval) {
        guard let player = player, hasActiveVideo else { return }
        let safeTime = max(0.0, time)
        let cmTime = CMTime(seconds: safeTime, preferredTimescale: 600)
        player.seek(to: cmTime, toleranceBefore: .zero, toleranceAfter: .zero)
        PlaybackProgress.shared.currentTime = safeTime
    }

    func setRate(_ rate: Float) {
        targetPlaybackRate = max(0.25, min(rate, 2.0))
        guard let player = player, hasActiveVideo else { return }
        if player.timeControlStatus == .playing || player.rate > 0 {
            player.rate = targetPlaybackRate
        }
    }

    func setVolume(_ volume: Float) {
        targetVolume = max(0.0, min(volume, 1.0))
        player?.volume = targetVolume
    }

    func stopAndRelease() {
        isFullScreenPresented = false
        hasActiveVideo = false
        currentURL = nil
        clearItemObservers()
        if let token = timeObserverToken, let p = player {
            p.removeTimeObserver(token)
        }
        timeObserverToken = nil
        rateStatusObservation?.invalidate()
        rateStatusObservation = nil
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
    }

    private func clearItemObservers() {
        if let endObs = endObserver {
            NotificationCenter.default.removeObserver(endObs)
            endObserver = nil
        }
        itemDurationObservation?.invalidate()
        itemDurationObservation = nil
    }

    private func attachPlayerObservers(to avPlayer: AVPlayer) {
        let interval = CMTime(seconds: 0.25, preferredTimescale: 600)
        timeObserverToken = avPlayer.addPeriodicTimeObserver(forInterval: interval, queue: .main) { [weak self] time in
            Task { @MainActor [weak self] in
                guard let self = self, self.hasActiveVideo else { return }
                if !PlaybackProgress.shared.isScrubbing {
                    let secs = time.seconds
                    if secs.isFinite && secs >= 0 {
                        PlaybackProgress.shared.currentTime = secs
                    }
                }
            }
        }

        rateStatusObservation = avPlayer.observe(\.timeControlStatus, options: [.new, .old]) { [weak self] player, change in
            guard let newStatus = change.newValue else { return }
            if change.oldValue == newStatus { return }
            Task { @MainActor [weak self] in
                guard let self = self, self.hasActiveVideo else { return }
                switch newStatus {
                case .playing:
                    self.onPlayingStateChanged?(true)
                case .paused:
                    self.onPlayingStateChanged?(false)
                default:
                    break
                }
            }
        }
    }

    private func configureVideoAudioSession() {
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .moviePlayback, options: [.allowAirPlay])
            try session.setActive(true)
        } catch {
            logger.error("[VideoPlayback] Ошибка настройки AVAudioSession: \(error.localizedDescription)")
        }
    }

    private func updateSupportedInterfaceOrientations() {
        if #available(iOS 16.0, *) {
            guard let scene = UIApplication.shared.connectedScenes.first as? UIWindowScene else { return }
            for window in scene.windows {
                window.rootViewController?.setNeedsUpdateOfSupportedInterfaceOrientations()
            }
            let mask: UIInterfaceOrientationMask = isFullScreenPresented ? .allButUpsideDown : .portrait
            scene.requestGeometryUpdate(.iOS(interfaceOrientations: mask)) { _ in }
        } else {
            UIViewController.attemptRotationToDeviceOrientation()
        }
    }
}

/// Нативный UIView-слой с AVPlayerLayer для отображения активного видео внутри карточки плеера
final class VideoPlayerLayerUIView: UIView {
    override class var layerClass: AnyClass {
        AVPlayerLayer.self
    }

    var playerLayer: AVPlayerLayer {
        layer as! AVPlayerLayer
    }

    private var readyObservation: NSKeyValueObservation?

    override init(frame: CGRect) {
        super.init(frame: frame)
        backgroundColor = .clear
        isOpaque = false
        playerLayer.videoGravity = .resizeAspect
        playerLayer.opacity = 0.0

        readyObservation = playerLayer.observe(\.isReadyForDisplay, options: [.new, .initial]) { [weak self] layer, _ in
            let ready = layer.isReadyForDisplay
            DispatchQueue.main.async {
                guard let self = self else { return }
                self.syncVisibility(isReady: ready)
            }
        }
    }

    func attachPlayer(_ newPlayer: AVPlayer?) {
        if playerLayer.player !== newPlayer {
            playerLayer.player = newPlayer
        }
        if let newPlayer = newPlayer {
            let itemReady = (newPlayer.currentItem?.status == .readyToPlay)
            syncVisibility(isReady: playerLayer.isReadyForDisplay || itemReady)
        } else {
            syncVisibility(isReady: false)
        }
    }

    private func syncVisibility(isReady: Bool) {
        let shouldShow = (playerLayer.player != nil) && isReady
        playerLayer.opacity = shouldShow ? 1.0 : 0.0
        backgroundColor = shouldShow ? .black : .clear
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }
}

/// Полноэкранный нативный видеоплеер (открывается по кнопке «На весь экран» из меню «•••»)
struct FullScreenVideoPlayerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var showCloseOverlay: Bool = true
    @State private var hideTask: Task<Void, Never>? = nil

    var body: some View {
        ZStack(alignment: .topLeading) {
            Color.black.ignoresSafeArea()

            NativeAVPlayerControllerRepresentable(
                onTapScreen: {
                    withAnimation(.easeInOut(duration: 0.2)) {
                        showCloseOverlay.toggle()
                    }
                    if showCloseOverlay {
                        scheduleAutoHide()
                    }
                },
                onSwipeDown: {
                    dismiss()
                }
            )
            .ignoresSafeArea()

            if showCloseOverlay {
                Button {
                    dismiss()
                } label: {
                    Image(systemName: "xmark")
                        .font(.system(size: 15, weight: .bold))
                        .foregroundStyle(.white)
                        .frame(width: 34, height: 34)
                        .background(Color.black.opacity(0.55))
                        .clipShape(Circle())
                        .overlay(
                            Circle()
                                .strokeBorder(Color.white.opacity(0.22), lineWidth: 0.75)
                        )
                }
                .padding(.top, 14)
                .padding(.leading, 16)
                .transition(.opacity)
            }
        }
        .statusBarHidden(true)
        .onAppear {
            VideoPlaybackCoordinator.shared.isFullScreenPresented = true
            scheduleAutoHide()
        }
        .onDisappear {
            hideTask?.cancel()
            hideTask = nil
            VideoPlaybackCoordinator.shared.isFullScreenPresented = false
        }
    }

    private func scheduleAutoHide() {
        hideTask?.cancel()
        hideTask = Task {
            try? await Task.sleep(nanoseconds: 3_500_000_000)
            guard !Task.isCancelled else { return }
            await MainActor.run {
                withAnimation(.easeInOut(duration: 0.25)) {
                    showCloseOverlay = false
                }
            }
        }
    }
}

private struct NativeAVPlayerControllerRepresentable: UIViewControllerRepresentable {
    var onTapScreen: () -> Void
    var onSwipeDown: () -> Void

    func makeCoordinator() -> Coordinator {
        Coordinator(onTapScreen: onTapScreen, onSwipeDown: onSwipeDown)
    }

    func makeUIViewController(context: Context) -> AVPlayerViewController {
        let controller = AVPlayerViewController()
        controller.player = VideoPlaybackCoordinator.shared.player
        controller.allowsPictureInPicturePlayback = false
        controller.updatesNowPlayingInfoCenter = false
        controller.showsPlaybackControls = true
        controller.videoGravity = .resizeAspect
        controller.view.backgroundColor = .black

        let tap = UITapGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleTap))
        tap.cancelsTouchesInView = false
        tap.delegate = context.coordinator
        controller.view.addGestureRecognizer(tap)

        let swipe = UISwipeGestureRecognizer(target: context.coordinator, action: #selector(Coordinator.handleSwipeDown))
        swipe.direction = .down
        swipe.cancelsTouchesInView = false
        swipe.delegate = context.coordinator
        controller.view.addGestureRecognizer(swipe)

        return controller
    }

    func updateUIViewController(_ uiViewController: AVPlayerViewController, context: Context) {
        if uiViewController.player !== VideoPlaybackCoordinator.shared.player {
            uiViewController.player = VideoPlaybackCoordinator.shared.player
        }
    }

    static func dismantleUIViewController(_ uiViewController: AVPlayerViewController, coordinator: Coordinator) {
        uiViewController.player = nil
    }

    final class Coordinator: NSObject, UIGestureRecognizerDelegate {
        let onTapScreen: () -> Void
        let onSwipeDown: () -> Void

        init(onTapScreen: @escaping () -> Void, onSwipeDown: @escaping () -> Void) {
            self.onTapScreen = onTapScreen
            self.onSwipeDown = onSwipeDown
        }

        @objc func handleTap() {
            onTapScreen()
        }

        @objc func handleSwipeDown() {
            onSwipeDown()
        }

        func gestureRecognizer(_ gestureRecognizer: UIGestureRecognizer, shouldRecognizeSimultaneouslyWith otherGestureRecognizer: UIGestureRecognizer) -> Bool {
            true
        }
    }
}

/// Живой видеослой для свёрнутого мини-плеера (перехватывает AVPlayer когда большая карточка полностью закрыта)
struct MiniVideoPreviewView: View {
    @ObservedObject private var coordinator = VideoPlaybackCoordinator.shared
    @ObservedObject private var sheetState = PlayerSheetState.shared

    var body: some View {
        MiniVideoLayerRepresentable(
            player: shouldAttachToMini ? coordinator.player : nil
        )
    }

    private var shouldAttachToMini: Bool {
        coordinator.hasActiveVideo &&
        !coordinator.isAppInBackground &&
        !coordinator.isFullScreenPresented &&
        !sheetState.isExpanded &&
        !sheetState.isTransitioning
    }
}

private struct MiniVideoLayerRepresentable: UIViewRepresentable {
    let player: AVPlayer?

    func makeUIView(context: Context) -> VideoPlayerLayerUIView {
        let view = VideoPlayerLayerUIView(frame: .zero)
        view.playerLayer.videoGravity = .resizeAspectFill
        view.isUserInteractionEnabled = false
        view.attachPlayer(player)
        return view
    }

    func updateUIView(_ uiView: VideoPlayerLayerUIView, context: Context) {
        uiView.attachPlayer(player)
    }

    static func dismantleUIView(_ uiView: VideoPlayerLayerUIView, coordinator: ()) {
        uiView.attachPlayer(nil)
    }
}
