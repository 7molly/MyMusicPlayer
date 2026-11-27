import Foundation
import AVFoundation
import Combine
import UIKit

/// Модель пользовательского плейлиста (Codable, iOS 16+)
struct Playlist: Identifiable, Codable, Equatable, Hashable {
    var id: UUID = UUID()
    var title: String = ""
    var playlistDescription: String = ""
    var artworkData: Data? = nil
    var trackIDs: [UUID] = []
    var dateCreated: Date = Date()
    var isPinned: Bool = false

    enum CodingKeys: String, CodingKey {
        case id, title, playlistDescription, artworkData, trackIDs, dateCreated, isPinned
    }

    init(id: UUID = UUID(),
         title: String,
         playlistDescription: String = "",
         artworkData: Data? = nil,
         trackIDs: [UUID] = [],
         dateCreated: Date = Date(),
         isPinned: Bool = false) {
        self.id = id
        self.title = title
        self.playlistDescription = playlistDescription
        self.artworkData = artworkData
        self.trackIDs = trackIDs
        self.dateCreated = dateCreated
        self.isPinned = isPinned
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.title = try container.decodeIfPresent(String.self, forKey: .title) ?? ""
        self.playlistDescription = try container.decodeIfPresent(String.self, forKey: .playlistDescription) ?? ""
        self.artworkData = try container.decodeIfPresent(Data.self, forKey: .artworkData)
        self.trackIDs = try container.decodeIfPresent([UUID].self, forKey: .trackIDs) ?? []
        self.dateCreated = try container.decodeIfPresent(Date.self, forKey: .dateCreated) ?? Date()
        self.isPinned = try container.decodeIfPresent(Bool.self, forKey: .isPinned) ?? false
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(playlistDescription, forKey: .playlistDescription)
        try container.encodeIfPresent(artworkData, forKey: .artworkData)
        try container.encode(trackIDs, forKey: .trackIDs)
        try container.encode(dateCreated, forKey: .dateCreated)
        try container.encode(isPinned, forKey: .isPinned)
    }

    /// Получение актуальных объектов треков/видео из медиатеки
    func resolvedTracks(in store: LibraryStore) -> [Track] {
        trackIDs.compactMap { id in
            store.tracks.first(where: { $0.id == id }) ?? store.videos.first(where: { $0.id == id })
        }
    }

    /// Обложка плейлиста (собственная или из первого трека)
    func resolvedArtwork(in store: LibraryStore) -> Data? {
        if let artworkData = artworkData { return artworkData }
        if let firstID = trackIDs.first,
           let track = store.tracks.first(where: { $0.id == firstID }) ?? store.videos.first(where: { $0.id == firstID }) {
            return track.artworkData
        }
        return nil
    }

    /// Общая длительность всех треков плейлиста в секундах
    func totalDuration(in store: LibraryStore) -> TimeInterval {
        resolvedTracks(in: store).reduce(0.0) { $0 + $1.duration }
    }
}

/// Хранилище медиатеки с сохранением в JSON в Application Support (полная поддержка iOS 16+)
final class LibraryStore: ObservableObject {
    static let shared = LibraryStore()

    @Published var tracks: [Track] = []
    @Published var albums: [Album] = []
    @Published var playlists: [Playlist] = []
    @Published var videos: [Track] = []

    private let fileManager = FileManager.default

    private var libraryFolderURL: URL {
        let appSupport = fileManager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        let dir = appSupport.appendingPathComponent("MyMusic", isDirectory: true)
        if !fileManager.fileExists(atPath: dir.path) {
            try? fileManager.createDirectory(at: dir, withIntermediateDirectories: true)
        }
        return dir
    }

    private var libraryFileURL: URL {
        libraryFolderURL.appendingPathComponent("library.json")
    }

    private struct StorageData: Codable {
        var albums: [Album]
        var tracks: [Track]
        var playlists: [Playlist]?
        var videos: [Track]?
    }

    init() {
        load()
    }

    // MARK: - Загрузка и сохранение данных
    func load() {
        let fileURL = libraryFileURL
        guard fileManager.fileExists(atPath: fileURL.path) else {
            return
        }

        do {
            let data = try Data(contentsOf: fileURL)
            let decoded = try JSONDecoder().decode(StorageData.self, from: data)
            self.albums = decoded.albums
            self.tracks = decoded.tracks
            self.playlists = decoded.playlists ?? []
            self.videos = decoded.videos ?? []
            repairAlbumTrackOrderingIfNeeded()
            upgradeExistingArtworksTo2000IfNeeded()
            DispatchQueue.main.async {
                PlayerViewModel.shared.restorePlaybackState(in: self)
            }
        } catch {
            print("Ошибка загрузки library.json: \(error.localizedDescription)")
        }
    }

    /// Восстанавливает правильные номера треков для уже сохранённых альбомов (из имени файла «01 - ...», плейлиста или ID3-тегов)
    private func repairAlbumTrackOrderingIfNeeded() {
        var didChangeSync = false
        var asyncFallbackAlbumIndices: [Int] = []

        for albumIdx in albums.indices where albums[albumIdx].tracks.count > 1 {
            let uniqueNumbers = Set(albums[albumIdx].tracks.map { $0.trackNumber })
            guard uniqueNumbers.count <= 1 else { continue }

            // 1. Попытка мгновенно восстановить из префикса имени файла («01 - Title.mp3»)
            var extractedMap: [UUID: Int] = [:]
            for track in albums[albumIdx].tracks {
                let fileName = URL(fileURLWithPath: track.relativeFilePath).deletingPathExtension().lastPathComponent
                if let parsed = Track.leadingTrackNumber(inFileName: fileName) {
                    extractedMap[track.id] = parsed
                }
            }

            // 2. Если префиксов в файлах нет, пробуем порядок одноимённого плейлиста
            if Set(extractedMap.values).count <= 1,
               let matchingPlaylist = playlists.first(where: { $0.title.caseInsensitiveCompare(albums[albumIdx].title) == .orderedSame }) {
                for (pos, trackID) in matchingPlaylist.trackIDs.enumerated() {
                    if albums[albumIdx].tracks.contains(where: { $0.id == trackID }) {
                        extractedMap[trackID] = pos + 1
                    }
                }
            }

            if Set(extractedMap.values).count > 1 {
                for tIdx in albums[albumIdx].tracks.indices {
                    let tid = albums[albumIdx].tracks[tIdx].id
                    if let newNum = extractedMap[tid] {
                        albums[albumIdx].tracks[tIdx].trackNumber = newNum
                        albums[albumIdx].tracks[tIdx].originalTrackNumber = newNum
                        if let globalIdx = tracks.firstIndex(where: { $0.id == tid }) {
                            tracks[globalIdx].trackNumber = newNum
                            tracks[globalIdx].originalTrackNumber = newNum
                        }
                    }
                }
                didChangeSync = true
            } else {
                asyncFallbackAlbumIndices.append(albumIdx)
            }
        }

        if didChangeSync {
            save()
        }

        guard !asyncFallbackAlbumIndices.isEmpty else { return }

        // 3. Для локальных файлов без префиксов дочитываем ID3/iTunes TRCK/trkn теги в фоне
        let albumSnapshots: [(UUID, [Track])] = asyncFallbackAlbumIndices.map { (albums[$0].id, albums[$0].tracks) }
        Task.detached(priority: .utility) { [weak self] in
            var updatesByAlbum: [UUID: [UUID: Int]] = [:]

            for (albumID, albumTracks) in albumSnapshots {
                var numMap: [UUID: Int] = [:]
                for track in albumTracks {
                    if let url = track.resolvedFileURL() {
                        let asset = AVURLAsset(url: url)
                        let fileName = url.deletingPathExtension().lastPathComponent
                        if let tagNum = await Track.extractTrackNumber(from: asset, fileName: fileName) {
                            numMap[track.id] = tagNum
                        }
                    }
                }
                if Set(numMap.values).count > 1 {
                    updatesByAlbum[albumID] = numMap
                }
            }

            guard !updatesByAlbum.isEmpty else { return }
            let finalUpdates = updatesByAlbum
            await MainActor.run { [weak self] in
                guard let self = self else { return }
                var changed = false
                for (albumID, numMap) in finalUpdates {
                    if let aIdx = self.albums.firstIndex(where: { $0.id == albumID }) {
                        for tIdx in self.albums[aIdx].tracks.indices {
                            let tid = self.albums[aIdx].tracks[tIdx].id
                            if let newNum = numMap[tid] {
                                self.albums[aIdx].tracks[tIdx].trackNumber = newNum
                                self.albums[aIdx].tracks[tIdx].originalTrackNumber = newNum
                                if let gIdx = self.tracks.firstIndex(where: { $0.id == tid }) {
                                    self.tracks[gIdx].trackNumber = newNum
                                    self.tracks[gIdx].originalTrackNumber = newNum
                                }
                                changed = true
                            }
                        }
                    }
                }
                if changed {
                    self.save()
                }
            }
        }
    }

    /// Фоновое обновление ранее сохранённых обложек с низким разрешением до 2000×2000 px
    private func upgradeExistingArtworksTo2000IfNeeded() {
        Task.detached(priority: .utility) { [weak self] in
            // Даём приложению мгновенно отрисовать первый кадр и завершить стартовые анимации
            try? await Task.sleep(nanoseconds: 1_500_000_000)
            guard let self = self else { return }

            let (tracksSnapshot, albumsSnapshot) = await MainActor.run {
                (self.tracks, self.albums)
            }

            var updatedTracks: [(UUID, Data)] = []
            for track in tracksSnapshot {
                if let data = track.artworkData,
                   let img = UIImage(data: data),
                   img.size.width < 1800 || img.size.height < 1800,
                   let upgraded = ArtworkProcessor.processTo2000x2000(image: img) {
                    updatedTracks.append((track.id, upgraded))
                }
            }

            var updatedAlbums: [(UUID, Data)] = []
            for album in albumsSnapshot {
                if let data = album.artworkData,
                   let img = UIImage(data: data),
                   img.size.width < 1800 || img.size.height < 1800,
                   let upgraded = ArtworkProcessor.processTo2000x2000(image: img) {
                    updatedAlbums.append((album.id, upgraded))
                }
            }

            if !updatedTracks.isEmpty || !updatedAlbums.isEmpty {
                let tracksToApply = updatedTracks
                let albumsToApply = updatedAlbums
                await MainActor.run {
                    for (trackID, upgraded) in tracksToApply {
                        if let idx = self.tracks.firstIndex(where: { $0.id == trackID }) {
                            self.tracks[idx].artworkData = upgraded
                        }
                    }
                    for (albumID, upgraded) in albumsToApply {
                        if let idx = self.albums.firstIndex(where: { $0.id == albumID }) {
                            self.albums[idx].artworkData = upgraded
                        }
                    }
                    self.save()
                }
            }
        }
    }

    private var saveWorkItem: DispatchWorkItem?
    private let saveQueue = DispatchQueue(label: "com.timuraliev.mymusic.librarysave", qos: .utility)

    func save() {
        saveWorkItem?.cancel()
        let fileURL = libraryFileURL
        let storage = StorageData(albums: albums, tracks: tracks, playlists: playlists, videos: videos)

        let item = DispatchWorkItem {
            do {
                let encoded = try JSONEncoder().encode(storage)
                try encoded.write(to: fileURL, options: [.atomicWrite])
            } catch {
                print("Ошибка фонового сохранения library.json: \(error.localizedDescription)")
            }
        }
        saveWorkItem = item
        saveQueue.asyncAfter(deadline: .now() + 0.35, execute: item)
    }

    /// Принудительное сохранение при закрытии приложения
    func saveImmediate() {
        saveWorkItem?.cancel()
        let fileURL = libraryFileURL
        let storage = StorageData(albums: albums, tracks: tracks, playlists: playlists, videos: videos)
        saveQueue.sync {
            do {
                let encoded = try JSONEncoder().encode(storage)
                try encoded.write(to: fileURL, options: [.atomicWrite])
            } catch {
                print("Ошибка немедленного сохранения library.json: \(error.localizedDescription)")
            }
        }
    }

    // MARK: - Добавление и управление видео
    func addVideo(_ newVideo: Track) {
        var video = newVideo
        video.isVideo = true
        if let existingIndex = videos.firstIndex(where: { $0.id == video.id }) {
            videos[existingIndex] = video
        } else {
            videos.insert(video, at: 0)
        }
        save()
    }

    func updateVideo(_ updatedVideo: Track) {
        var videoToSave = updatedVideo
        videoToSave.isVideo = true
        let trimmedTitle = videoToSave.title.trimmingCharacters(in: .whitespacesAndNewlines)
        videoToSave.title = trimmedTitle.isEmpty ? "Без названия" : trimmedTitle
        let trimmedArtist = videoToSave.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        videoToSave.artist = trimmedArtist.isEmpty ? "YouTube" : trimmedArtist

        if let idx = videos.firstIndex(where: { $0.id == videoToSave.id }) {
            videos[idx] = videoToSave
        }
        save()

        DispatchQueue.main.async {
            PlayerViewModel.shared.updateTrackMetadata(videoToSave)
        }
    }

    func deleteVideo(_ video: Track) {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let fileURL = docs.appendingPathComponent(video.relativeFilePath)
        let parentDir = fileURL.deletingLastPathComponent()
        try? fileManager.removeItem(at: fileURL)
        if parentDir.lastPathComponent == video.id.uuidString {
            try? fileManager.removeItem(at: parentDir)
        }

        videos.removeAll { $0.id == video.id }
        save()

        DispatchQueue.main.async {
            PlayerViewModel.shared.removeQueueTrack(withID: video.id)
        }
    }

    // MARK: - Добавление треков и альбомов
    func addTracks(_ newTracks: [Track], forAlbum albumTitle: String, artist: String, artwork: Data?) {
        var targetAlbum: Album

        if let index = albums.firstIndex(where: { $0.title.caseInsensitiveCompare(albumTitle) == .orderedSame }) {
            targetAlbum = albums[index]
            for track in newTracks {
                if !targetAlbum.tracks.contains(where: { $0.id == track.id }) {
                    targetAlbum.tracks.append(track)
                }
            }
            if targetAlbum.artworkData == nil && artwork != nil {
                targetAlbum.artworkData = artwork
            }
            albums[index] = targetAlbum
        } else {
            targetAlbum = Album(
                title: albumTitle,
                artist: artist,
                artworkData: artwork,
                tracks: newTracks
            )
            albums.append(targetAlbum)
        }

        // Добавляем в общий список всех треков
        for track in newTracks {
            if let existingIndex = tracks.firstIndex(where: { $0.id == track.id }) {
                tracks[existingIndex] = track
            } else {
                tracks.append(track)
            }
        }

        save()
    }

    // MARK: - Обновление метаданных трека
    func updateTrack(_ updatedTrack: Track) {
        if updatedTrack.isVideo {
            updateVideo(updatedTrack)
            return
        }
        var trackToSave = updatedTrack

        // Валидация входных значений
        let trimmedTitle = trackToSave.title.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmedTitle.isEmpty {
            trackToSave.title = "Без названия"
        } else {
            trackToSave.title = trimmedTitle
        }

        let trimmedArtist = trackToSave.artist.trimmingCharacters(in: .whitespacesAndNewlines)
        trackToSave.artist = trimmedArtist.isEmpty ? "Неизвестный исполнитель" : trimmedArtist

        let trimmedAlbum = trackToSave.albumName.trimmingCharacters(in: .whitespacesAndNewlines)
        trackToSave.albumName = trimmedAlbum.isEmpty ? "Неизвестный альбом" : trimmedAlbum

        // 1. Обновляем в глобальном списке треков
        if let idx = tracks.firstIndex(where: { $0.id == trackToSave.id }) {
            tracks[idx] = trackToSave
        }

        // 2. Удаляем трек из всех предыдущих альбомов
        for i in 0..<albums.count {
            albums[i].tracks.removeAll { $0.id == trackToSave.id }
        }

        // 3. Помещаем трек в целевой альбом (или создаём новый)
        if let targetIdx = albums.firstIndex(where: { $0.title.caseInsensitiveCompare(trackToSave.albumName) == .orderedSame }) {
            albums[targetIdx].tracks.append(trackToSave)
            if albums[targetIdx].artworkData == nil && trackToSave.artworkData != nil {
                albums[targetIdx].artworkData = trackToSave.artworkData
            }
        } else {
            let newAlbum = Album(
                title: trackToSave.albumName,
                artist: trackToSave.artist,
                artworkData: trackToSave.artworkData,
                tracks: [trackToSave]
            )
            albums.append(newAlbum)
        }

        // 4. Очищаем альбомы, оставшиеся без треков
        albums.removeAll { $0.tracks.isEmpty }

        save()

        // 5. Мгновенно синхронизируем с плеером
        DispatchQueue.main.async {
            PlayerViewModel.shared.updateTrackMetadata(trackToSave)
        }
    }

    // MARK: - Обновление метаданных альбома
    func updateAlbum(
        albumID: UUID,
        newTitle: String,
        newArtist: String,
        newArtwork: Data?,
        applyToTracks: Bool,
        newAnimatedCoverFileName: String? = nil,
        applyAnimatedCoverToTracks: Bool = false
    ) {
        guard let albumIdx = albums.firstIndex(where: { $0.id == albumID }) else { return }

        let trimmedTitle = newTitle.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = trimmedTitle.isEmpty ? "Неизвестный альбом" : trimmedTitle

        let trimmedArtist = newArtist.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalArtist = trimmedArtist.isEmpty ? "Неизвестный исполнитель" : trimmedArtist

        albums[albumIdx].title = finalTitle
        albums[albumIdx].artist = finalArtist
        if let artwork = newArtwork {
            albums[albumIdx].artworkData = artwork
        }

        var candidateCoversToCleanup: [String] = []

        // Обновление анимированной обложки альбома
        let oldAnimated = albums[albumIdx].animatedCoverFileName
        if oldAnimated != newAnimatedCoverFileName {
            albums[albumIdx].animatedCoverFileName = newAnimatedCoverFileName
            if let old = oldAnimated {
                candidateCoversToCleanup.append(old)
            }
        }

        if applyToTracks {
            for trackIdx in 0..<albums[albumIdx].tracks.count {
                albums[albumIdx].tracks[trackIdx].albumName = finalTitle
                albums[albumIdx].tracks[trackIdx].artist = finalArtist
                if let artwork = newArtwork {
                    albums[albumIdx].tracks[trackIdx].artworkData = artwork
                }
                if applyAnimatedCoverToTracks {
                    let oldTrackCover = albums[albumIdx].tracks[trackIdx].animatedCoverFileName
                    albums[albumIdx].tracks[trackIdx].animatedCoverFileName = newAnimatedCoverFileName
                    if let old = oldTrackCover, old != newAnimatedCoverFileName {
                        candidateCoversToCleanup.append(old)
                    }
                }

                let trackID = albums[albumIdx].tracks[trackIdx].id
                if let globalIdx = tracks.firstIndex(where: { $0.id == trackID }) {
                    tracks[globalIdx] = albums[albumIdx].tracks[trackIdx]
                    DispatchQueue.main.async {
                        PlayerViewModel.shared.updateTrackMetadata(self.tracks[globalIdx])
                    }
                }
            }
        } else if applyAnimatedCoverToTracks {
            for trackIdx in 0..<albums[albumIdx].tracks.count {
                let oldTrackCover = albums[albumIdx].tracks[trackIdx].animatedCoverFileName
                albums[albumIdx].tracks[trackIdx].animatedCoverFileName = newAnimatedCoverFileName
                if let old = oldTrackCover, old != newAnimatedCoverFileName {
                    candidateCoversToCleanup.append(old)
                }
                let trackID = albums[albumIdx].tracks[trackIdx].id
                if let globalIdx = tracks.firstIndex(where: { $0.id == trackID }) {
                    tracks[globalIdx] = albums[albumIdx].tracks[trackIdx]
                    DispatchQueue.main.async {
                        PlayerViewModel.shared.updateTrackMetadata(self.tracks[globalIdx])
                    }
                }
            }
        }

        scheduleCoverCleanup(candidateCoversToCleanup)
        save()
    }

    private func scheduleCoverCleanup(_ fileNames: [String]) {
        let unique = Array(Set(fileNames.filter { !$0.isEmpty }))
        guard !unique.isEmpty else { return }
        Task { @MainActor in
            for name in unique {
                AnimatedCoverManager.shared.deleteCoverFileIfUnused(fileName: name, in: self)
            }
        }
    }

    // MARK: - Сброс метаданных трека к исходным данным из файла
    func revertTrackToOriginal(_ track: Track) async -> Track {
        let (origTitle, origArtist, origAlbum, origNum, origArtwork) = await track.readOriginalTagsFromFile()

        var reverted = track
        reverted.title = origTitle ?? track.originalTitle ?? track.title
        reverted.artist = origArtist ?? track.originalArtist ?? track.artist
        reverted.albumName = origAlbum ?? track.originalAlbumName ?? track.albumName
        reverted.trackNumber = origNum ?? track.originalTrackNumber ?? track.trackNumber
        reverted.artworkData = origArtwork ?? track.originalArtworkData

        updateTrack(reverted)
        return reverted
    }

    // MARK: - Удаление данных
    func deleteTrack(_ track: Track) {
        if track.isVideo {
            deleteVideo(track)
            return
        }
        // Удаляем физический аудиофайл из Documents/Library/Music
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let fileURL = docs.appendingPathComponent(track.relativeFilePath)
        try? fileManager.removeItem(at: fileURL)

        // Удаляем из общего списка
        tracks.removeAll { $0.id == track.id }

        // Удаляем из альбомов
        for i in 0..<albums.count {
            albums[i].tracks.removeAll { $0.id == track.id }
        }

        // Удаляем из плейлистов
        for i in 0..<playlists.count {
            playlists[i].trackIDs.removeAll { $0 == track.id }
        }

        // Удаляем опустевшие альбомы
        albums.removeAll { $0.tracks.isEmpty }

        if let cover = track.animatedCoverFileName {
            scheduleCoverCleanup([cover])
        }

        save()

        DispatchQueue.main.async {
            PlayerViewModel.shared.removeQueueTrack(withID: track.id)
        }
    }

    func deleteAlbum(_ album: Album) {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        var coverCandidates: [String] = []
        if let cover = album.animatedCoverFileName {
            coverCandidates.append(cover)
        }

        // Удаляем аудиофайлы всех треков альбома
        let albumTrackIDs = Set(album.tracks.map { $0.id })
        for track in album.tracks {
            let fileURL = docs.appendingPathComponent(track.relativeFilePath)
            try? fileManager.removeItem(at: fileURL)
            if let cover = track.animatedCoverFileName {
                coverCandidates.append(cover)
            }
            DispatchQueue.main.async {
                PlayerViewModel.shared.removeQueueTrack(withID: track.id)
            }
        }

        tracks.removeAll { albumTrackIDs.contains($0.id) }
        for i in 0..<playlists.count {
            playlists[i].trackIDs.removeAll { albumTrackIDs.contains($0) }
        }
        albums.removeAll { $0.id == album.id }

        scheduleCoverCleanup(coverCandidates)
        save()
    }

    func clearAll() {
        let docs = fileManager.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let musicDir = docs.appendingPathComponent("Library/Music", isDirectory: true)
        try? fileManager.removeItem(at: musicDir)

        Task { @MainActor in
            AnimatedCoverManager.shared.clearAllCovers(in: self)
        }

        tracks.removeAll()
        albums.removeAll()
        playlists.removeAll()
        save()
    }

    // MARK: - Управление плейлистами
    @discardableResult
    func createPlaylist(title: String, description: String = "", initialTrackIDs: [UUID] = [], artworkData: Data? = nil) -> Playlist {
        let name = title.trimmingCharacters(in: .whitespacesAndNewlines)
        let finalTitle = name.isEmpty ? "Новый плейлист" : name
        let playlist = Playlist(
            id: UUID(),
            title: finalTitle,
            playlistDescription: description,
            artworkData: artworkData,
            trackIDs: initialTrackIDs,
            dateCreated: Date()
        )
        playlists.insert(playlist, at: 0)
        save()
        return playlist
    }

    func updatePlaylist(_ playlist: Playlist) {
        if let index = playlists.firstIndex(where: { $0.id == playlist.id }) {
            playlists[index] = playlist
            save()
        }
    }

    func deletePlaylist(_ playlist: Playlist) {
        playlists.removeAll { $0.id == playlist.id }
        save()
    }

    func addTrack(_ track: Track, to playlist: Playlist) {
        if let index = playlists.firstIndex(where: { $0.id == playlist.id }) {
            if !playlists[index].trackIDs.contains(track.id) {
                playlists[index].trackIDs.append(track.id)
                save()
            }
        }
    }

    func removeTrack(id trackID: UUID, from playlist: Playlist) {
        if let index = playlists.firstIndex(where: { $0.id == playlist.id }) {
            playlists[index].trackIDs.removeAll { $0 == trackID }
            save()
        }
    }

    func moveTracks(in playlist: Playlist, from source: IndexSet, to destination: Int) {
        if let index = playlists.firstIndex(where: { $0.id == playlist.id }) {
            playlists[index].trackIDs.move(fromOffsets: source, toOffset: destination)
            save()
        }
    }

    // MARK: - Поиск альбома для трека
    func album(for track: Track) -> Album? {
        if let albumID = track.albumID, let album = albums.first(where: { $0.id == albumID }) {
            return album
        }
        if !track.albumName.isEmpty {
            return albums.first(where: { $0.title.caseInsensitiveCompare(track.albumName) == .orderedSame })
        }
        return nil
    }

    // MARK: - Закрепление плейлистов
    func togglePin(playlist: Playlist) {
        if let index = playlists.firstIndex(where: { $0.id == playlist.id }) {
            playlists[index].isPinned.toggle()
            save()
        }
    }

    func setPin(playlist: Playlist, isPinned: Bool) {
        if let index = playlists.firstIndex(where: { $0.id == playlist.id }) {
            playlists[index].isPinned = isPinned
            save()
        }
    }

    // MARK: - Плейлист «Нравится» (Избранное)
    func getOrCreateFavoritesPlaylist() -> Playlist {
        if let existing = playlists.first(where: {
            let t = $0.title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            return t == "нравится" || t == "нравиться" || t == "любимые" || t == "избранное"
        }) {
            return existing
        }
        return createPlaylist(title: "Нравится", description: "Любимые треки")
    }

    func isTrackFavorite(_ track: Track) -> Bool {
        guard let fav = playlists.first(where: {
            let t = $0.title.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
            return t == "нравится" || t == "нравиться" || t == "любимые" || t == "избранное"
        }) else { return false }
        return fav.trackIDs.contains(track.id)
    }

    @discardableResult
    func toggleFavorite(for track: Track) -> Bool {
        let playlist = getOrCreateFavoritesPlaylist()
        if let index = playlists.firstIndex(where: { $0.id == playlist.id }) {
            if playlists[index].trackIDs.contains(track.id) {
                playlists[index].trackIDs.removeAll { $0 == track.id }
                save()
                return false
            } else {
                playlists[index].trackIDs.append(track.id)
                save()
                return true
            }
        }
        return false
    }
}
