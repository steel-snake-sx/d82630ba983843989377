import Foundation
import CryptoKit

/// Exercises reviewable bundled fixtures. Public catalog membership or network
/// access is never consent to download and run a remote script in Plugin Lab.
@MainActor
final class PluginTestRunner {

    /// Runs the diagnostic lifecycle for a single plugin, capturing technical evidence and recovering from faults.
    func runDiagnostic(
        item: PluginLabItem,
        runtimeProbe: PluginRuntimeProbe,
        onStageChanged: @escaping (PluginLabTestStage, String) -> Void
    ) async -> (item: PluginLabItem, evidence: PluginDiagnosticEvidence?)? {
        guard !Task.isCancelled else { return nil }
        var updatedItem = item
        guard let resource = PluginLabDiscovery.bundledFixtureName(for: item.url) else {
            updatedItem.stage = .skipped
            updatedItem.status = .untested
            updatedItem.confidence = .low
            updatedItem.primaryRootCause = .unverifiedTestLimitation
            updatedItem.failureSummary = "Лаборатория автоматически запускает только встроенные тестовые скрипты."
            updatedItem.testedAt = nil
            return (updatedItem, nil)
        }
        updatedItem.testedAt = Date()
        var timeline: [PluginLabTimelineEvent] = []
        var nativeErrors: [String] = []

        func logEvent(_ level: String, _ category: String, _ message: String, _ metadata: [String: String]? = nil) {
            let evt = PluginLabTimelineEvent(
                stage: updatedItem.stage.rawValue,
                category: category,
                message: PluginDiagnosticsRecorder.redactSensitiveData(message),
                level: level,
                metadata: metadata?.mapValues { PluginDiagnosticsRecorder.redactSensitiveData($0) }
            )
            timeline.append(evt)
        }

        // MARK: - Step 1-4: Fixture & validation
        onStageChanged(.downloading, "Чтение встроенного скрипта...")
        updatedItem.stage = .downloading
        logEvent("INFO", "[Lifecycle]", "Starting diagnostic lifecycle for \(item.name) (\(item.url))")

        let downloadStart = Date()
        let path = Bundle.main.path(forResource: resource, ofType: "js", inDirectory: "plugins")
            ?? Bundle.main.path(forResource: resource, ofType: "js")
        guard let path, let code = try? String(contentsOfFile: path, encoding: .utf8), !code.isEmpty else {
            let message = "Встроенный тестовый скрипт отсутствует в сборке."
            updatedItem.status = .blocked
            updatedItem.confidence = .high
            updatedItem.primaryRootCause = .unverifiedTestLimitation
            updatedItem.failureSummary = message
            updatedItem.stage = .failed
            logEvent("ERROR", "[Fixture]", message)

            let evidence = PluginDiagnosticEvidence(
                item: updatedItem,
                timeline: timeline,
                jsErrors: [],
                nativeErrors: [message],
                uiComponents: [],
                apiCoverage: [],
                bridgeEvents: [],
                networkErrors: [],
                screenshotData: nil
            )
            return (updatedItem, evidence)
        }
        updatedItem.downloadDurationMs = Date().timeIntervalSince(downloadStart) * 1000.0

        // Record content metadata & hash
        let sha = SHA256.hash(data: Data(code.utf8)).map { String(format: "%02x", $0) }.joined()
        updatedItem.sha256 = sha
        updatedItem.byteCount = code.utf8.count
        logEvent("SUCCESS", "[Validation]", "Script retrieved (\(code.utf8.count) bytes, SHA-256: \(sha.prefix(12))...)")

        // MARK: - Step 5: Static Analysis
        onStageChanged(.staticAnalysis, "Статический анализ API...")
        updatedItem.stage = .staticAnalysis

        var detectedAPIs: [String] = []
        let apiPatterns = [
            "Lampa.Plugins", "Lampa.Component", "Lampa.Sources", "Lampa.SettingsApi",
            "Lampa.Listener", "Lampa.Storage", "Lampa.Platform", "Lampa.Activity",
            "Lampa.Reguest", "Lampa.Request", "Lampa.Template", "Lampa.Lang",
            "Lampa.Select", "Lampa.Modal", "Lampa.Noty"
        ]
        for api in apiPatterns {
            if code.contains(api) { detectedAPIs.append(api) }
        }
        if code.contains("$(") || code.contains("jQuery") { detectedAPIs.append("jQuery") }
        if code.contains("document.") { detectedAPIs.append("DOM") }
        updatedItem.detectedAPIs = detectedAPIs
        logEvent("INFO", "[StaticAnalysis]", "Detected APIs: \(detectedAPIs.joined(separator: ", "))")

        // MARK: - Step 6-10: Runtime Activation & Probe Execution
        onStageChanged(.runtimeInit, "Подготовка изолированного рантайма...")
        updatedItem.stage = .runtimeInit

        var runtimeReady = false
        do {
            try await runtimeProbe.prepareRuntime()
            runtimeReady = true
            logEvent("SUCCESS", "[RuntimeInit]", "Isolated test runtime initialized")
        } catch {
            logEvent("ERROR", "[RuntimeInit]", "Failed to initialize runtime: \(error.localizedDescription)")
            nativeErrors.append("Runtime init failed: \(error.localizedDescription)")
        }
        guard !Task.isCancelled else { return nil }

        var rawReport = PluginProbeRawReport()
        var probeBlocked = !runtimeReady
        if runtimeReady {
            onStageChanged(.activating, "Выполнение скрипта плагина...")
            updatedItem.stage = .activating
            do {
                rawReport = try await runtimeProbe.evaluatePlugin(script: code, url: item.url)
                logEvent("INFO", "[Activation]", "Fixture evaluated in test WebKit")
            } catch {
                logEvent("ERROR", "[Activation]", "Plugin probe failed: \(error.localizedDescription)")
                // Script exceptions are returned in the report. Native WebKit failures
                // do not prove that the script itself is broken.
                probeBlocked = true
                nativeErrors.append("Probe limitation: \(error.localizedDescription)")
            }
        }
        guard !Task.isCancelled else { return nil }

        // MARK: - Step 11-13: UI & Action Probing
        onStageChanged(.probingUI, "Анализ интерфейса и нативных действий...")
        updatedItem.stage = .probingUI

        let (uiComponents, uiFailures, uiSummaries) = PluginUIProbe.analyze(
            rawReport: rawReport,
            pluginUrl: item.url,
            pluginName: item.name
        )

        for comp in uiComponents {
            logEvent("INFO", "[UIProbe]", "Component «\(comp.name)»: \(comp.nativeActionStatus)")
        }

        // MARK: - Step 14: Settings Probing
        if !rawReport.registeredSettings.isEmpty {
            onStageChanged(.probingSettings, "Проверка настроек...")
            updatedItem.stage = .probingSettings
            for s in rawReport.registeredSettings {
                logEvent("INFO", "[SettingsProbe]", "Setting param: \(s.name) (\(s.type)), default=\(s.defaultValue)")
            }
        }

        // MARK: - Step 15: Source & Resolver Probing
        if !rawReport.registeredSources.isEmpty {
            onStageChanged(.probingResolvers, "Проверка источников и резолверов...")
            updatedItem.stage = .probingResolvers
            for src in rawReport.registeredSources {
                logEvent("INFO", "[SourceProbe]", "Source provider: \(src.name) (operational=\(src.isOperational))")
            }
        }

        // MARK: - Step 16-17: Visual Snapshot & Cleanup
        onStageChanged(.cleanup, "Очистка рантайма...")
        updatedItem.stage = .cleanup

        // Snapshots may contain credentials/account data. Do not export them without redaction.
        let screenshotData: Data? = nil
        let observedNativeEvents = runtimeProbe.drainCollectedEvents()
        runtimeProbe.teardown()
        timeline.append(contentsOf: observedNativeEvents)
        logEvent("INFO", "[Cleanup]", "Test WebKit runtime disposed")

        // MARK: - Step 18: Verdict Analysis & Evidence Persistence
        let analysis = PluginCapabilityAnalyzer.analyze(
            item: updatedItem,
            rawReport: rawReport,
            uiComponents: uiComponents,
            uiFailures: uiFailures,
            uiSummaries: uiSummaries,
            downloadError: nil
        )

        updatedItem.status = probeBlocked ? .blocked : analysis.status
        updatedItem.confidence = probeBlocked ? .high : analysis.confidence
        updatedItem.primaryRootCause = probeBlocked ? .unverifiedTestLimitation : analysis.primaryRootCause
        updatedItem.failureSummary = probeBlocked ? "Не удалось проверить выполнение в диагностическом WebKit." : analysis.failureSummary
        updatedItem.stage = .completed

        onStageChanged(.completed, "Готово: \(updatedItem.status.displayName)")
        logEvent("INFO", "[Verdict]", "Final status: \(updatedItem.status.rawValue), Confidence: \(updatedItem.confidence.rawValue)")

        // Package evidence
        let evidence = PluginDiagnosticEvidence(
            item: updatedItem,
            timeline: timeline,
            jsErrors: rawReport.jsErrors,
            nativeErrors: nativeErrors,
            uiComponents: uiComponents,
            apiCoverage: analysis.apiCoverage,
            bridgeEvents: rawReport.events,
            // An observed request is not automatically a failed request.
            networkErrors: [],
            screenshotData: screenshotData
        )
        return (updatedItem, evidence)
    }
}
