# Watch Stats source tests

Run `bash app/Tests/WatchStatsOwnerSourceUnit/run.sh` from the repository root on a Mac with Swift 6. The script uses a temporary directory beneath `TMPDIR` and removes it on exit. All inputs are synthetic.

The first executable tests the calendar and search against dated history, current and retained positions, mark ties, episode aliases, removals, UTC boundaries and 100,000 records. It uses the production JSON type and identity helper extracted from their source files. The standalone test has no player or account dependency.

The second executable exercises the actual visit, presentation and ownership epoch with controllable viewer and snapshot readers. It verifies denial before reads, retirement during profile mutation, return to the original profile, source replacement during capture, cancellation and history-only erasure during a pending projection. `ModelFixtureSuffix.swift` is a regular extension compiled alongside the model.

The test doubles supply admission outcomes. Device UI, authentication, persistence and sync behavior require separate integration checks. The historical bucket files are unused by the active reader.
