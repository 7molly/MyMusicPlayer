import SwiftUI

/// Экран деталей альбома в стиле Apple Music с возможностью редактирования (iOS 16+)
struct AlbumDetailView: View {
    @EnvironmentObject private var libraryStore: LibraryStore
    @Environment(\.dismiss) private var dismiss
    @Environment(\.colorScheme) private var colorScheme
    let album: Album
    var isPresentedInSheet: Bool = false

    @ObservedObject var playerVM = PlayerViewModel.shared
    @ObservedObject private var themeManager = ThemeManager.shared
    @ObservedObject private var sheetState = PlayerSheetState.shared
    @ObservedObject private var coverManager = AnimatedCoverManager.shared

    @State private var showEditAlbumSheet: Bool = false
    @State private var trackToEdit: Track? = nil
    @State private var showDeleteConfirmation: Bool = false

    /// Динамическое получение актуального состояния альбома из хранилища
    var currentAlbum: Album {
        libraryStore.albums.first(where: { $0.id == album.id }) ?? album
    }

    var sortedTracks: [Track] {
        currentAlbum.tracks.sorted {
            if $0.trackNumber != $1.trackNumber {
                return $0.trackNumber < $1.trackNumber
            }
            return $0.title < $1.title
        }
    }

    var body: some View {
        let screenW = PlayerLayoutCalculator.standard.screenW
        let topInset = PlayerLayoutCalculator.standard.topInset
        let hasVisualCover = (currentAlbum.resolvedArtworkData?.isEmpty == false) || (currentAlbum.resolvedAnimatedCoverURL != nil)
        let heroHeight = isPresentedInSheet ? max(screenW * 0.90, 340) : max(screenW * 1.12, 420)

        ScrollView {
            VStack(spacing: 16) {
                if hasVisualCover {
                    StretchyArtworkHeader(
                        artworkData: currentAlbum.resolvedArtworkData,
                        animatedURL: currentAlbum.resolvedAnimatedCoverURL,
                        canPlayAnimation: coverManager.canPlayAnimation && !sheetState.isExpanded && !sheetState.isTransitioning,
                        scrollCoordinateSpace: "albumScroll",
                        screenWidth: screenW,
                        heroHeight: heroHeight
                    ) {
                        VStack(spacing: 6) {
                            Text(currentAlbum.title)
                                .font(.title2)
                                .fontWeight(.bold)
                                .multilineTextAlignment(.center)
                                .lineLimit(2)
                                .minimumScaleFactor(0.85)
                                .foregroundStyle(.primary)
                                .shadow(color: colorScheme == .dark ? Color.black.opacity(0.35) : .clear, radius: 8, x: 0, y: 2)
                                .padding(.horizontal)

                            Text(currentAlbum.artist)
                                .font(.title3)
                                .foregroundStyle(.secondary)
                                .lineLimit(1)

                            Text("\(currentAlbum.formattedTrackCount) • \(currentAlbum.formattedDuration)")
                                .font(.footnote)
                                .foregroundStyle(.secondary)
                                .padding(.top, 2)
                        }
                    }
                } else {
                    // Компактная заглушка, если у альбома нет обложки
                    VStack(spacing: 12) {
                        ArtworkView(data: nil, cornerRadius: 16, targetPixelSize: 600)
                            .frame(width: 190, height: 190)
                            .shadow(color: .black.opacity(0.25), radius: 14, x: 0, y: 8)

                        Text(currentAlbum.title)
                            .font(.title2)
                            .fontWeight(.bold)
                            .multilineTextAlignment(.center)
                            .lineLimit(2)
                            .minimumScaleFactor(0.85)
                            .padding(.horizontal)

                        Text(currentAlbum.artist)
                            .font(.title3)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)

                        Text("\(currentAlbum.formattedTrackCount) • \(currentAlbum.formattedDuration)")
                            .font(.footnote)
                            .foregroundStyle(.secondary)
                    }
                    .padding(.top, isPresentedInSheet ? 20 : (topInset + 58))
                }

                // Кнопки «Слушать» и «Перемешать»
                HStack(spacing: 16) {
                    Button(action: {
                        playerVM.logger.info("[AlbumDetailView] Нажатие «Слушать» для альбома '\(currentAlbum.title)'")
                        playerVM.playAlbum(currentAlbum, shuffle: false)
                    }) {
                        HStack {
                            Image(systemName: "play.fill")
                            Text("Слушать")
                        }
                        .font(.headline)
                        .foregroundStyle(themeManager.contrastForegroundColor)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(themeManager.accentColor)
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }

                    Button(action: {
                        playerVM.logger.info("[AlbumDetailView] Нажатие «Перемешать» для альбома '\(currentAlbum.title)'")
                        playerVM.playAlbum(currentAlbum, shuffle: true)
                    }) {
                        HStack {
                            Image(systemName: "shuffle")
                            Text("Перемешать")
                        }
                        .font(.headline)
                        .foregroundStyle(.primary)
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 12)
                        .background(Color(uiColor: .secondarySystemFill))
                        .clipShape(RoundedRectangle(cornerRadius: 12, style: .continuous))
                    }
                }
                .padding(.horizontal)
                .padding(.bottom, 4)

                Divider()
                    .padding(.horizontal)

                // Список треков альбома
                LazyVStack(spacing: 12) {
                    ForEach(Array(sortedTracks.enumerated()), id: \.element.id) { index, track in
                        TrackRowView(
                            track: track,
                            showTrackNumber: true,
                            trackIndex: index + 1,
                            isCurrentTrack: playerVM.currentTrack?.id == track.id,
                            isPlaying: playerVM.isPlaying,
                            onPlay: {
                                playerVM.logger.info("[AlbumDetailView] Тап по треку '\(track.title)', id=\(track.id)")
                                playerVM.playAlbum(currentAlbum, startingFrom: track, shuffle: false)
                            },
                            onEdit: {
                                trackToEdit = track
                            },
                            onAddToQueue: {
                                playerVM.addToQueue(track)
                            },
                            onDelete: {
                                deleteTrack(track)
                            }
                        )
                        .padding(.horizontal)

                        if index < sortedTracks.count - 1 {
                            Divider()
                                .padding(.leading, 50)
                        }
                    }
                }
                .padding(.bottom, 20)
            }
        }
        .coordinateSpace(name: "albumScroll")
        .ignoresSafeArea(edges: isPresentedInSheet ? [] : .top)
        .safeAreaInset(edge: .bottom) {
            Color.clear.frame(height: playerVM.currentTrack != nil ? 144 : 76)
        }
        .navigationBarTitleDisplayMode(.inline)
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Menu {
                    Button(action: { showEditAlbumSheet = true }) {
                        Label("Изменить альбом", systemImage: "pencil")
                    }

                    Divider()

                    Button(role: .destructive, action: { showDeleteConfirmation = true }) {
                        Label("Удалить альбом", systemImage: "trash")
                    }
                } label: {
                    Image(systemName: "ellipsis.circle")
                        .font(.system(size: 20))
                        .foregroundStyle(themeManager.accentColor)
                }
            }
        }
        // Модальное окно редактирования альбома
        .sheet(isPresented: $showEditAlbumSheet) {
            EditAlbumView(album: currentAlbum)
                .environmentObject(libraryStore)
        }
        // Модальное окно редактирования отдельного трека
        .sheet(item: $trackToEdit) { track in
            EditTrackView(track: track)
                .environmentObject(libraryStore)
        }
        // Подтверждение удаления альбома
        .alert("Удалить альбом?", isPresented: $showDeleteConfirmation) {
            Button("Удалить", role: .destructive) {
                libraryStore.deleteAlbum(currentAlbum)
                dismiss()
            }
            Button("Отмена", role: .cancel) {}
        } message: {
            Text("Все треки альбома «\(currentAlbum.title)» будут удалены из медиатеки.")
        }
    }

    private func deleteTrack(_ track: Track) {
        if playerVM.currentTrack?.id == track.id {
            playerVM.pause()
            playerVM.currentTrack = nil
        }
        libraryStore.deleteTrack(track)
    }
}

/// Общая шапка с растянутой на всю ширину обложкой, pull-to-stretch и размытыми границами (для альбомов и плейлистов)
struct StretchyArtworkHeader<HeaderContent: View>: View {
    let artworkData: Data?
    var animatedURL: URL? = nil
    var canPlayAnimation: Bool = false
    let scrollCoordinateSpace: String
    let screenWidth: CGFloat
    let heroHeight: CGFloat
    @ViewBuilder let headerContent: () -> HeaderContent

    var body: some View {
        ZStack(alignment: .bottom) {
            GeometryReader { geo in
                let minY = geo.frame(in: .named(scrollCoordinateSpace)).minY
                let pullOffset = max(0, minY)

                AlbumHeroArtworkView(
                    artworkData: artworkData,
                    animatedURL: animatedURL,
                    canPlayAnimation: canPlayAnimation
                )
                .frame(width: screenWidth, height: heroHeight + pullOffset)
                .offset(y: minY > 0 ? -minY : 0)
            }
            .frame(width: screenWidth, height: heroHeight)

            headerContent()
                .padding(.horizontal, 16)
                .padding(.bottom, 10)
        }
        .frame(width: screenWidth)
    }
}

/// Растянутая на всю ширину hero-обложка альбома/плейлиста с мягким размытием и растворением по границам
struct AlbumHeroArtworkView: View {
    let artworkData: Data?
    let animatedURL: URL?
    let canPlayAnimation: Bool

    var body: some View {
        ZStack {
            // Основная чёткая растянутая обложка
            ArtworkView(data: artworkData, cornerRadius: 0, targetPixelSize: 1200)

            if let url = animatedURL, canPlayAnimation {
                AnimatedCoverPlayerView(
                    url: url,
                    cornerRadius: 0,
                    isPlaying: true
                )
            }

            // Лёгкое размытие по границам (центр остаётся максимально чётким)
            ArtworkView(data: artworkData, cornerRadius: 0, targetPixelSize: 600)
                .scaleEffect(1.06)
                .blur(radius: 18)
                .mask(
                    ZStack {
                        LinearGradient(
                            stops: [
                                .init(color: .white.opacity(0.65), location: 0.0),
                                .init(color: .clear, location: 0.14),
                                .init(color: .clear, location: 0.54),
                                .init(color: .white, location: 0.84),
                                .init(color: .white, location: 1.0)
                            ],
                            startPoint: .top,
                            endPoint: .bottom
                        )

                        LinearGradient(
                            stops: [
                                .init(color: .white.opacity(0.55), location: 0.0),
                                .init(color: .clear, location: 0.07),
                                .init(color: .clear, location: 0.93),
                                .init(color: .white.opacity(0.55), location: 1.0)
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    }
                )
                .allowsHitTesting(false)

            // Верхний лёгкий градиент для контрастности статус-бара и кнопок навигации
            LinearGradient(
                stops: [
                    .init(color: Color.black.opacity(0.45), location: 0.0),
                    .init(color: Color.black.opacity(0.18), location: 0.14),
                    .init(color: .clear, location: 0.28)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)

            // Мягкое растворение боковых кромок в основной фон
            LinearGradient(
                stops: [
                    .init(color: Color(uiColor: .systemBackground).opacity(0.45), location: 0.0),
                    .init(color: .clear, location: 0.05),
                    .init(color: .clear, location: 0.95),
                    .init(color: Color(uiColor: .systemBackground).opacity(0.45), location: 1.0)
                ],
                startPoint: .leading,
                endPoint: .trailing
            )
            .allowsHitTesting(false)

            // Нижний плавный переход в цвет основного фона под названием и треками
            LinearGradient(
                stops: [
                    .init(color: .clear, location: 0.42),
                    .init(color: Color(uiColor: .systemBackground).opacity(0.62), location: 0.66),
                    .init(color: Color(uiColor: .systemBackground).opacity(0.92), location: 0.84),
                    .init(color: Color(uiColor: .systemBackground), location: 1.0)
                ],
                startPoint: .top,
                endPoint: .bottom
            )
            .allowsHitTesting(false)
        }
        .clipped()
    }
}
