# Repository Instructions

## Scope

This repository contains a macOS-only guard for Codex's local SQLite log database. Keep the project focused on diagnosing and stopping writes to `~/.codex/logs_2.sqlite`.

## Structure

- `README.md`: user-facing overview and quick start.
- `docs/manual.md`: complete diagnosis, installation, recovery, and rollback guide.
- `scripts/`: production guard scripts.
- `launchd/`: portable LaunchAgent templates. Use `__HOME__` for user-specific paths.
- `tests/`: isolated tests that must never modify the real Codex database.

## Rules

- Never include personal paths, credentials, tokens, database copies, or generated state.
- Tests must use temporary SQLite databases.
- Changes to trigger behavior, WAL handling, notifications, or launchd configuration must update both `README.md` and `docs/manual.md`.
- Preserve the warning that the trigger blocks all inserts into `logs`, not only TRACE.
- Do not add network calls, model calls, telemetry, or third-party runtime dependencies.

## Validation

Run before every commit:

```bash
./tests/run.sh
```
