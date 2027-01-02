# Native memory bench (copy of spike 2)

`Sources/` and `disclaim.c` are copied from the spike 2 memory benchmark (which stays a historical
record), plus `harness/lib/spi/` and `harness/lib/swift/AlertBeepSuppression.swift` compiled in place.
Build with `build.zsh` (output in `build/bench-native/`). Run through `harness/bench.zsh`.

Changes against spike 2:

- `--pages-file <json>`: an array of five URLs replacing the live pages (the local corpus). Result rows
  record it as `pagesFile`, relative to the repository root (derived from the binary's place,
  `build/bench-native/memory-bench`), or as the bare file name when it lies outside the repository or
  the binary runs from elsewhere, so no absolute path reaches a committed row. `check-recorded-path.zsh`
  tests this.
- `--audit-network`: after the five tabs load, lists non-loopback sockets of the WebKit processes
  (`externalConnections`) and how many sockets `lsof` saw (`socketsSeen`).
- Silence: `AlertBeepSuppression.install()` at startup (`alertBeepsSuppressed` in the results), page audio
  muted with WebKit's page mute where it exists.
- Invisibility: `WindowGuard` polls for a visible window of this process and exits 3 if one appears
  (`windowGuardCleanPolls` counts clean polls).
- `footprint` runs with a 12 s timeout and falls back to `proc_pid_rusage` (`fpSource` per step).
