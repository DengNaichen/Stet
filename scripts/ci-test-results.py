#!/usr/bin/env python3
"""Confirm Xcode actually ran each requested suite before accepting a scoped run."""

import json
import subprocess
import sys


def executed_suites(nodes):
    suites = set()
    for node in nodes:
        if node["nodeType"] == "Test Case" and node.get("result") in ("Passed", "Expected Failure"):
            suites.add(node["nodeIdentifier"].split("/")[0])
        suites.update(executed_suites(node.get("children", [])))
    return suites


if __name__ == "__main__":
    result = json.loads(subprocess.check_output([
        "xcrun", "xcresulttool", "get", "test-results", "tests", "--path", sys.argv[1],
    ]))
    missing = set(sys.argv[2:]) - executed_suites(result["testNodes"])
    if missing:
        sys.exit(f"Missing test results for {sorted(missing)}")
