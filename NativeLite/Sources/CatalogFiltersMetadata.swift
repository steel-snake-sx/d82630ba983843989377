import Foundation

struct CatalogClassification: Codable, Equatable, Sendable {
    // A malformed optional provider field must not discard an otherwise usable catalog response.
    struct Field<Value: Decodable>: Decodable {
        let value: Value?

        init(from decoder: Decoder) { value = try? Value(from: decoder) }
    }

    struct Country: Codable, Hashable, Sendable {
        let code: String

        init?(_ raw: String) {
            let code = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            guard Self.validCodes.contains(code) else { return nil }
            self.code = code
        }

        var title: String { Locale(identifier: "ru").localizedString(forRegionCode: code) ?? code }

        private static let validCodes = Set(Locale.Region.isoRegions.map(\.identifier)
            .filter { $0.utf8.count == 2 && $0.utf8.allSatisfy { (65...90).contains($0) } })
            .subtracting(["ZZ"])
    }

    struct AgeRating: Codable, Hashable, Sendable {
        enum System: String, Codable, Sendable {
            case mal = "MAL"
            case aniLibria = "AniLibria"
        }

        let system: System
        let code: String

        var title: String { "\(code) (\(system.rawValue))" }

        static func shikimori(_ raw: String?) -> Self? {
            let code: String? = switch raw {
            case "g": "G"
            case "pg": "PG"
            case "pg_13": "PG-13"
            case "r": "R"
            case "r_plus": "R+"
            case "rx": "Rx"
            default: nil
            }
            return code.map { Self(system: .mal, code: $0) }
        }

        static func aniLibria(_ label: String?) -> Self? {
            guard let label, label.range(of: #"\A(?:0|[1-9][0-9]?)\+\z"#, options: .regularExpression) != nil else { return nil }
            return Self(system: .aniLibria, code: label)
        }
    }

    enum ReleaseStatus: String, CaseIterable, Codable, Sendable {
        case announced = "anons"
        case ongoing
        case released
        case aniLibriaOngoing

        var title: String {
            switch self {
            case .announced: return "Анонсировано"
            case .ongoing: return "Выходит"
            case .released: return "Вышло"
            case .aniLibriaOngoing: return "Выходит (AniLibria)"
            }
        }

        static func shikimori(_ raw: String?) -> Self? {
            guard let raw, let status = Self(rawValue: raw), status != .aniLibriaOngoing else { return nil }
            return status
        }
    }

    let countries: [Country]
    let ageRatings: [AgeRating]
    let shikimoriStatus: ReleaseStatus?
    let aniLibriaOngoing: Bool?

    var releaseStatus: ReleaseStatus? {
        shikimoriStatus ?? (aniLibriaOngoing == true ? .aniLibriaOngoing : nil)
    }

    init?(countries: [Country] = [], ageRatings: [AgeRating] = [],
          shikimoriStatus: ReleaseStatus? = nil, aniLibriaOngoing: Bool? = nil) {
        guard !countries.isEmpty || !ageRatings.isEmpty || shikimoriStatus != nil || aniLibriaOngoing != nil else { return nil }
        var seen = Set<Country>()
        self.countries = countries.filter { seen.insert($0).inserted }
        self.ageRatings = ageRatings
        self.shikimoriStatus = shikimoriStatus
        self.aniLibriaOngoing = aniLibriaOngoing
    }

    func merging(_ newer: Self) -> Self? {
        let updatedSystems = Set(newer.ageRatings.map(\.system))
        return Self(countries: countries + newer.countries,
                    ageRatings: ageRatings.filter { !updatedSystems.contains($0.system) } + newer.ageRatings,
                    shikimoriStatus: newer.shikimoriStatus ?? shikimoriStatus,
                    aniLibriaOngoing: newer.aniLibriaOngoing ?? aniLibriaOngoing)
    }
}
