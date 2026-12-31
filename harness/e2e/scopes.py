"""How each e2e case may share the app with other cases, for `harness/e2e.zsh --parallel N` (ofs-2vk).

Every suite file keeps a SCOPES table next to CASES, one entry per case that has a function:

    "session-local"        the case touches only the pages of the sessions it starts. It may run at the same time as
                           other session-local cases, each in its own sessions, inside one invariant window. So it must not depend on
                           the order the cases run in or on state an earlier case left: with --durations the cases of a
                           group are reordered slowest first.
    "app-global: <why>"    anything else: the case restarts or quits the app, pauses every session, switches the
                           credential provider, ends sessions, reads the app's counters or other app-wide state (the
                           menu bar icon, every session's listing, the app's log, window counts, footprints), or holds a
                           bound that other sessions' load would break. It runs alone, as every case does without
                           --parallel.

A case with no entry, or an entry in neither form, runs alone; harness/e2e/test_scopes.py fails for it.

`plan` turns a suite's cases into steps: an app-global case is a step of its own; the session-local cases between two
app-global ones are cut into groups of at most N, in their order, or slowest first when earlier seconds are known, so the
cases of a group take about the same time. A group of one runs alone.
"""

from dataclasses import dataclass

LOCAL = "session-local"
GLOBAL = "app-global"
_GLOBAL_PREFIX = GLOBAL + ": "


@dataclass(frozen=True)
class Planned:
    """One case to run: its suite, its id and its scope."""
    suite: str
    id: str
    scope: str

    @property
    def key(self):
        return f"{self.suite}/{self.id}"


def parse(value):
    """(scope, reason) for a SCOPES entry; raises ValueError for one in neither form."""
    if value == LOCAL:
        return LOCAL, ""
    if isinstance(value, str) and value.startswith(_GLOBAL_PREFIX) and value[len(_GLOBAL_PREFIX):].strip():
        return GLOBAL, value[len(_GLOBAL_PREFIX):].strip()
    raise ValueError(f"a SCOPES entry is {LOCAL!r} or '{GLOBAL}: <why>', not {value!r}")


def scope_of(table, case_id):
    """The scope of `case_id` in a suite's SCOPES table (None when the suite has none): LOCAL, or GLOBAL for an
    app-global case and for any case the table does not classify."""
    try:
        return parse((table or {}).get(case_id))[0]
    except ValueError:
        return GLOBAL


def problems(cases, table):
    """What is wrong with a suite's SCOPES table against its CASES: each case with a function and no valid entry, and
    each entry for an id CASES does not have. Empty when every case is classified."""
    found = []
    if table is None:
        return ["the suite has no SCOPES table"] if any(function is not None for function in (cases or {}).values()) else []
    for case_id, function in (cases or {}).items():
        if function is None:
            continue
        if case_id not in table:
            found.append(f"{case_id}: not classified")
            continue
        try:
            parse(table[case_id])
        except ValueError as error:
            found.append(f"{case_id}: {error}")
    found += [f"{case_id}: classified, but CASES has no such case" for case_id in table if case_id not in (cases or {})]
    return found


def plan(cases, width, durations=None):
    """The steps that run `cases` (Planned, in run order) with at most `width` cases at once: a list of lists, each
    inner list one step. A step of one case runs alone; a longer one is a parallel group of session-local cases.
    `durations` maps "suite/id" to the seconds a case took before: with it, the session-local cases between two
    app-global ones are grouped slowest first (cases it does not know keep their order, after the known ones)."""
    width = max(1, int(width))
    steps, segment = [], []

    def flush():
        ordered = segment
        if durations:
            known = sorted((case for case in segment if case.key in durations), key=lambda case: -durations[case.key])
            ordered = known + [case for case in segment if case.key not in durations]
        steps.extend(ordered[index:index + width] for index in range(0, len(ordered), width))
        segment.clear()

    for case in cases:
        if width > 1 and case.scope == LOCAL:
            segment.append(case)
            continue
        flush()
        steps.append([case])
    flush()
    return steps
