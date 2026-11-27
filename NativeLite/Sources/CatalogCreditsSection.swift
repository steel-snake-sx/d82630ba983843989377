import SwiftUI

struct CatalogCreditsSection: View {
    let title: String
    let credits: [CatalogCredit]

    @ScaledMetric(relativeTo: .subheadline) private var cardWidth = 96.0

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            UXSectionTitle(title)
            ScrollView(.horizontal) {
                LazyHStack(alignment: .top, spacing: 12) {
                    ForEach(credits) { credit in
                        VStack(alignment: .leading, spacing: 5) {
                            CatalogArtwork(address: credit.portrait, artwork: nil, ratio: 2 / 3)
                                .clipShape(.rect(cornerRadius: 9))
                                .frame(width: 64)
                            Text(credit.name)
                                .font(.subheadline.weight(.semibold))
                                .fixedSize(horizontal: false, vertical: true)
                            if let role = credit.role {
                                Text(role)
                                    .font(.caption)
                                    .foregroundStyle(UXColor.muted)
                                    .fixedSize(horizontal: false, vertical: true)
                            }
                        }
                        .frame(width: min(cardWidth, 200), alignment: .leading)
                        .accessibilityElement(children: .combine)
                    }
                }
            }
            .scrollIndicators(.hidden)
        }
    }
}
