import Foundation

enum TorrentMetainfo {
    static let limit = 4 * 1024 * 1024

    enum Failure: LocalizedError, Equatable {
        case invalidFile, inaccessible, tooLarge

        var errorDescription: String? {
            switch self {
            case .invalidFile: return "Выбери обычный файл .torrent."
            case .inaccessible: return "Нет доступа к выбранному файлу .torrent."
            case .tooLarge: return "Файл .torrent превышает 4 МиБ."
            }
        }
    }

    static func isLocalTorrent(_ url: URL) -> Bool {
        url.isFileURL && ["", "localhost"].contains(url.host?.lowercased() ?? "")
            && url.pathExtension.lowercased() == "torrent"
    }

    static func magnetURI(_ url: URL) -> String? {
        guard url.absoluteString.utf8.count <= 8192,
              var parts = URLComponents(url: url, resolvingAgainstBaseURL: false),
              parts.scheme?.lowercased() == "magnet", parts.path.isEmpty,
              case .torrent? = try? PlaybackLocation(url.absoluteString),
              let query = parts.percentEncodedQueryItems else { return nil }
        // The app accepts case-insensitive magnet schemes and URNs; the
        // libtorrent parser expects these literals in lowercase. Leave
        // everything else percent-encoded, including private tracker tokens.
        parts.scheme = "magnet"
        parts.fragment = nil
        parts.percentEncodedQueryItems = query.map { item in
            if item.name == "tr", let value = item.value,
               let hash = value.range(of: "%23", options: .caseInsensitive) {
                // Foundation may fold the outer fragment of a non-hierarchical
                // magnet URL into its query. A tracker request never sends a
                // fragment; keep nested %2523 escapes in private tokens.
                return URLQueryItem(name: item.name, value: String(value[..<hash.lowerBound]))
            }
            guard item.name == "xt", let urn = item.value?.removingPercentEncoding?.lowercased(),
                  urn.range(of: #"^(urn:btih:([0-9a-f]{40}|[a-z2-7]{32})|urn:btmh:1220[0-9a-f]{64})$"#,
                            options: .regularExpression) != nil else { return item }
            return URLQueryItem(name: "xt", value: urn)
        }
        return parts.url?.absoluteString
    }

    static func cacheKey(for magnet: String) -> String? {
        let hashes = URLComponents(string: magnet)?.queryItems?
            .filter { $0.name == "xt" }.compactMap { $0.value?.lowercased() }.sorted() ?? []
        return hashes.isEmpty ? nil : PlaybackVariantPreference.digest(hashes.joined(separator: "|"))
    }

    #if NATIVE_TORRENT
    /// Only the system file import supplies a local URL to open. The scope is
    /// held during coordinated reading only, never during torrent playback.
    static func readImported(_ url: URL) throws -> Data {
        guard isLocalTorrent(url) else { throw Failure.invalidFile }
        guard url.startAccessingSecurityScopedResource() else { throw Failure.inaccessible }
        defer { url.stopAccessingSecurityScopedResource() }

        var coordinationError: NSError?
        var result: Result<Data, Error>?
        NSFileCoordinator().coordinate(readingItemAt: url, options: [], error: &coordinationError) { item in
            result = Result { try readRegularFile(item) }
        }
        if coordinationError != nil { throw Failure.inaccessible }
        guard let result else { throw Failure.inaccessible }
        return try result.get()
    }
    #endif

    /// Bounded reader for the coordinated local file, also testable without a
    /// document picker. Read one extra byte to detect growth past the limit.
    static func readRegularFile(_ url: URL) throws -> Data {
        let values = try url.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard values.isRegularFile == true, values.isSymbolicLink == false else { throw Failure.invalidFile }
        guard values.fileSize.map({ $0 <= limit }) != false else { throw Failure.tooLarge }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        var data = Data()
        while let part = try file.read(upToCount: min(64 * 1024, limit - data.count + 1)), !part.isEmpty {
            guard part.count <= limit - data.count else { throw Failure.tooLarge }
            data.append(part)
        }
        guard !data.isEmpty else { throw Failure.invalidFile }
        return data
    }
}
