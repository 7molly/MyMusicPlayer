import Foundation
import AVFoundation
import UIKit
import Combine
import UniformTypeIdentifiers
import SwiftUI

// MARK: - Режим импорта документов
enum ImportPickerMode {
    case files
    case folder
}

/// Очистка строки для использования в качестве имени папки или файла
func sanitizeFileName(_ name: String) -> String {
    let invalidCharacters = CharacterSet(charactersIn: "\\/:*?\"<>|")
        .union(.newlines)
        .union(.controlCharacters)
    var cleaned = name.components(separatedBy: invalidCharacters).joined(separator: " ")
    cleaned = cleaned.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
    cleaned = cleaned.trimmingCharacters(in: .whitespacesAndNewlines)
    return cleaned.isEmpty ? "Untitled" : cleaned
}

// MARK: - Нативный координатор DocumentPicker (iOS 16+)
@MainActor
final class DocumentPickerPresenter: NSObject, UIDocumentPickerDelegate {
    static let shared = DocumentPickerPresenter()

    private var onPicked: (([URL]) -> Void)?
    private var onCancelled: (() -> Void)?

    func present(
        mode: ImportPickerMode,
        onPicked: @escaping ([URL]) -> Void,
        onCancelled: (() -> Void)? = nil
    ) {
        self.onPicked = onPicked
        self.onCancelled = onCancelled

        let contentTypes: [UTType]
        let allowsMultiple: Bool

        switch mode {
        case .files:
            // UTType.audio охватывает все аудиоформаты: mp3, wav, m4a, flac, aac, aiff
            contentTypes = [.audio, .mp3, .wav, .mpeg4Audio]
            allowsMultiple = true
        case .folder:
            contentTypes = [.folder]
            allowsMultiple = false
        }

        let picker = UIDocumentPickerViewController(forOpeningContentTypes: contentTypes, asCopy: false)
        picker.delegate = self
        picker.allowsMultipleSelection = allowsMultiple
        picker.shouldShowFileExtensions = true

        guard let windowScene = UIApplication.shared.connectedScenes
            .compactMap({ $0 as? UIWindowScene })
            .first(where: { $0.activationState == .foregroundActive }) ?? UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first,
              let window = windowScene.windows.first(where: { $0.isKeyWindow }) ?? windowScene.windows.first,
              var topController = window.rootViewController else {
            print("Не удалось найти контроллер для показа UIDocumentPickerViewController")
            return
        }

        while let presented = topController.presentedViewController, !presented.isBeingDismissed {
            topController = presented
        }

        topController.present(picker, animated: true)
    }

    // MARK: - UIDocumentPickerDelegate
    nonisolated func documentPicker(_ controller: UIDocumentPickerViewController, didPickDocumentsAt urls: [URL]) {
        Task { @MainActor in
            let callback = self.onPicked
            self.cleanup()
            callback?(urls)
        }
    }

    nonisolated func documentPickerWasCancelled(_ controller: UIDocumentPickerViewController) {
        Task { @MainActor in
            let callback = self.onCancelled
            self.cleanup()
            callback?()
        }
    }

    private func cleanup() {
        onPicked = nil
        onCancelled = nil
    }
}

/// Сервис импорта аудиофайлов и папок в медиатеку приложения (iOS 16+)
@MainActor
final class ImportService: ObservableObject {
    static let shared = ImportService()

    @Published var isImporting: Bool = false
    @Published var importProgress: Double = 0.0
    @Published var statusText: String = ""
    @Published var errorMessage: String? = nil

    private let supportedExtensions: Set<String> = ["mp3", "wav", "m4a", "aac", "flac", "aif", "aiff", "alac", "caf"]

    private init() {}

    // MARK: - Импорт списка отдельных файлов (пачками по 20 треков)
    func importFiles(urls: [URL], libraryStore: LibraryStore = .shared) async {
        guard !urls.isEmpty else { return }

        isImporting = true
        importProgress = 0.0
        statusText = "Подготовка файлов..."
        errorMessage = nil

        var currentBatch: [(track: Track, albumTitle: String, albumArtist: String, artwork: Data?)] = []
        var totalImportedCount = 0
        let total = Double(urls.count)

        for (index, url) in urls.enumerated() {
            let accessing = url.startAccessingSecurityScopedResource()
            defer {
                if accessing {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            statusText = "Импорт: \(url.lastPathComponent) (\(index + 1) из \(urls.count))..."
            importProgress = Double(index) / total

            do {
                if let trackInfo = try await processSingleAudioFile(sourceURL: url, fallbackTrackNumber: index + 1) {
                    currentBatch.append(trackInfo)
                    totalImportedCount += 1

                    // Пачка по 20 треков: сразу добавляем в медиатеку и даем UI перерисоваться
                    if currentBatch.count >= 20 {
                        commitBatch(currentBatch, to: libraryStore)
                        currentBatch.removeAll()
                        await Task.yield()
                    }
                }
            } catch {
                print("Ошибка при обработке файла \(url.lastPathComponent): \(error)")
            }
        }

        // Сохранение оставшихся треков последней пачки
        if !currentBatch.isEmpty {
            commitBatch(currentBatch, to: libraryStore)
            currentBatch.removeAll()
        }

        if totalImportedCount == 0 {
            errorMessage = "Не удалось импортировать аудиофайлы. Проверьте формат файлов."
            isImporting = false
            return
        }

        importProgress = 1.0
        statusText = "Импорт завершён! Добавлено треков: \(totalImportedCount)"
        try? await Task.sleep(nanoseconds: 500_000_000)
        isImporting = false
    }

    private func commitBatch(
        _ batch: [(track: Track, albumTitle: String, albumArtist: String, artwork: Data?)],
        to store: LibraryStore
    ) {
        guard !batch.isEmpty else { return }
        let groupedByAlbum = Dictionary(grouping: batch) { $0.albumTitle }
        for (albumTitle, items) in groupedByAlbum {
            let albumArtist = items.first?.albumArtist ?? "Неизвестный исполнитель"
            let artwork = items.first(where: { $0.artwork != nil })?.artwork
            let tracks = items.map { item -> Track in
                var t = item.track
                if t.artworkData == nil {
                    t.artworkData = artwork
                }
                return t
            }
            store.addTracks(tracks, forAlbum: albumTitle, artist: albumArtist, artwork: artwork)
        }
    }

    // MARK: - Импорт папки (создание альбома пачками по 20 треков)
    func importFolder(url: URL, libraryStore: LibraryStore = .shared) async {
        let accessing = url.startAccessingSecurityScopedResource()
        defer {
            if accessing {
                url.stopAccessingSecurityScopedResource()
            }
        }

        isImporting = true
        importProgress = 0.0
        statusText = "Сканирование папки..."
        errorMessage = nil

        let audioURLs = findAudioFiles(in: url)
        guard !audioURLs.isEmpty else {
            errorMessage = "В выбранной папке не найдено поддерживаемых аудиофайлов (.mp3, .wav, .m4a и др.)."
            isImporting = false
            return
        }

        let folderName = url.lastPathComponent
        var currentBatch: [Track] = []
        var totalProcessedCount = 0
        var detectedAlbumName: String?
        var detectedArtistName: String?
        var detectedArtwork: Data?

        let total = Double(audioURLs.count)

        for (index, fileURL) in audioURLs.enumerated() {
            let fileAccessing = fileURL.startAccessingSecurityScopedResource()
            defer {
                if fileAccessing {
                    fileURL.stopAccessingSecurityScopedResource()
                }
            }

            statusText = "Импорт: \(fileURL.lastPathComponent) (\(index + 1) из \(audioURLs.count))..."
            importProgress = Double(index) / total

            do {
                if let info = try await processSingleAudioFile(sourceURL: fileURL, fallbackTrackNumber: index + 1) {
                    currentBatch.append(info.track)
                    totalProcessedCount += 1

                    if detectedAlbumName == nil && info.albumTitle != "Неизвестный альбом" {
                        detectedAlbumName = info.albumTitle
                    }
                    if detectedArtistName == nil && info.albumArtist != "Неизвестный исполнитель" {
                        detectedArtistName = info.albumArtist
                    }
                    if detectedArtwork == nil && info.artwork != nil {
                        detectedArtwork = info.artwork
                    }

                    // Сохраняем пачками по 20 треков
                    if currentBatch.count >= 20 {
                        let finalAlbumTitle = (detectedAlbumName?.isEmpty == false) ? detectedAlbumName! : folderName
                        let finalArtist = detectedArtistName ?? "Неизвестный исполнитель"
                        let tracksToSave = currentBatch.map { track -> Track in
                            var t = track
                            t.albumName = finalAlbumTitle
                            if t.artworkData == nil { t.artworkData = detectedArtwork }
                            return t
                        }
                        libraryStore.addTracks(tracksToSave, forAlbum: finalAlbumTitle, artist: finalArtist, artwork: detectedArtwork)
                        currentBatch.removeAll()
                        await Task.yield()
                    }
                }
            } catch {
                print("Ошибка обработки \(fileURL.lastPathComponent): \(error)")
            }
        }

        let finalAlbumTitle = (detectedAlbumName?.isEmpty == false) ? detectedAlbumName! : folderName
        let finalArtist = detectedArtistName ?? "Неизвестный исполнитель"

        if !currentBatch.isEmpty {
            let tracksToSave = currentBatch.map { track -> Track in
                var t = track
                t.albumName = finalAlbumTitle
                if t.artworkData == nil { t.artworkData = detectedArtwork }
                return t
            }
            libraryStore.addTracks(tracksToSave, forAlbum: finalAlbumTitle, artist: finalArtist, artwork: detectedArtwork)
            currentBatch.removeAll()
        }

        guard totalProcessedCount > 0 else {
            errorMessage = "Не удалось прочитать аудиофайлы из папки."
            isImporting = false
            return
        }

        importProgress = 1.0
        statusText = "Альбом успешно добавлен (\(totalProcessedCount) треков)!"
        try? await Task.sleep(nanoseconds: 500_000_000)
        isImporting = false
    }

    // MARK: - Обработка отдельного аудиофайла
    private func processSingleAudioFile(sourceURL: URL, fallbackTrackNumber: Int = 1) async throws -> (track: Track, albumTitle: String, albumArtist: String, artwork: Data?)? {
        guard supportedExtensions.contains(sourceURL.pathExtension.lowercased()) else {
            return nil
        }

        let bookmarkData = try? sourceURL.bookmarkData(
            options: .minimalBookmark,
            includingResourceValuesForKeys: nil,
            relativeTo: nil
        )

        let fileManager = FileManager.default
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let musicDir = docs.appendingPathComponent("Library/Music", isDirectory: true)

        if !fileManager.fileExists(atPath: musicDir.path) {
            try fileManager.createDirectory(at: musicDir, withIntermediateDirectories: true)
        }

        let trackID = UUID()
        let trackDir = musicDir.appendingPathComponent(trackID.uuidString, isDirectory: true)

        if !fileManager.fileExists(atPath: trackDir.path) {
            try fileManager.createDirectory(at: trackDir, withIntermediateDirectories: true)
        }

        let ext = sourceURL.pathExtension.isEmpty ? "mp3" : sourceURL.pathExtension.lowercased()
        let safeName = sanitizeFileName(sourceURL.deletingPathExtension().lastPathComponent)
        let uniqueFileName = "\(safeName).\(ext)"
        let destinationURL = trackDir.appendingPathComponent(uniqueFileName)

        // Копирование файла в sandbox приложения
        var didCopy = false
        var copyError: Error?

        let coordinator = NSFileCoordinator()
        var coordinationError: NSError?
        coordinator.coordinate(readingItemAt: sourceURL, options: .withoutChanges, error: &coordinationError) { readURL in
            do {
                if fileManager.fileExists(atPath: destinationURL.path) {
                    try? fileManager.removeItem(at: destinationURL)
                }
                try fileManager.copyItem(at: readURL, to: destinationURL)
                didCopy = true
            } catch {
                copyError = error
            }
        }

        // Если координатор или copyItem не сработал, пробуем прямое чтение Data
        if !didCopy {
            do {
                let data = try Data(contentsOf: sourceURL)
                try data.write(to: destinationURL, options: .atomic)
                didCopy = true
            } catch {
                print("Не удалось скопировать \(sourceURL.lastPathComponent): \(copyError?.localizedDescription ?? error.localizedDescription)")
            }
        }

        guard didCopy else { return nil }

        let relativePath = "Library/Music/\(trackID.uuidString)/\(uniqueFileName)"

        // Извлечение метаданных через AVURLAsset
        let asset = AVURLAsset(url: destinationURL)
        let commonMetadata = try await asset.load(.commonMetadata)

        var title: String?
        var artist: String?
        var albumName: String?
        var artworkData: Data?

        for item in commonMetadata {
            guard let key = item.commonKey else { continue }
            switch key {
            case .commonKeyTitle:
                title = try? await item.load(.stringValue)
            case .commonKeyArtist:
                artist = try? await item.load(.stringValue)
            case .commonKeyAlbumName:
                albumName = try? await item.load(.stringValue)
            case .commonKeyArtwork:
                if let rawArt = try? await item.load(.dataValue) {
                    artworkData = ArtworkProcessor.processTo2000x2000(data: rawArt) ?? rawArt
                }
            default:
                break
            }
        }

        let durationCM = try await asset.load(.duration)
        var duration: TimeInterval = durationCM.seconds
        if !duration.isFinite || duration <= 0 {
            if let file = try? AVAudioFile(forReading: destinationURL) {
                duration = Double(file.length) / file.processingFormat.sampleRate
            } else {
                duration = 0.0
            }
        }

        let fallbackTitle = sourceURL.deletingPathExtension().lastPathComponent
        let finalTitle = (title?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? title! : fallbackTitle
        let finalArtist = (artist?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? artist! : "Неизвестный исполнитель"
        let finalAlbum = (albumName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false) ? albumName! : "Неизвестный альбом"
        let finalTrackNumber = await Track.extractTrackNumber(from: asset, fileName: fallbackTitle) ?? fallbackTrackNumber

        let track = Track(
            id: trackID,
            title: finalTitle,
            artist: finalArtist,
            albumName: finalAlbum,
            relativeFilePath: relativePath,
            bookmarkData: bookmarkData,
            duration: duration,
            trackNumber: finalTrackNumber,
            artworkData: artworkData
        )

        return (track: track, albumTitle: finalAlbum, albumArtist: finalArtist, artwork: artworkData)
    }

    private func findAudioFiles(in folderURL: URL) -> [URL] {
        var results: [URL] = []
        let fileManager = FileManager.default
        let enumerator = fileManager.enumerator(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey],
            options: [.skipsHiddenFiles, .skipsPackageDescendants]
        )

        while let fileURL = enumerator?.nextObject() as? URL {
            if supportedExtensions.contains(fileURL.pathExtension.lowercased()) {
                results.append(fileURL)
            }
        }
        return results.sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }
    }
}

// MARK: - Делегат для перехвата редиректов коротких ссылок (on.soundcloud.com)
final class SoundCloudRedirectDelegate: NSObject, URLSessionTaskDelegate {
    var redirectedURL: String?

    func urlSession(
        _ session: URLSession,
        task: URLSessionTask,
        willPerformHTTPRedirection response: HTTPURLResponse,
        newRequest request: URLRequest,
        completionHandler: @escaping (URLRequest?) -> Void
    ) {
        if let location = response.value(forHTTPHeaderField: "Location") {
            redirectedURL = location
        } else if let location = response.allHeaderFields["Location"] as? String {
            redirectedURL = location
        } else if let location = response.allHeaderFields["location"] as? String {
            redirectedURL = location
        } else if let u = request.url?.absoluteString {
            redirectedURL = u
        }

        // Если получен целевой URL soundcloud.com (не короткий), прерываем редирект
        if let target = redirectedURL, target.contains("soundcloud.com") && !target.contains("on.soundcloud.com") {
            completionHandler(nil)
            return
        }

        // Если это кастомная схема (soundcloud://), останавливаем, чтобы не было ошибки unsupported URL
        if request.url?.scheme != "http" && request.url?.scheme != "https" {
            completionHandler(nil)
            return
        }

        completionHandler(request)
    }
}

// MARK: - Автоопределение платформы по ссылке (SoundCloud / YouTube)
enum ImportLinkPlatform {
    case soundcloud
    case youtube

    static func detect(from rawString: String) -> ImportLinkPlatform? {
        let clean = rawString.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !clean.isEmpty else { return nil }
        if clean.contains("soundcloud.com") || clean.contains("snd.sc") {
            return .soundcloud
        }
        if clean.contains("youtube.com") || clean.contains("youtu.be") {
            return .youtube
        }
        return nil
    }

    var displayName: String {
        switch self {
        case .soundcloud: return "SoundCloud"
        case .youtube: return "YouTube"
        }
    }

    var badgeText: String {
        switch self {
        case .soundcloud: return "SoundCloud • трек или альбом (MP3 320)"
        case .youtube: return "YouTube • аудиодорожка (AAC M4A)"
        }
    }

    var tintColor: Color {
        switch self {
        case .soundcloud: return .orange
        case .youtube: return .red
        }
    }

    var iconName: String {
        switch self {
        case .soundcloud: return "waveform.circle.fill"
        case .youtube: return "play.rectangle.fill"
        }
    }
}

enum YouTubeImportFormat: String, CaseIterable, Identifiable {
    case audio = "Аудио (M4A)"
    case video = "Видео (MP4)"
    var id: String { rawValue }
}

// MARK: - Результат разрешения ссылки SoundCloud
enum SoundCloudResolvedItem {
    case track([String: Any])
    case playlist([String: Any])
}

private struct YouTubeClientProfile {
    let clientName: String
    let clientVersion: String
    let clientIdHeader: String
    let deviceMake: String
    let deviceModel: String
    let osName: String
    let osVersion: String
    let androidSdkVersion: Int?
    let userAgent: String

    static let allProfiles: [YouTubeClientProfile] = [
        YouTubeClientProfile(
            clientName: "IOS",
            clientVersion: "20.10.4",
            clientIdHeader: "5",
            deviceMake: "Apple",
            deviceModel: "iPhone16,2",
            osName: "iPhone",
            osVersion: "18.3.2.22D82",
            androidSdkVersion: nil,
            userAgent: "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)"
        ),
        YouTubeClientProfile(
            clientName: "ANDROID",
            clientVersion: "20.10.38",
            clientIdHeader: "3",
            deviceMake: "Google",
            deviceModel: "Pixel 8",
            osName: "Android",
            osVersion: "14",
            androidSdkVersion: 34,
            userAgent: "com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip"
        ),
        YouTubeClientProfile(
            clientName: "ANDROID_VR",
            clientVersion: "1.62.27",
            clientIdHeader: "28",
            deviceMake: "Oculus",
            deviceModel: "Quest 3",
            osName: "Android",
            osVersion: "12L",
            androidSdkVersion: 32,
            userAgent: "com.google.android.apps.youtube.vr.oculus/1.62.27 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip"
        )
    ]
}

private struct YouTubeResolvedStream {
    enum Kind {
        case directAudioMP4
        case muxedVideoMP4
        case adaptiveVideoMP4
        case hlsManifest
    }

    let url: URL
    let kind: Kind
    let userAgent: String
    let bitrate: Int
    let height: Int
}

private struct YouTubeResolvedVideo {
    let videoId: String
    let title: String
    let artist: String
    let fallbackDuration: TimeInterval
    let artworkUrls: [String]
    let streams: [YouTubeResolvedStream]
    let audioStreams: [YouTubeResolvedStream]
    let adaptiveVideoStreams: [YouTubeResolvedStream]
    let muxedVideoStreams: [YouTubeResolvedStream]
    let hlsStreams: [YouTubeResolvedStream]
}

// MARK: - Загрузчик треков и альбомов из SoundCloud (MP3 320 kbps)
@MainActor
final class SoundCloudDownloader: ObservableObject {
    static let shared = SoundCloudDownloader()

    @Published var isDownloading: Bool = false
    @Published var progress: Double = 0.0
    @Published var statusMessage: String = ""
    @Published var errorMessage: String? = nil
    @Published var lastImportedTrack: Track? = nil
    @Published var lastImportedPlaylist: Playlist? = nil
    @Published var lastImportedTracksCount: Int = 0

    private let fallbackClientId = "39AVoiZVrdvJEMFLH8T0c5WGshQaAPRJ"
    private let desktopUserAgent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/120.0.0.0 Safari/537.36"

    func reset() {
        isDownloading = false
        progress = 0.0
        statusMessage = ""
        errorMessage = nil
        lastImportedTrack = nil
        lastImportedPlaylist = nil
        lastImportedTracksCount = 0
    }

    func clearCompletedResult() {
        guard !isDownloading else { return }
        errorMessage = nil
        lastImportedTrack = nil
        lastImportedPlaylist = nil
        lastImportedTracksCount = 0
    }

    /// Очистка строки для использования в качестве имени папки или файла
    func sanitizeName(_ name: String) -> String {
        sanitizeFileName(name)
    }

    /// Извлечение актуального client_id или fallback
    func getClientId() async -> String {
        do {
            guard let pageURL = URL(string: "https://soundcloud.com") else { return fallbackClientId }
            var req = URLRequest(url: pageURL)
            req.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
            req.timeoutInterval = 6
            let (htmlData, _) = try await URLSession.shared.data(for: req)
            guard let html = String(data: htmlData, encoding: .utf8) else { return fallbackClientId }

            let pattern = #"https://a-v2\.sndcdn\.com/assets/[^"']+\.js"#
            guard let regex = try? NSRegularExpression(pattern: pattern) else { return fallbackClientId }
            let matches = regex.matches(in: html, range: NSRange(html.startIndex..., in: html))

            for m in matches.suffix(2).reversed() {
                if let range = Range(m.range, in: html), let scriptURL = URL(string: String(html[range])) {
                    var sReq = URLRequest(url: scriptURL)
                    sReq.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
                    sReq.timeoutInterval = 5
                    if let (sData, _) = try? await URLSession.shared.data(for: sReq),
                       let sContent = String(data: sData, encoding: .utf8) {
                        let cidPattern = #"client_id[:=]["']([a-zA-Z0-9]{32})["']"#
                        if let cidRegex = try? NSRegularExpression(pattern: cidPattern),
                           let cidMatch = cidRegex.firstMatch(in: sContent, range: NSRange(sContent.startIndex..., in: sContent)),
                           let cidRange = Range(cidMatch.range(at: 1), in: sContent) {
                            let cid = String(sContent[cidRange])
                            if !cid.isEmpty {
                                return cid
                            }
                        }
                    }
                }
            }
        } catch {
            print("SoundCloud client_id fallback used: \(error)")
        }
        return fallbackClientId
    }

    /// Удаление трекинговых параметров из ссылки (?si=..., utm_...) и нормализация домена
    func cleanUrlString(_ rawUrlString: String) -> String {
        var clean = rawUrlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !clean.hasPrefix("http://") && !clean.hasPrefix("https://") {
            clean = "https://" + clean
        }

        // Заменяем мобильный домен m.soundcloud.com на десктопный soundcloud.com,
        // так как api-v2.soundcloud.com/resolve возвращает пустой объект {} для m.soundcloud.com!
        clean = clean.replacingOccurrences(of: "://m.soundcloud.com", with: "://soundcloud.com")
        clean = clean.replacingOccurrences(of: "://mobile.soundcloud.com", with: "://soundcloud.com")

        guard let comp = URLComponents(string: clean) else { return clean }
        var cleanComp = comp
        if let items = comp.queryItems {
            let filtered = items.filter { item in
                let n = item.name.lowercased()
                return n != "si" && !n.hasPrefix("utm_") && n != "ref"
            }
            cleanComp.queryItems = filtered.isEmpty ? nil : filtered
        }
        return cleanComp.url?.absoluteString ?? clean
    }

    /// Разворачивание коротких ссылок (on.soundcloud.com)
    func expandUrlIfNeeded(_ rawUrlString: String) async -> String {
        let clean = cleanUrlString(rawUrlString)
        guard let url = URL(string: clean) else { return clean }

        if url.host?.contains("on.soundcloud.com") == true {
            statusMessage = "Распознавание короткой ссылки..."

            // Способ 1: через URLSession delegate с прерыванием
            let delegate = SoundCloudRedirectDelegate()
            let config = URLSessionConfiguration.default
            let session = URLSession(configuration: config, delegate: delegate, delegateQueue: nil)

            var request = URLRequest(url: url)
            request.httpMethod = "GET"
            request.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
            request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")
            request.timeoutInterval = 10

            if let (data, response) = try? await session.data(for: request) {
                if let loc = delegate.redirectedURL, loc.contains("soundcloud.com") && !loc.contains("on.soundcloud.com") {
                    return cleanUrlString(loc)
                }
                if let respUrl = response.url?.absoluteString, respUrl.contains("soundcloud.com") && !respUrl.contains("on.soundcloud.com") {
                    return cleanUrlString(respUrl)
                }
                if let html = String(data: data, encoding: .utf8) {
                    if let ogUrl = extractRegexMatch(in: html, pattern: #"<meta\s+property=["']og:url["']\s+content=["'](https://[^"']*soundcloud\.com/[^"']+)["']"#) {
                        return cleanUrlString(ogUrl)
                    }
                    if let canonical = extractRegexMatch(in: html, pattern: #"<link\s+rel=["']canonical["']\s+href=["'](https://[^"']*soundcloud\.com/[^"']+)["']"#) {
                        return cleanUrlString(canonical)
                    }
                    if let trackID = extractRegexMatch(in: html, pattern: #"soundcloud://tracks[:/](\d+)"#) {
                        return "track_id:\(trackID)"
                    }
                }
            }

            // Способ 2: резервный запрос без делегата (URLSession сам следует редиректам)
            var directReq = URLRequest(url: url)
            directReq.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
            directReq.timeoutInterval = 10
            if let (dData, dResp) = try? await URLSession.shared.data(for: directReq) {
                if let finalUrl = dResp.url?.absoluteString, finalUrl.contains("soundcloud.com") && !finalUrl.contains("on.soundcloud.com") {
                    return cleanUrlString(finalUrl)
                }
                if let html = String(data: dData, encoding: .utf8) {
                    if let ogUrl = extractRegexMatch(in: html, pattern: #"<meta\s+property=["']og:url["']\s+content=["'](https://[^"']*soundcloud\.com/[^"']+)["']"#) {
                        return cleanUrlString(ogUrl)
                    }
                }
            }
        }
        return clean
    }

    private func extractRegexMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)),
              match.numberOfRanges > 1,
              let range = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[range])
    }

    /// Разрешение URL: трек или альбом/плейлист
    private func resolveItem(from rawUrlString: String, clientId: String) async throws -> SoundCloudResolvedItem {
        let resolvedUrlString = await expandUrlIfNeeded(rawUrlString)

        // Вариант 1: Поиск по track_id
        if resolvedUrlString.hasPrefix("track_id:") {
            let trackId = resolvedUrlString.replacingOccurrences(of: "track_id:", with: "")
            if let trackURL = URL(string: "https://api-v2.soundcloud.com/tracks/\(trackId)?client_id=\(clientId)") {
                var req = URLRequest(url: trackURL)
                req.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
                if let (data, resp) = try? await URLSession.shared.data(for: req),
                   let http = resp as? HTTPURLResponse, http.statusCode == 200,
                   let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
                    return .track(json)
                }
            }
        }

        // Вариант 2: Запрос к resolve endpoint
        var components = URLComponents(string: "https://api-v2.soundcloud.com/resolve")
        components?.queryItems = [
            URLQueryItem(name: "url", value: resolvedUrlString),
            URLQueryItem(name: "client_id", value: clientId)
        ]
        if let resolveURL = components?.url {
            var req = URLRequest(url: resolveURL)
            req.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
            if let (resolveData, resolveResp) = try? await URLSession.shared.data(for: req),
               let http = resolveResp as? HTTPURLResponse, http.statusCode == 200,
               let json = try? JSONSerialization.jsonObject(with: resolveData) as? [String: Any],
               !json.isEmpty,
               (json["id"] != nil || json["tracks"] != nil) {
                let kind = json["kind"] as? String ?? ""
                if kind == "playlist" {
                    return .playlist(json)
                } else {
                    return .track(json)
                }
            }
        }

        // Вариант 3: Резервный парсинг window.__sc_hydration из HTML страницы
        if let pageURL = URL(string: resolvedUrlString) {
            statusMessage = "Анализ страницы SoundCloud..."
            var pageReq = URLRequest(url: pageURL)
            pageReq.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
            if let (pageData, _) = try? await URLSession.shared.data(for: pageReq),
               let html = String(data: pageData, encoding: .utf8) {
                let hydrationPattern = #"window\.__sc_hydration\s*=\s*(\[.*?\]);\s*<\/script>"#
                if let regex = try? NSRegularExpression(pattern: hydrationPattern, options: .dotMatchesLineSeparators),
                   let match = regex.firstMatch(in: html, range: NSRange(html.startIndex..., in: html)),
                   match.numberOfRanges > 1,
                   let jsonRange = Range(match.range(at: 1), in: html),
                   let hData = String(html[jsonRange]).data(using: .utf8),
                   let items = try? JSONSerialization.jsonObject(with: hData) as? [[String: Any]] {
                    for item in items where (item["hydratable"] as? String) == "playlist" {
                        if let playlist = item["data"] as? [String: Any] {
                            return .playlist(playlist)
                        }
                    }
                    for item in items where (item["hydratable"] as? String) == "sound" {
                        if let sound = item["data"] as? [String: Any] {
                            return .track(sound)
                        }
                    }
                }

                // Дополнительный поиск ID трека в мета-тегах (al:ios:url или twitter:app:url:iphone)
                if let trackID = extractRegexMatch(in: html, pattern: #"soundcloud:\/\/(?:tracks|sounds)[:/](\d+)"#),
                   let trackURL = URL(string: "https://api-v2.soundcloud.com/tracks/\(trackID)?client_id=\(clientId)") {
                    var tReq = URLRequest(url: trackURL)
                    tReq.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
                    if let (tData, tResp) = try? await URLSession.shared.data(for: tReq),
                       let tHttp = tResp as? HTTPURLResponse, tHttp.statusCode == 200,
                       let tJson = try? JSONSerialization.jsonObject(with: tData) as? [String: Any],
                       !tJson.isEmpty {
                        return .track(tJson)
                    }
                }
            }
        }

        throw NSError(domain: "SoundCloud", code: 404, userInfo: [NSLocalizedDescriptionKey: "Трек или альбом не найден. Проверьте ссылку на SoundCloud."])
    }

    /// Скачивание аудиопотока одного трека
    private func downloadTrackAudio(
        trackDict: [String: Any],
        clientId: String,
        progressBase: Double,
        progressSpan: Double
    ) async throws -> (audioData: Data, fileExtension: String, duration: Double) {
        guard let media = trackDict["media"] as? [String: Any],
              let transcodings = media["transcodings"] as? [[String: Any]],
              !transcodings.isEmpty else {
            throw NSError(domain: "SoundCloud", code: 4, userInfo: [NSLocalizedDescriptionKey: "У трека нет доступного аудиопотока."])
        }

        let sortedTranscodings = transcodings.sorted { t1, t2 in
            let f1 = t1["format"] as? [String: Any]
            let p1 = f1?["protocol"] as? String ?? ""
            let m1 = f1?["mime_type"] as? String ?? ""

            let f2 = t2["format"] as? [String: Any]
            let p2 = f2?["protocol"] as? String ?? ""
            let m2 = f2?["mime_type"] as? String ?? ""

            func score(p: String, m: String) -> Int {
                if p == "progressive" && m.contains("mpeg") { return 100 }
                if p == "hls" && m.contains("mp4") { return 90 }
                if p == "hls" && m.contains("mpeg") { return 80 }
                return 50
            }
            return score(p: p1, m: m1) > score(p: p2, m: m2)
        }

        var activeStreamDirectURL: URL? = nil
        var chosenTranscoding: [String: Any]? = nil

        for t in sortedTranscodings {
            guard let streamApiUrlStr = t["url"] as? String,
                  let streamApiURL = URL(string: "\(streamApiUrlStr)?client_id=\(clientId)") else { continue }

            var streamReq = URLRequest(url: streamApiURL)
            streamReq.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
            streamReq.timeoutInterval = 8

            if let (streamData, sResp) = try? await URLSession.shared.data(for: streamReq),
               let http = sResp as? HTTPURLResponse, http.statusCode == 200,
               let streamJson = try? JSONSerialization.jsonObject(with: streamData) as? [String: Any],
               let directMediaUrlStr = streamJson["url"] as? String,
               let directMediaURL = URL(string: directMediaUrlStr) {
                activeStreamDirectURL = directMediaURL
                chosenTranscoding = t
                break
            }
        }

        guard let directMediaURL = activeStreamDirectURL, let transcoding = chosenTranscoding else {
            throw NSError(domain: "SoundCloud", code: 6, userInfo: [NSLocalizedDescriptionKey: "Не удалось получить ссылку на аудиопоток."])
        }

        let format = transcoding["format"] as? [String: Any]
        let proto = format?["protocol"] as? String ?? ""
        let isHls = proto == "hls" || directMediaURL.pathExtension.lowercased() == "m3u8" || directMediaURL.absoluteString.contains(".m3u8")

        var finalAudioData = Data()
        var fileExtension = "mp3"

        if isHls {
            var m3u8Req = URLRequest(url: directMediaURL)
            m3u8Req.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
            let (m3u8Data, _) = try await URLSession.shared.data(for: m3u8Req)
            guard let m3u8Text = String(data: m3u8Data, encoding: .utf8) else {
                throw NSError(domain: "SoundCloud", code: 7, userInfo: [NSLocalizedDescriptionKey: "Не удалось прочитать m3u8 плейлист."])
            }

            var segmentUrls: [URL] = []
            var initUrl: URL? = nil

            let lines = m3u8Text.components(separatedBy: .newlines)
            for line in lines {
                let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
                if trimmed.hasPrefix("#EXT-X-MAP:URI=\"") {
                    let mapPart = trimmed.replacingOccurrences(of: "#EXT-X-MAP:URI=\"", with: "")
                    if let endQuote = mapPart.firstIndex(of: "\"") {
                        let uriString = String(mapPart[..<endQuote])
                        initUrl = URL(string: uriString, relativeTo: directMediaURL)?.absoluteURL
                    }
                } else if !trimmed.hasPrefix("#") && !trimmed.isEmpty {
                    if let segURL = URL(string: trimmed, relativeTo: directMediaURL)?.absoluteURL {
                        segmentUrls.append(segURL)
                    }
                }
            }

            if initUrl != nil {
                fileExtension = "m4a"
                if let iUrl = initUrl, let (iData, _) = try? await URLSession.shared.data(from: iUrl) {
                    finalAudioData.append(iData)
                }
            }

            let totalSegs = max(1, segmentUrls.count)
            for (idx, segUrl) in segmentUrls.enumerated() {
                if let (segData, _) = try? await URLSession.shared.data(from: segUrl) {
                    finalAudioData.append(segData)
                }
                let segFrac = Double(idx + 1) / Double(totalSegs)
                self.progress = min(0.98, progressBase + progressSpan * segFrac)
            }
        } else {
            var audioReq = URLRequest(url: directMediaURL)
            audioReq.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
            let (downloadedData, _) = try await URLSession.shared.data(for: audioReq)
            finalAudioData = downloadedData
            fileExtension = "mp3"
            self.progress = min(0.98, progressBase + progressSpan)
        }

        guard !finalAudioData.isEmpty else {
            throw NSError(domain: "SoundCloud", code: 8, userInfo: [NSLocalizedDescriptionKey: "Загруженный аудиофайл пуст."])
        }

        let durationMs = (trackDict["duration"] as? Double) ?? ((trackDict["full_duration"] as? Double) ?? 0.0)
        let durationSec = durationMs > 0 ? durationMs / 1000.0 : 0.0

        return (finalAudioData, fileExtension, durationSec)
    }

    /// Импорт альбома или плейлиста SoundCloud: создаёт новую папку с названием альбома и сохраняет туда все треки
    private func importPlaylist(
        playlistDict: [String: Any],
        clientId: String,
        targetPlaylist: Playlist?,
        libraryStore: LibraryStore
    ) async throws -> (tracks: [Track], playlist: Playlist?) {
        let albumTitle = (playlistDict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Альбом SoundCloud"
        let userDict = playlistDict["user"] as? [String: Any]
        let albumArtist = (userDict?["username"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "SoundCloud Artist"

        // Загрузка обложки альбома (2000×2000 px)
        statusMessage = "Загрузка обложки альбома «\(albumTitle)» (2000×2000)..."
        progress = 0.15

        let rawAlbumArtUrl = (playlistDict["artwork_url"] as? String) ?? (userDict?["avatar_url"] as? String)
        let albumArtworkData = await fetchHighResArtworkData(from: rawAlbumArtUrl)

        guard let rawTracks = playlistDict["tracks"] as? [[String: Any]], !rawTracks.isEmpty else {
            throw NSError(domain: "SoundCloud", code: 404, userInfo: [NSLocalizedDescriptionKey: "В этом альбоме нет доступных треков."])
        }

        statusMessage = "Получение списка треков альбома (\(rawTracks.count))..."
        progress = 0.20

        // SoundCloud возвращает треки после первых пяти без media (заглушки). Пакетно догружаем недостающие
        var allTrackDicts: [[String: Any]] = []
        let stubIds = rawTracks.filter { $0["media"] == nil }.compactMap { ($0["id"] as? Int) ?? ($0["id"] as? Int64).map(Int.init) }

        var resolvedStubs: [Int: [String: Any]] = [:]
        let chunkSize = 50
        for i in stride(from: 0, to: stubIds.count, by: chunkSize) {
            let end = Swift.min(i + chunkSize, stubIds.count)
            let chunk = stubIds[i..<end]
            let idsStr = chunk.map(String.init).joined(separator: ",")
            if let batchURL = URL(string: "https://api-v2.soundcloud.com/tracks?ids=\(idsStr)&client_id=\(clientId)") {
                var bReq = URLRequest(url: batchURL)
                bReq.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
                if let (bData, _) = try? await URLSession.shared.data(for: bReq),
                   let bArray = try? JSONSerialization.jsonObject(with: bData) as? [[String: Any]] {
                    for t in bArray {
                        if let tid = t["id"] as? Int {
                            resolvedStubs[tid] = t
                        }
                    }
                }
            }
        }

        for t in rawTracks {
            if t["media"] != nil {
                allTrackDicts.append(t)
            } else if let tid = (t["id"] as? Int) ?? (t["id"] as? Int64).map(Int.init), let full = resolvedStubs[tid] {
                allTrackDicts.append(full)
            }
        }

        guard !allTrackDicts.isEmpty else {
            throw NSError(domain: "SoundCloud", code: 4, userInfo: [NSLocalizedDescriptionKey: "Не удалось получить аудиопотоки треков из альбома."])
        }

        // 1. Создание отдельной изолированной папки на диске с уникальным UUID альбома
        let fileManager = FileManager.default
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let albumFolderID = UUID().uuidString
        let albumDir = docs.appendingPathComponent("Library/Music/\(albumFolderID)", isDirectory: true)
        if !fileManager.fileExists(atPath: albumDir.path) {
            try fileManager.createDirectory(at: albumDir, withIntermediateDirectories: true)
        }

        let total = allTrackDicts.count
        var downloadedTracks: [Track] = []

        // 2. Скачивание всех треков альбома в эту папку
        for (index, tDict) in allTrackDicts.enumerated() {
            let trackID = UUID()
            let trackTitle = (tDict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "Track \(index + 1)"
            let tUser = tDict["user"] as? [String: Any]
            let trackArtist = (tUser?["username"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? albumArtist

            statusMessage = "Загрузка [\(index + 1)/\(total)]: \(trackTitle)..."

            let progressBase = 0.22 + (Double(index) / Double(total)) * 0.70
            let progressSpan = 0.70 / Double(total)

            do {
                let (audioData, ext, fallbackDur) = try await downloadTrackAudio(
                    trackDict: tDict,
                    clientId: clientId,
                    progressBase: progressBase,
                    progressSpan: progressSpan
                )

                let safeTrackTitle = sanitizeName(trackTitle)
                let trackIndexStr = String(format: "%02d", index + 1)
                let fileName = "\(trackIndexStr) - \(safeTrackTitle).\(ext)"
                let destinationURL = albumDir.appendingPathComponent(fileName)

                try audioData.write(to: destinationURL, options: .atomic)

                let relativePath = "Library/Music/\(albumFolderID)/\(fileName)"
                let bookmarkData = try? destinationURL.bookmarkData(options: .minimalBookmark)

                var finalDuration = fallbackDur
                let asset = AVURLAsset(url: destinationURL)
                if let cmDur = try? await asset.load(.duration), cmDur.seconds.isFinite && cmDur.seconds > 0 {
                    finalDuration = cmDur.seconds
                }

                // Индивидуальная обложка трека (2000×2000 px) или обложка альбома
                var trackArtworkData: Data? = nil
                if let tArtStr = tDict["artwork_url"] as? String {
                    trackArtworkData = await fetchHighResArtworkData(from: tArtStr)
                }
                if trackArtworkData == nil {
                    trackArtworkData = albumArtworkData
                }

                let track = Track(
                    id: trackID,
                    title: trackTitle,
                    artist: trackArtist,
                    albumName: albumTitle,
                    relativeFilePath: relativePath,
                    bookmarkData: bookmarkData,
                    duration: finalDuration,
                    trackNumber: index + 1,
                    artworkData: trackArtworkData
                )
                downloadedTracks.append(track)
            } catch {
                print("Пропуск трека \(trackTitle) из-за ошибки: \(error)")
            }
        }

        guard !downloadedTracks.isEmpty else {
            throw NSError(domain: "SoundCloud", code: 9, userInfo: [NSLocalizedDescriptionKey: "Не удалось загрузить ни одного трека из альбома."])
        }

        // 3. Добавление треков в медиатеку (под именем альбома)
        statusMessage = "Сохранение альбома и плейлиста..."
        progress = 0.95

        libraryStore.addTracks(downloadedTracks, forAlbum: albumTitle, artist: albumArtist, artwork: albumArtworkData)

        // 4. Создание плейлиста с названием альбома и добавление в него всех треков
        let playlist = libraryStore.createPlaylist(
            title: albumTitle,
            description: "Альбом из SoundCloud • \(albumArtist)",
            initialTrackIDs: downloadedTracks.map { $0.id },
            artworkData: albumArtworkData
        )

        // Если было выбрано добавление в целевой плейлист, добавляем и в него
        if let target = targetPlaylist, target.id != playlist.id {
            for t in downloadedTracks {
                libraryStore.addTrack(t, to: target)
            }
        }

        progress = 1.0
        statusMessage = "Альбом «\(albumTitle)» загружен! Сохранено \(downloadedTracks.count) треков и создан плейлист."
        lastImportedPlaylist = playlist
        lastImportedTracksCount = downloadedTracks.count
        isDownloading = false

        return (downloadedTracks, playlist)
    }

    /// Импорт одиночного трека SoundCloud в папку с названием альбома
    private func importSingleTrack(
        trackDict: [String: Any],
        clientId: String,
        targetPlaylist: Playlist?,
        libraryStore: LibraryStore
    ) async throws -> Track {
        let title = (trackDict["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "SoundCloud Track"
        let userDict = trackDict["user"] as? [String: Any]
        let artist = (userDict?["username"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "SoundCloud Artist"

        // Название альбома трека (если есть тег, иначе SoundCloud)
        var rawAlbumName = (trackDict["release_title"] as? String)
            ?? ((trackDict["publisher_metadata"] as? [String: Any])?["album_title"] as? String)
            ?? ((trackDict["publisher_metadata"] as? [String: Any])?["release_title"] as? String)
        if rawAlbumName == nil || rawAlbumName?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == true {
            rawAlbumName = "SoundCloud"
        }
        let albumTitle = rawAlbumName!

        progress = 0.25
        statusMessage = "Загрузка обложки трека (2000×2000)..."

        let rawTrackArtUrl = (trackDict["artwork_url"] as? String) ?? (userDict?["avatar_url"] as? String)
        let artworkData = await fetchHighResArtworkData(from: rawTrackArtUrl)

        progress = 0.35
        statusMessage = "Загрузка аудиопотока (320 kbps)..."

        let (audioData, fileExtension, fallbackDuration) = try await downloadTrackAudio(
            trackDict: trackDict,
            clientId: clientId,
            progressBase: 0.35,
            progressSpan: 0.55
        )

        progress = 0.92
        statusMessage = "Сохранение трека в папку альбома..."

        return try await saveImportedAudioData(
            audioData,
            fileExtension: fileExtension,
            title: title,
            artist: artist,
            albumTitle: albumTitle,
            artworkData: artworkData,
            fallbackDuration: fallbackDuration,
            targetPlaylist: targetPlaylist,
            libraryStore: libraryStore
        )
    }

    /// Общее сохранение аудиоданных трека в изолированную папку `Library/Music/<UUID>/` и регистрация в `LibraryStore`
    private func saveImportedAudioData(
        _ audioData: Data,
        fileExtension: String,
        title: String,
        artist: String,
        albumTitle: String,
        artworkData: Data?,
        fallbackDuration: TimeInterval,
        targetPlaylist: Playlist?,
        libraryStore: LibraryStore
    ) async throws -> Track {
        let trackID = UUID()
        let fileManager = FileManager.default
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let trackDir = docs.appendingPathComponent("Library/Music/\(trackID.uuidString)", isDirectory: true)
        if !fileManager.fileExists(atPath: trackDir.path) {
            try fileManager.createDirectory(at: trackDir, withIntermediateDirectories: true)
        }

        let safeTitle = sanitizeName(title)
        let fileName = "\(safeTitle).\(fileExtension)"
        let destinationURL = trackDir.appendingPathComponent(fileName)
        try audioData.write(to: destinationURL, options: .atomic)

        return try await registerSavedTrackFile(
            at: destinationURL,
            trackID: trackID,
            fileName: fileName,
            title: title,
            artist: artist,
            albumTitle: albumTitle,
            artworkData: artworkData,
            fallbackDuration: fallbackDuration,
            targetPlaylist: targetPlaylist,
            libraryStore: libraryStore
        )
    }

    /// Сохраняет уже готовый временный аудио- или видеофайл в изолированную папку и регистрирует в `LibraryStore`
    private func saveImportedAudioFile(
        from tempFileURL: URL,
        fileExtension: String,
        title: String,
        artist: String,
        albumTitle: String,
        artworkData: Data?,
        fallbackDuration: TimeInterval,
        targetPlaylist: Playlist?,
        libraryStore: LibraryStore,
        isVideo: Bool = false
    ) async throws -> Track {
        let trackID = UUID()
        let fileManager = FileManager.default
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let rootSubdir = isVideo ? "Library/Videos" : "Library/Music"
        let trackDir = docs.appendingPathComponent("\(rootSubdir)/\(trackID.uuidString)", isDirectory: true)
        if !fileManager.fileExists(atPath: trackDir.path) {
            try fileManager.createDirectory(at: trackDir, withIntermediateDirectories: true)
        }

        let safeTitle = sanitizeName(title)
        let fileName = "\(safeTitle).\(fileExtension)"
        let destinationURL = trackDir.appendingPathComponent(fileName)
        if fileManager.fileExists(atPath: destinationURL.path) {
            try fileManager.removeItem(at: destinationURL)
        }
        try fileManager.moveItem(at: tempFileURL, to: destinationURL)

        let relativePath = "\(rootSubdir)/\(trackID.uuidString)/\(fileName)"
        let bookmarkData = try? destinationURL.bookmarkData(options: .minimalBookmark)

        var finalDuration = fallbackDuration
        let asset = AVURLAsset(url: destinationURL)
        if let cmDuration = try? await asset.load(.duration), cmDuration.seconds.isFinite && cmDuration.seconds > 0 {
            finalDuration = cmDuration.seconds
        }

        let track = Track(
            id: trackID,
            title: title,
            artist: artist,
            albumName: albumTitle,
            relativeFilePath: relativePath,
            bookmarkData: bookmarkData,
            duration: finalDuration,
            artworkData: artworkData,
            isVideo: isVideo
        )

        if isVideo {
            libraryStore.addVideo(track)
            statusMessage = "Видео «\(title)» сохранено во вкладку «Видео»!"
        } else {
            libraryStore.addTracks([track], forAlbum: albumTitle, artist: artist, artwork: artworkData)
            if let playlist = targetPlaylist {
                libraryStore.addTrack(track, to: playlist)
            }
            statusMessage = "Трек «\(title)» успешно импортирован!"
        }

        progress = 1.0
        lastImportedTrack = track
        isDownloading = false
        return track
    }

    private func registerSavedTrackFile(
        at destinationURL: URL,
        trackID: UUID,
        fileName: String,
        title: String,
        artist: String,
        albumTitle: String,
        artworkData: Data?,
        fallbackDuration: TimeInterval,
        targetPlaylist: Playlist?,
        libraryStore: LibraryStore
    ) async throws -> Track {
        let relativePath = "Library/Music/\(trackID.uuidString)/\(fileName)"
        let bookmarkData = try? destinationURL.bookmarkData(options: .minimalBookmark)

        var finalDuration = fallbackDuration
        let asset = AVURLAsset(url: destinationURL)
        if let cmDuration = try? await asset.load(.duration), cmDuration.seconds.isFinite && cmDuration.seconds > 0 {
            finalDuration = cmDuration.seconds
        }

        let track = Track(
            id: trackID,
            title: title,
            artist: artist,
            albumName: albumTitle,
            relativeFilePath: relativePath,
            bookmarkData: bookmarkData,
            duration: finalDuration,
            artworkData: artworkData
        )

        libraryStore.addTracks([track], forAlbum: albumTitle, artist: artist, artwork: artworkData)

        if let playlist = targetPlaylist {
            libraryStore.addTrack(track, to: playlist)
        }

        progress = 1.0
        statusMessage = "Трек «\(title)» успешно импортирован!"
        lastImportedTrack = track
        isDownloading = false

        return track
    }

    /// Загружает обложку в ультра-высоком разрешении (пытается взять исходный мастер -original. до 2000×2000 / 3000×3000)
    /// и приводит её к эталону 2000×2000 пикселей высокой чёткости.
    func fetchHighResArtworkData(from rawUrlString: String?) async -> Data? {
        guard let rawUrlString = rawUrlString, !rawUrlString.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        var candidateUrls: [String] = []

        // 1. Приоритет: -original. (полноразмерный мастер-оригинал, залитый автором)
        if rawUrlString.contains("-large.") {
            candidateUrls.append(rawUrlString.replacingOccurrences(of: "-large.", with: "-original."))
            candidateUrls.append(rawUrlString.replacingOccurrences(of: "-large.", with: "-t500x500."))
        } else if rawUrlString.contains("-t500x500.") {
            candidateUrls.append(rawUrlString.replacingOccurrences(of: "-t500x500.", with: "-original."))
            candidateUrls.append(rawUrlString)
        }
        candidateUrls.append(rawUrlString)

        for urlStr in candidateUrls {
            guard let url = URL(string: urlStr) else { continue }
            var request = URLRequest(url: url)
            request.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 12.0

            if let (data, response) = try? await URLSession.shared.data(for: request),
               let httpResp = response as? HTTPURLResponse,
               httpResp.statusCode == 200,
               data.count > 1000,
               let image = UIImage(data: data),
               image.size.width > 0, image.size.height > 0 {
                return ArtworkProcessor.processTo2000x2000(image: image) ?? data
            }
        }

        return nil
    }

    /// Главный метод импорта: автоматически определяет платформу (SoundCloud или YouTube)
    @discardableResult
    func importTrackOrAlbum(
        from rawUrl: String,
        youTubeFormat: YouTubeImportFormat = .audio,
        targetPlaylist: Playlist? = nil,
        libraryStore: LibraryStore
    ) async throws -> (tracks: [Track], playlist: Playlist?) {
        let trimmedUrl = rawUrl.trimmingCharacters(in: .whitespacesAndNewlines)
        isDownloading = true
        progress = 0.05
        errorMessage = nil
        lastImportedTrack = nil
        lastImportedPlaylist = nil
        lastImportedTracksCount = 0

        if ImportLinkPlatform.detect(from: trimmedUrl) == .youtube {
            let track = try await importYouTubeTrack(
                from: trimmedUrl,
                format: youTubeFormat,
                targetPlaylist: targetPlaylist,
                libraryStore: libraryStore
            )
            return ([track], nil)
        }

        statusMessage = "Подключение к SoundCloud..."
        let clientId = await getClientId()
        progress = 0.12
        statusMessage = "Поиск метаданных..."

        let item = try await resolveItem(from: trimmedUrl, clientId: clientId)

        switch item {
        case .playlist(let playlistDict):
            return try await importPlaylist(
                playlistDict: playlistDict,
                clientId: clientId,
                targetPlaylist: targetPlaylist,
                libraryStore: libraryStore
            )
        case .track(let trackDict):
            let track = try await importSingleTrack(
                trackDict: trackDict,
                clientId: clientId,
                targetPlaylist: targetPlaylist,
                libraryStore: libraryStore
            )
            return ([track], nil)
        }
    }

    // MARK: - Импорт аудио или видео с YouTube (InnerTube + fallback)

    private func importYouTubeTrack(
        from rawUrl: String,
        format: YouTubeImportFormat,
        targetPlaylist: Playlist?,
        libraryStore: LibraryStore
    ) async throws -> Track {
        statusMessage = "Анализ ссылки YouTube..."
        guard let videoId = extractYouTubeVideoID(from: rawUrl) else {
            throw NSError(
                domain: "YouTube",
                code: 400,
                userInfo: [NSLocalizedDescriptionKey: "Не удалось распознать видео в ссылке YouTube. Вставьте ссылку на конкретный ролик или трек."]
            )
        }

        progress = 0.15
        statusMessage = "Получение метаданных YouTube..."

        let resolvedCandidates = await resolveYouTubeCandidates(videoId: videoId)
        guard let primaryInfo = resolvedCandidates.first else {
            throw NSError(
                domain: "YouTube",
                code: 404,
                userInfo: [NSLocalizedDescriptionKey: "Не удалось получить потоки с YouTube. Возможно, видео имеет возрастные ограничения или недоступно."]
            )
        }

        progress = 0.28
        statusMessage = "Загрузка обложки (2000×2000)..."
        let artworkData = await fetchYouTubeArtworkData(candidateUrls: primaryInfo.artworkUrls, videoId: videoId)

        let isVideo = (format == .video)
        progress = 0.40
        statusMessage = isVideo ? "Загрузка видео YouTube..." : "Загрузка аудиопотока YouTube..."

        var exportedMediaURL: URL? = nil
        var lastError: Error? = nil

        for candidate in resolvedCandidates where exportedMediaURL == nil {
            do {
                if isVideo {
                    exportedMediaURL = try await downloadAndPrepareYouTubeVideo(candidate: candidate, videoId: videoId)
                } else {
                    for stream in candidate.streams {
                        do {
                            exportedMediaURL = try await downloadAndPrepareYouTubeAudio(stream: stream, videoId: videoId)
                            break
                        } catch {
                            lastError = error
                        }
                    }
                }
            } catch {
                lastError = error
            }
        }

        guard let readyTempURL = exportedMediaURL else {
            throw lastError ?? NSError(
                domain: "YouTube",
                code: 500,
                userInfo: [NSLocalizedDescriptionKey: isVideo ? "Не удалось скачать видео с YouTube." : "Не удалось скачать аудиодорожку с YouTube."]
            )
        }

        defer {
            try? FileManager.default.removeItem(at: readyTempURL)
        }

        progress = 0.90
        statusMessage = isVideo ? "Сохранение во вкладку «Видео»..." : "Сохранение трека в медиатеку..."

        return try await saveImportedAudioFile(
            from: readyTempURL,
            fileExtension: isVideo ? "mp4" : "m4a",
            title: primaryInfo.title,
            artist: primaryInfo.artist,
            albumTitle: isVideo ? "Видео" : "YouTube",
            artworkData: artworkData,
            fallbackDuration: primaryInfo.fallbackDuration,
            targetPlaylist: isVideo ? nil : targetPlaylist,
            libraryStore: libraryStore,
            isVideo: isVideo
        )
    }

    private func extractYouTubeVideoID(from rawUrlString: String) -> String? {
        var prepared = rawUrlString.trimmingCharacters(in: .whitespacesAndNewlines)
        if !prepared.lowercased().hasPrefix("http://") && !prepared.lowercased().hasPrefix("https://") {
            prepared = "https://" + prepared
        }

        guard let components = URLComponents(string: prepared),
              let host = components.host?.lowercased() else {
            return nil
        }

        var candidateId: String? = nil

        if host.contains("youtu.be") {
            let parts = components.path.split(separator: "/").map(String.init)
            candidateId = parts.first
        } else if host.contains("youtube.com") {
            if let vParam = components.queryItems?.first(where: { $0.name == "v" })?.value, !vParam.isEmpty {
                candidateId = vParam
            } else {
                let parts = components.path.split(separator: "/").map(String.init)
                if parts.count >= 2 && ["shorts", "live", "embed", "v"].contains(parts[0].lowercased()) {
                    candidateId = parts[1]
                }
            }
        }

        guard let cleaned = candidateId?.trimmingCharacters(in: .whitespacesAndNewlines),
              (6...20).contains(cleaned.count),
              cleaned.range(of: #"^[A-Za-z0-9_-]+$"#, options: .regularExpression) != nil else {
            return nil
        }

        return cleaned
    }

    private func resolveYouTubeCandidates(videoId: String) async -> [YouTubeResolvedVideo] {
        var results: [YouTubeResolvedVideo] = []

        for profile in YouTubeClientProfile.allProfiles {
            if let resolved = await fetchYouTubeInnerTube(videoId: videoId, profile: profile),
               !resolved.streams.isEmpty {
                results.append(resolved)
                // Если уже есть прямой audio/mp4 поток, не тратим время на все профили сразу,
                // кроме 1 запасного на случай CDN 403 при скачивании.
                if results.contains(where: { $0.streams.contains(where: { $0.kind == .directAudioMP4 }) }) && results.count >= 2 {
                    return results
                }
            }
        }

        if results.isEmpty, let htmlFallback = await fetchYouTubeWatchPage(videoId: videoId), !htmlFallback.streams.isEmpty {
            results.append(htmlFallback)
        }

        return results
    }

    private func fetchYouTubeInnerTube(videoId: String, profile: YouTubeClientProfile) async -> YouTubeResolvedVideo? {
        guard let endpoint = URL(string: "https://www.youtube.com/youtubei/v1/player?prettyPrint=false") else { return nil }

        var clientInfo: [String: Any] = [
            "clientName": profile.clientName,
            "clientVersion": profile.clientVersion,
            "deviceMake": profile.deviceMake,
            "deviceModel": profile.deviceModel,
            "osName": profile.osName,
            "osVersion": profile.osVersion,
            "hl": "ru",
            "gl": "US"
        ]
        if let sdk = profile.androidSdkVersion {
            clientInfo["androidSdkVersion"] = sdk
        }

        let payload: [String: Any] = [
            "videoId": videoId,
            "contentCheckOk": true,
            "racyCheckOk": true,
            "context": [
                "client": clientInfo
            ]
        ]

        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else { return nil }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.httpBody = bodyData
        request.timeoutInterval = 12.0
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(profile.userAgent, forHTTPHeaderField: "User-Agent")
        request.setValue(profile.clientIdHeader, forHTTPHeaderField: "X-YouTube-Client-Name")
        request.setValue(profile.clientVersion, forHTTPHeaderField: "X-YouTube-Client-Version")

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let httpResp = response as? HTTPURLResponse,
              httpResp.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }

        return parseYouTubePlayerJSON(json, videoId: videoId, userAgent: profile.userAgent)
    }

    private func fetchYouTubeWatchPage(videoId: String) async -> YouTubeResolvedVideo? {
        guard let url = URL(string: "https://www.youtube.com/watch?v=\(videoId)&hl=en") else { return nil }
        var request = URLRequest(url: url)
        request.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
        request.setValue("en-US,en;q=0.9", forHTTPHeaderField: "Accept-Language")
        request.timeoutInterval = 12.0

        guard let (data, response) = try? await URLSession.shared.data(for: request),
              let httpResp = response as? HTTPURLResponse,
              httpResp.statusCode == 200,
              let html = String(data: data, encoding: .utf8),
              let playerJSON = extractBalancedJSON(in: html, marker: "ytInitialPlayerResponse =") else {
            return nil
        }

        return parseYouTubePlayerJSON(playerJSON, videoId: videoId, userAgent: desktopUserAgent)
    }

    private func extractBalancedJSON(in text: String, marker: String) -> [String: Any]? {
        guard let markerRange = text.range(of: marker) else { return nil }
        let suffix = text[markerRange.upperBound...]
        guard let braceStart = suffix.firstIndex(of: "{") else { return nil }

        var depth = 0
        var inString = false
        var escaped = false
        var currentIndex = braceStart

        while currentIndex < suffix.endIndex {
            let ch = suffix[currentIndex]
            if escaped {
                escaped = false
            } else if ch == "\\" && inString {
                escaped = true
            } else if ch == "\"" {
                inString.toggle()
            } else if !inString {
                if ch == "{" {
                    depth += 1
                } else if ch == "}" {
                    depth -= 1
                    if depth == 0 {
                        let jsonSlice = String(suffix[braceStart...currentIndex])
                        if let jsonData = jsonSlice.data(using: .utf8),
                           let parsed = try? JSONSerialization.jsonObject(with: jsonData) as? [String: Any] {
                            return parsed
                        }
                        return nil
                    }
                }
            }
            currentIndex = suffix.index(after: currentIndex)
        }

        return nil
    }

    private func parseYouTubePlayerJSON(
        _ json: [String: Any],
        videoId: String,
        userAgent: String
    ) -> YouTubeResolvedVideo? {
        guard let streamingData = json["streamingData"] as? [String: Any] else {
            return nil
        }

        let videoDetails = json["videoDetails"] as? [String: Any]
        let rawTitle = (videoDetails?["title"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let title = (rawTitle?.isEmpty == false ? rawTitle! : "YouTube Track")

        var rawAuthor = (videoDetails?["author"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? "YouTube"
        if rawAuthor.hasSuffix(" - Topic") {
            rawAuthor = String(rawAuthor.dropLast(" - Topic".count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let artist = rawAuthor.isEmpty ? "YouTube" : rawAuthor

        let lengthSecondsStr = videoDetails?["lengthSeconds"] as? String ?? "0"
        let fallbackDuration = TimeInterval(lengthSecondsStr) ?? 0.0

        var artworkUrls: [String] = []
        if let thumbsDict = videoDetails?["thumbnail"] as? [String: Any],
           let thumbnails = thumbsDict["thumbnails"] as? [[String: Any]] {
            for thumb in thumbnails.reversed() {
                if let urlStr = thumb["url"] as? String, !urlStr.isEmpty {
                    artworkUrls.append(urlStr)
                }
            }
        }

        var audioMP4Streams: [YouTubeResolvedStream] = []
        var adaptiveVideoMP4Streams: [YouTubeResolvedStream] = []
        var muxedMP4Streams: [YouTubeResolvedStream] = []

        let adaptiveFormats = (streamingData["adaptiveFormats"] as? [[String: Any]]) ?? []
        let muxedFormats = (streamingData["formats"] as? [[String: Any]]) ?? []

        for format in adaptiveFormats {
            guard let rawUrl = format["url"] as? String,
                  let streamURL = URL(string: rawUrl) else {
                continue
            }
            let mimeType = (format["mimeType"] as? String)?.lowercased() ?? ""
            let bitrate = (format["bitrate"] as? Int) ?? (format["averageBitrate"] as? Int) ?? 0
            let height = (format["height"] as? Int) ?? 0

            if mimeType.contains("audio/mp4") {
                audioMP4Streams.append(
                    YouTubeResolvedStream(url: streamURL, kind: .directAudioMP4, userAgent: userAgent, bitrate: bitrate, height: 0)
                )
            } else if mimeType.contains("video/mp4") && mimeType.contains("avc1") && height > 0 && height <= 1080 {
                adaptiveVideoMP4Streams.append(
                    YouTubeResolvedStream(url: streamURL, kind: .adaptiveVideoMP4, userAgent: userAgent, bitrate: bitrate, height: height)
                )
            }
        }

        for format in muxedFormats {
            guard let rawUrl = format["url"] as? String,
                  let streamURL = URL(string: rawUrl) else {
                continue
            }
            let mimeType = (format["mimeType"] as? String)?.lowercased() ?? ""
            let bitrate = (format["bitrate"] as? Int) ?? (format["averageBitrate"] as? Int) ?? 0
            let height = (format["height"] as? Int) ?? 0

            if mimeType.contains("video/mp4") {
                muxedMP4Streams.append(
                    YouTubeResolvedStream(url: streamURL, kind: .muxedVideoMP4, userAgent: userAgent, bitrate: bitrate, height: height)
                )
            }
        }

        audioMP4Streams.sort { $0.bitrate > $1.bitrate }
        // Предпочитаем 720p/1080p H.264 для быстрого скачивания и плавного воспроизведения
        adaptiveVideoMP4Streams.sort {
            let lhsPreferred = ($0.height == 720 ? 2 : ($0.height == 1080 ? 1 : 0))
            let rhsPreferred = ($1.height == 720 ? 2 : ($1.height == 1080 ? 1 : 0))
            if lhsPreferred != rhsPreferred { return lhsPreferred > rhsPreferred }
            if $0.height != $1.height { return $0.height > $1.height }
            return $0.bitrate > $1.bitrate
        }
        muxedMP4Streams.sort {
            if $0.height != $1.height { return $0.height > $1.height }
            return $0.bitrate > $1.bitrate
        }

        var hlsStreams: [YouTubeResolvedStream] = []
        if let hlsStr = streamingData["hlsManifestUrl"] as? String,
           let hlsURL = URL(string: hlsStr) {
            hlsStreams.append(YouTubeResolvedStream(url: hlsURL, kind: .hlsManifest, userAgent: userAgent, bitrate: 0, height: 720))
        }

        let audioPriorityStreams = audioMP4Streams + muxedMP4Streams + hlsStreams
        guard !audioPriorityStreams.isEmpty || !adaptiveVideoMP4Streams.isEmpty else { return nil }

        return YouTubeResolvedVideo(
            videoId: videoId,
            title: title,
            artist: artist,
            fallbackDuration: fallbackDuration,
            artworkUrls: artworkUrls,
            streams: audioPriorityStreams,
            audioStreams: audioMP4Streams,
            adaptiveVideoStreams: adaptiveVideoMP4Streams,
            muxedVideoStreams: muxedMP4Streams,
            hlsStreams: hlsStreams
        )
    }

    private func fetchYouTubeArtworkData(candidateUrls: [String], videoId: String) async -> Data? {
        var urlsToTry: [String] = [
            "https://i.ytimg.com/vi/\(videoId)/maxresdefault.jpg",
            "https://i.ytimg.com/vi/\(videoId)/sddefault.jpg"
        ]
        urlsToTry.append(contentsOf: candidateUrls)
        urlsToTry.append("https://i.ytimg.com/vi/\(videoId)/hqdefault.jpg")

        for urlStr in urlsToTry {
            guard let url = URL(string: urlStr) else { continue }
            var request = URLRequest(url: url)
            request.setValue(desktopUserAgent, forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 10.0

            if let (data, response) = try? await URLSession.shared.data(for: request),
               let httpResp = response as? HTTPURLResponse,
               httpResp.statusCode == 200,
               data.count > 2000,
               let image = UIImage(data: data),
               image.size.width >= 300, image.size.height >= 180 {
                return ArtworkProcessor.processTo2000x2000(image: image) ?? data
            }
        }

        return nil
    }

    private func downloadYouTubeStreamToTempFile(
        stream: YouTubeResolvedStream,
        videoId: String,
        fileExtension: String,
        progressBase: Double,
        progressSpan: Double
    ) async throws -> URL {
        let tempDir = FileManager.default.temporaryDirectory
        let rawTempURL = tempDir.appendingPathComponent("yt_dl_\(videoId)_\(UUID().uuidString).\(fileExtension)")

        var request = URLRequest(url: stream.url)
        request.setValue(stream.userAgent, forHTTPHeaderField: "User-Agent")
        request.timeoutInterval = 120.0

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            let delegate = YouTubeStreamDownloadDelegate(
                destinationURL: rawTempURL,
                onProgress: { [weak self] frac in
                    Task { @MainActor [weak self] in
                        self?.progress = min(0.88, progressBase + progressSpan * frac)
                    }
                },
                completion: { result in
                    switch result {
                    case .success:
                        continuation.resume(returning: ())
                    case .failure(let err):
                        continuation.resume(throwing: err)
                    }
                }
            )
            let session = URLSession(configuration: .default, delegate: delegate, delegateQueue: nil)
            delegate.sessionToInvalidate = session
            let task = session.downloadTask(with: request)
            task.resume()
        }

        let fileAttrs = try? FileManager.default.attributesOfItem(atPath: rawTempURL.path)
        let fileSize = (fileAttrs?[.size] as? NSNumber)?.intValue ?? 0
        guard fileSize > 4096 else {
            try? FileManager.default.removeItem(at: rawTempURL)
            throw NSError(domain: "YouTube", code: 8, userInfo: [NSLocalizedDescriptionKey: "Загруженный файл пуст."])
        }
        return rawTempURL
    }

    private func downloadAndPrepareYouTubeAudio(stream: YouTubeResolvedStream, videoId: String) async throws -> URL {
        let tempDir = FileManager.default.temporaryDirectory
        let outputURL = tempDir.appendingPathComponent("yt_ready_\(videoId)_\(UUID().uuidString).m4a")

        switch stream.kind {
        case .hlsManifest:
            statusMessage = "Конвертация аудиопотока YouTube..."
            let asset = AVURLAsset(
                url: stream.url,
                options: ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": stream.userAgent]]
            )
            try await exportAsset(asset: asset, outputURL: outputURL, fileType: .m4a, presetName: AVAssetExportPresetAppleM4A)
            progress = 0.85
            return outputURL

        case .directAudioMP4, .muxedVideoMP4, .adaptiveVideoMP4:
            let rawExt = stream.kind == .directAudioMP4 ? "m4a" : "mp4"
            let rawTempURL = try await downloadYouTubeStreamToTempFile(
                stream: stream,
                videoId: videoId,
                fileExtension: rawExt,
                progressBase: 0.40,
                progressSpan: 0.36
            )
            defer { try? FileManager.default.removeItem(at: rawTempURL) }

            progress = 0.72
            statusMessage = "Подготовка M4A аудио..."

            let asset = AVURLAsset(url: rawTempURL)
            if stream.kind == .directAudioMP4 {
                if (try? await exportAsset(asset: asset, outputURL: outputURL, fileType: .m4a, presetName: AVAssetExportPresetPassthrough)) != nil,
                   (try? AVAudioFile(forReading: outputURL)) != nil {
                    progress = 0.85
                    return outputURL
                }
                try? FileManager.default.removeItem(at: outputURL)

                if (try? await exportAsset(asset: asset, outputURL: outputURL, fileType: .m4a, presetName: AVAssetExportPresetAppleM4A)) != nil,
                   (try? AVAudioFile(forReading: outputURL)) != nil {
                    progress = 0.85
                    return outputURL
                }
                try? FileManager.default.removeItem(at: outputURL)

                _ = try AVAudioFile(forReading: rawTempURL)
                try FileManager.default.moveItem(at: rawTempURL, to: outputURL)
                progress = 0.85
                return outputURL
            } else {
                try await exportAsset(asset: asset, outputURL: outputURL, fileType: .m4a, presetName: AVAssetExportPresetAppleM4A)
                _ = try AVAudioFile(forReading: outputURL)
                progress = 0.85
                return outputURL
            }
        }
    }

    private func downloadAndPrepareYouTubeVideo(candidate: YouTubeResolvedVideo, videoId: String) async throws -> URL {
        let tempDir = FileManager.default.temporaryDirectory
        let outputURL = tempDir.appendingPathComponent("yt_video_\(videoId)_\(UUID().uuidString).mp4")
        var lastError: Error? = nil

        // 1. Приоритет: скачиваем рабочую аудиодорожку + HD видео (720p/1080p H.264) -> Passthrough MP4
        if !candidate.audioStreams.isEmpty && !candidate.adaptiveVideoStreams.isEmpty {
            var downloadedAudioURL: URL? = nil
            for audioStream in candidate.audioStreams {
                do {
                    statusMessage = "Загрузка аудиодорожки..."
                    downloadedAudioURL = try await downloadYouTubeStreamToTempFile(
                        stream: audioStream,
                        videoId: videoId,
                        fileExtension: "m4a",
                        progressBase: 0.40,
                        progressSpan: 0.16
                    )
                    break
                } catch {
                    lastError = error
                }
            }

            if let rawAudioURL = downloadedAudioURL {
                defer { try? FileManager.default.removeItem(at: rawAudioURL) }
                progress = 0.56

                for videoStream in candidate.adaptiveVideoStreams {
                    do {
                        statusMessage = "Загрузка видео (\(videoStream.height)p)..."
                        let rawVideoURL = try await downloadYouTubeStreamToTempFile(
                            stream: videoStream,
                            videoId: videoId,
                            fileExtension: "mp4",
                            progressBase: 0.56,
                            progressSpan: 0.26
                        )
                        defer { try? FileManager.default.removeItem(at: rawVideoURL) }
                        progress = 0.82

                        statusMessage = "Объединение видео и звука..."
                        try await muxVideoAndAudioToMP4(videoURL: rawVideoURL, audioURL: rawAudioURL, outputURL: outputURL)
                        progress = 0.88
                        return outputURL
                    } catch {
                        try? FileManager.default.removeItem(at: outputURL)
                        lastError = error
                    }
                }
            }
        }

        // 2. Резерв: готовый прогрессивный MP4 (уже содержит и видео, и аудио)
        for muxedStream in candidate.muxedVideoStreams {
            do {
                statusMessage = "Загрузка MP4 видео..."
                let rawMuxedURL = try await downloadYouTubeStreamToTempFile(
                    stream: muxedStream,
                    videoId: videoId,
                    fileExtension: "mp4",
                    progressBase: 0.40,
                    progressSpan: 0.44
                )
                progress = 0.82
                let asset = AVURLAsset(url: rawMuxedURL)
                let videoTracks = try await asset.loadTracks(withMediaType: .video)
                if !videoTracks.isEmpty {
                    if FileManager.default.fileExists(atPath: outputURL.path) {
                        try FileManager.default.removeItem(at: outputURL)
                    }
                    try FileManager.default.moveItem(at: rawMuxedURL, to: outputURL)
                    progress = 0.88
                    return outputURL
                }
                try? FileManager.default.removeItem(at: rawMuxedURL)
            } catch {
                lastError = error
            }
        }

        // 3. Резерв: HLS поток (iOS InnerTube)
        for hlsStream in candidate.hlsStreams {
            do {
                statusMessage = "Сохранение HLS видео в MP4..."
                let asset = AVURLAsset(
                    url: hlsStream.url,
                    options: ["AVURLAssetHTTPHeaderFieldsKey": ["User-Agent": hlsStream.userAgent]]
                )
                try await exportAsset(asset: asset, outputURL: outputURL, fileType: .mp4, presetName: AVAssetExportPreset1280x720)
                progress = 0.88
                return outputURL
            } catch {
                try? FileManager.default.removeItem(at: outputURL)
                lastError = error
            }
        }

        throw lastError ?? NSError(domain: "YouTube", code: 500, userInfo: [NSLocalizedDescriptionKey: "Не найден совместимый видеопоток MP4."])
    }

    private func muxVideoAndAudioToMP4(videoURL: URL, audioURL: URL, outputURL: URL) async throws {
        let composition = AVMutableComposition()
        let videoAsset = AVURLAsset(url: videoURL)
        let audioAsset = AVURLAsset(url: audioURL)

        let videoTracks = try await videoAsset.loadTracks(withMediaType: .video)
        let audioTracks = try await audioAsset.loadTracks(withMediaType: .audio)

        guard let sourceVideo = videoTracks.first, let sourceAudio = audioTracks.first else {
            throw NSError(domain: "YouTube", code: 15, userInfo: [NSLocalizedDescriptionKey: "Отсутствует видео или аудиодорожка."])
        }

        let videoDuration = try await videoAsset.load(.duration)
        let audioDuration = try await audioAsset.load(.duration)
        let minDuration = CMTimeMinimum(videoDuration, audioDuration)

        if let compVideo = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try compVideo.insertTimeRange(CMTimeRange(start: .zero, duration: minDuration), of: sourceVideo, at: .zero)
            if let transform = try? await sourceVideo.load(.preferredTransform) {
                compVideo.preferredTransform = transform
            }
        }
        if let compAudio = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
            try compAudio.insertTimeRange(CMTimeRange(start: .zero, duration: minDuration), of: sourceAudio, at: .zero)
        }

        do {
            try await exportAsset(asset: composition, outputURL: outputURL, fileType: .mp4, presetName: AVAssetExportPresetPassthrough)
        } catch {
            try await exportAsset(asset: composition, outputURL: outputURL, fileType: .mp4, presetName: AVAssetExportPresetHighestQuality)
        }
    }

    private func exportAsset(asset: AVAsset, outputURL: URL, fileType: AVFileType, presetName: String) async throws {
        if FileManager.default.fileExists(atPath: outputURL.path) {
            try FileManager.default.removeItem(at: outputURL)
        }
        guard let exporter = AVAssetExportSession(asset: asset, presetName: presetName) else {
            throw NSError(domain: "YouTube", code: 10, userInfo: [NSLocalizedDescriptionKey: "Не удалось инициализировать медиаконвертер."])
        }
        exporter.outputURL = outputURL
        exporter.outputFileType = fileType
        exporter.shouldOptimizeForNetworkUse = true

        if #available(iOS 18.0, *) {
            try await exporter.export(to: outputURL, as: fileType)
            return
        }

        nonisolated(unsafe) let legacyExporter = exporter
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            legacyExporter.exportAsynchronously {
                switch legacyExporter.status {
                case .completed:
                    continuation.resume(returning: ())
                case .failed, .cancelled:
                    let err = legacyExporter.error ?? NSError(
                        domain: "YouTube",
                        code: 11,
                        userInfo: [NSLocalizedDescriptionKey: "Ошибка конвертации медиа YouTube."]
                    )
                    continuation.resume(throwing: err)
                default:
                    let err = legacyExporter.error ?? NSError(
                        domain: "YouTube",
                        code: 12,
                        userInfo: [NSLocalizedDescriptionKey: "Экспорт завершился некорректно."]
                    )
                    continuation.resume(throwing: err)
                }
            }
        }
    }

    /// Совместимость для импорта одиночного трека
    @discardableResult
    func importTrack(
        from soundcloudUrl: String,
        targetPlaylist: Playlist? = nil,
        libraryStore: LibraryStore
    ) async throws -> Track {
        let (tracks, _) = try await importTrackOrAlbum(from: soundcloudUrl, targetPlaylist: targetPlaylist, libraryStore: libraryStore)
        guard let first = tracks.first else {
            throw NSError(domain: "SoundCloud", code: 404, userInfo: [NSLocalizedDescriptionKey: "Не удалось загрузить трек."])
        }
        return first
    }
}

private final class YouTubeStreamDownloadDelegate: NSObject, URLSessionDownloadDelegate, @unchecked Sendable {
    private let destinationURL: URL
    private let onProgress: @Sendable (Double) -> Void
    private var completion: ((Result<Void, Error>) -> Void)?
    private var lastReportTime: CFAbsoluteTime = 0
    private var didMoveFile: Bool = false
    weak var sessionToInvalidate: URLSession?

    init(
        destinationURL: URL,
        onProgress: @escaping @Sendable (Double) -> Void,
        completion: @escaping (Result<Void, Error>) -> Void
    ) {
        self.destinationURL = destinationURL
        self.onProgress = onProgress
        self.completion = completion
    }

    private func finish(_ result: Result<Void, Error>) {
        guard let cb = completion else { return }
        completion = nil
        sessionToInvalidate?.finishTasksAndInvalidate()
        cb(result)
    }

    func urlSession(
        _ session: URLSession,
        downloadTask: URLSessionDownloadTask,
        didWriteData bytesWritten: Int64,
        totalBytesWritten: Int64,
        totalBytesExpectedToWrite: Int64
    ) {
        guard totalBytesExpectedToWrite > 0 else { return }
        let now = CFAbsoluteTimeGetCurrent()
        if now - lastReportTime >= 0.08 {
            lastReportTime = now
            let fraction = min(1.0, max(0.0, Double(totalBytesWritten) / Double(totalBytesExpectedToWrite)))
            onProgress(fraction)
        }
    }

    func urlSession(_ session: URLSession, downloadTask: URLSessionDownloadTask, didFinishDownloadingTo location: URL) {
        if let httpResp = downloadTask.response as? HTTPURLResponse,
           !(200...299).contains(httpResp.statusCode) {
            try? FileManager.default.removeItem(at: location)
            finish(.failure(NSError(domain: "YouTube", code: httpResp.statusCode, userInfo: [NSLocalizedDescriptionKey: "YouTube отклонил запрос на загрузку потока."])))
            return
        }

        do {
            if FileManager.default.fileExists(atPath: destinationURL.path) {
                try FileManager.default.removeItem(at: destinationURL)
            }
            try FileManager.default.moveItem(at: location, to: destinationURL)
            didMoveFile = true
            onProgress(1.0)
            finish(.success(()))
        } catch {
            finish(.failure(error))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error {
            finish(.failure(error))
        } else if !didMoveFile {
            finish(.failure(NSError(domain: "YouTube", code: 500, userInfo: [NSLocalizedDescriptionKey: "Файл загрузки не был сохранён."])))
        }
    }
}

// MARK: - Универсальное модальное окно импорта по ссылке (SoundCloud / YouTube)
struct SoundCloudImportSheet: View {
    @Environment(\.dismiss) private var dismiss
    @EnvironmentObject private var libraryStore: LibraryStore
    @ObservedObject var playerVM = PlayerViewModel.shared
    @ObservedObject private var themeManager = ThemeManager.shared
    @StateObject private var downloader = SoundCloudDownloader.shared

    var initialYouTubeFormat: YouTubeImportFormat = .audio

    @State private var urlText: String = ""
    @State private var selectedYouTubeFormat: YouTubeImportFormat = .audio

    init(initialYouTubeFormat: YouTubeImportFormat = .audio) {
        self.initialYouTubeFormat = initialYouTubeFormat
        _selectedYouTubeFormat = State(initialValue: initialYouTubeFormat)
    }

    private var detectedPlatform: ImportLinkPlatform? {
        ImportLinkPlatform.detect(from: urlText)
    }

    private var activeAccentColor: Color {
        detectedPlatform?.tintColor ?? themeManager.accentColor
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(spacing: 24) {
                    VStack(spacing: 12) {
                        ZStack {
                            Circle()
                                .fill(activeAccentColor.opacity(0.15))
                                .frame(width: 80, height: 80)

                            Image(systemName: detectedPlatform?.iconName ?? "arrow.down.circle.fill")
                                .font(.system(size: 40))
                                .foregroundStyle(activeAccentColor)
                        }
                        .padding(.top, 16)
                        .animation(.easeInOut(duration: 0.2), value: detectedPlatform == nil)

                        Text("Импорт по ссылке")
                            .font(.title2)
                            .fontWeight(.bold)

                        Text("Вставьте ссылку из SoundCloud (трек или альбом в MP3 320 kbps) или YouTube (можно выбрать Аудио или Видео во вкладку «Видео»).")
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 24)
                    }

                    VStack(alignment: .leading, spacing: 8) {
                        Text("Ссылка на SoundCloud или YouTube")
                            .font(.caption)
                            .fontWeight(.semibold)
                            .foregroundStyle(.secondary)
                            .padding(.horizontal, 4)

                        HStack(spacing: 10) {
                            Image(systemName: "link")
                                .foregroundStyle(.secondary)

                            TextField("https://soundcloud.com/... или https://youtu.be/...", text: $urlText)
                                .textInputAutocapitalization(.never)
                                .autocorrectionDisabled(true)
                                .keyboardType(.URL)
                                .disabled(downloader.isDownloading)

                            if !urlText.isEmpty && !downloader.isDownloading {
                                Button {
                                    urlText = ""
                                    downloader.clearCompletedResult()
                                } label: {
                                    Image(systemName: "xmark.circle.fill")
                                        .foregroundStyle(.secondary)
                                }
                            }

                            Button {
                                if let clip = UIPasteboard.general.string {
                                    urlText = clip
                                    downloader.clearCompletedResult()
                                }
                            } label: {
                                Image(systemName: "doc.on.clipboard")
                                    .font(.system(size: 16, weight: .medium))
                                    .foregroundStyle(activeAccentColor)
                            }
                            .disabled(downloader.isDownloading)
                        }
                        .padding(.horizontal, 14)
                        .padding(.vertical, 12)
                        .background(Color(uiColor: .secondarySystemBackground))
                        .clipShape(RoundedRectangle(cornerRadius: 12))

                        if let platform = detectedPlatform {
                            HStack(spacing: 6) {
                                Image(systemName: platform.iconName)
                                Text(platform == .youtube
                                     ? (selectedYouTubeFormat == .video ? "YouTube • Видео во вкладку «Видео» (MP4)" : "YouTube • Аудио в медиатеку (M4A)")
                                     : platform.badgeText)
                            }
                            .font(.caption.weight(.semibold))
                            .foregroundStyle(platform.tintColor)
                            .padding(.horizontal, 10)
                            .padding(.vertical, 5)
                            .background(platform.tintColor.opacity(0.14))
                            .clipShape(Capsule())
                            .padding(.top, 2)

                            if platform == .youtube {
                                Picker("Формат загрузки", selection: $selectedYouTubeFormat) {
                                    ForEach(YouTubeImportFormat.allCases) { fmt in
                                        Text(fmt.rawValue).tag(fmt)
                                    }
                                }
                                .pickerStyle(.segmented)
                                .disabled(downloader.isDownloading)
                                .padding(.top, 6)
                            }
                        } else {
                            Text("Автоопределение: soundcloud.com, on.soundcloud.com, youtube.com, youtu.be")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 4)
                                .padding(.top, 2)
                        }
                    }
                    .padding(.horizontal, 20)

                    if downloader.isDownloading {
                        VStack(spacing: 12) {
                            ProgressView(value: downloader.progress, total: 1.0)
                                .tint(activeAccentColor)

                            Text(downloader.statusMessage)
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .multilineTextAlignment(.center)
                        }
                        .padding(.horizontal, 20)
                    }

                    // Карточка успешно импортированного альбома
                    if let playlist = downloader.lastImportedPlaylist {
                        VStack(spacing: 14) {
                            HStack(spacing: 14) {
                                ArtworkView(
                                    data: playlist.artworkData,
                                    cornerRadius: 8,
                                    placeholderBackground: Color(white: 0.2),
                                    placeholderSymbolColor: .white,
                                    placeholderSymbol: "music.note.list"
                                )
                                .frame(width: 60, height: 60)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(playlist.title)
                                        .font(.headline)
                                        .lineLimit(1)

                                    Text(playlist.playlistDescription)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)

                                    HStack(spacing: 6) {
                                        Text("Альбом • \(downloader.lastImportedTracksCount) треков")
                                            .font(.caption2)
                                            .fontWeight(.bold)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(Color.orange.opacity(0.2))
                                            .foregroundStyle(Color.orange)
                                            .clipShape(Capsule())

                                        Text("📁 Папка создана")
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                            }
                            .padding(12)
                            .background(Color(uiColor: .secondarySystemBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 12))

                            Button {
                                playerVM.logger.info("[SoundCloud] Нажатие «Слушать альбом» для '\(playlist.title)', треков: \(playlist.trackIDs.count)")
                                playerVM.playPlaylist(playlist, in: libraryStore)
                                dismiss()
                            } label: {
                                HStack {
                                    Image(systemName: "play.fill")
                                    Text("Слушать альбом")
                                }
                                .font(.headline)
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .background(Color.orange)
                                .clipShape(Capsule())
                            }
                        }
                        .padding(.horizontal, 20)
                    } else if let track = downloader.lastImportedTrack {
                        // Карточка одиночного трека
                        VStack(spacing: 14) {
                            HStack(spacing: 14) {
                                ArtworkView(
                                    data: track.artworkData,
                                    cornerRadius: 8,
                                    placeholderBackground: Color(white: 0.2),
                                    placeholderSymbolColor: .white
                                )
                                .frame(width: 56, height: 56)

                                VStack(alignment: .leading, spacing: 4) {
                                    Text(track.title)
                                        .font(.headline)
                                        .lineLimit(1)
                                    Text(track.artist)
                                        .font(.subheadline)
                                        .foregroundStyle(.secondary)
                                        .lineLimit(1)
                                    HStack(spacing: 6) {
                                        let isVideo = track.isVideo
                                        let isYouTubeAudio = !isVideo && track.relativeFilePath.lowercased().hasSuffix(".m4a")
                                        let badgeText = isVideo ? "MP4 ВИДЕО" : (isYouTubeAudio ? "AAC M4A" : "MP3 320 kbps")
                                        let badgeColor: Color = (isVideo || isYouTubeAudio) ? .red : .orange
                                        Text(badgeText)
                                            .font(.caption2)
                                            .fontWeight(.bold)
                                            .padding(.horizontal, 6)
                                            .padding(.vertical, 2)
                                            .background(badgeColor.opacity(0.2))
                                            .foregroundStyle(badgeColor)
                                            .clipShape(Capsule())

                                        Text(formatTime(track.duration))
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                    }
                                }
                                Spacer()
                            }
                            .padding(12)
                            .background(Color(uiColor: .secondarySystemBackground))
                            .clipShape(RoundedRectangle(cornerRadius: 12))

                            Button {
                                playerVM.logger.info("[Import] Нажатие запуска для '\(track.title)', isVideo=\(track.isVideo), id=\(track.id)")
                                if track.isVideo {
                                    let playableVideo = libraryStore.videos.first(where: { $0.id == track.id }) ?? track
                                    guard playableVideo.resolvedFileURL() != nil else {
                                        downloader.errorMessage = "Видеофайл ещё не готов. Попробуйте нажать ещё раз."
                                        return
                                    }
                                    playerVM.playTrack(playableVideo, in: libraryStore.videos)
                                    PlayerSheetState.shared.open()
                                } else {
                                    let playableTrack = libraryStore.tracks.first(where: { $0.id == track.id }) ?? track
                                    guard playableTrack.resolvedFileURL() != nil else {
                                        downloader.errorMessage = "Файл трека ещё не готов. Попробуйте нажать ещё раз."
                                        return
                                    }
                                    playerVM.playTrack(playableTrack, in: [playableTrack])
                                }
                                dismiss()
                            } label: {
                                let buttonColor: Color = (track.isVideo || track.relativeFilePath.lowercased().hasSuffix(".m4a")) ? .red : .orange
                                HStack {
                                    Image(systemName: "play.fill")
                                    Text(track.isVideo ? "Смотреть сейчас" : "Слушать сейчас")
                                }
                                .font(.headline)
                                .foregroundStyle(.white)
                                .frame(maxWidth: .infinity)
                                .padding(.vertical, 14)
                                .background(buttonColor)
                                .clipShape(Capsule())
                            }
                        }
                        .padding(.horizontal, 20)
                    }

                    if let err = downloader.errorMessage {
                        HStack(spacing: 10) {
                            Image(systemName: "exclamationmark.triangle.fill")
                                .foregroundStyle(.red)
                            Text(err)
                                .font(.footnote)
                                .foregroundStyle(.red)
                        }
                        .padding(.horizontal, 20)
                    }

                    if downloader.lastImportedTrack == nil && downloader.lastImportedPlaylist == nil {
                        Button {
                            startDownload()
                        } label: {
                            HStack(spacing: 8) {
                                if downloader.isDownloading {
                                    ProgressView()
                                        .tint(.white)
                                } else {
                                    Image(systemName: "arrow.down.to.line")
                                }
                                Text(downloader.isDownloading ? "Загрузка..." : downloadButtonTitle)
                            }
                            .font(.headline)
                            .foregroundStyle(.white)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 15)
                            .background(canDownload ? activeAccentColor : Color.gray.opacity(0.4))
                            .clipShape(Capsule())
                        }
                        .disabled(!canDownload || downloader.isDownloading)
                        .padding(.horizontal, 20)
                    }

                    Spacer(minLength: 30)
                }
            }
            .navigationTitle("Импорт по ссылке")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("Закрыть") {
                        dismiss()
                    }
                }
            }
            .onAppear {
                if !downloader.isDownloading {
                    downloader.errorMessage = nil
                    if urlText.isEmpty,
                       downloader.lastImportedTrack == nil,
                       downloader.lastImportedPlaylist == nil,
                       let clip = UIPasteboard.general.string,
                       ImportLinkPlatform.detect(from: clip) != nil {
                        urlText = clip
                    }
                }
            }
            .onChange(of: urlText) { _ in
                if !downloader.isDownloading {
                    downloader.clearCompletedResult()
                }
            }
        }
    }

    private var downloadButtonTitle: String {
        switch detectedPlatform {
        case .youtube:
            return selectedYouTubeFormat == .video ? "Скачать видео с YouTube" : "Скачать аудио с YouTube"
        case .soundcloud:
            return "Скачать с SoundCloud"
        case nil:
            return "Скачать (SoundCloud / YouTube)"
        }
    }

    private var canDownload: Bool {
        detectedPlatform != nil
    }

    private func startDownload() {
        guard canDownload else { return }
        Task {
            do {
                _ = try await downloader.importTrackOrAlbum(
                    from: urlText,
                    youTubeFormat: selectedYouTubeFormat,
                    libraryStore: libraryStore
                )
            } catch {
                downloader.errorMessage = error.localizedDescription
                downloader.isDownloading = false
            }
        }
    }

    private func formatTime(_ time: TimeInterval) -> String {
        let total = Int(time)
        return String(format: "%d:%02d", total / 60, total % 60)
    }
}
