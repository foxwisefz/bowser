# Browser performance gates

Run `bin/check-performance --output /tmp/bowser-performance-$(date +%s)` on an
Apple Silicon Mac with a graphical login session. The runner builds a fresh
release stage. To reuse a build, pass `--stage PATH`, where PATH is the output
written to `BOWSER_STAGE_FILE` by `bin/install --stage-only`.

The runner uses disposable state under `/tmp`, synthetic registrations, loopback
pages, and telemetry disabled. Each browser fixture sets both `BOWSER_HOME`
and `CFFIXED_USER_HOME` so macOS resolves saved-app and Library paths inside
the fixture. It does not read the installed browser's session,
connect to its sockets, or install an update. Build, signing, fixture preparation,
and release copying happen outside measured intervals. Keep the machine idle and
unlocked; visible WebKit windows are required for paint and animation callbacks.

## Coverage

| Workload | What the interval measures |
|---|---|
| Native startup, 7 fresh processes | Spawn the release app to a valid native protocol hello. Includes window/tab creation; excludes backend startup. |
| Complete browser startup, 7 each | Spawn the app through normal backend bootstrap until 1 or 100 restored tabs are registered. Pages use a refused loopback destination; page paint is measured separately. |
| Backend startup, 7 fresh processes | Spawn the shipped backend helper to agent socket and initialized fixture mod. Uses a synthetic native peer. |
| Live backend upgrade, 7 | Candidate preparation to update acknowledgment, with a separate freeze/handoff pause measurement. Checks mod state and native connection survive. |
| Offline upgrade, 3 | Verified backup and activation with 32 MiB in 128 persistent files; checks backup, completion and preserved previous pair. Uses minimal bundle/runtime contents; download and app relaunch are excluded. |
| Live toolbar upgrade, 31 | Verify/load/adopt alternate signed native modules into a visible slot. First adoption of the replacement generation has its own budget; the next 30 alternate already-used generations with a separate main-thread adoption budget. Signature verification normally runs off the main thread. |
| New tab, 5 | Create, activate and lay out a blank tab. |
| 100 restored tabs, 3 batches | Construct deferred tabs; assert no background navigation starts. Also records native host resident memory. |
| Fresh-profile navigation, 1 | First navigation in a unique persistent WebKit store to native page reveal. Includes first-use work after navigation begins; store/view construction is outside the interval. |
| Cold navigation, 30 | Load a unique, uncached loopback URL in a fresh webview in the initialized store. Measure until native page reveal (visible layout, with load-finish fallback). |
| Cached tab, 30 | Mount a deferred fresh webview to native page reveal. Check every restore for unexpected HTTP requests. |
| Loaded tab switch, 30 | Activate and lay out tabs in an eight-tab loaded session. |
| Sleeping tab, 30 | Cycle through seven tabs from a fixed eighth tab. Measure mount and native page reveal separately, then verify the restored URL after loading finishes. |
| Omnibar, 30 | Query 1,000 tab candidates and produce suggestions. |
| Scroll, 120 frames | Animation-frame intervals during programmatic scrolling of a local page. |

The `_first_content_ms` metrics use Bowser’s reveal signal, which falls back to
load completion for empty pages or unavailable WebKit rendering callbacks; they
are not compositor presentation timestamps.

With `BOWSER_PERF=1`, reports also include per-switch detach, mount, responder,
chrome, toolbar, and layout durations, plus navigation callback timestamps from
the native load/resume request. These distinguish synchronous activation work
from WebKit startup and the delay before Bowser observes content. Callback
timestamps and the page's Navigation Timing entries have different origins;
do not subtract one clock's values from the other. Diagnostic serialization
runs outside the measured workload. Base revisions without these optional host
fields report `null` diagnostics while retaining the same measured workloads.

Full browser startup also saves `browser-<tab-count>-<sample>-probes.json`,
including failed probes, elapsed time, reply latency, and restored tab count.
Use these with the shell and backend logs to distinguish backend startup from
tab restoration and slow readiness replies. Probe files are saved after timing
ends, including when startup fails.

CI confirms a candidate that fails only a browser revision-relative baseline
with a second pair on the same runner, measuring candidate before base.
Only groups containing a failed relative metric run again. For example, a
backend startup miss reruns backend startup and live upgrade on each revision. The
same relative limit must fail in both pairs to block the change. Absolute
budget violations, incomplete measurements, and incompatible references fail
without confirmation. Both pairs and their phase traces are uploaded.
The confirmation reference runs from the pinned base checkout, including its
Swift tests and native toolbar build, with the candidate harness copied in.
Passing a base app stage alone is insufficient: source-built workloads use the
runner script’s checkout. Confirmation verifies each checkout SHA before running,
and report metadata records `source_root` for auditing.

Fresh-process startup does not purge the OS disk cache. Cached-tab coverage uses
a unique persistent WebKit store shared by fresh views within the test process;
it does not restart the browser between cache priming and activation.
Memory is native host RSS, not aggregate WebKit child-process memory. The scroll
fixture detects frame stalls; it does not measure hardware input-to-display
latency. These deterministic gates complement real-site testing and Safari
comparisons; they cannot reproduce remote network congestion or every website.

## Budgets and CI

`tests/performance/budgets.json` defines required sample counts, absolute p95
limits, and noise allowances. `_ms` metrics use milliseconds; `_mb` uses MiB.
Fresh-profile first content has a 2,000 ms cap and first-generation toolbar
adoption a 50 ms cap. These explicit first-use allowances are separate from the
unchanged 750 ms uncached-navigation and 16.67 ms repeat-adoption caps. First-use
measurements are required single samples, not discarded warmups; their reported
p50 and p95 both equal that observation. This separation does not make a 50 ms
main-thread adoption frame-smooth. All 31 toolbar upgrades also retain the
750 ms total-upgrade gate. Report schema version 5 identifies these workloads and sample counts.
With five observations, nearest-rank p95 always equals the maximum. With 30
cold loads, 30 cache restores and 30 repeat adoptions, each series has a p95
equal to its second-slowest observation. Reports also retain every maximum
and all raw samples.

The evaluator uses nearest-rank percentiles. Missing workloads, short runs,
invalid values, failed behavioral assertions, and exceeded limits all fail.
Tests are opt-in (`BOWSER_PERF=1`) and run serially in the release configuration.

Three GitHub workflows use hosted macOS 26 runners. All support manual runs.

* **Correctness** runs the harness tests and browser contract suite on PRs,
  including drafts.
* **Native performance** runs when a PR opens ready for review, leaves draft
  status or receives changes while ready. It measures both revisions serially
  on one Mac. A merge to main does not trigger a duplicate benchmark.
* **Safari rendering** runs daily at 02:23 UTC. It reports failures separately
  from the two PR checks.

PRs pin the base SHA. Scheduled and manual comparisons use the selected
commit's first parent. A missing base commit fails the job. The nightly job
warms the main build cache for PRs. The cache key includes the revision, OS,
architecture, toolchain, build recipe, Swift benchmark sources and SwiftPM
output path. XCTest builds use a scratch directory per revision so the same
binary can run from either checkout. Before measurement the action restores
the resource bundle to the absolute path SwiftPM compiled into that binary.
Only ad hoc stages and their matching tests are reused. Measurements are always
fresh. The desktop release workflow builds independently.

The candidate's performance harness is copied into the disposable CI base source
checkout; production code and build tools remain at the base revision. Reports
record both source SHAs, the harness revision, and the shared run/attempt/job ID.
Incompatible fixtures or failed/incomplete reference measurements fail the job;
they never silently disable relative comparisons. A complete reference may
exceed an absolute budget: its measurements remain usable, but the candidate
must still pass every absolute cap. Both reports and diagnostics are uploaded.

A relative regression exceeds both 125% of the base measurement and that
measurement plus the metric's noise allowance. Startup and live backend upgrade
compare seven-sample medians. Other metrics compare p95. Absolute p95 limits
apply to every candidate, including a single slow launch in seven samples.
Same-runner measurement reduces differences between machines; sequential runs
can still experience different load, so raw samples remain essential evidence.

The desktop release workflow also enforces absolute budgets against its freshly
built stage before publication. CI uploads raw samples, p50/p95 summaries,
XCTest results, environment details, and build/runtime logs, including failures.
Navigation diagnostics are retained before the disposable home is removed.
Budget failures print samples in collection order so a slow first load remains
visible rather than disappearing into an aggregate.
Toolbar adoption also reports opt-in phase durations for creation, mounting,
snapshot update, retirement, activation, layout, and responder restoration.
Sample 0 is first use; samples 1–30 correspond to the repeat-adoption samples.
These diagnostic timings leave the overall timed boundary and budget intact.
Reports are printed after the measurements, not inside timed blocks. Older base
revisions without the diagnostic accessor still run the same workload.
`--reference` collects a reference locally (threshold violations are reported,
but incomplete measurements fail its exit status). `--baseline PATH/report.json`
requires a complete compatible reference; missing reports fail. Set the same
`BOWSER_PERF_SESSION` for paired local runs to enforce session matching. The output
path must be new so previous samples cannot accidentally make a run pass.

Validate the gate logic with:

```sh
python3 -m unittest discover -s tests/performance -p test_report.py
```

Treat budget changes as reviewed product decisions. Investigate the workload and
artifact before increasing a threshold; shared CI runners have noise, but a
missing readiness signal must never be replaced with a fixed successful sleep.

## Large History and site-mod fixtures

Run the focused release fixtures to print timings on an Apple Silicon Mac:

```sh
fixture=$(mktemp -d /tmp/bowser-perf-detail.XXXXXX)
BOWSER_HOME="$fixture" CFFIXED_USER_HOME="$fixture" BOWSER_PERF=1 \
  swift test -c release --package-path shell \
  --filter 'testLargeHistoryBrowseAndSiteDeletion|testToolbarFollowsCatalogChangesOnTheSamePage'
```

History seeds 4,500 synthetic visits and 4,500 indexed captures, times 25
recent-page queries including retention and statistics, then deletes 500
visits and 500 captures belonging to one site. The toolbar fixture times 100
refreshes of an unchanged page with 128 matching entries in a catalog of 4,096
site mods. The existing release gates cover whole-browser workloads separately.

## Safari comparison

Run the same local rendering fixture in Safari and the complete Bowser release:

```sh
bin/compare-safari --stage PATH --output /tmp/safari-comparison-$(date +%s)
```

Safari must have **Settings → Developer → Allow remote automation** enabled.
The runner does not change that setting. If enabled temporarily, turn it off
when testing finishes. Safari uses its isolated WebDriver windows; Bowser uses
a uniquely identified disposable app and home with the shipped backend. Neither
adapter closes personal browser windows or connects to the installed Bowser.

Both windows use the primary display’s available desktop area, up to 1200×900
points. CI auto-hides the Dock on its disposable runner. Local runs leave the
Dock alone. If the page reports clipping, make room for a 1000×650 CSS-pixel
viewport plus browser controls before retrying.

The default order is Safari, Bowser, Bowser, Safari, with one unmeasured warmup
and five measured navigations per batch: ten runs per browser. Both load the
same no-store HTML from one loopback server. All compared intervals come from
`performance.now()` or Navigation Timing inside the page, so WebDriver/IPC
round-trip latency is excluded. The scrolling/layout surface has identical
1000×650 CSS-pixel bounds; the report also checks matching inner content sizes
(scrollbars may consume space), display scale, visibility, and scroll distance.
Both pages must have keyboard focus throughout every measured run. An overlay
can leave a page visible while taking its focus. A hidden or unfocused page,
clipped viewport, missing result, or incomplete sample set fails.

The report compares:

- Navigation start to two animation callbacks (not physical screen presentation).
- DOMContentLoaded completion.
- Forced layout after updating 1,000 rows, 20 iterations per navigation.
- Animation-frame intervals during 120 programmatic scroll steps.
- Percentage of scroll intervals longer than 50 ms.

Each navigation is one replicate. The comparison uses the median of per-run
p95s, retaining each run and its range in the artifacts. Adjacent frames are not
treated as independent benchmark runs. `safari-budgets.json` enforces a 25%
Safari-relative allowance plus a metric-specific absolute noise allowance;
long-frame rate may exceed Safari by at most two percentage points. Both
thresholds must be exceeded to fail a timing metric. CI adds two pinned base batches
at the midpoint with `--reference-stage`, using the same Safari samples for both
revisions. A timing up to 1 ms above its limit can pass only when the base
also exceeds that limit and the candidate matches or beats the base on that
metric. The report retains the original limit and records each allowed overage.
Standalone runs without a base and long-frame percentages have no such margin.
Incomplete evidence always fails.

The nightly workflow enables WebDriver on a disposable hosted Mac and uploads
the comparison even when a rendering limit fails. Raw data, browser/build/OS/CPU details and logs stay in the output
directory.

This is a **page-rendering comparison**. It does not compare native cold launch,
tab-switch input-to-frame latency, or omnibar keystroke latency. Bowser's internal
timings and Safari WebDriver command timings have different boundaries and
must not be divided to claim a browser speed ratio. Those native UI acceptance
items remain tracked in `bowser-browser-ehu`; the existing Bowser-only CI gates
continue to cover their internal workloads.

Safari comparison reports `FAIL` when complete measurements exceed a relative
budget, and `INCOMPLETE` when execution or measurement validation fails. Both
exit nonzero. The table includes the enforced limit and each browser's range of
per-run p95s; ranges describe spread, not confidence intervals. Existing relative
thresholds and noise allowances apply regardless of how narrowly a metric fails.
