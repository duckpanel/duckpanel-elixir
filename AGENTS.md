# Duckpanel Elixir SDK

**Before doing anything else, read `PREFERENCES.md` in the repo root if it exists.** It holds the local working rules and where plans and specs live. It is gitignored and never committed.

The device client targets [contract 1.2](https://github.com/duckpanel/sdk-contract/blob/main/SPEC.md) and the server client targets [contract 1.3](https://github.com/duckpanel/sdk-contract/blob/main/SPEC.md). Record the version each meets after conformance passes.

Use a separate worktree on `planN-<slug>` from `main` for each approved plan.
Write a failing test first, make it pass and commit once per task.
Run `./scripts/check.sh` locally. There is no CI.
Open a PR into `main`. The owner merges after a demo.
