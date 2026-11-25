import Foundation

/// Describes why two plugin records are considered to be in collision.
enum PluginCollisionReason: Equatable {
    /// Two enabled plugins register the same Lampa component ID (e.g. "online_mod").
    case duplicateComponentId(componentId: String)
    /// A remote URL mirrors a bundled plugin already in the bundle.
    case remoteReplicatesBundled(bundledUrl: String)
}

/// Result of a collision check.
struct PluginCollisionReport: Equatable {
    let winner: LampaPluginRecord
    let loser: LampaPluginRecord
    let reason: PluginCollisionReason
    
    /// Human-readable explanation shown to users.
    var userMessage: String {
        switch reason {
        case .duplicateComponentId(let id):
            return "Two plugins register the same component \"\(id)\". \"\(winner.name)\" takes priority. \"\(loser.name)\" has been disabled to avoid conflicts."
        case .remoteReplicatesBundled:
            return "\"\(winner.name)\" is already built into iLampa. The external copy \"\(loser.name)\" has been disabled."
        }
    }
}

/// Encapsulates the collision-resolution policy for Lampa plugin records.
/// Never executes two implementations registering the same exclusive component ID.
/// Respects explicit user preference for Online Mod (bundled vs community/remote).
enum PluginCollisionPolicy {
    /// Inspect an array of enabled plugins and return any collision reports.
    /// Plugins identified as losers should be disabled by the caller.
    static func resolveCollisions(in plugins: [LampaPluginRecord]) -> [PluginCollisionReport] {
        var reports: [PluginCollisionReport] = []
        let enabled = plugins.filter(\.isEnabled)

        // 1. Online Mod exclusive conflict resolution respecting user preference
        let onlinePlugins = enabled.filter { PluginAdapterIdentity.isOnlineMod($0.urlString) }
        let bundled = onlinePlugins.first { $0.urlString == PluginAdapterIdentity.bundledOnlineModURL }
        let remote = onlinePlugins.first { $0.urlString != PluginAdapterIdentity.bundledOnlineModURL }
        if let winner = (OnlineModPreferenceManager.currentPreference == .remote ? remote : bundled) ?? onlinePlugins.first {
            for loser in onlinePlugins where loser.id != winner.id {
                reports.append(PluginCollisionReport(
                    winner: winner,
                    loser: loser,
                    reason: .duplicateComponentId(componentId: "online_mod")
                ))
            }
        }

        // 2. SomaFM conflict resolution
        let somaPlugins = enabled.filter { PluginAdapterIdentity.isSomaFM($0.urlString) }
        if let bundled = somaPlugins.first(where: { $0.urlString == PluginAdapterIdentity.bundledSomaURL }) {
            for remote in somaPlugins where remote.id != bundled.id {
                reports.append(PluginCollisionReport(
                    winner: bundled,
                    loser: remote,
                    reason: .remoteReplicatesBundled(bundledUrl: PluginAdapterIdentity.bundledSomaURL)
                ))
            }
        }

        // Deduplicate reports by loser
        var seen = Set<String>()
        return reports.filter { seen.insert($0.loser.id.uuidString).inserted }
    }
}

