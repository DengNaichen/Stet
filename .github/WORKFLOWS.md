# GitHub Actions

## Active workflows (repository root)

| Workflow | Trigger | Purpose |
|----------|---------|---------|
| [monorepo-ci.yml](workflows/monorepo-ci.yml) | PR, push to `main` or `migration/**`, nightly and manual | Linux repository checks, affected Swift lint/format and macOS build/tests, aggregate result |
| [macos-release.yml](workflows/macos-release.yml) | Tags `v*` + manual | Signed macOS release (runs at repository root) |
| [macos-release-candidate.yml](workflows/macos-release-candidate.yml) | Manual | Release candidate build (runs at repository root) |

Release jobs run at the repository root, where the scripts and Xcode project now live.

macOS CI cache design, measured baseline, and cold/warm validation results: [CI performance](ci-performance.md).

## Change-based CI scope

Every event starts `Repository Checks` on Linux. It computes the complete Git
diff with [scripts/ci-changes.py](../scripts/ci-changes.py), validates the compatibility list and revision,
runs the CI helper regression tests, and checks harness entrypoints. Workflow
changes also run actionlint 1.7.12. No workflow-level path filters are used.

| Level | Inputs | Additional work |
| --- | --- | --- |
| L0 | Docs, prototypes, compatibility and rewrite catalogs, numeric version edits only | Linux validation |
| L1 | Known helper tests, workflow syntax, formal specs, lint configuration, offline rewrite evaluations, iOS Swift | Relevant helper, actionlint, formal or Swift Quality checks |
| L2 | Existing macOS test suites and selected app domains | Swift Quality, Debug build and affected suites |
| L3 | Other macOS inputs, shared packages, CI routing, unclassified files | Full macOS tests, plus Swift Quality when selected. Engine and CI routing changes also run all StetEngine tests. |
| L4 | Daily at 18:37 UTC (02:37 Shanghai), or manual dispatch | All checks, cold macOS build, package tests and unsigned Debug iOS simulator build |

The planner removes the Xcode project from routing only when the two blobs match
after normalizing numeric version fields. Other changed files still contribute.
Swift Quality includes the offline rewrite harness for evaluation and CI changes.
Evaluation-only changes skip SwiftLint and architecture checks. Tests, visuals and iOS alone skip the macOS architecture tool. No cloud model credentials are required. Release and RC jobs are separate.

The [planner](../scripts/ci-changes.py) combines a directory test floor with a
reverse index of Swift type names, following readers transitively. This is a
lexical approximation. It cannot reconstruct dynamic dispatch or every implicit
reference. Eligible domains are MacShell, onboarding, dictation presentation,
clipboard, calendar, media playback and the app update manager. Test files are
consumers. Shared test support changes, unknown suites, changed declarations,
multiple source domains, new or removed inputs, more than 50 macOS inputs and
MainActor isolation cases use the full run. A changed test file with a matching
suite can be selected directly. The job summary records the scope and suites.

To reproduce a selection, use `make test-scoped TEST_SUITES="ClipboardServiceTests"`.
[Result validation](../scripts/ci-test-results.py) requires an executed test in
each selected suite. Full runs use `make test` and reuse the build for the
separate MainActor process. Scheduled and manual runs bypass Actions caches.
Ordinary runs restore exact FunASR and architecture tool keys. The runtime key
includes pinned revisions via the build script, local runtime inputs, package
manifest, architecture and toolchain. CI checks the header and both library
architectures. The architecture helper also checks its own identity and checksum.

PR routing uses the merge-base-to-head diff across all commits; builds still use
GitHub's merged checkout. Compatibility revision validation uses the current PR
base SHA. Pushes compare `before` to `after`, including all commits in the push;
new branches inspect the full tree. Deleted and renamed paths are included, with
no 300-file limit. Missing Git history fails the check rather than skipping jobs.
PR and post-merge push checks both remain enabled to validate integration; both
use the same routing, so a list-only merge never needs a macOS runner.

`CI Result` always runs and requires repository checks plus every selected job to
succeed. Intentionally unselected jobs must report `skipped`; missing outputs,
failures, and cancellations fail the gate. Use **CI Result** as the required
branch-protection check if protection is enabled; remove the retired **macOS
Build** requirement. This workflow change does not edit repository protection.

Local verification: `python3 -m unittest discover -s scripts/tests -p 'test_*.py'`,
`python3 scripts/validate-app-compatibility.py --base-ref origin/main`,
`scripts/validate-agent-entrypoints`, and `actionlint`.

## Documentation links

Repository Checks installs the hash-pinned Python 3.11 dependencies with `make docs-lint-setup`,
runs `make docs-lint-test`, then checks all in-scope Markdown with `make docs-lint` on every run.
The imported reference library is excluded from source scanning; legacy specs are included.
Existing broken links fail the check without a baseline waiver. This validates local targets and
Markdown headings, not document accuracy or external URLs. See [validation scope](../docs/VALIDATION.md#文档链接-lint).
Swift Quality selects `make swiftlint format-lint` and `make arch-check` independently. Local `make lint` also includes documentation checks.
