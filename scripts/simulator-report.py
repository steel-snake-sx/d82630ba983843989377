#!/usr/bin/env python3
"""Write an evidence index for the public iPhone simulator lab (no device data)."""
from __future__ import annotations

import argparse
import json
from pathlib import Path
import re


# Only runtime/UI assertions are a simulator pass. In particular an IPTV
# rejection check is not a passing live channel workflow.
SCENARIOS = {
    "Plugin lifecycle": ("testManagedFixtureInstallsRegistersActivatesAndCleansUpInRealWebKit",),
    "Video selection and episodes": ("testRealPluginDOMClickOpensNativePlayer",
                                     "testPluginEpisodeQueueContinuesFromDirectToDeferredStream"),
    "Radio selection, switching and stop": ("testLoadsCatalogFallbackAndResolvesOnlySuccessfulStationPlaylist",
                                            "testSlowSelectionCannotReplaceLatestStationOrRestartAfterStop",
                                            "testRadioPlayerAdvancesBothSelectedTracksAndStops"),
    "Settings and callback persistence": ("testUnmodifiedHeadFilterLegacyRegistrationInRealWebKit",
                                          "testLegacySettingsInRealWebKit"),
    "Catalog results and back navigation": ("testCatalogOpensSelectedSectionRendersResultsAndReturns",),
    "Structured card metadata": ("testManagedMetadataProviderInRealWebKit",),
    "Mock account session and logout": ("testMockAccountSessionPersistsAcrossReloadAndLogoutClearsIt",),
    "Web theme on/off (computed style)": ("testThemeControlChangesActualComputedStyleAndRestoresDefault",),
}
LIMITS = {
    "Live IPTV": "No verified native channel adapter; the JS preflight only checks rejection of an unsupported route.",
    "Provider accounts and sync": "Mock WebKit state only; no real login, remote read/write, or sync.",
    "Platform features, games and sockets": "No functional result from this run.",
    "Third-party catalog": "Fixtures are not certification of untested third-party scripts or live endpoints.",
    "Physical iPhone": "Simulator only; no phone was used and no app was installed on a phone.",
}


def read_json(path: Path) -> dict:
    try:
        value = json.loads(path.read_text(encoding="utf-8"))
        return value if isinstance(value, dict) else {}
    except (FileNotFoundError, UnicodeError, json.JSONDecodeError):
        return {}


def xctest_cases(data: dict) -> dict[str, list[dict]]:
    cases: dict[str, list[dict]] = {}

    def visit(node: dict) -> None:
        if node.get("nodeType") == "Test Case":
            identifier = node.get("nodeIdentifier") or node.get("name") or ""
            method = identifier.rsplit("/", 1)[-1].removesuffix("()")
            if re.fullmatch(r"test[A-Za-z0-9_]+", method):
                cases.setdefault(method, []).append({
                    "identifier": identifier, "result": node.get("result", "Unknown"),
                    "duration": node.get("duration"),
                })
        for child in node.get("children", []):
            visit(child)

    for root in data.get("testNodes", []):
        visit(root)
    return cases


def scenario_results(cases: dict) -> dict:
    result = {}
    for label, methods in SCENARIOS.items():
        observations = {name: cases.get(name, []) for name in methods}
        seen = [case["result"] for values in observations.values() for case in values]
        counts = {name: len(values) for name, values in observations.items()}
        if "Failed" in seen:
            status = "FAILED"
        elif all(count == 1 for count in counts.values()) and all(value == "Passed" for value in seen):
            status = "PASS (fixture)"
        elif not seen:
            status = "NOT OBSERVED"
        else:
            status = "INCOMPLETE"
        result[label] = {"status": status, "tests": observations}
    return result


def write_report(out: Path, commit: str, run_id: str, attempt: str, outcome: str) -> None:
    out.mkdir(parents=True, exist_ok=True)
    simulator = read_json(out / "simulator.json")
    summary = read_json(out / "xctest-summary.json")
    cases = xctest_cases(read_json(out / "xctest-tests.json"))
    report = {
        "schema": 1, "commit": commit, "run_id": run_id, "attempt": attempt, "xctest_step": outcome,
        "simulator": simulator, "counts": {key: summary.get(key) for key in
                                         ("totalTestCount", "passedTests", "failedTests", "skippedTests")},
        "scenarios": scenario_results(cases), "limits": LIMITS,
    }
    (out / "report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")
    lines = [
        "# iLampa iPhone simulator report", "",
        f"- Commit: `{commit}`", f"- GitHub Actions: `{run_id}`, attempt `{attempt}`",
        f"- Simulator: {simulator.get('name', 'not booted / unknown')} ({simulator.get('runtime', 'unknown OS')})",
        f"- Requested model: {simulator.get('preferred', 'not recorded')}",
        f"- XCTest step: **{outcome}**",
        f"- Totals: {', '.join(f'{key}={value}' for key, value in report['counts'].items())}",
        "", "| Scenario | Evidence |", "|---|---|",
    ]
    for label, observation in report["scenarios"].items():
        lines.append(f"| {label} | {observation['status']} |")
    lines += ["", "## Limits", ""]
    lines.extend(f"- **{label}:** {limit}" for label, limit in LIMITS.items())
    lines += ["", "## Files", "",
              "- `plugin-steps.log`: timed step markers from synthetic fixtures.",
              "- `xctest-summary.json` / `xctest-tests.json`: counts, failures, individual cases and durations, if available.",
              "- `ios-lab-tests.xcresult.zip`: full XCTest evidence, including UI steps and failure attachments, if available.",
              "- A missing result bundle is not a pass; see the workflow job log for boot/build failures.", ""]
    (out / "REPORT.md").write_text("\n".join(lines), encoding="utf-8")


if __name__ == "__main__":
    cli = argparse.ArgumentParser(description=__doc__)
    cli.add_argument("--output", type=Path, required=True)
    cli.add_argument("--commit", required=True)
    cli.add_argument("--run-id", required=True)
    cli.add_argument("--attempt", required=True)
    cli.add_argument("--outcome", required=True)
    args = cli.parse_args()
    write_report(args.output, args.commit, args.run_id, args.attempt, args.outcome)
