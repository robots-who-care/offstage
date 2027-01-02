/// The history database's schema and its migrations.
///
/// The schema's version is SQLite's `user_version`. At launch the store runs every migration above the file's version,
/// each in its own transaction with the version bump, so a migration either lands whole or not at all; a file at the
/// current version runs none. A file at a version above `currentVersion` (written by a newer Offstage) is never written:
/// the store leaves it as it is and records nothing this launch.
///
/// A released migration's SQL never changes. A new table or column comes in a new migration with the next version.
///
/// **What no column holds.** No table has a column for a form field's value, typed text, a password, a one-time code, a
/// cookie, a header, a request or response body, or a URL's query: no column name says any of those, and the store
/// has no way to write one. Enumerations (a tool, a mode, an outcome, a kind, an event) are one lowercase word of
/// letters, digits and underscores that starts with a letter, at most 32 characters; ids are short and hold no
/// spaces; an origin is `scheme://host[:port]` with no path, query, fragment or user; free text (a URL, a title, a
/// description, a failure message) is capped in length and reaches its column only through `HistoryRedaction`. Every
/// table is `STRICT`, so an integer column never takes text.
enum HistorySchema {
    /// The version the migrations below bring a file to.
    static let currentVersion = 1

    /// One step from `version - 1` to `version`.
    struct Migration {
        let version: Int
        let sql: String
    }

    /// Every migration, in order; `migrations.last?.version == currentVersion`.
    static let migrations: [Migration] = [Migration(version: 1, sql: version1)]

    /// v0 to v1: the first schema (ofs-5mq.6). Times are integer milliseconds since 1970-01-01 UTC; durations are
    /// integer milliseconds.
    private static let version1 = """
        CREATE TABLE sessions (
            id INTEGER PRIMARY KEY,
            claude_session_id TEXT NOT NULL
                CHECK (length(claude_session_id) BETWEEN 1 AND 128 AND claude_session_id NOT GLOB '*[^A-Za-z0-9_.:-]*'),
            name TEXT CHECK (length(name) <= 200),
            profile TEXT CHECK (length(profile) <= 200),
            started_at INTEGER NOT NULL,
            ended_at INTEGER,
            end_reason TEXT
                CHECK (length(end_reason) BETWEEN 1 AND 32 AND end_reason GLOB '[a-z]*' AND end_reason NOT GLOB '*[^a-z0-9_]*')
        ) STRICT;
        CREATE INDEX sessions_by_claude_session ON sessions (claude_session_id, ended_at);
        CREATE INDEX sessions_by_time ON sessions (started_at);

        CREATE TABLE tool_calls (
            id INTEGER PRIMARY KEY,
            session_id INTEGER NOT NULL REFERENCES sessions (id) ON DELETE CASCADE,
            tab_id TEXT CHECK (length(tab_id) BETWEEN 1 AND 64 AND tab_id NOT GLOB '*[^A-Za-z0-9_.-]*'),
            tool TEXT NOT NULL CHECK (length(tool) BETWEEN 1 AND 32 AND tool GLOB '[a-z]*' AND tool NOT GLOB '*[^a-z0-9_]*'),
            mode TEXT CHECK (length(mode) BETWEEN 1 AND 32 AND mode GLOB '[a-z]*' AND mode NOT GLOB '*[^a-z0-9_]*'),
            phase TEXT NOT NULL CHECK (phase IN ('call', 'start', 'end')),
            description TEXT NOT NULL CHECK (length(description) <= 500),
            outcome TEXT NOT NULL
                CHECK (length(outcome) BETWEEN 1 AND 32 AND outcome GLOB '[a-z]*' AND outcome NOT GLOB '*[^a-z0-9_]*'),
            started_at INTEGER NOT NULL,
            duration_ms INTEGER NOT NULL CHECK (duration_ms >= 0)
        ) STRICT;
        CREATE INDEX tool_calls_by_session ON tool_calls (session_id, started_at);
        CREATE INDEX tool_calls_by_time ON tool_calls (started_at);

        CREATE TABLE visits (
            id INTEGER PRIMARY KEY,
            session_id INTEGER NOT NULL REFERENCES sessions (id) ON DELETE CASCADE,
            tab_id TEXT NOT NULL CHECK (length(tab_id) BETWEEN 1 AND 64 AND tab_id NOT GLOB '*[^A-Za-z0-9_.-]*'),
            visited_at INTEGER NOT NULL,
            kind TEXT NOT NULL CHECK (length(kind) BETWEEN 1 AND 32 AND kind GLOB '[a-z]*' AND kind NOT GLOB '*[^a-z0-9_]*'),
            url TEXT NOT NULL CHECK (length(url) <= 2048),
            title TEXT CHECK (length(title) <= 300),
            redirected_from TEXT CHECK (length(redirected_from) <= 2048),
            failure TEXT CHECK (length(failure) <= 300)
        ) STRICT;
        CREATE INDEX visits_by_session ON visits (session_id, visited_at);
        CREATE INDEX visits_by_time ON visits (visited_at);

        CREATE TABLE credential_events (
            id INTEGER PRIMARY KEY,
            session_id INTEGER NOT NULL REFERENCES sessions (id) ON DELETE CASCADE,
            occurred_at INTEGER NOT NULL,
            tool TEXT NOT NULL CHECK (length(tool) BETWEEN 1 AND 32 AND tool GLOB '[a-z]*' AND tool NOT GLOB '*[^a-z0-9_]*'),
            origin TEXT NOT NULL CHECK (length(origin) <= 300 AND (origin = 'null' OR (origin GLOB '[a-z]*://?*'
                AND substr(origin, instr(origin, '://') + 3) NOT GLOB '*[/?#@ ]*'))),
            item_id TEXT CHECK (length(item_id) BETWEEN 1 AND 128 AND item_id NOT GLOB '*[^A-Za-z0-9_.:-]*'),
            outcome TEXT NOT NULL
                CHECK (length(outcome) BETWEEN 1 AND 32 AND outcome GLOB '[a-z]*' AND outcome NOT GLOB '*[^a-z0-9_]*')
        ) STRICT;
        CREATE INDEX credential_events_by_session ON credential_events (session_id, occurred_at);
        CREATE INDEX credential_events_by_time ON credential_events (occurred_at);

        CREATE TABLE handoffs (
            id INTEGER PRIMARY KEY,
            session_id INTEGER NOT NULL REFERENCES sessions (id) ON DELETE CASCADE,
            handoff_number INTEGER CHECK (handoff_number >= 0),
            event TEXT NOT NULL CHECK (length(event) BETWEEN 1 AND 32 AND event GLOB '[a-z]*' AND event NOT GLOB '*[^a-z0-9_]*'),
            occurred_at INTEGER NOT NULL,
            duration_ms INTEGER CHECK (duration_ms >= 0),
            refused_actions INTEGER CHECK (refused_actions >= 0)
        ) STRICT;
        CREATE INDEX handoffs_by_session ON handoffs (session_id, occurred_at);
        CREATE INDEX handoffs_by_time ON handoffs (occurred_at);

        CREATE TABLE resource_samples (
            id INTEGER PRIMARY KEY,
            session_id INTEGER REFERENCES sessions (id) ON DELETE CASCADE,
            sampled_at INTEGER NOT NULL,
            footprint_bytes INTEGER CHECK (footprint_bytes >= 0),
            cpu_percent REAL CHECK (cpu_percent >= 0),
            process_count INTEGER CHECK (process_count >= 0),
            loaded_tabs INTEGER CHECK (loaded_tabs >= 0)
        ) STRICT;
        CREATE INDEX resource_samples_by_session ON resource_samples (session_id);
        CREATE INDEX resource_samples_by_time ON resource_samples (sampled_at);
        """
}
