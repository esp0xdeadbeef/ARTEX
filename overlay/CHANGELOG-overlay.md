<!-- overlay change log: newest first -->

- 2026-12-28: sync-upstream: exclude upstream workflow files so new upstream
  workflows (`.github/workflows/stale.yml`) no longer fail the push with
  `GITHUB_TOKEN` lacking `workflows` permission; only reviewed overlay
  workflows land in `main`.

- 2026-11-30: fork converted to overlay + generated main (sync workflow introduced).
