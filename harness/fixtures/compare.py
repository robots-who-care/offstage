"""Compares driver output with cases.json expectations. Run with python3 -I.

usage: compare.py CASES.json DRIVER_OUT.json RESULT.json GIT_SHA OS_BUILD TIMESTAMP MODE
Prints reports=N/N and a PASS/FAIL table; exits 0 only if every case matches.
"""
import json
import sys

MISSING = object()


def lookup(root, dotted):
    node = root
    for part in dotted.split("."):
        if isinstance(node, list):
            if not part.isdigit() or int(part) >= len(node):
                return MISSING
            node = node[int(part)]
        elif isinstance(node, dict) and part in node:
            node = node[part]
        else:
            return MISSING
    return node


def check(actual, want):
    """Returns None when `actual` satisfies `want`, else a reason string."""
    if isinstance(want, dict):
        if want.get("absent"):
            return None if actual is MISSING else f"expected absent, got {actual!r}"
        if actual is MISSING:
            return "missing"
        if "gte" in want and not (isinstance(actual, (int, float)) and actual >= want["gte"]):
            return f"{actual!r} < {want['gte']}"
        if "lte" in want and not (isinstance(actual, (int, float)) and actual <= want["lte"]):
            return f"{actual!r} > {want['lte']}"
        if "ne" in want and actual == want["ne"]:
            return f"equals {want['ne']!r}"
        if "in" in want and actual not in want["in"]:
            return f"{actual!r} not in {want['in']!r}"
        if "contains" in want:
            needle = want["contains"]
            pool = actual if isinstance(actual, list) else [actual]
            if not any(isinstance(item, str) and needle in item for item in pool):
                return f"{actual!r} lacks {needle!r}"
        return None
    if actual is MISSING:
        return "missing"
    if type(actual) is not type(want) and not (isinstance(actual, (int, float)) and isinstance(want, (int, float))
                                              and not isinstance(actual, bool) and not isinstance(want, bool)):
        return f"{actual!r} != {want!r}"
    return None if actual == want else f"{actual!r} != {want!r}"


def case_failures(case, observed, mode):
    if observed is None:
        return ["no report from driver"]
    if "error" in observed:
        return [observed["error"]]
    expect = dict(case["expect"])
    # A hosting mode can override some expectations (a windowless view has no window to
    # attach a picker to, for example): "expect_by_mode": {"windowless": {...}}.
    expect.update(case.get("expect_by_mode", {}).get(mode, {}))
    # Invariants for every case: nothing visible, app never activated, no
    # unexpected driver errors unless the case lists them.
    expect.setdefault("native.driver.notes", [])
    expect.setdefault("visibleToUser", False)
    expect.setdefault("appActivations", 0)
    expect.setdefault("visibleDuringRun", False)
    failures = []
    for path, want in expect.items():
        reason = check(lookup(observed, path), want)
        if reason:
            failures.append(f"{path}: {reason}")
    return failures


def main():
    cases_path, out_path, result_path, git_sha, os_build, timestamp, mode = sys.argv[1:8]
    cases = json.load(open(cases_path))["cases"]
    driver = json.load(open(out_path))
    by_id = {c["id"]: c for c in driver["cases"]}
    rows, reports = [], 0
    for case in cases:
        observed = by_id.get(case["id"])
        if observed is not None and "report" in observed and isinstance(observed["report"], dict):
            reports += 1
        failures = case_failures(case, observed, mode)
        rows.append({"id": case["id"], "pass": not failures, "failures": failures,
                     "limitation": case.get("limitation"), "observed": observed})
    width = max(len(r["id"]) for r in rows)
    for row in rows:
        mark = "PASS" if row["pass"] else "FAIL"
        print(f"{mark}  {row['id']:<{width}}" + ("  [limitation recorded]" if row["limitation"] else ""))
        for failure in row["failures"]:
            print(f"        {failure}")
    passed = sum(r["pass"] for r in rows)
    print(f"reports={reports}/{len(cases)}")
    print(f"passed={passed}/{len(cases)}")
    json.dump({"git_sha": git_sha, "os_build": os_build, "timestamp": timestamp, "mode": mode,
               "policy": driver.get("policy"), "webKitVersion": driver.get("webKitVersion"),
               "reports": reports, "total": len(cases), "passed": passed, "cases": rows},
              open(result_path, "w"), indent=1, sort_keys=True)
    sys.exit(0 if passed == len(cases) and reports == len(cases) else 1)


main()
