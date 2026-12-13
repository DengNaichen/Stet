#!/usr/bin/env python3
"""Typecheck and run deterministic invariant checks on Stet's Quint protocol specs.

Usage:
  python3 scripts/check-formal.py                  # typecheck + bounded simulation
  python3 scripts/check-formal.py --typecheck-only # syntax/type check only
  python3 scripts/check-formal.py --strict         # fail if quint/npx is unavailable
"""
from __future__ import annotations

import argparse
import shutil
import subprocess
import sys
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
FORMAL_DIR = ROOT / "formal"

SPECS: dict[str, tuple[str, ...]] = {
    "capture_mutex.qnt": (
        "invMutualExclusion",
        "invHardwareOwnerConsistent",
        "invNoHardwareLeak",
    ),
    "media_mute.qnt": (
        "invNoOrphanedMute",
        "invNoResumeScheduledDuringCapture",
    ),
    "clipboard_delivery.qnt": (
        "invNeverOverwriteUserCopy",
        "invNoStaleSnapshotOnReady",
    ),
}


def resolve_quint_command() -> list[str] | None:
    if quint := shutil.which("quint"):
        return [quint]
    if npx := shutil.which("npx"):
        return [npx, "--yes", "@informalsystems/quint"]
    return None


def verify_spec_files(formal_dir: Path = FORMAL_DIR) -> list[Path]:
    missing = [name for name in SPECS if not (formal_dir / name).is_file()]
    if missing:
        raise FileNotFoundError(f"Missing formal protocol specs: {', '.join(missing)}")
    return [formal_dir / name for name in SPECS]


def run_checks(
    cmd_prefix: list[str],
    formal_dir: Path = FORMAL_DIR,
    typecheck_only: bool = False,
    seed: int = 42,
    max_samples: int = 500,
    max_steps: int = 25,
) -> int:
    for name, invariants in SPECS.items():
        spec_path = formal_dir / name
        print(f"formal-check: typecheck {name}", flush=True)
        res = subprocess.run([*cmd_prefix, "typecheck", str(spec_path)], cwd=ROOT)
        if res.returncode != 0:
            return res.returncode

        if typecheck_only:
            continue

        for inv in invariants:
            print(f"formal-check: simulate {name} ({inv})", flush=True)
            res = subprocess.run(
                [
                    *cmd_prefix,
                    "run",
                    str(spec_path),
                    "--backend=typescript",
                    f"--seed={seed}",
                    f"--max-samples={max_samples}",
                    f"--max-steps={max_steps}",
                    f"--invariant={inv}",
                    "--verbosity=1",
                ],
                cwd=ROOT,
            )
            if res.returncode != 0:
                return res.returncode

    print(f"formal-check: all {len(SPECS)} specs passed.", flush=True)
    return 0


def main(argv: list[str] | None = None) -> int:
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--typecheck-only", action="store_true")
    parser.add_argument("--strict", action="store_true", help="fail if quint/npx is missing")
    parser.add_argument("--seed", type=int, default=42)
    parser.add_argument("--max-samples", type=int, default=500)
    parser.add_argument("--max-steps", type=int, default=25)
    args = parser.parse_args(argv)

    verify_spec_files()
    cmd_prefix = resolve_quint_command()
    if cmd_prefix is None:
        message = "formal-check: neither `quint` nor `npx` found in PATH."
        if args.strict:
            print(message, file=sys.stderr)
            return 2
        print(f"{message} Skipping simulation (use --strict to fail).")
        return 0

    return run_checks(
        cmd_prefix,
        typecheck_only=args.typecheck_only,
        seed=args.seed,
        max_samples=args.max_samples,
        max_steps=args.max_steps,
    )


if __name__ == "__main__":
    sys.exit(main())
