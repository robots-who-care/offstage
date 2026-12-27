# Dogfood runner (ofs-57v.11)

`harness/dogfood.zsh [--log FILE] [--force-activation] [--list] <task-id | task.json>` measures one task
and appends one row to `docs/dogfood.jsonl`. Tests must pass `--log <temp file>`; the default log holds
real runs only.

## Task file (`harness/dogfood/tasks/<id>.json`)

| Key | Required | Meaning |
|---|---|---|
| `id` | yes | Row's `task`; matches the file name |
| `description` | yes | What the task does, in a sentence |
| `run` | yes | Shell command (zsh, cwd = repo root). Exit 0 means the run completed |
| `success_check` | yes | Shell command run after `run`; exit 0 means the task's own check passed |
| `timeout_s` | no | Kill `run` after this long (default 300) |
| `baseline_tool_calls` | no | Playwright baseline N; copied into the row for the G3 comparison |

Both commands get `OFFSTAGE_DOGFOOD_WORKDIR` (a scratch dir removed afterwards, shared by the two),
`OFFSTAGE_DOGFOOD_EVENTS` (a JSONL file) and `OFFSTAGE_DOGFOOD_TASK`. A task, or the person running it,
appends `{"event":"prompt","app":"com.1password.1password","detail":"..."}` to the events file for each
1Password or permission prompt that took the front; they become `attributed_prompts`. An
`{"event":"wait_fixed"}` line counts a fixed-time wait the app could not see.

## Row

`ts`, `task`, `success` (run and check both exit 0), `tool_calls` (sum of every session's per-tool
call-count delta), `wait_fixed_calls` (delta of a `wait_fixed` key in status `tool_calls`, plus
`wait_fixed` events), `handoffs` (delta of `request_human` calls), `wall_s` (the `run` command only),
`counter_deltas` (every `app.counters` key, after minus before), `attributed_prompts`; and
`unattributed_frontmost_changes` (the frontmost_changes delta: the app counts only Offstage taking the front, so prompts are not in it, ofs-jx1), `tool_calls_by_tool`,
`run_exit`, `check_exit`, `forced_activation`, `failure_output` on failure, `baseline_tool_calls`.

`--force-activation` sends `offstage-mcp --dev-force-activation` after the first snapshot: the app counts
one activation without being activated (dev-signed apps only; a refusal exits 2 with no row).

Limit: the app's status has no `wait_fixed` counter yet (the wait tool ships in ofs-vhe.20), so
`wait_fixed_calls` is 0 until it reports one.
