# AGENTS.md

Instructions for coding agents working on `.github`, the shared standard for the joaocarmo repositories. [README.md](README.md) describes each file and the script.

## Before you finish

Run these and report each result:

```sh
shellcheck sync.sh
./sync.sh self-test
```

## Limits

- Run only `./sync.sh check` and `./sync.sh self-test` on your own. `settings` and `protect` change live repositories, so ask first.
- Never merge a PR or weaken a check to make it pass.
- Never edit `.github/workflows/actions.lock` by hand. Run `gh actions-lock` after you change a `uses:` line.

## Rules

- The files here are public, and GitHub shows the community files in other repositories. Keep them free of details about 1 project.
- `.editorconfig` and `dependabot-auto-merge.yml` are reference copies. After you change one, list the repositories that need the same change in the PR.
- A new comparison in `sync.sh` needs a case in `self_test`.
- Docs use British English. Code and commit messages use American English. Use Conventional Commits.
