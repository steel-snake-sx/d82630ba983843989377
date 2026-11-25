/// IDs of the implementations with dedicated native routes. A filename, host
/// substring, catalog label or component registration alone grants no adapter.
enum PluginAdapterIdentity {
    static let bundledOnlineModURL = "bundled://plugins/online_mod.js"
    static let bundledSomaURL = "bundled://plugins/soma.js"
    private static let onlineModURLs: Set<String> = [
        bundledOnlineModURL,
        "https://nb557.github.io/plugins/online_mod.js",
        "https://bylampa.online/plugins/online.js"
    ]
    private static let somaURLs: Set<String> = [
        bundledSomaURL,
        "https://tsynik.github.io/lampa/soma.js"
    ]

    static func isOnlineMod(_ url: String) -> Bool { onlineModURLs.contains(url) }
    static func isSomaFM(_ url: String) -> Bool { somaURLs.contains(url) }
}
