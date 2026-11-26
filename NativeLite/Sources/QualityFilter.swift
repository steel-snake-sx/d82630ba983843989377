import Foundation
import SwiftUI

/// User-facing display resolution options persisted across app launches.
/// This strictly controls which resolution variants are listed in the UI
/// without restricting the video player's own playback engine.
struct DisplayQualitySettings: Codable, Equatable, Sendable {
    static let storageKey = "display-quality-filter-v1"
    static let availableResolutions: [Int] = [2160, 1440, 1080, 720, 480, 360, 240]

    var showAll: Bool = true
    var selectedHeights: [Int] = [1080, 720]
    var includeNearestLower: Bool = true

    static func load(from defaults: UserDefaults = .standard) -> DisplayQualitySettings {
        guard let data = defaults.data(forKey: storageKey),
              let decoded = try? JSONDecoder().decode(DisplayQualitySettings.self, from: data) else {
            return DisplayQualitySettings()
        }
        return decoded
    }

    func save(to defaults: UserDefaults = .standard) {
        if let data = try? JSONEncoder().encode(self) {
            defaults.set(data, forKey: Self.storageKey)
        }
    }

    mutating func toggleResolution(_ height: Int) {
        showAll = false
        if let idx = selectedHeights.firstIndex(of: height) {
            selectedHeights.remove(at: idx)
        } else {
            selectedHeights.append(height)
            selectedHeights.sort(by: >)
        }
    }
}

/// Parses quality labels across all sources, deduplicates identical streams,
/// and applies `DisplayQualitySettings` per (source, voice) group.
enum DisplayQualityFilter {
    /// Extracts numeric vertical pixel height when a stream represents a fixed resolution.
    /// Returns `nil` for adaptive master playlists (`"HLS"`, `"Auto"`, unspecified).
    static func height(from label: String?) -> Int? {
        guard let raw = label?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        let lower = raw.lowercased()
        if lower.contains("4k") || lower.contains("uhd") || lower.contains("2160") { return 2160 }
        if lower.contains("2k") || lower.contains("qhd") || lower.contains("1440") { return 1440 }
        if lower.contains("fullhd") || lower.contains("fhd") || lower.contains("1080") { return 1080 }
        if lower.contains("720") || lower == "hd" { return 720 }
        if lower.contains("480") || lower == "sd" { return 480 }
        if lower.contains("360") { return 360 }
        if lower.contains("240") { return 240 }
        if let regex = try? NSRegularExpression(pattern: #"\b(\d{3,4})p\b"#),
           let match = regex.firstMatch(in: lower, range: NSRange(lower.startIndex..., in: lower)),
           let r = Range(match.range(at: 1), in: lower),
           let n = Int(lower[r]), (144...4320).contains(n) {
            return n
        }
        return nil
    }

    /// Removes duplicate streams (same normalized source, voice, resolution/quality, and canonical URL).
    static func deduplicate<Element>(
        _ items: [Element],
        source: (Element) -> String,
        voice: (Element) -> String?,
        quality: (Element) -> String?,
        url: (Element) -> String
    ) -> [Element] {
        var seen = Set<String>()
        return items.filter { item in
            let s = source(item).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let v = (voice(item) ?? "").trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            let q = renditionKey(quality(item) ?? "")
            let canonicalURL = url(item).trimmingCharacters(in: .whitespacesAndNewlines)
            let key = "\(s)|\(v)|\(q)|\(canonicalURL)"
            return seen.insert(key).inserted
        }
    }

    /// Normalize plain resolution aliases, never named encodes (Ultra, HDR).
    static func renditionKey(_ quality: String) -> String {
        let label = quality.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let isPlainResolution = label.range(of: #"^(?:\d{3,4}p?|4k|2k|uhd|qhd|fhd|fullhd|hd|sd)$"#,
                                            options: .regularExpression) != nil
        return isPlainResolution ? (height(from: label).map(String.init) ?? label) : label
    }

    private struct BucketKey: Hashable {
        let source: String
        let voice: String
    }

    /// Applies user's resolution filter and optional nearest-lower-quality fallback per (source, voice) bucket.
    static func apply<Element>(
        _ items: [Element],
        settings: DisplayQualitySettings,
        source: (Element) -> String,
        voice: (Element) -> String?,
        quality: (Element) -> String?,
        url: (Element) -> String
    ) -> [Element] {
        let deduped = deduplicate(items, source: source, voice: voice, quality: quality, url: url)
        guard !settings.showAll else { return deduped }

        let targetSet = Set(settings.selectedHeights)
        guard !targetSet.isEmpty else { return deduped }
        let minSelected = targetSet.min() ?? 0

        var bucketOrder: [BucketKey] = []
        var buckets: [BucketKey: [Element]] = [:]
        for item in deduped {
            let key = BucketKey(
                source: source(item).lowercased(),
                voice: (voice(item) ?? "").lowercased()
            )
            if buckets[key] == nil { bucketOrder.append(key) }
            buckets[key, default: []].append(item)
        }

        var output: [Element] = []
        for key in bucketOrder {
            guard let group = buckets[key] else { continue }
            var exactMatches: [Element] = []
            var adaptiveItems: [Element] = []
            var fixedCandidates: [(height: Int, item: Element)] = []

            for item in group {
                if let h = height(from: quality(item)) {
                    fixedCandidates.append((h, item))
                    if targetSet.contains(h) {
                        exactMatches.append(item)
                    }
                } else {
                    adaptiveItems.append(item)
                }
            }

            if !exactMatches.isEmpty {
                output.append(contentsOf: exactMatches)
            } else if settings.includeNearestLower {
                let lowerFixed = fixedCandidates
                    .filter { $0.height < minSelected }
                    .sorted { $0.height > $1.height }
                if let bestHeight = lowerFixed.first?.height {
                    output.append(contentsOf: lowerFixed.filter { $0.height == bestHeight }.map(\.item))
                } else {
                    output.append(contentsOf: adaptiveItems)
                }
            } else {
                output.append(contentsOf: adaptiveItems)
            }
        }
        return output
    }
}

/// Settings screen under `СМОТРЕТЬ` -> `Отображаемое качество`.
struct QualitySettingsView: View {
    @AppStorage(DisplayQualitySettings.storageKey) private var rawData = Data()
    @State private var settings = DisplayQualitySettings.load()

    var body: some View {
        Form {
            Section {
                Toggle("Все качества", isOn: Binding(
                    get: { settings.showAll },
                    set: { newValue in
                        settings.showAll = newValue
                        persist()
                    }
                ))
            } footer: {
                Text("Ограничивает только список вариантов на экране произведения. Встроенный видеоплеер продолжает поддерживать любые разрешения.")
            }

            if !settings.showAll {
                Section("Отображаемые разрешения") {
                    ForEach(DisplayQualitySettings.availableResolutions, id: \.self) { height in
                        Button {
                            settings.toggleResolution(height)
                            persist()
                        } label: {
                            HStack {
                                Text("\(height)p")
                                    .foregroundStyle(.primary)
                                Spacer()
                                if settings.selectedHeights.contains(height) {
                                    Image(systemName: "checkmark")
                                        .foregroundStyle(.blue)
                                        .fontWeight(.semibold)
                                }
                            }
                        }
                    }
                }

                Section {
                    Toggle("Показывать ближайшее меньшее качество", isOn: Binding(
                        get: { settings.includeNearestLower },
                        set: { newValue in
                            settings.includeNearestLower = newValue
                            persist()
                        }
                    ))
                } footer: {
                    Text("Если ни одно из выбранных разрешений недоступно у озвучки, будет показано максимальное доступное качество ниже выбранного.")
                }
            }
        }
        .navigationTitle("Отображаемое качество")
        .onAppear {
            settings = DisplayQualitySettings.load()
        }
        .onChange(of: rawData) { _, newValue in
            if let decoded = try? JSONDecoder().decode(DisplayQualitySettings.self, from: newValue) {
                settings = decoded
            }
        }
    }

    private func persist() {
        if let encoded = try? JSONEncoder().encode(settings) {
            rawData = encoded
        }
        settings.save()
    }
}
