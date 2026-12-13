#!/usr/bin/env python3
"""Choose CI jobs from the complete Git diff, without GitHub path-filter limits."""

from collections import defaultdict
import argparse
import json
import os
from pathlib import Path
import re
import subprocess


COMPATIBILITY = "StetMac/Resources/app-compatibility.json"
REWRITE_MODELS = "Packages/StetEngine/Sources/StetAI/Resources/rewrite-models.json"
MACOS_ROOTS = ("StetMac/", "StetMacTests/", "StetMacUITests/", "StetVisuals/")
IOS_SWIFT_ROOTS = (
    "StetMobile/StetKeyboard/",
    "StetMobile/StetMobile/", "StetMobile/StetMobileTests/",
    "StetMobile/StetMobileUITests/",
)
FULL_CI = {
    "Makefile", ".github/workflows/monorepo-ci.yml",
    "scripts/ci-test-results.py", "scripts/ci-changes.py", "scripts/tests/test_ci_changes.py",
}


def classify(paths):
    selected = {"quality": False, "macos": False, "workflows": False}
    for path in paths:
        if path in FULL_CI:
            selected.update(quality=True, macos=True, workflows=True)
        elif path.startswith(".github/workflows/"):
            selected["workflows"] = True
        elif path in (".swiftlint.yml", ".swift-format") or path.startswith("evals/rewrite/"):
            selected["quality"] = True
        elif path in (COMPATIBILITY, REWRITE_MODELS):
            # Validated on Linux, including revision monotonicity.
            continue
        elif path.startswith(MACOS_ROOTS):
            selected["macos"] = True
            selected["quality"] |= path.endswith(".swift")
        elif path.startswith("StetMobile/"):
            # The extended workflow builds the simulator on stable Xcode.
            selected["quality"] |= path.startswith(IOS_SWIFT_ROOTS) and path.endswith(".swift")
        elif path.startswith(
            ("docs/", "prototype/", "research/", ".agents/", ".claude/", ".codex/", ".cursor/")
        ):
            continue
        elif path.endswith(".md") or path in ("LICENSE", ".gitignore", "buildServer.json"):
            continue
        elif path.startswith(("Packages/", "Stet.xcodeproj/")) or path == "Info.plist":
            selected["macos"] = True
        elif path in (
            "scripts/validate-app-compatibility.py", "scripts/validate-rewrite-models.py",
            "scripts/validate-agent-entrypoints",
        ):
            continue  # These execute on every run in Repository Checks.
        elif path in ("scripts/tests/test_cleanup_branches.py", "scripts/tests/test_new_worktree.py",
                      "scripts/tests/test_pre_commit.py", "scripts/tests/test_prefetch_release_binaries.py",
                      "scripts/tests/test_worktree_cache.py", "scripts/tests/test_worktree_setup.py",
                      "scripts/tests/test_xcode_storage.py"):
            continue  # Linux runs the entire Python helper suite.
        elif path.startswith("formal/") or path in (
            "scripts/check-formal.py", "scripts/tests/test_check_formal.py",
        ):
            continue  # Formal protocol specs do not require a macOS Xcode build.
        elif path in (
            "scripts/arch-check.py", "scripts/arch-baseline.json",
            "scripts/tests/test_arch_check_paths.py",
        ) or path.startswith("tools/deps-graph/"):
            selected["quality"] = True
        elif path in ("scripts/ci-source-mtimes.py", "scripts/tests/test_ci_source_mtimes.py"):
            selected["macos"] = True
        else:
            # New or unclassified inputs must not silently lose coverage.
            selected.update(quality=True, macos=True)
    return selected


def git(*args):
    return subprocess.check_output(["git", *args])


PROJECT = "Stet.xcodeproj/project.pbxproj"
VERSION = re.compile(rb"^(\s*(?:CURRENT_PROJECT_VERSION|MARKETING_VERSION) = )[0-9]+(?:\.[0-9]+){0,2};$", re.M)


def version_only(base, head):
    """Allow only numeric substitutions in existing fields, including on multi-commit pushes."""
    if git("diff", "--summary", base, head, "--", PROJECT):
        return False
    old, new = (git("show", f"{ref}:{PROJECT}") for ref in (base, head))
    return old != new and VERSION.sub(rb"\1;", old) == VERSION.sub(rb"\1;", new)


# Directory coverage is a floor for implicit Swift references and protocol dispatch.
# Keep the rest of the application (especially shared services) on full coverage.
DOMAINS = {
    "App/Lifecycle/AppUpdateManager.swift": ("App/Lifecycle/", "Features/MacShell/"),
    "Features/MacShell/": ("Features/MacShell/", "App/"),
    "Features/Onboarding/": ("Features/Onboarding/", "App/"),
    "Features/Dictation/": ("Features/Dictation/", "App/"),
    "Core/Clipboard/": ("Core/Clipboard/", "Core/TextInput/", "App/Workflows/"),
    "Core/Calendar/": ("Core/Calendar/", "Features/MacShell/", "App/"),
    "Core/Media/": ("Core/Media/", "App/Workflows/"),
}
TYPE = re.compile(r"\b(?:struct|enum|actor|class|protocol|extension|typealias)\s+([A-Z]\w*)")
SUITE = re.compile(r"\b(?:struct|class)\s+([A-Za-z_]\w*Tests)\b")


def dependents(files, seeds):
    """Conservative lexical reverse edges. Include extensions and transitive consumers."""
    readers = defaultdict(set)
    for path, text in files.items():
        for word in set(re.findall(r"[A-Za-z_]\w*", text)):
            readers[word].add(path)
    declared = set(re.findall(r"\b(?:struct|class|protocol|actor|enum)\s+([A-Z]\w*)", "\n".join(files.values())))
    visited = set(seeds)
    pending = list(seeds)
    while pending:
        current = pending.pop()
        if current.startswith("StetMacTests/") and current not in seeds:
            continue
        declarations = [(len(line) - len(line.lstrip()), m[1]) for line in files[current].splitlines()
                        if (m := TYPE.search(line)) and not line.lstrip().startswith("//")]
        top = min((indent for indent, _ in declarations), default=0)
        for indent, name in declarations:
            if indent != top:
                continue
            if name not in declared:
                continue
            for path in readers[name] - visited:
                visited.add(path)
                pending.append(path)
    return visited


def affected_suites(paths, base, head):
    # New, removed, renamed and mode-changed files need full coverage.
    if len(paths) > 50 or git("diff", "--summary", base, head, "--", *paths):
        return []
    seeds, floors, domains = set(), set(), set()
    for path in paths:
        if path.startswith("StetMacTests/") and path.endswith("Tests.swift") and not path.startswith("StetMacTests/Support/"):
            seeds.add(path)
            continue
        relative = path.removeprefix("StetMac/")
        domain = next((d for d in DOMAINS if relative == d or (d.endswith("/") and relative.startswith(d))), None)
        if not path.startswith("StetMac/") or not domain or not path.endswith(".swift"):
            return []
        domains.add(domain)
        if len(domains) > 1:
            return []
        floors.update("StetMacTests/" + d for d in DOMAINS[domain])
        seeds.add(path)
    names = os.fsdecode(git("ls-files", "-z", "StetMac", "StetMacTests")).split("\0")
    files = {p: Path(p).read_text() for p in names if p.endswith(".swift") and not Path(p).is_symlink()}
    if not seeds <= files.keys():
        return []
    for path in seeds:
        # A removed declaration may have consumers absent from the current graph.
        old = git("show", f"{base}:{path}").decode()
        if not TYPE.search(files[path]) or set(TYPE.findall(old)) != set(TYPE.findall(files[path])):
            return []
    selected = dependents(files, seeds)
    selected.update(p for p in files if p.startswith(tuple(floors)))
    suites = set()
    for path in selected:
        if not path.startswith("StetMacTests/") or path == "StetMacTests/Support/TestSupport.swift":
            continue
        found = SUITE.findall(files[path])
        if not found or Path(path).stem not in found or path.startswith("StetMacTests/Support/"):
            return []
        suites.update(found)
    # Preserve the separate process for tests which deliberately block MainActor.
    if suites & {"DefaultAudioPostProcessorTests", "MacRecordingFileStabilizerTests"}:
        return []
    return sorted(suites)


def route(paths, base, head):
    effective = list(paths)
    if PROJECT in paths and version_only(base, head):
        effective.remove(PROJECT)
    jobs = classify(effective)
    mac = [p for p in effective if classify([p])["macos"]]
    suites = affected_suites(mac, base, head) if mac else []
    engine = any(p.startswith("Packages/StetEngine/") or p in FULL_CI for p in mac)
    return dict(jobs, paths=paths, suites=suites, engine=engine, ios=False,
                scope="changed" if suites else "full" if mac else "none")


def plan(event_name, event):
    if event_name in ("schedule", "workflow_dispatch"):
        return dict(quality=True, macos=True, workflows=True, ios=True, engine=True,
                    scope="full", suites=[], paths=[], base_ref="")
    if event_name == "pull_request":
        base = event["pull_request"]["base"]["sha"]
        head = event["pull_request"]["head"]["sha"]
        # Compare the entire PR, not just its last commit. Check the merged
        # configuration against the current base revision, not the merge-base.
        diff_base = git("merge-base", base, head).decode().strip()
    elif event_name == "push":
        base = event["before"]
        head = event["after"]
        if not base.strip("0"):
            # A new branch has no previous configuration. Check every file.
            paths = os.fsdecode(git("ls-tree", "-r", "--name-only", "-z", head)).split("\0")[:-1]
            return dict(classify(paths), base_ref="", paths=paths, scope="full", suites=[], engine=True, ios=False)
        diff_base = base
    else:
        raise ValueError(f"Unsupported CI event: {event_name}")

    # No rename detection: both the removed and added paths affect routing.
    # NUL delimiters preserve spaces/newlines and there is no 300-file limit.
    paths = os.fsdecode(git("diff", "--no-renames", "--name-only", "-z", diff_base, head, "--")).split("\0")[:-1]
    return dict(route(paths, diff_base, head), base_ref=base)


def quality_steps(result):
    # arch-check reads StetMac only. Test files, visuals and iOS cannot change its graph.
    paths = result["paths"]
    complete = result["ios"] or any(p in FULL_CI for p in paths)
    return {
        "evals": complete or any(p.startswith("evals/rewrite/") for p in paths),
        "lint": complete or any(classify([p])["quality"] and not p.startswith("evals/rewrite/") for p in paths),
        "arch": complete or any(
            classify([p])["quality"] and not p.startswith((
                "StetMobile/", "StetMacTests/", "StetMacUITests/", "StetVisuals/",
                "evals/rewrite/", ".swiftlint.yml", ".swift-format",
            )) for p in paths
        ),
    }


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--event-name", default=os.environ.get("GITHUB_EVENT_NAME"), required=False)
    parser.add_argument("--event-path", default=os.environ.get("GITHUB_EVENT_PATH"), required=False)
    args = parser.parse_args()
    result = plan(args.event_name, json.loads(Path(args.event_path).read_text()))
    result.update(quality_steps(result))
    print(json.dumps(result, indent=2))
    if output := os.environ.get("GITHUB_OUTPUT"):
        with open(output, "a") as stream:
            for name in ("quality", "macos", "workflows", "engine", "ios", "evals", "lint", "arch"):
                stream.write(f"{name}={str(result[name]).lower()}\n")
            stream.write(f"scope={result['scope']}\nsuites={' '.join(result['suites'])}\n")
            stream.write(f"base_ref={result['base_ref']}\n")
    if summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(summary, "a") as stream:
            stream.write("## CI scope\n\nRepository Checks always run on Linux.\n\n")
            for name in ("quality", "macos", "workflows", "engine", "ios", "evals", "lint", "arch"):
                stream.write(f"- {name}: {'run' if result[name] else 'skip'}\n")
            stream.write(f"- macOS scope: {result['scope']} {' '.join(result['suites'])}\n")
            stream.write(f"\nCompared {len(result['paths'])} changed paths.\n")


if __name__ == "__main__":
    main()
