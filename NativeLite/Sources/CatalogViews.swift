import SwiftUI
import UIKit

// Poster grid, category chips and rating badge from the old native catalog,
// adapted to Lite's provider-agnostic model.
enum CatalogCategory: String, CaseIterable, Identifiable {
    case all = "Все"
    case movies = "Фильмы"
    case series = "Сериалы"
    case anime = "Аниме"
    case archive = "Архивные фильмы"

    var id: Self { self }

    func includes(_ item: LibraryItem) -> Bool {
        switch self {
        case .all: return true
        case .movies: return item.kind == .movie
        case .series: return item.kind == .series
        case .anime: return item.anime == true
        case .archive: return PublicMediaSource.handles(item.id)
        }
    }
}

struct CategoryChips: View {
    @Binding var category: CatalogCategory

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            HStack(spacing: 8) {
                ForEach(CatalogCategory.allCases) { choice in
                    Button { category = choice } label: {
                        Text(choice.rawValue)
                            .font(.subheadline.weight(.semibold))
                            .padding(.horizontal, 14)
                            .padding(.vertical, 8)
                            .foregroundStyle(category == choice ? Color.white : Color.primary)
                            .background(category == choice ? Color.accentColor : Color(uiColor: .secondarySystemBackground),
                                        in: Capsule())
                    }
                    .buttonStyle(.plain)
                    .accessibilityAddTraits(category == choice ? .isSelected : [])
                }
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 4)
        }
    }
}

struct LitePoster: View {
    let address: String?
    let artwork: PersonalArtwork?
    @State private var authenticatedImage: UIImage?

    init(address: String?, artwork: PersonalArtwork? = nil) {
        self.address = address
        self.artwork = artwork
    }

    var body: some View {
        RoundedRectangle(cornerRadius: 8)
            .fill(.quaternary)
            .aspectRatio(2 / 3, contentMode: .fit)
            .overlay {
                GeometryReader { bounds in
                    Group {
                        if let artwork, !artwork.itemID.isEmpty {
                            if let authenticatedImage {
                                Image(uiImage: authenticatedImage).resizable().scaledToFill()
                            } else {
                                Image(systemName: "film").foregroundStyle(.secondary)
                            }
                        } else {
                            AsyncImage(url: address.flatMap(httpsURL)) { image in
                                image.resizable().scaledToFill()
                            } placeholder: {
                                Image(systemName: "film").foregroundStyle(.secondary)
                            }
                        }
                    }
                    .frame(width: bounds.size.width, height: bounds.size.height)
                }
            }
            .clipShape(.rect(cornerRadius: 8))
            .accessibilityHidden(true)
            .task(id: artwork?.identity) {
                authenticatedImage = nil
                guard let artwork, let data = try? await artwork.source.artwork(for: artwork.itemID),
                      !Task.isCancelled else { return }
                authenticatedImage = UIImage(data: data)
            }
    }
}

struct PersonalArtwork {
    let source: PersonalLibrarySource
    let itemID: String
    var identity: String { "\(source.connection.id.uuidString):\(itemID)" }
}

struct PosterTile: View {
    let item: LibraryItem
    var artwork: PersonalArtwork? = nil

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            LitePoster(address: item.poster, artwork: artwork)
                .overlay(alignment: .topTrailing) {
                    if let rating = item.rating, rating.isFinite, (0.01...10).contains(rating) {
                        Label(rating.formatted(.number.precision(.fractionLength(1))), systemImage: "star.fill")
                            .font(.caption2.bold())
                            .foregroundStyle(.yellow)
                            .padding(4)
                            .background(.black.opacity(0.8), in: RoundedRectangle(cornerRadius: 4))
                            .padding(4)
                    }
                }
            Text(item.title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.primary)
                .lineLimit(2, reservesSpace: true)
            if let year = item.year {
                Text(year, format: .number.grouping(.never))
                    .font(.caption).foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        .contentShape(Rectangle())
    }
}

struct ContinueTile: View {
    let record: WatchRecord

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            ZStack(alignment: .bottom) {
                RoundedRectangle(cornerRadius: 10)
                    .fill(.quaternary)
                    .frame(height: 86)
                    .overlay { Image(systemName: "play.circle.fill").font(.title).foregroundStyle(.tint) }
                ProgressView(value: record.fraction).padding(8)
            }
            Text(record.item.title).font(.subheadline.bold()).lineLimit(1)
            Text(record.episodeLabel ?? "Продолжить").font(.caption).foregroundStyle(.secondary).lineLimit(1)
        }
        .frame(width: 150)
    }
}
