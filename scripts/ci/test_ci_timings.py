import unittest

import ci_timings as ci


def at(minute):
    return f"2026-12-01T00:{minute:02}:00Z"


def item(name, start, stop, result="success", **kwargs):
    return dict(name=name, started_at=at(start), completed_at=at(stop), conclusion=result, **kwargs)


def run(number=1, result="success"):
    return dict(id=number, event="pull_request", created_at=at(0), updated_at=at(40),
                conclusion=result, run_attempt=2, jobs=[
        item("classify", 0, 1),
        item("verify-specs", 2, 4, created_at=at(1)),
        item("native-deps-check", 2, 3, steps=[item("Look up verified native archive", 2, 3)]),
        item("native-deps", 3, 3, "skipped"),
        item("macos-build-and-test", 9, 24, created_at=at(5),
             steps=[item("Build app + tests (warnings as errors)", 10, 16),
                    item("Test package targets in isolated processes", 17, 22)]),
        item("macos-build-and-test", 9, 24, created_at=at(29), run_attempt=2),
    ])


class TimingsTests(unittest.TestCase):
    def test_no_rerun_or_cancellation_bias(self):
        data = ci.summarize([run(), run(), run(2, "cancelled")])
        self.assertEqual(data["PR latency"], [40])
        self.assertEqual(data["PR warm"], [40])
        self.assertEqual(data["Canceled after"], [40])
        self.assertEqual(data["After attempt one"], [16])
        self.assertEqual(data["First feedback"], [4])
        self.assertEqual(data["Mac queue"], [4])
        self.assertEqual(data["Mac dependencies"], [4])
        self.assertEqual(data["Mac build"], [6])
        self.assertEqual(data["Mac tests"], [5])

    def test_versions_and_cache_evidence(self):
        cold = run()
        cold["jobs"][3] = item("native-deps", 3, 15, steps=[item("Build native dependencies", 4, 12)])
        self.assertEqual(ci.summarize([cold])["PR cold"], [40])
        self.assertNotEqual(ci.version(cold), ci.version(dict(cold, jobs=cold["jobs"][3:])))
        cold["jobs"][3] = item("native-deps", 3, 4, "failure")
        self.assertEqual(ci.cache(cold["jobs"]), "unknown")

    def test_skipping_the_builder_does_not_change_the_workflow_version(self):
        warm, cold = run(), run()
        for sample in (warm, cold):
            sample["jobs"][2]["steps"].append(item("Wait for a matching main native build", 3, 3, "skipped"))
        cold["jobs"][3] = item("native-deps", 3, 15, steps=[
            item("Restore compiled inputs for validation", 3, 4),
            item("Build native dependencies", 4, 12),
        ])
        self.assertEqual(ci.version(warm), ci.version(cold))
        self.assertNotEqual(ci.version(warm), ci.version(run()))

    def test_nearest_rank_and_median(self):
        self.assertEqual(ci.stats(list(range(1, 21))), (20, 10.5, 19))
        self.assertEqual(ci.stats([2]), (1, 2, 2))


if __name__ == "__main__":
    unittest.main()
