import Foundation
import AVFoundation

/// Модель трека (Codable, совместима с iOS 16+)
struct Track: Identifiable, Codable, Equatable, Hashable {
    var id: UUID = UUID()
    var title: String = ""
    var artist: String = ""
    var albumName: String = ""
    var albumID: UUID? = nil
    /// Относительный путь к файлу внутри Documents (например: "Library/Music/uuid_song.mp3")
    var relativeFilePath: String = ""
    /// Закладка безопасности (bookmarkData) для гарантированного доступа к внешним файлам
    var bookmarkData: Data? = nil
    var duration: TimeInterval = 0.0
    var trackNumber: Int = 1
    var artworkData: Data? = nil
    var dateAdded: Date = Date()
    /// Относительное имя файла анимированной обложки в Documents/Covers (например: "uuid.mp4")
    var animatedCoverFileName: String? = nil
    /// Флаг, обозначающий видеофайл (хранится во вкладке «Видео» и проигрывается видеоплеером)
    var isVideo: Bool = false

    // Исходные метаданные файла (для кнопки «Вернуть исходные данные»)
    var originalTitle: String? = nil
    var originalArtist: String? = nil
    var originalAlbumName: String? = nil
    var originalTrackNumber: Int? = nil
    var originalArtworkData: Data? = nil

    enum CodingKeys: String, CodingKey {
        case id, title, artist, albumName, albumID, relativeFilePath, bookmarkData
        case duration, trackNumber, artworkData, dateAdded, animatedCoverFileName, isVideo
        case originalTitle, originalArtist, originalAlbumName, originalTrackNumber, originalArtworkData
    }

    init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.title = try c.decodeIfPresent(String.self, forKey: .title) ?? ""
        self.artist = try c.decodeIfPresent(String.self, forKey: .artist) ?? "Неизвестный исполнитель"
        self.albumName = try c.decodeIfPresent(String.self, forKey: .albumName) ?? "Неизвестный альбом"
        self.albumID = try c.decodeIfPresent(UUID.self, forKey: .albumID)
        self.relativeFilePath = try c.decodeIfPresent(String.self, forKey: .relativeFilePath) ?? ""
        self.bookmarkData = try c.decodeIfPresent(Data.self, forKey: .bookmarkData)
        self.duration = try c.decodeIfPresent(TimeInterval.self, forKey: .duration) ?? 0.0
        self.trackNumber = try c.decodeIfPresent(Int.self, forKey: .trackNumber) ?? 1
        self.artworkData = try c.decodeIfPresent(Data.self, forKey: .artworkData)
        self.dateAdded = try c.decodeIfPresent(Date.self, forKey: .dateAdded) ?? Date()
        self.animatedCoverFileName = try c.decodeIfPresent(String.self, forKey: .animatedCoverFileName)
        self.isVideo = try c.decodeIfPresent(Bool.self, forKey: .isVideo) ?? false
        self.originalTitle = try c.decodeIfPresent(String.self, forKey: .originalTitle)
        self.originalArtist = try c.decodeIfPresent(String.self, forKey: .originalArtist)
        self.originalAlbumName = try c.decodeIfPresent(String.self, forKey: .originalAlbumName)
        self.originalTrackNumber = try c.decodeIfPresent(Int.self, forKey: .originalTrackNumber)
        self.originalArtworkData = try c.decodeIfPresent(Data.self, forKey: .originalArtworkData)
    }

    init(id: UUID = UUID(),
         title: String,
         artist: String = "Неизвестный исполнитель",
         albumName: String = "Неизвестный альбом",
         albumID: UUID? = nil,
         relativeFilePath: String,
         bookmarkData: Data? = nil,
         duration: TimeInterval = 0.0,
         trackNumber: Int = 1,
         artworkData: Data? = nil,
         dateAdded: Date = Date(),
         animatedCoverFileName: String? = nil,
         isVideo: Bool = false,
         originalTitle: String? = nil,
         originalArtist: String? = nil,
         originalAlbumName: String? = nil,
         originalTrackNumber: Int? = nil,
         originalArtworkData: Data? = nil) {
        self.id = id
        self.title = title
        self.artist = artist
        self.albumName = albumName
        self.albumID = albumID
        self.relativeFilePath = relativeFilePath
        self.bookmarkData = bookmarkData
        self.duration = duration
        self.trackNumber = trackNumber
        self.artworkData = artworkData
        self.dateAdded = dateAdded
        self.animatedCoverFileName = animatedCoverFileName
        self.isVideo = isVideo
        self.originalTitle = originalTitle ?? title
        self.originalArtist = originalArtist ?? artist
        self.originalAlbumName = originalAlbumName ?? albumName
        self.originalTrackNumber = originalTrackNumber ?? trackNumber
        self.originalArtworkData = originalArtworkData ?? artworkData
    }

    /// Разрешение абсолютного URL анимированной обложки (с фолбэком на обложку альбома)
    func resolvedAnimatedCoverURL(in libraryStore: LibraryStore? = nil) -> URL? {
        if let fileName = animatedCoverFileName, !fileName.isEmpty {
            let url = AnimatedCoverManager.shared.coversDirectory.appendingPathComponent(fileName)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        let store = libraryStore ?? LibraryStore.shared
        if let album = store.album(for: self), let albumCover = album.animatedCoverFileName, !albumCover.isEmpty {
            let url = AnimatedCoverManager.shared.coversDirectory.appendingPathComponent(albumCover)
            if FileManager.default.fileExists(atPath: url.path) {
                return url
            }
        }
        return nil
    }

    /// Обложка трека с фолбэком на обложку альбома
    func resolvedArtworkData(in libraryStore: LibraryStore? = nil) -> Data? {
        if let data = artworkData, !data.isEmpty {
            return data
        }
        if let orig = originalArtworkData, !orig.isEmpty {
            return orig
        }
        let store = libraryStore ?? LibraryStore.shared
        return store.album(for: self)?.resolvedArtworkData
    }

    /// Разрешение абсолютного URL файла в песочнице приложения
    func resolvedFileURL() -> URL? {
        let documentsURL = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let candidate = documentsURL.appendingPathComponent(relativeFilePath)
        if FileManager.default.fileExists(atPath: candidate.path) {
            return candidate
        }

        // Если файл перемещён, пробуем восстановить из закладки bookmarkData
        if let bookmarkData = bookmarkData {
            var isStale = false
            if let resolved = try? URL(resolvingBookmarkData: bookmarkData,
                                       options: .withoutUI,
                                       relativeTo: nil,
                                       bookmarkDataIsStale: &isStale),
               FileManager.default.fileExists(atPath: resolved.path) {
                return resolved
            }
        }
        return nil
    }

    /// Извлечение исходных тегов непосредственно из аудиофайла
    func readOriginalTagsFromFile() async -> (title: String?, artist: String?, albumName: String?, trackNumber: Int?, artwork: Data?) {
        guard let url = resolvedFileURL() else {
            return (originalTitle, originalArtist, originalAlbumName, originalTrackNumber, originalArtworkData)
        }

        let asset = AVURLAsset(url: url)
        var fileTitle: String?
        var fileArtist: String?
        var fileAlbum: String?
        var fileArtwork: Data?

        if let commonMetadata = try? await asset.load(.commonMetadata) {
            for item in commonMetadata {
                guard let key = item.commonKey else { continue }
                switch key {
                case .commonKeyTitle:
                    fileTitle = try? await item.load(.stringValue)
                case .commonKeyArtist:
                    fileArtist = try? await item.load(.stringValue)
                case .commonKeyAlbumName:
                    fileAlbum = try? await item.load(.stringValue)
                case .commonKeyArtwork:
                    fileArtwork = try? await item.load(.dataValue)
                default:
                    break
                }
            }
        }

        let fallbackTitle = url.deletingPathExtension().lastPathComponent
        let finalTitle = fileTitle ?? originalTitle ?? fallbackTitle
        let finalArtist = fileArtist ?? originalArtist ?? "Неизвестный исполнитель"
        let finalAlbum = fileAlbum ?? originalAlbumName ?? "Неизвестный альбом"
        let finalArtwork = fileArtwork ?? originalArtworkData
        let parsedTrackNumber = await Track.extractTrackNumber(from: asset, fileName: fallbackTitle)

        return (finalTitle, finalArtist, finalAlbum, parsedTrackNumber ?? originalTrackNumber ?? 1, finalArtwork)
    }

    /// Извлекает номер трека из метаданных AVAsset (ID3 TRCK, iTunes trkn) или из префикса имени файла («01 - Title»)
    static func extractTrackNumber(from asset: AVAsset, fileName: String) async -> Int? {
        if let allMetadata = try? await asset.load(.metadata) {
            for item in allMetadata {
                let idStr = (item.identifier?.rawValue ?? "").lowercased()
                let keyStr = (item.key as? String)?.lowercased() ?? ""
                let isTrackKey = idStr.contains("trck") ||
                                 idStr.contains("trkn") ||
                                 idStr.contains("tracknumber") ||
                                 keyStr == "trck" ||
                                 keyStr == "trkn" ||
                                 keyStr == "tracknumber"
                guard isTrackKey else { continue }

                if let numVal = try? await item.load(.numberValue) {
                    let v = numVal.intValue
                    if v > 0 && v < 1000 { return v }
                }
                if let strVal = try? await item.load(.stringValue) {
                    let prefix = strVal.split(separator: "/").first.map(String.init) ?? strVal
                    let digits = prefix.trimmingCharacters(in: .whitespacesAndNewlines)
                    if let v = Int(digits), v > 0 && v < 1000 {
                        return v
                    }
                }
                if let dataVal = try? await item.load(.dataValue), dataVal.count >= 4 {
                    // Формат iTunes trkn: [0, 0, hi, lo, ...]
                    let v = (Int(dataVal[2]) << 8) | Int(dataVal[3])
                    if v > 0 && v < 1000 {
                        return v
                    }
                }
            }
        }
        return leadingTrackNumber(inFileName: fileName)
    }

    /// Парсит номер трека в начале имени файла («01 - Title», «02. Title», «03 Title»)
    static func leadingTrackNumber(inFileName rawName: String) -> Int? {
        let trimmed = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        let pattern = #"^(\d{1,3})\s*(?:[-._)]|\s)\s*\S"#
        guard let regex = try? NSRegularExpression(pattern: pattern),
              let match = regex.firstMatch(in: trimmed, range: NSRange(trimmed.startIndex..., in: trimmed)),
              let range = Range(match.range(at: 1), in: trimmed),
              let num = Int(trimmed[range]),
              num > 0 && num < 1000 else {
            return nil
        }
        return num
    }

    /// Форматированная длительность трека вида "3:45" или "1:02:15"
    var formattedDuration: String {
        let total = Int(duration)
        let hours = total / 3600
        let minutes = (total % 3600) / 60
        let seconds = total % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        } else {
            return String(format: "%d:%02d", minutes, seconds)
        }
    }
}
