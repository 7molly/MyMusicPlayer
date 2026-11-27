import SwiftUI
import UIKit

/// Нативная стеклянная подложка (UIVisualEffectView), идентичная фону стартового кадра карточки плеера в Apple Music
struct NativeMaterialSurface: UIViewRepresentable {
    var style: UIBlurEffect.Style = .systemChromeMaterial

    func makeUIView(context: Context) -> UIVisualEffectView {
        let view = UIVisualEffectView(effect: UIBlurEffect(style: style))
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ uiView: UIVisualEffectView, context: Context) {}
}

/// Внутреннее содержимое мини-плеера (переиспользуется в статичном мини-плеере и в заголовке карточки при переходе)
struct MiniPlayerHeaderContent: View {
    let track: Track
    let artworkImage: UIImage?
    let artworkData: Data?
    let isPlaying: Bool
    let showArtwork: Bool
    let isInteractive: Bool
    var onTogglePlayPause: () -> Void
    var onPlayNext: () -> Void

    var body: some View {
        HStack(spacing: 12) {
            if showArtwork {
                ZStack {
                    if let uiImage = artworkImage {
                        Image(uiImage: uiImage)
                            .resizable()
                            .interpolation(.medium)
                            .antialiased(true)
                            .aspectRatio(1, contentMode: .fill)
                            .frame(width: 44, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    } else {
                        ArtworkView(
                            data: artworkData,
                            cornerRadius: 6,
                            targetPixelSize: 120
                        )
                        .frame(width: 44, height: 44)
                    }

                    if track.isVideo {
                        MiniVideoPreviewView()
                            .frame(width: 44, height: 44)
                            .clipShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
                    }
                }
            } else {
                // Прозрачный слот под общую «летящую» обложку карточки (ровно 44×44 pt на позиции x=14, y=8)
                Color.clear
                    .frame(width: 44, height: 44)
            }

            VStack(alignment: .leading, spacing: 2) {
                Text(track.title)
                    .font(.subheadline)
                    .fontWeight(.semibold)
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Text(track.artist)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
            }

            Spacer(minLength: 8)

            Button(action: onTogglePlayPause) {
                Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                    .font(.system(size: 21, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 40, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isInteractive)

            Button(action: onPlayNext) {
                Image(systemName: "forward.fill")
                    .font(.system(size: 19, weight: .semibold))
                    .foregroundStyle(.primary)
                    .frame(width: 40, height: 44)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .disabled(!isInteractive)
        }
        .padding(.horizontal, 14)
        .frame(height: 60)
    }
}

/// Компактный мини-плеер в стиле Apple Music, закреплённый над плавающим TabBar
struct MiniPlayerView: View {
    @ObservedObject var playerVM = PlayerViewModel.shared
    @EnvironmentObject private var libraryStore: LibraryStore

    var onTap: () -> Void

    var body: some View {
        if let track = playerVM.currentTrack {
            MiniPlayerHeaderContent(
                track: track,
                artworkImage: playerVM.currentMiniArtworkImage,
                artworkData: playerVM.currentArtworkData ?? track.resolvedArtworkData(in: libraryStore),
                isPlaying: playerVM.isPlaying,
                showArtwork: true,
                isInteractive: true,
                onTogglePlayPause: { playerVM.togglePlayPause() },
                onPlayNext: { playerVM.playNext() }
            )
            .background(
                NativeMaterialSurface(style: .systemChromeMaterial)
                    .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
                    .overlay(
                        RoundedRectangle(cornerRadius: 14, style: .continuous)
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
            )
            .clipShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .shadow(color: .black.opacity(0.18), radius: 12, x: 0, y: 4)
            .contentShape(RoundedRectangle(cornerRadius: 14, style: .continuous))
            .onTapGesture {
                onTap()
            }
        }
    }
}
