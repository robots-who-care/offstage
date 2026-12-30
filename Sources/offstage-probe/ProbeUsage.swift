/// `offstage-probe help`.
enum ProbeUsage {
    static let text = """
        offstage-probe: the M2 spike probe (spikes 3, 7, 10). Procedure: docs/m2-sitting.md.

        Server (scripts/probe.zsh start|stop wraps it):
          serve [--probe NAME] [--out-dir DIR] [--config a|b|c] [--store NAME|ephemeral]
                [--no-session] [--allow-reveal] [--nsevent] [--full-urls]
            configs: a windowless (.suspend); b parked offscreen, occlusion detection on (.suspend);
                     c the engine's live hosting, occlusion off, hidden-page throttling off.
            stores:  ephemeral, local-a, local-b, github, unifi, azure, itp, cookie-loss-a,
                     cookie-loss-b (spike-only, fixed ids).

        Client: offstage-probe <command> [--key value | --key=value | --flag]...
          Client options: --probe NAME (default probe), --socket PATH, --client-timeout S.
          Every command takes --session NAME (default main) and --note TEXT (kept in actions.jsonl).
          Replies are JSON: ok, ms (wall time in the probe), result or error, roundTripMs.

        Sessions
          ping | sessions | wait --seconds S | quit [--graceful]   (exit(0), or NSApp.terminate)
          session-open --name N [--config a|b|c] [--store NAME]    session-close --name N
        Pages
          navigate --url U | --back | --forward | --reload [--timeout S]
          state [--no-page]          url, title, navigation counts, process, visibility, focus, scroll
          cadence [--ms 1000]        animation frames and 10 ms ticks per second
          frames                     every frame: index, parent, origin, url
          text [--preview N]         innerText of every frame (isolated worlds) to a file
          snapshot [--rects]         WebKit text extraction with every subframe to a file
          eval --js BODY [--frame N]           isolated world; returns the value
          eval-all --sessions A,B --js BODY    the same script in several sessions at once
        Input (SPI routes; --frame N limits the search to one frame)
          click --selector CSS | --text VISIBLE | --uid NODE [--nth N] [--route nsevent] [--allow-picker]
          type --text T | --secret NAME [--selector CSS | --target-text VISIBLE]
          press --key K [--times N]  a key or key name (Enter, Tab, ArrowDown) into the focus
          secret --remember NAME [--echo]   prompt on this terminal; the probe keeps it in memory
          secret --remember NAME --stdin    the same, read from a pipe (op read op://... | ...)
          secret [--selector CSS] [--echo]  prompt, then type it
          forget-secrets
        Capture
          screenshot [--path P] [--after-updates false] [--wait-suspended] [--timeout S]
        Stores and cookies
          cookies [--domain D]       names, flags and expiry; never values
          stores                     the spike stores, on disk or not, and who uses them
          delete-store --store NAME|all
          flush-cookies [--timeout S]   write the store's cookies to disk now (SPI); reports flushMs
        Unload tiers (spike 7)
          tier1 | wait-suspended [--timeout S]   wait until the page process is suspended
          tier2 [--kill] [--flush] [--no-restore]   close the tab, reopen at the same URL, same store
                                     object (--no-restore: leave the session with no tab)
          tier3 [--kill] [--flush] [--carry-cookies]   also release the store object and reopen it
            --flush writes the cookies to disk first (--flush-timeout S, default 5)
        Reveal (spike 10)
          reveal --to windowless|offscreen|visible [--live]   visible needs serve --allow-reveal
        Settle (ofs-1t4.4; the engine's settle wait, ofs-vhe.14)
          settle [SETTLE OPTIONS]    wait for the page to settle now (with --sleep-ms alone: sleep, then
                                     record the signals as they stand; with both: record at the sleep's end
                                     and go on waiting)
          navigate, click, type and press take --settle and/or --sleep-ms N: the same, after the action
          SETTLE OPTIONS: --quiet-ms 500 --cap-ms 10000 --signals navigation,network,dom
                          --long-request-ms N (open requests older than N stop holding it back)
                          --keep-throttling (leave hidden-page timer throttling on while waiting)
            Defaults are the measured ones (ofs-1t4.5). The reply's settle/sleep records (signals met and
            skipped, timings, in-flight count changes, open request kinds; no URLs) go to actions.jsonl.
        """
}
