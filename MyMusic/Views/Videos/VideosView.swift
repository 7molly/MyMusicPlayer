import SwiftUI
import AVFoundation
import UniformTypeIdentifiers

/// Вкладка «Видео» — библиотека скачанных и импортированных видеоклипов (iOS 16+)
struct VideosView: View {
    @EnvironmentObject private var libraryStore: LibraryStore
    @ObservedObject var playerVM = PlayerViewModel.shared
    @ObservedObject private var themeManager = ThemeManager.shared

    @State private var searchText: String = ""
    @State private var showImportSheet: Bool = false
    @State private var showFileImporter: Bool = false
    @State private var videoToEdit: Track? = nil
    @State private var videoToDelete: Track? = nil

    private var filteredVideos: [Track] {
        let base = libraryStore.videos
        let trimmed = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return base }
        return base.filter {
            $0.title.localizedCaseInsensitiveContains(trimmed) ||
            $0.artist.localizedCaseInsensitiveContains(trimmed)
        }
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                VStack(alignment: .leading, spacing: 18) {
                    headerBar

                    if libraryStore.videos.isEmpty {
                        emptyStateView
                    } else if filteredVideos.isEmpty {
                        VStack(spacing: 10) {
                            Image(systemName: "magnifyingglass")
                                .font(.system(size: 36))
                                .foregroundStyle(.secondary)
                            Text("Ничего не найдено")
                                .font(.headline)
                            Text("Попробуйте изменить поисковый запрос")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 60)
                    } else {
                        LazyVStack(spacing: 18) {
                            ForEach(filteredVideos) { video in
                                VideoLibraryCard(
                                    video: video,
                                    isCurrent: playerVM.currentTrack?.id == video.id,
                                    isPlaying: playerVM.isPlaying && playerVM.currentTrack?.id == video.id,
                                    accentColor: themeManager.accentColor,
                                    onPlay: {
                                        playerVM.logger.info("[VideosView] Запуск видео '\(video.title)', id=\(video.id)")
                                        playerVM.playTrack(video, in: filteredVideos)
                                        PlayerSheetState.shared.open()
                                    },
                                    onAddToQueue: {
                                        playerVM.addToQueue(video)
                                    },
                                    onEdit: {
                                        videoToEdit = video
                                    },
                                    onDelete: {
                                        videoToDelete = video
                                    }
                                )
                            }
                        }
                        .padding(.horizontal, 16)
                    }
                }
                .padding(.bottom, 32)
            }
            .searchable(text: $searchText, prompt: "Поиск видео")
            .safeAreaInset(edge: .bottom) {
                Color.clear.frame(height: playerVM.currentTrack != nil ? 144 : 76)
            }
            .sheet(isPresented: $showImportSheet) {
                SoundCloudImportSheet(initialYouTubeFormat: .video)
                    .environmentObject(libraryStore)
            }
            .fileImporter(
                isPresented: $showFileImporter,
                allowedContentTypes: [.movie, .mpeg4Movie],
                allowsMultipleSelection: true
            ) { result in
                if case .success(let urls) = result {
                    Task {
                        await importLocalVideos(from: urls)
                    }
                }
            }
            .sheet(item: $videoToEdit) { video in
                EditTrackView(track: video)
                    .environmentObject(libraryStore)
            }
            .alert("Удалить видео?", isPresented: Binding(
                get: { videoToDelete != nil },
                set: { if !$0 { videoToDelete = nil } }
            )) {
                Button("Удалить", role: .destructive) {
                    if let target = videoToDelete {
                        libraryStore.deleteVideo(target)
                    }
                    videoToDelete = nil
                }
                Button("Отмена", role: .cancel) {
                    videoToDelete = nil
                }
            } message: {
                Text("Видео «\(videoToDelete?.title ?? "")» будет удалено с устройства.")
            }
        }
    }

    private var headerBar: some View {
        HStack {
            Text("Видео")
                .font(.system(size: 34, weight: .bold))
                .foregroundStyle(.primary)

            Spacer()

            Menu {
                Button {
                    showImportSheet = true
                } label: {
                    Label("Скачать с YouTube (Видео)", systemImage: "play.rectangle.fill")
                }

                Button {
                    showFileImporter = true
                } label: {
                    Label("Выбрать видеофайлы…", systemImage: "folder.badge.plus")
                }
            } label: {
                Image(systemName: "plus.circle.fill")
                    .font(.system(size: 28))
                    .foregroundStyle(themeManager.accentColor)
            }
        }
        .padding(.horizontal, 16)
        .padding(.top, 8)
    }

    private var emptyStateView: some View {
        VStack(spacing: 18) {
            Image(systemName: "play.rectangle.on.rectangle.fill")
                .font(.system(size: 56))
                .foregroundStyle(themeManager.accentColor)
                .padding(.top, 54)

            Text("Пока нет видео")
                .font(.title2.bold())

            Text("Скачивайте клипы с YouTube в режиме «Видео» или добавляйте файлы MP4/MOV с устройства.")
                .font(.subheadline)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .padding(.horizontal, 28)

            VStack(spacing: 12) {
                Button {
                    showImportSheet = true
                } label: {
                    HStack {
                        Image(systemName: "play.rectangle.fill")
                        Text("Скачать видео с YouTube")
                    }
                    .font(.headline)
                    .foregroundStyle(.white)
                    .padding(.horizontal, 24)
                    .padding(.vertical, 14)
                    .frame(maxWidth: 270)
                    .background(Color.red)
                    .clipShape(Capsule())
                }

                Button {
                    showFileImporter = true
                } label: {
                    HStack {
                        Image(systemName: "folder.badge.plus")
                        Text("Выбрать файл с iPhone")
                    }
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(themeManager.accentColor)
                    .padding(.horizontal, 20)
                    .padding(.vertical, 12)
                    .frame(maxWidth: 270)
                    .background(themeManager.accentColor.opacity(0.12))
                    .clipShape(Capsule())
                }
            }
            .padding(.top, 6)
        }
        .frame(maxWidth: .infinity)
    }

    private func importLocalVideos(from urls: [URL]) async {
        let fm = FileManager.default
        let docs = fm.urls(for: .documentDirectory, in: .userDomainMask)[0]

        for sourceURL in urls {
            let needsStop = sourceURL.startAccessingSecurityScopedResource()
            defer {
                if needsStop {
                    sourceURL.stopAccessingSecurityScopedResource()
                }
            }

            let videoID = UUID()
            let folderURL = docs.appendingPathComponent("Library/Videos/\(videoID.uuidString)", isDirectory: true)
            try? fm.createDirectory(at: folderURL, withIntermediateDirectories: true)

            let rawTitle = sourceURL.deletingPathExtension().lastPathComponent
            let ext = sourceURL.pathExtension.isEmpty ? "mp4" : sourceURL.pathExtension
            let safeName = sanitizeFileName(rawTitle) + ".\(ext)"
            let destURL = folderURL.appendingPathComponent(safeName)

            do {
                if fm.fileExists(atPath: destURL.path) {
                    try fm.removeItem(at: destURL)
                }
                try fm.copyItem(at: sourceURL, to: destURL)

                let asset = AVURLAsset(url: destURL)
                var duration: TimeInterval = 0
                if let cmDur = try? await asset.load(.duration), cmDur.seconds.isFinite && cmDur.seconds > 0 {
                    duration = cmDur.seconds
                }

                let thumbnailData = await generateThumbnail(for: asset)
                let bookmark = try? destURL.bookmarkData(options: .minimalBookmark)
                let relativePath = "Library/Videos/\(videoID.uuidString)/\(safeName)"

                let item = Track(
                    id: videoID,
                    title: rawTitle.isEmpty ? "Видео" : rawTitle,
                    artist: "Локальное видео",
                    albumName: "Видео",
                    relativeFilePath: relativePath,
                    bookmarkData: bookmark,
                    duration: duration,
                    artworkData: thumbnailData,
                    isVideo: true
                )
                await MainActor.run {
                    libraryStore.addVideo(item)
                }
            } catch {
                try? fm.removeItem(at: folderURL)
            }
        }
    }

    private func generateThumbnail(for asset: AVAsset) async -> Data? {
        let generator = AVAssetImageGenerator(asset: asset)
        generator.appliesPreferredTrackTransform = true
        generator.maximumSize = CGSize(width: 1280, height: 1280)
        return await withCheckedContinuation { continuation in
            let time = CMTime(seconds: 1.0, preferredTimescale: 600)
            generator.generateCGImageAsynchronously(for: time) { cgImage, _, _ in
                if let cgImage = cgImage {
                    let img = UIImage(cgImage: cgImage)
                    let processed = ArtworkProcessor.processTo2000x2000(image: img) ?? img.jpegData(compressionQuality: 0.9)
                    continuation.resume(returning: processed)
                } else {
                    continuation.resume(returning: nil)
                }
            }
        }
    }
}

private struct VideoLibraryCard: View {
    let video: Track
    let isCurrent: Bool
    let isPlaying: Bool
    let accentColor: Color
    let onPlay: () -> Void
    let onAddToQueue: () -> Void
    let onEdit: () -> Void
    let onDelete: () -> Void

    var body: some View {
        Button(action: onPlay) {
            VStack(alignment: .leading, spacing: 10) {
                ZStack(alignment: .bottomTrailing) {
                    ZStack {
                        ArtworkView(
                            data: video.artworkData,
                            cornerRadius: 14,
                            targetPixelSize: 800,
                            placeholderBackground: Color(white: 0.14),
                            placeholderSymbolColor: .white.opacity(0.65),
                            placeholderSymbol: "play.rectangle.fill"
                        )
                        .frame(maxWidth: .infinity)
                        .frame(height: 196)
                        .clipped()
                        .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))

                        Circle()
                            .fill(Color.black.opacity(0.50))
                            .frame(width: 50, height: 50)
                            .overlay(
                                Image(systemName: isPlaying ? "waveform" : "play.fill")
                                    .font(.system(size: 20, weight: .bold))
                                    .foregroundStyle(.white)
                                    .offset(x: isPlaying ? 0 : 1.5)
                            )
                    }

                    Text(video.formattedDuration)
                        .font(.caption.weight(.semibold))
                        .monospacedDigit()
                        .foregroundStyle(.white)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(Color.black.opacity(0.72))
                        .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                        .padding(10)
                }

                HStack(alignment: .top, spacing: 10) {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(video.title)
                            .font(.headline)
                            .foregroundStyle(isCurrent ? accentColor : .primary)
                            .lineLimit(2)

                        Text(video.artist)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    Menu {
                        Button(action: onPlay) {
                            Label("Смотреть", systemImage: "play.fill")
                        }
                        Button(action: onAddToQueue) {
                            Label("Добавить в очередь", systemImage: "text.badge.plus")
                        }
                        Button(action: onEdit) {
                            Label("Изменить информацию", systemImage: "pencil")
                        }
                        Divider()
                        Button(role: .destructive, action: onDelete) {
                            Label("Удалить видео", systemImage: "trash")
                        }
                    } label: {
                        Image(systemName: "ellipsis")
                            .font(.system(size: 16, weight: .semibold))
                            .foregroundStyle(.secondary)
                            .frame(width: 34, height: 34)
                            .contentShape(Rectangle())
                    }
                }
            }
            .padding(12)
            .background(Color(uiColor: .secondarySystemGroupedBackground))
            .clipShape(RoundedRectangle(cornerRadius: 18, style: .continuous))
        }
        .buttonStyle(.plain)
        .contextMenu {
            Button(action: onPlay) {
                Label("Смотреть", systemImage: "play.fill")
            }
            Button(action: onAddToQueue) {
                Label("Добавить в очередь", systemImage: "text.badge.plus")
            }
            Button(action: onEdit) {
                Label("Изменить информацию", systemImage: "pencil")
            }
            Divider()
            Button(role: .destructive, action: onDelete) {
                Label("Удалить видео", systemImage: "trash")
            }
        }
    }
}
