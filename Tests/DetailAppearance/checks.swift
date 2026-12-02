import Foundation
import CoreGraphics

@main enum DetailAppearanceChecks {
    static func main() {
        checkEpisodeOrder()
        // A three-card viewport preloads one neighbour at each end, including after jumping to a resume episode.
        for (first, expected) in [(0, 0...3), (14, 13...17), (27, 26...29)] {
            let loaded = (0..<30).filter { index in
                let frame = CGRect(x: CGFloat(index - first) * 214, y: 0, width: 200, height: 112)
                return CatalogDetailLayout.shouldLoadEpisodeArtwork(in: frame, railWidth: 628)
            }
            precondition(loaded == Array(expected))
        }
        precondition(!CatalogDetailLayout.shouldLoadEpisodeArtwork(in: .zero, railWidth: 0))
        let tablets = [CGSize(width: 1024, height: 768), CGSize(width: 1180, height: 820),
                       CGSize(width: 1366, height: 1024)]
        for size in tablets {
            precondition(CatalogDetailLayout.usesWideHero(in: size), "Landscape iPads use two hero columns")
            precondition(CatalogDetailLayout.heroHeight(in: size) <= size.height * 0.56,
                         "The artwork must leave the lower screen available to episodes and cast")
            precondition(CatalogDetailLayout.identityTopInset(in: size) <= 76,
                         "The identity must not start halfway down a landscape iPad")
            let railWidth = CatalogDetailLayout.cardWidth(in: size.width) * 5 + 14 * 4 + 20 * 2
            precondition(railWidth <= size.width + 0.5, "Five episode cards must fit a landscape iPad")
            let actionWidth = CatalogDetailLayout.actionsWidth(in: size.width, wide: true)
            precondition(actionWidth >= 180 + 44 * 4 + 12, "Play and four tool targets must fit together")
            precondition(size.width - 40 - 24 - actionWidth >= 260, "The identity needs its own space")
        }
        for size in [CGSize(width: 320, height: 568), CGSize(width: 390, height: 844),
                     CGSize(width: 768, height: 1024), CGSize(width: 1024, height: 1366)] {
            precondition(!CatalogDetailLayout.usesWideHero(in: size), "Portrait uses stacked hero content")
            precondition(CatalogDetailLayout.identityTopInset(in: size) < CatalogDetailLayout.heroHeight(in: size) / 2,
                         "Portrait identity must remain within the artwork")
            precondition(CatalogDetailLayout.cardWidth(in: size.width) <= size.width - 40,
                         "An episode card must fit even on the smallest phone")
            precondition(CatalogDetailLayout.actionsWidth(in: size.width, wide: false) == size.width - 40,
                         "Stacked actions use the available content width")
        }
        for size in [CGSize(width: 667, height: 375), CGSize(width: 844, height: 390)] {
            precondition(CatalogDetailLayout.heroHeight(in: size) < size.height,
                         "A phone in landscape must not get a portrait-height artwork")
            precondition(CatalogDetailLayout.identityTopInset(in: size) <= 76,
                         "A rotated phone must not retain the portrait top gap")
        }
        print("Detail layout checks passed for landscape iPad, portrait, narrow windows and rotated phones.")
    }

    static func checkEpisodeOrder() {
        typealias Rules = LocalCatalogDetailRules
        let source = (1...48).reversed().enumerated().map { index, number in
            Rules.EpisodeKey(index: index, season: 1, number: number, extra: false)
        }
        for descending in [true, false] {
            let ordered = Rules.ordered(source, descending: descending)
            let expected = descending ? Array((1...48).reversed()) : Array(1...48)
            let first = Rules.page(ordered, group: 0)
            let second = Rules.page(ordered, group: 1)
            precondition(first.compactMap(\.number) == Array(expected.prefix(30)))
            precondition(second.compactMap(\.number) == Array(expected.dropFirst(30)))
            precondition(Rules.pageTitle(ordered, group: 0) == (descending ? "48–19" : "1–30"))
            precondition(Rules.pageTitle(ordered, group: 1) == (descending ? "18–1" : "31–48"))
            precondition(ordered.allSatisfy { source[$0.index].number == $0.number })
        }
        let mixed: [Rules.EpisodeKey] = [
            .init(index: 0, season: 1, number: 10, extra: true),
            .init(index: 1, season: 2, number: 1, extra: false),
            .init(index: 2, season: 1, number: 10, extra: false),
            .init(index: 3, season: 1, number: nil, extra: false),
            .init(index: 4, season: 1, number: 2, extra: false)
        ]
        precondition(Rules.ordered(mixed, descending: false).map(\.index) == [4, 2, 1, 3, 0])
        precondition(Rules.ordered(mixed, descending: true).map(\.index) == [1, 2, 4, 3, 0])
    }
}
