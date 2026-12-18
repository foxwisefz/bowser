import unittest
from compare_safari import assess_batches
from compare_report import EXPECTED, summarize, gate, assess, navigation_phases

class ComparisonTests(unittest.TestCase):
    def runs(self):
        return [dict(browser=browser, rendering=dict(focused=True), fixture=[1000,650], viewport=[1000,650], visibility='visible', scrollTop=3840,
                     devicePixelRatio=2, client=[983,650], samples=[dict(metric=name,value=value) for name,count in EXPECTED.items() for _ in range(count)])
                for browser,value in [('bowser',10),('safari',5)]]
    def test_base_never_masks_safari_failure(self):
        candidate, safari = self.runs()
        base = dict(candidate, browser='base')
        budgets = {name: dict(max_ratio=1, noise_floor=0) for name in EXPECTED}
        result, reference = assess_batches([candidate, safari, base], 1, budgets, [], True)
        self.assertEqual(reference['status'], 'FAIL')
        self.assertEqual(result['status'], 'FAIL')
        self.assertEqual(result['comparison'], reference['comparison'])
        base['rendering'] = dict(focused=False)
        result, reference = assess_batches([candidate, safari, base], 1, budgets, [], True)
        self.assertEqual(reference['status'], 'INCOMPLETE')
        self.assertEqual(result['status'], 'INCOMPLETE')

    def test_unfocused_or_unverified_pages_cannot_pass(self):
        for browser in (0, 1):
            for evidence in ({}, dict(focused=False)):
                runs = self.runs()
                runs[browser]['rendering'] = evidence
                self.assertEqual(assess(runs, 1, {})['status'], 'INCOMPLETE')
                with self.assertRaisesRegex(ValueError, 'focus'):
                    summarize(runs, 1)

    def test_phase_durations_are_paired_before_taking_medians(self):
        runs = []
        for start, built in [(1, 9), (5, 6), (7, 9)]:
            run = self.runs()[0]
            run['timing'] = dict(responseEnd=1, scriptStart=start, rowsBuilt=built,
                                 layoutReady=9, domContentLoadedEventEnd=10)
            runs.append(run)
        phases = navigation_phases([*runs, dict(runs[0], warmup=True), dict(runs[0], error='failed')])
        self.assertEqual(phases['Build rows']['bowser'], 2)
        self.assertEqual(phases['Reach second frame']['bowser'], 0)
        self.assertEqual(navigation_phases(self.runs()), {})

    def test_complete_over_budget_is_failure_not_incomplete(self):
        budgets = {name: dict(max_ratio=1.25, noise_floor=0) for name in EXPECTED}
        report = assess(self.runs(), 1, budgets)
        self.assertEqual(report['status'], 'FAIL')
        self.assertEqual(len(report['failures']), len(EXPECTED))
        self.assertEqual(report['comparison']['layout_1000_rows_ms']['limit'], 6.25)

    def test_complete_within_budget_passes(self):
        budgets = {name: dict(max_ratio=2, noise_floor=0) for name in EXPECTED}
        report = assess(self.runs(), 1, budgets)
        self.assertEqual(report['status'], 'PASS')
        self.assertFalse(report['failures'])

    def test_missing_or_failed_execution_is_incomplete(self):
        budgets = {name: dict(max_ratio=2, noise_floor=0) for name in EXPECTED}
        for runs, errors in [(self.runs()[:1], []), (self.runs(), ['driver failed'])]:
            report = assess(runs, 1, budgets, errors)
            self.assertEqual(report['status'], 'INCOMPLETE')
            self.assertTrue(report['failures'])

    def test_identical_measurements_compare_ratios(self):
        summary, comparison = summarize(self.runs(), 1)
        self.assertEqual(comparison['layout_1000_rows_ms']['ratio'], 2)
        self.assertEqual(summary['bowser']['scroll_frame_interval_ms']['runs'], 1)
    def test_missing_browser_or_samples_fails(self):
        for missing_browser in (True,False):
            runs=self.runs()
            if missing_browser: runs.pop()
            else: runs[0]['samples'].pop()
            with self.assertRaises(ValueError): summarize(runs,1)
    def test_hidden_clipped_failed_and_mismatched_display_fail(self):
        for key,value in [('visibility','hidden'),('fixture',[100,100]),('error','timeout'),('devicePixelRatio',1),('scrollTop',0),('client',[1000,650])]:
            runs=self.runs(); runs[0][key]=value
            with self.assertRaises(ValueError): summarize(runs,1)
    def test_clipped_viewport_fails_even_without_page_error(self):
        for viewport in ([1024,637], [999,900], None, [1000]):
            runs = self.runs()
            runs[0]['viewport'] = viewport
            with self.assertRaisesRegex(ValueError, 'bowser: viewport'):
                summarize(runs, 1)

    def test_invalid_numbers_fail(self):
        for value in (float('nan'),float('inf'),-1,True):
            runs=self.runs(); runs[0]['samples'][0]['value']=value
            with self.assertRaises(ValueError): summarize(runs,1)
    def test_zero_safari_value_is_not_infinite_speedup(self):
        runs=self.runs()
        for row in runs[1]['samples']: row['value']=0
        self.assertIsNone(summarize(runs,1)[1]['layout_1000_rows_ms']['ratio'])

class RelativeGateTests(unittest.TestCase):
    def test_noise_floor_and_relative_threshold(self):
        budgets={'metric':dict(max_ratio=1.25,noise_floor=3)}
        self.assertFalse(gate({'metric':dict(bowser=12,safari=10)},budgets))
        self.assertTrue(gate({'metric':dict(bowser=14,safari=10)},budgets))
        self.assertTrue(gate({'metric':dict(bowser=126,safari=100)},budgets))
    def test_timer_subtraction_roundoff_at_limit(self):
        budgets = {'metric': dict(max_ratio=1.25, noise_floor=3)}
        self.assertFalse(gate({'metric': dict(bowser=13.000000000000028, safari=10)}, budgets))
        self.assertTrue(gate({'metric': dict(bowser=13.000001, safari=10)}, budgets))

    def test_one_ms_only_with_nonregressing_timing_and_reference(self):
        for metric, candidate, base, allowed in [
            ('dom_content_loaded_ms', 49, 51, True),
            ('layout_1000_rows_ms', 49, 49, True),
            ('layout_1000_rows_ms', 49.0001, 51, False),
            ('navigation_two_frames_ms', 49, 48.99, False),
            ('scroll_frame_interval_ms', 49, None, False),
            ('scroll_long_frames_percent', 48.1, 51, False),
        ]:
            with self.subTest(metric=metric, candidate=candidate, base=base):
                budgets = {metric: dict(max_ratio=1.25, noise_floor=10)}
                rows = {metric: dict(bowser=candidate, safari=38)}
                prior = {metric: dict(bowser=base)} if base else None
                self.assertEqual(not gate(rows, budgets, prior), allowed)
                self.assertEqual('allowed_overage_ms' in rows[metric], allowed)
                self.assertEqual(rows[metric]['limit'], 48)

    def test_missing_metric_fails(self):
        with self.assertRaises(ValueError): gate({}, {'metric':dict(max_ratio=1.25,noise_floor=3)})

if __name__ == '__main__': unittest.main()
