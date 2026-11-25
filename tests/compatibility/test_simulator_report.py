import importlib.util
import json
from pathlib import Path
import tempfile
import unittest


SCRIPT = Path(__file__).resolve().parents[2] / "scripts" / "simulator-report.py"
SPEC = importlib.util.spec_from_file_location("simulator_report", SCRIPT)
REPORT = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(REPORT)


def case(name, status, suite="PluginScenarioTests"):
    return {"nodeType": "Test Case", "nodeIdentifier": f"{suite}/{name}()",
            "result": status, "duration": "0.1s"}


class SimulatorReportTests(unittest.TestCase):
    def test_class_pass_requires_all_its_expected_cases(self):
        name1, name2 = REPORT.SCENARIOS["Video selection and episodes"]
        tree = {"testNodes": [{"nodeType": "Test Plan", "children": [case(name1, "Passed")]}]}
        scenarios = REPORT.scenario_results(REPORT.xctest_cases(tree))
        self.assertEqual(scenarios["Video selection and episodes"]["status"], "INCOMPLETE")
        tree["testNodes"][0]["children"].append(case(name2, "Passed"))
        scenarios = REPORT.scenario_results(REPORT.xctest_cases(tree))
        self.assertEqual(scenarios["Video selection and episodes"]["status"], "PASS (fixture)")
        self.assertEqual(scenarios["Catalog results and back navigation"]["status"], "NOT OBSERVED")
        self.assertNotIn("Live IPTV", scenarios)

    def test_failure_is_not_erased_by_another_attempt(self):
        method = REPORT.SCENARIOS["Catalog results and back navigation"][0]
        data = {"testNodes": [case(method, "Passed"), case(method, "Failed")]}
        scenarios = REPORT.scenario_results(REPORT.xctest_cases(data))
        self.assertEqual(scenarios["Catalog results and back navigation"]["status"], "FAILED")

    def test_build_failure_still_emits_a_downloadable_report(self):
        with tempfile.TemporaryDirectory() as tmp:
            out = Path(tmp)
            (out / "xctest-tests.json").write_text("[truncated", encoding="utf-8")
            REPORT.write_report(out, "a" * 40, "123", "2", "failure")
            evidence = json.loads((out / "report.json").read_text(encoding="utf-8"))
            self.assertEqual(evidence["xctest_step"], "failure")
            self.assertEqual(evidence["run_id"], "123")
            self.assertEqual(evidence["attempt"], "2")
            self.assertTrue(all(item["status"] == "NOT OBSERVED" for item in evidence["scenarios"].values()))
            self.assertIn("no app was installed", (out / "REPORT.md").read_text(encoding="utf-8"))
