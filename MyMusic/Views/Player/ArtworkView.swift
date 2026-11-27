import SwiftUI
import UIKit
import ImageIO
import os

/// Сверхбыстрый O(1) отпечаток данных обложки для ключей кэша без хэширования мегабайт на главном потоке
func fastArtworkFingerprint(_ data: Data) -> String {
    let count = data.count
    var h1: UInt64 = 14695981039346656037
    var h2: UInt64 = 0xcbf29ce484222325
    data.withUnsafeBytes { raw in
        guard let ptr = raw.baseAddress?.assumingMemoryBound(to: UInt8.self), count > 0 else { return }
        let samplePositions = [
            0,
            min(count - 1, 16),
            min(count - 1, 64),
            count / 4,
            count / 2,
            (count * 3) / 4,
            max(0, count - 64),
            max(0, count - 16)
        ]
        for base in samplePositions {
            let end = min(count, base + 8)
            for i in base..<end {
                let b = UInt64(ptr[i])
                h1 = (h1 ^ b) &* 1099511628211
                h2 = (h2 &* 1315423911) ^ (b &+ UInt64(i))
            }
        }
    }
    return "\(count)_\(h1)_\(h2)"
}

// MARK: - Процессор обложек 2000×2000 px
/// Обработчик масштабирования и оптимизации обложек альбомов и треков до эталонного разрешения 2000×2000 px
enum ArtworkProcessor {
    static let targetDimension: CGFloat = 2000.0

    /// Масштабирует, центрирует и обрезает изображение до квадрата 2000×2000 px с максимальным качеством (Lanczos/bicubic)
    static func processTo2000x2000(data: Data?) -> Data? {
        guard let data = data, !data.isEmpty, let image = UIImage(data: data) else {
            return data
        }
        return processTo2000x2000(image: image) ?? data
    }

    /// Преобразует любое изображение в идеальный квадрат 2000×2000 px высокой чёткости с сохранением пропорций и качеством JPEG 0.92
    static func processTo2000x2000(image: UIImage) -> Data? {
        let originalSize = image.size
        guard originalSize.width > 0 && originalSize.height > 0 else {
            return image.jpegData(compressionQuality: 0.92)
        }

        let targetSize = CGSize(width: targetDimension, height: targetDimension)

        // Центрированный кроп в квадрат с масштабированием до targetSize (aspect fill)
        let aspectWidth = targetSize.width / originalSize.width
        let aspectHeight = targetSize.height / originalSize.height
        let scale = max(aspectWidth, aspectHeight)

        let scaledWidth = originalSize.width * scale
        let scaledHeight = originalSize.height * scale
        let originX = (targetSize.width - scaledWidth) / 2.0
        let originY = (targetSize.height - scaledHeight) / 2.0
        let drawRect = CGRect(x: originX, y: originY, width: scaledWidth, height: scaledHeight)

        let format = UIGraphicsImageRendererFormat()
        format.scale = 1.0 // Фиксированное физическое разрешение 2000×2000 пикселей
        format.opaque = true

        let renderer = UIGraphicsImageRenderer(size: targetSize, format: format)
        let processedImage = renderer.image { context in
            // Чёрная подложка
            UIColor.black.setFill()
            context.fill(CGRect(origin: .zero, size: targetSize))
            image.draw(in: drawRect)
        }

        return processedImage.jpegData(compressionQuality: 0.92)
    }
}

// MARK: - Высокопроизводительный кэш миниатюр обложек (NSCache + Диск + ImageIO Downsampling)
final class ArtworkThumbnailCache {
    static let shared = ArtworkThumbnailCache()

    private let memoryCache = NSCache<NSString, UIImage>()
    private let fileManager = FileManager.default
    private let cacheQueue = DispatchQueue(label: "com.timuraliev.mymusic.artworkcache", qos: .utility)
    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "com.timuraliev.mymusic", category: "ArtworkCache")

    private var diskCacheDirectory: URL {
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("ArtworkThumbnails_v3", isDirectory: true)
        if !fileManager.fileExists(atPath: dir.path) {
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private init() {
        memoryCache.countLimit = 150
        memoryCache.totalCostLimit = 48 * 1024 * 1024 // 48 МБ максимум в RAM

        // Фоновая очистка старых версий дискового кэша без блокировки старта приложения
        let caches = fileManager.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        cacheQueue.async { [fileManager] in
            for legacyName in ["ArtworkThumbnails", "ArtworkThumbnails_v2"] {
                let legacyDir = caches.appendingPathComponent(legacyName, isDirectory: true)
                if fileManager.fileExists(atPath: legacyDir.path) {
                    try? fileManager.removeItem(at: legacyDir)
                }
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleMemoryWarning),
            name: UIApplication.didReceiveMemoryWarningNotification,
            object: nil
        )
    }

    @objc private func handleMemoryWarning() {
        logger.warning("Очистка кэша обложек в памяти из-за предупреждения системы (didReceiveMemoryWarning).")
        clearMemoryCache()
    }

    func clearMemoryCache() {
        memoryCache.removeAllObjects()
    }

    func cacheKey(for data: Data, pixelSize: Int) -> String {
        return "\(fastArtworkFingerprint(data))_\(pixelSize)"
    }

    func cachedImage(forKey key: String) -> UIImage? {
        return memoryCache.object(forKey: key as NSString)
    }

    func cachedImage(for data: Data?, pixelSize: Int) -> UIImage? {
        guard let data, !data.isEmpty else { return nil }
        return memoryCache.object(forKey: cacheKey(for: data, pixelSize: pixelSize) as NSString)
    }

    func loadThumbnail(data: Data, pixelSize: Int, completion: @escaping (UIImage?) -> Void) {
        let key = cacheKey(for: data, pixelSize: pixelSize)

        // 1. Проверяем быструю RAM
        if let cached = memoryCache.object(forKey: key as NSString) {
            completion(cached)
            return
        }

        // 2. Фоновый поток: проверка дискового кэша и ImageIO downsampling
        cacheQueue.async { [weak self] in
            guard let self = self else { return }

            let diskURL = self.diskCacheDirectory.appendingPathComponent("\(key).jpg")
            if let diskData = try? Data(contentsOf: diskURL), let rawImg = UIImage(data: diskData) {
                let decodedImg = rawImg.preparingForDisplay() ?? rawImg
                let cost = Int(decodedImg.size.width * decodedImg.size.height * 4)
                self.memoryCache.setObject(decodedImg, forKey: key as NSString, cost: cost)
                DispatchQueue.main.async {
                    completion(decodedImg)
                }
                return
            }

            // Downsampling и немедленное декодирование в фоне без блокировки главного потока
            guard let source = CGImageSourceCreateWithData(data as CFData, nil) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }

            let options: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageAlways: true,
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: pixelSize
            ]

            guard let cgThumb = CGImageSourceCreateThumbnailAtIndex(source, 0, options as CFDictionary) else {
                DispatchQueue.main.async { completion(nil) }
                return
            }

            let rawThumbnail = UIImage(cgImage: cgThumb)
            let thumbnail = rawThumbnail.preparingForDisplay() ?? rawThumbnail
            let cost = Int(thumbnail.size.width * thumbnail.size.height * 4)
            self.memoryCache.setObject(thumbnail, forKey: key as NSString, cost: cost)

            // Сохраняем на диск в кэш
            if let jpegData = rawThumbnail.jpegData(compressionQuality: 0.85) {
                try? jpegData.write(to: diskURL, options: .atomic)
            }

            DispatchQueue.main.async {
                completion(thumbnail)
            }
        }
    }
}

/// Компонент отображения обложки трека или альбома с downsampling и поддержкой кастомной заглушки (iOS 16+)
struct ArtworkView: View {
    let data: Data?
    var cornerRadius: CGFloat = 8
    var targetPixelSize: Int = 120 // ~120 px для списков, ~800 px для плеера
    var placeholderBackground: Color? = nil
    var placeholderSymbolColor: Color? = nil
    var placeholderSymbol: String = "music.note"

    @State private var loadedImage: UIImage? = nil
    @State private var loadedKey: String? = nil
    @ObservedObject private var themeManager = ThemeManager.shared

    private var currentKey: String? {
        guard let data = data, !data.isEmpty else { return nil }
        return ArtworkThumbnailCache.shared.cacheKey(for: data, pixelSize: targetPixelSize)
    }

    var body: some View {
        let key = currentKey
        ZStack {
            if let image = displayImage(forKey: key) {
                Image(uiImage: image)
                    .resizable()
                    .interpolation(.medium)
                    .antialiased(true)
                    .aspectRatio(1, contentMode: .fill)
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .clipped()
                    .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
            } else {
                placeholderView
            }
        }
        .onAppear {
            requestLoad(key: key)
        }
        .onChange(of: key) { newKey in
            requestLoad(key: newKey)
        }
    }

    private func displayImage(forKey key: String?) -> UIImage? {
        guard let key = key else { return nil }
        if let memCached = ArtworkThumbnailCache.shared.cachedImage(forKey: key) {
            return memCached
        }
        if loadedKey == key {
            return loadedImage
        }
        return nil
    }

    private func requestLoad(key: String?) {
        guard let inputData = data, !inputData.isEmpty, let key = key else {
            self.loadedImage = nil
            self.loadedKey = nil
            return
        }

        // Если уже есть в памяти для этого ключа
        if let memCached = ArtworkThumbnailCache.shared.cachedImage(forKey: key) {
            if self.loadedKey != key || self.loadedImage !== memCached {
                self.loadedImage = memCached
                self.loadedKey = key
            }
            return
        }

        // Сбрасываем старую обложку, чтобы она не залипала при смене трека
        if self.loadedKey != key {
            self.loadedImage = nil
            self.loadedKey = key
        }

        ArtworkThumbnailCache.shared.loadThumbnail(data: inputData, pixelSize: targetPixelSize) { [expectedKey = key] img in
            guard let img = img, self.currentKey == expectedKey else { return }
            self.loadedImage = img
            self.loadedKey = expectedKey
        }
    }

    private var placeholderView: some View {
        ZStack {
            if let bg = placeholderBackground {
                bg
            } else {
                LinearGradient(
                    colors: [
                        themeManager.accentColor.opacity(0.85),
                        themeManager.accentColor.opacity(0.55)
                    ],
                    startPoint: .topLeading,
                    endPoint: .bottomTrailing
                )
            }

            Image(systemName: placeholderSymbol)
                .font(.system(size: cornerRadius * 2.2, weight: .semibold))
                .foregroundStyle(placeholderSymbolColor ?? themeManager.contrastForegroundColor)
        }
        .aspectRatio(1, contentMode: .fill)
        .clipped()
        .clipShape(RoundedRectangle(cornerRadius: cornerRadius, style: .continuous))
    }
}
