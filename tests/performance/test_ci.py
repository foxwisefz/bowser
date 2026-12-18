import json
from pathlib import Path
import unittest
from unittest.mock import patch

from baseline import reference_metrics
from ci_reference import base_revision
from confirm import confirmed_regressions, relative_failures
from report import evaluate
from run import swift_workloads
from workloads import GROUPS, groups_for, select


class WorkflowTests(unittest.TestCase):
    def test_nightly_uses_first_parent(self):
        sha = '1' * 40
        self.assertEqual(base_revision('schedule', {}, lambda: sha), sha)

    def test_every_metric_has_one_confirmation_group(self):
        budgets = json.loads(Path(__file__).with_name('budgets.json').read_text())
        self.assertCountEqual([name for names in GROUPS.values() for name in names], list(budgets))
        groups = groups_for({'startup_backend_ready_ms', 'backend_upgrade_pause_ms'})
        self.assertEqual(groups, ['backend'])
        self.assertEqual(set(select(budgets, groups)), set(GROUPS['backend']))
        with self.assertRaises(ValueError):
            groups_for({'startup_backend_ready_ms', 'unexpected'})

    def test_prepared_navigation_skips_compilers_and_toolbar(self):
        import tempfile
        with tempfile.TemporaryDirectory() as directory, patch('run.command') as launch, \
                patch.dict('os.environ', BOWSER_PERF_PREPARED='1'):
            root = Path(directory)
            swift_workloads(root, root, root, root / 'samples', groups_for({'cached_tab_first_content_ms'}), True)
            launch.assert_called_once()
            args, _, env = launch.call_args.args
            self.assertEqual(args[:4], ['xcrun', 'xctest', '-XCTest',
                                        'BowserTests.BrowserPerformanceTests/testNavigationCacheAndDeferredActivation'])
            self.assertNotIn('BOWSER_PERF_TOOLBAR_A', env)

    def test_relative_median_and_absolute_tail_are_independent(self):
        budgets = {'startup': dict(min_samples=7, noise_floor=5, max_p95=100, relative_stat='p50')}
        previous = dict(environment={}, measurement_failures=[], metrics={'startup': dict(samples=7, p95=90)})
        with self.assertRaisesRegex(ValueError, 'p50'):
            reference_metrics(previous, {}, budgets)
        previous['metrics']['startup']['p50'] = 20
        baseline = reference_metrics(previous, {}, budgets)

        def check(typical, slow):
            rows = [dict(metric='startup', value=x) for x in [typical]*6 + [slow]]
            metrics, failures = evaluate(rows, budgets, baseline)
            return dict(metrics=metrics, failures=failures, measurement_failures=[],
                        baseline='Compared with reference base')

        with patch('confirm.BUDGETS', budgets):
            self.assertFalse(relative_failures(check(20, 99)))
            failed = relative_failures(check(26, 90))
            self.assertEqual(failed, {'startup'})
            self.assertEqual(confirmed_regressions(failed, check(28, 80)['metrics']), failed)
            with self.assertRaisesRegex(ValueError, 'absolute'):
                relative_failures(check(20, 101))
