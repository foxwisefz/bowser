import unittest
import json
from pathlib import Path
from report import evaluate

class GateTests(unittest.TestCase):
    budgets = {'load': dict(min_samples=3, max_p95=100, noise_floor=5)}
    def rows(self, values): return [dict(metric='load', value=v) for v in values]
    def test_missing_and_short_workloads_fail(self):
        for values in ([], [1, 2]):
            self.assertTrue(evaluate(self.rows(values), self.budgets)[1])
    def test_absolute_budget_and_nearest_rank(self):
        metrics, failures = evaluate(self.rows([1, 2, 101]), self.budgets)
        self.assertEqual(metrics['load']['p50'], 2)
        self.assertEqual(metrics['load']['p95'], 101)
        self.assertTrue(failures)
    def test_failure_preserves_sample_order_without_dropping_outlier(self):
        metrics, failures = evaluate(self.rows([1300, 196, 180, 210, 190]), self.budgets)
        self.assertEqual(metrics['load']['p95'], 1300)
        self.assertIn('1300.00, 196.00, 180.00, 210.00, 190.00', failures[0])
    def test_first_use_is_required_and_gated_independently(self):
        configured = json.loads(Path(__file__).with_name('budgets.json').read_text())
        names = ('fresh_profile_first_content_ms', 'cold_navigation_first_content_ms',
                 'native_toolbar_first_adopt_ms', 'native_toolbar_adopt_ms', 'native_toolbar_upgrade_ms')
        budgets = {name: configured[name] for name in names}
        rows = [dict(metric=name, value=budget['max_p95'] / 2)
                for name, budget in budgets.items() for _ in range(budget['min_samples'])]
        self.assertFalse(evaluate(rows, budgets)[1])
        for name in names:
            with self.subTest(metric=name):
                absent = [row for row in rows if row['metric'] != name]
                self.assertTrue(evaluate(absent, budgets)[1])
                slow = [dict(row, value=budgets[name]['max_p95'] + 1)
                        if row['metric'] == name else row for row in rows]
                failures = evaluate(slow, budgets)[1]
                self.assertEqual(len(failures), 1)
                self.assertTrue(failures[0].startswith(name + ':'))

    def test_thirty_samples_keep_maximum_and_gate_repeated_slowdowns(self):
        budget = {'load': dict(min_samples=30, max_p95=16.67, noise_floor=2)}
        metrics, failures = evaluate(self.rows([10] * 29 + [20]), budget)
        self.assertFalse(failures)
        self.assertEqual(metrics['load']['p95'], 10)
        self.assertEqual(metrics['load']['max'], 20)
        self.assertEqual(metrics['load']['samples'], 30)
        self.assertTrue(evaluate(self.rows([10] * 28 + [20, 21]), budget)[1])
        self.assertTrue(evaluate(self.rows([10] * 29), budget)[1])

    def test_navigation_requires_full_series_and_gates_relative_and_absolute_tails(self):
        configured = json.loads(Path(__file__).with_name('budgets.json').read_text())
        for name, cap in [('cold_navigation_first_content_ms', 750), ('cached_tab_first_content_ms', 500)]:
            with self.subTest(metric=name):
                def measure(values, reference=None):
                    rows = [dict(metric=name, value=value) for value in values]
                    return evaluate(rows, {name: configured[name]}, reference)

                baseline = {name: {'p95': 100}}
                self.assertTrue(measure([100] * 29, baseline)[1])
                metrics, failures = measure([180] + [100] * 29, baseline)
                self.assertFalse(failures)
                self.assertEqual(metrics[name]['max'], 180)
                self.assertEqual(metrics[name]['p95'], 100)
                self.assertEqual(metrics[name]['limit'], 125)
                self.assertTrue(measure([180, 126] + [100] * 28, baseline)[1])
                self.assertFalse(measure([cap] * 30)[1])
                self.assertTrue(measure([cap + 1] * 2 + [100] * 28)[1])

    def test_relative_regression_with_noise_floor(self):
        baseline = {'load': {'p95': 20}}
        self.assertFalse(evaluate(self.rows([23]*3), self.budgets, baseline)[1])
        self.assertTrue(evaluate(self.rows([26]*3), self.budgets, baseline)[1])
    def test_invalid_samples_fail_closed(self):
        for value in (float('nan'), float('inf'), -1, True, '3'):
            with self.assertRaises(ValueError): evaluate(self.rows([value]), self.budgets)
    def test_unknown_metric_fails(self):
        with self.assertRaises(ValueError): evaluate([dict(metric='typo', value=1)], self.budgets)
    def test_complete_run_passes(self):
        self.assertFalse(evaluate(self.rows([1, 2, 3]), self.budgets)[1])

if __name__ == '__main__': unittest.main()
