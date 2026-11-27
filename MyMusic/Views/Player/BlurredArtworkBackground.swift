import SwiftUI
import UIKit
import CoreImage
import ImageIO
import Combine

/// Надёжный наблюдатель активности приложения (работает стабильно даже внутри UIHostingController на iOS 16+)
@MainActor
final class AppActiveStateObserver: ObservableObject {
    static let shared = AppActiveStateObserver()

    @Published private(set) var isActive: Bool

    private var cancellables = Set<AnyCancellable>()

    private init() {
        self.isActive = UIApplication.shared.applicationState != .background

        NotificationCenter.default.publisher(for: UIApplication.didBecomeActiveNotification)
            .sink { [weak self] _ in
                self?.isActive = true
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.willEnterForegroundNotification)
            .sink { [weak self] _ in
                self?.isActive = true
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.willResignActiveNotification)
            .sink { [weak self] _ in
                self?.isActive = false
            }
            .store(in: &cancellables)

        NotificationCenter.default.publisher(for: UIApplication.didEnterBackgroundNotification)
            .sink { [weak self] _ in
                self?.isActive = false
            }
            .store(in: &cancellables)
    }
}

/// Готовая размытая миниатюра: декодирование и фильтры не участвуют в анимации.
final class ArtworkBackdropCache {
    static let shared = ArtworkBackdropCache()

    private let cache = NSCache<NSString, UIImage>()
    private let queue = DispatchQueue(label: "com.timuraliev.mymusic.artwork-backdrop", qos: .utility)
    private lazy var context = CIContext(options: [.cacheIntermediates: false])

    private init() {
        cache.totalCostLimit = 8 * 1024 * 1024
        NotificationCenter.default.addObserver(
            self, selector: #selector(clear),
            name: UIApplication.didReceiveMemoryWarningNotification, object: nil
        )
    }

    @objc private func clear() {
        cache.removeAllObjects()
    }

    func cachedImage(for data: Data?) -> UIImage? {
        guard let data, !data.isEmpty else { return nil }
        let key = fastArtworkFingerprint(data) as NSString
        return cache.object(forKey: key)
    }

    func load(_ data: Data?, completion: @escaping (UIImage?) -> Void) {
        guard let data, !data.isEmpty else {
            completion(nil)
            return
        }
        let keyString = fastArtworkFingerprint(data)
        let key = keyString as NSString
        if let cached = cache.object(forKey: key) {
            completion(cached)
            return
        }
        queue.async {
            if let cached = self.cache.object(forKey: key) {
                DispatchQueue.main.async { completion(cached) }
                return
            }
            let image: UIImage?
            if let rendered = self.render(data) {
                self.cache.setObject(rendered, forKey: key, cost: 192 * 192 * 4)
                image = rendered
            } else {
                image = nil
            }
            DispatchQueue.main.async { completion(image) }
        }
    }

    private func render(_ data: Data) -> UIImage? {
        guard let source = CGImageSourceCreateWithData(data as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceShouldCacheImmediately: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 192
              ] as CFDictionary) else { return nil }

        let image = CIImage(cgImage: thumbnail)
        let backdrop = image.clampedToExtent()
            .applyingGaussianBlur(sigma: 9)
            .cropped(to: image.extent)
            .applyingFilter("CIColorControls", parameters: [kCIInputSaturationKey: 1.18])
        if let cgImage = context.createCGImage(backdrop, from: image.extent) {
            let raw = UIImage(cgImage: cgImage)
            return raw.preparingForDisplay() ?? raw
        }

        // Фолбэк на базовый CGImage, если Metal/CIContext временно недоступен после пробуждения
        let fallback = UIImage(cgImage: thumbnail)
        return fallback.preparingForDisplay() ?? fallback
    }
}

/// Увеличенная копия обложки плавно движется за элементами управления.
struct BlurredArtworkBackground: View {
    let trackId: UUID?
    let artworkData: Data?
    let isMoving: Bool

    @State private var backdrop: UIImage?
    @State private var loadedKey: String?
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var activeObserver = AppActiveStateObserver.shared
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    private var artworkKey: String? {
        guard let artworkData, !artworkData.isEmpty else { return nil }
        return "\(trackId?.uuidString ?? "nil")_\(fastArtworkFingerprint(artworkData))"
    }

    var body: some View {
        let key = artworkKey
        let gradientEnabled = themeManager.isPlayerGradientEnabled
        let intensity = themeManager.playerGradientIntensity
        let resolvedBackdrop = gradientEnabled
            ? (ArtworkBackdropCache.shared.cachedImage(for: artworkData) ?? (loadedKey == key ? backdrop : nil))
            : nil
        let animate = gradientEnabled && themeManager.isPlayerGradientMotionEnabled && isMoving && !reduceMotion && activeObserver.isActive

        let backdropOpacity = min(1.0, max(0.20, intensity))
        let topScrim = min(0.65, max(0.08, 0.34 - (intensity - 1.0) * 0.22))
        let midScrim = min(0.75, max(0.22, 0.52 - (intensity - 1.0) * 0.22))
        let bottomScrim = min(0.90, max(0.52, 0.78 - (intensity - 1.0) * 0.16))

        ZStack {
            if gradientEnabled {
                LinearGradient(
                    colors: [Color(white: 0.22), Color(white: 0.10)],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )

                if let resolvedBackdrop {
                    TimelineView(.animation(minimumInterval: 1.0 / 30, paused: !animate)) { timeline in
                        movingCover(
                            resolvedBackdrop,
                            time: (animate && !reduceMotion) ? timeline.date.timeIntervalSinceReferenceDate : 0
                        )
                    }
                    .saturation(0.85 + intensity * 0.25)
                    .opacity(backdropOpacity)
                }

                LinearGradient(
                    colors: [.black.opacity(topScrim), .black.opacity(midScrim), .black.opacity(bottomScrim)],
                    startPoint: .top,
                    endPoint: .bottom
                )
            } else {
                Color(red: 0.11, green: 0.11, blue: 0.13)
            }
        }
        .clipped()
        .allowsHitTesting(false)
        .accessibilityHidden(true)
        .onAppear { updateBackdrop(forKey: key) }
        .onChange(of: key) { newKey in updateBackdrop(forKey: newKey) }
        .onChange(of: activeObserver.isActive) { active in
            if active && (ArtworkBackdropCache.shared.cachedImage(for: artworkData) == nil || loadedKey != key || backdrop == nil) {
                updateBackdrop(forKey: key)
            }
        }
        .onChange(of: themeManager.isPlayerGradientEnabled) { enabled in
            if enabled && backdrop == nil {
                updateBackdrop(forKey: key)
            }
        }
    }

    private func movingCover(_ image: UIImage, time: TimeInterval) -> some View {
        let phase = time.truncatingRemainder(dividingBy: 12) * 2 * .pi / 12
        return GeometryReader { proxy in
            let size = proxy.size
            Image(uiImage: image)
                .resizable()
                .scaledToFill()
                .frame(width: size.width, height: size.height)
                // Overscan keeps the edges covered even at maximum drift.
                .scaleEffect(1.46 + 0.12 * cos(phase * 2))
                .offset(x: size.width * 0.14 * sin(phase),
                        y: size.height * 0.15 * cos(phase))
        }
    }

    private func updateBackdrop(forKey key: String?) {
        guard let data = artworkData, !data.isEmpty, let key = key else {
            backdrop = nil
            loadedKey = nil
            return
        }
        if let cached = ArtworkBackdropCache.shared.cachedImage(for: data) {
            backdrop = cached
            loadedKey = key
            return
        }
        ArtworkBackdropCache.shared.load(data) { image in
            guard self.artworkKey == key else { return }
            withAnimation(.easeInOut(duration: 0.35)) {
                self.backdrop = image
                self.loadedKey = key
            }
        }
    }
}
