# macOS CI performance

## Routing and cache baseline — December 13, 2026

Baseline for [change-based CI](WORKFLOWS.md#change-based-ci-scope) at
`3057952`. Times are seconds from successful GitHub Actions macOS job and step
timestamps. The job excludes queue time and other parallel jobs.

| Run | macOS job | FunASR | Build and test |
| --- | ---: | ---: | ---: |
| [#300, retry](https://github.com/DengNaichen/Stet/actions/runs/49072557440) | 416 | 213 | 119 |
| [#299](https://github.com/DengNaichen/Stet/actions/runs/49072183341) | 624 | 309 | 199 |
| [0.8.8](https://github.com/DengNaichen/Stet/actions/runs/49067312021) | 500 | 264 | 126 |
| [#298](https://github.com/DengNaichen/Stet/actions/runs/49066387817) | 516 | 270 | 150 |
| [#297](https://github.com/DengNaichen/Stet/actions/runs/48976011143) | 592 | 324 | 162 |
| Mean | 529.6 | 276 | 151.2 |

FunASR accounted for 52% of these job seconds. Cache transfer and verification
still cost time. Compare future warm hits and cold misses separately, including
Swift Quality on the critical path. No hosted speedup has been measured yet.

Replaying the eight first-parent changes through `3057952` skipped macOS for
0.8.6, 0.8.7 and 0.8.8, selected 17 suites for #297, and kept full coverage for
#296, #298, #299 and #300.

### Local measurements

Counts include both Swift Testing and XCTest. One run per case on Apple silicon with Xcode 27.2. The app used warm DerivedData
and CI package resolution flags. Times include Xcode startup and test execution.
The local app used the checkout's existing runtime. Hosted cache transfer and
FunASR rebuilds are outside this comparison.

| Command or selection | Tests | Elapsed seconds |
| --- | ---: | ---: |
| Full baseline | 665 | 39.98 |
| Full, isolated second pass reuses build | 665 | 39.86 |
| ClipboardService implementation | 174 | 13.59 |
| MacGeneralSettingsViewModel implementation | 169 | 14.36 |
| #297 selection on the current checkout | 80 | 18.27 |
| ClipboardServiceTests alone | 2 | 14.75 |

The two full runs were effectively tied. Lint, formatting and architecture
checks took 162.49 s with a cold architecture tool and 1.60 s with a validated
local hit. Other builds were active during the cold measurement. An earlier
cold app run timed out in a dictation presentation test. Both warm full runs
and the isolated presentation suite passed without changing test deadlines.

## Historical routing — September 11, 2026

The workflow now selects jobs by changed paths; see [CI scope](WORKFLOWS.md#change-based-ci-scope).
Compatibility-list and documentation changes use Linux checks without starting
macOS runners. App changes run the existing full `make test` command, which builds
the app; the duplicate standalone Debug build is removed. Existing test cache
keys and test execution remain intact. PR and post-merge integration checks are
both retained, using the same path routing.

The measurements below describe the previous all-files, two-job build/test
workflow. They are historical cache evidence, not measurements of this routing
change. Do not infer a new wall-clock speedup from the removed job: jobs previously
ran in parallel, and runner allocation and cache state still affect elapsed time.

## Baseline — September 10, 2026

Baseline: [PR #56 run 34456673443](https://github.com/DengNaichen/Stet/actions/runs/34456673443), commit `b5b84c05fdfae7e35e358023c5f058a02adfddab`, macos-26 ARM64, Xcode 26.6 (17F113). Job elapsed times include cache/setup/cleanup when present; phase measurements use timestamped logs.

| Measurement | Baseline |
| --- | ---: |
| Swift Quality (attempt 1) | 18 s |
| macOS Build (attempt 1) | 349 s |
| Build: dependency resolution | 88 s |
| macOS Tests (attempt 2) | 355 s |
| Tests: dependency resolution | 66 s |
| Tests: resolved packages to test start | 232 s |
| Actual Swift Testing execution (521 tests) | 33.443 s |
| Metal component installation | 4–5 s |

Attempt 1 tests failed after 398 s on timing-sensitive tests. An unchanged rerun passed. Successful build/quality jobs were retained, not rerun; do not interpret the rerun's workflow duration as a fresh full pipeline measurement.

## Experiment

Keep the same checks, test suite, coverage, runner and Xcode selection. Separate dependency resolution so GitHub records its elapsed time. Cache SwiftPM sources and binary artifacts using manifests, lockfiles and exact toolchain/OS identity. Save packages before compilation so a test failure does not discard the download work.

Enable Xcode's input-addressed Swift/Clang compilation cache, isolated by toolchain and build/test mode, with a per-commit key and compatible fallback. Cache compiler results even on test failure. The first experiment cached only compiler results. The incremental follow-up also caches unsigned Build products and ModuleCache, validating tracked input SHA-256 hashes before restoring nanosecond mtimes. Test result logs, signing material and app data are not cached. Local Makefile behavior is unchanged unless `CI_XCODEBUILD_FLAGS` is supplied.

The package cache stays in DerivedData/SourcePackages because [normalize-binary-frameworks.sh](../scripts/normalize-binary-frameworks.sh) locates the Sherpa framework there. Do not independently move that directory without updating its consumer.

Validation: run the modified workflow cold, then rerun the same commit warm. Compare job elapsed times including cache transfer overhead, dependency resolution, compilation cache hits, and the number/result of executed tests. Follow with a changed-source run to check invalidation. No estimated speedup is a measured result.

References: [Apple Xcode 26 release notes](https://developer.apple.com/documentation/Xcode-Release-Notes/xcode-26-release-notes), [GitHub cache action](https://github.com/actions/cache), [GitHub cache scope](https://docs.github.com/en/actions/reference/workflows-and-actions/dependency-caching).

## Intermediate measurements

| Experiment | Build job | Test job | Result |
| --- | ---: | ---: | --- |
| Native cache cold, [34458876587 attempt 1](https://github.com/DengNaichen/Stet/actions/runs/34458876587/attempts/1) | 280 s | 524 s | 521 tests passed |
| Native cache warm, same commit, attempt 2 | 176 s | 244 s | Existing clipboard timing test failed |
| Skip redundant resolution, changed test source, [34460313988 attempt 1](https://github.com/DengNaichen/Stet/actions/runs/34460313988/attempts/1) | 154 s | 265 s | 521 tests passed; tests: 996 cache-hit and 15 cache-miss diagnostics |
| Native + manifests fully warm, same commit, attempt 2 | 137 s | 246 s | 521 tests passed |

The first clipboard-test adjustment captured and awaited the cancelled task and passed two runs, but failed again in the final cold run. Increasing the timeout did not establish reliable readiness; those two passes were insufficient evidence of stability.

Native caching leaves substantial build preparation and Swift test macro work even with zero compiler misses. The next experiment caches incremental products with content-checked source timestamps. Changed files retain fresh mtimes; removed/untracked paths and symlinks cannot be restored by cached metadata. The helper is covered by fixture tests, including same-length edits and nanosecond precision. Each CI job still invokes its original build/test command; test results are never used to skip execution.

| Incremental experiment | Build job | Test job | Result |
| --- | ---: | ---: | --- |
| Seed products from native caches, [34461659602 attempt 1](https://github.com/DengNaichen/Stet/actions/runs/34461659602/attempts/1) | 163 s | 184 s | 521 tests passed |
| Same revision with incremental cache, attempt 2 | 109 s | 168 s | 521 tests passed; build has no SwiftCompile/SwiftDriver tasks |

Incremental archives are approximately 476 MiB (build) / 501 MiB (tests), taking 12–14 seconds to restore in this sample. Total job times include that cost. Directory fingerprints cover nested resource contents, with fixture coverage for same-name edits and malformed cache metadata.

The changed-source run [34462415559](https://github.com/DengNaichen/Stet/actions/runs/34462415559) passed all checks: build 126 s, tests 298 s, including cache uploads. The test-source edit was recompiled and all 521 tests ran. This is slower than a no-change rerun; do not advertise warm rerun timing as the cost of every code change.

The v2 namespace intentionally started empty in [34463067580](https://github.com/DengNaichen/Stet/actions/runs/34463067580): build passed in 254 s; tests took 504 s and failed on clipboard restoration and pending-result readiness. Package resolution alone took 78 s in the test job. This failed run is not a successful performance result. It retained package/native caches but deliberately did not save incremental test products.

## Flaky-test investigation

Historical runs failed intermittently on `restoreHandlesEmptyClipboardGracefully`, `hotkeyPreservesNewerClipboardAndCancelsOldTimeout`, and `listeningToProcessingTransitionDefersResumeUntilConfiguredDelayElapses`. Tests assumed that a short real sleep or a brief polling window established asynchronous completion. A busy runner can start or resume the production task later than the test expects.

The fix injects controllable sleep functions into clipboard restore, pending-result dismissal and media resume, keeping their existing real-time defaults in the app. Tests await sleep registration, advance a virtual clock and await the actual task. Cancellation assertions also await completion. All related pending-result timeout tests use the same approach. The hotkey action test starts from an already-copied pending result; separate tests retain coverage of the failed-paste fallback pipeline. Its fixture uses a private pasteboard.

The clock has regression tests for deadline ordering and cancellation before/after registration. A standalone harness passed 1,000 repetitions of each of these three cases. Local validation of the final timing fixes (`c9c7526`):

- Four affected suites: `xcodebuild test` with `-test-iterations 20 -run-tests-until-failure`; all 1,220 executions passed (61 tests per iteration).
- Full suite: `xcodebuild test-without-building` with `-only-testing:StetTests -test-iterations 3 -run-tests-until-failure`; all 1,572 executions passed (524 per iteration).
- No retry-on-failure option is enabled. The clock helper's three tests account for the increase from 521 to 524 tests.
- The first deterministic run caught two incorrect assumptions in the rewritten tests: failed copy preserves the pending result when the deadline expires; successful copy cancels through an asynchronous state subscription. Both now wait for the actual behavior.
- Local Xcode's Clang dependency scanner crashed twice before tests started during intermediate validation. Removing only the temporary Build/ModuleCache output resolved it; the subsequent incremental build and repetitions passed. No workflow fallback or automatic retry was added to conceal this tooling failure.

## Final hosted validation

The timing fixes at `c9c7526` passed [34466147590 attempt 1](https://github.com/DengNaichen/Stet/actions/runs/34466147590/attempts/1): build 116 s, tests 339 s, quality 20 s. All 524 tests executed and passed in 35.425 s. The test job had package/compiler caches but no incremental products; its build/test step took 266 s and saving the new incremental products took 17 s. The build job restored previous products and recompiled changed application inputs.

The exact same commit passed again in [attempt 2](https://github.com/DengNaichen/Stet/actions/runs/34466147590/attempts/2), with all cache layers present:

| Successful job measurement | PR #56 baseline | Final warm run | Reduction |
| --- | ---: | ---: | ---: |
| macOS Build | 349 s | 112 s | 68% |
| macOS Tests | 355 s | 215 s | 39% |
| Swift Quality | 18 s | 15 s | 17% |
| Sum of successful job durations | 722 s | 342 s | 53% |

These are job durations, not queue time, billed minutes or sequential workflow duration; build and tests run in parallel. The baseline combines retained successful jobs with its successful test rerun. Both final attempts executed the full 524-test suite. The warm build/test command steps took 61 s / 138 s; package restores took 14 s / 22 s and incremental restores 10 s / 17 s. Those transfer costs are included above.

The earlier warm sample was faster (109 s / 168 s), demonstrating runner/network variation. Use the final measurements above rather than the best sample as the comparison. New toolchains, evicted caches and changed inputs can still require compilation; warm no-change timings are not a promise for every PR.
