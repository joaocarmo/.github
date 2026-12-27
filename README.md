# .github

The shared standard for my public repositories: default community files, GitHub settings and a script that finds differences.

## Default community files

GitHub shows these in every public repository of mine that has no file of its own:[^1]

- [SECURITY.md](SECURITY.md)
- [CODE_OF_CONDUCT.md](CODE_OF_CONDUCT.md)
- [Issue forms](.github/ISSUE_TEMPLATE) and the [PR template](.github/PULL_REQUEST_TEMPLATE.md)

A repository with its own `ISSUE_TEMPLATE` folder uses none of the default issue forms.

## The standard

| File | What it sets |
|---|---|
| [repos.json](repos.json) | The repositories, and where one departs from the standard |
| [settings.json](settings.json) | Merging, security features, GitHub Actions and CodeQL |
| [labels.json](labels.json) | The labels for issues and PRs. A repository can have more |
| [ruleset.json](ruleset.json) | The rules for the default branch. Nobody can bypass them |
| [ruleset-tags.json](ruleset-tags.json) | Nobody can move or delete a `v*` tag |
| [policy.json](policy.json) | GitHub runs a workflow only if `actions.lock` covers its actions |
| [.editorconfig](.editorconfig) | The same file in every repository |
| [dependabot-auto-merge.yml](.github/workflows/dependabot-auto-merge.yml) | The same workflow in every repository that uses Dependabot |

Every `dependabot.yml` also has a weekly schedule, a 7-day cooldown, me as the assignee and an entry for `github-actions`. Groups and ignored packages can differ.

The JavaScript repositories use the same pnpm version in `packageManager`. Dependabot does not update that field.

## Use the script

`sync.sh` needs Bash 4.4 or later, [`jq`](https://jqlang.org) and [`gh`](https://cli.github.com), signed in as an admin of the repositories. It runs on your machine, so CI holds no admin token.

```sh
./sync.sh check                    # print every difference, change nothing
./sync.sh check vcard-creator      # the same, for 1 repository
./sync.sh settings vcard-creator   # apply settings.json and labels.json
./sync.sh protect vcard-creator    # turn on CodeQL, apply the rulesets and the policy
```

The script never changes files in another repository. Fix those with a PR there.

Before you run `protect`, make sure that the repository's CI reports the checks `check` and `lockfile`. The ruleset requires both, so without them no PR can merge. Also run `gh actions-lock` there first, because the policy blocks every workflow that `actions.lock` does not cover.

`protect` deletes any other ruleset or Actions policy in the repository.

## Add a repository

1. Add it to `repos.json`.
2. Copy `.editorconfig`, the auto-merge workflow and `dependabot.yml`, and add the package ecosystems it uses.
3. Add a `check` job that needs every other required job, and a `lockfile` job.
4. Run `settings`, then `protect`, then `check`.

## Licence

[MIT](LICENSE). The code of conduct is adapted from the Contributor Covenant and licensed under CC BY-SA 4.0.

[^1]: GitHub Docs, "Creating a default community health file". <https://docs.github.com/en/communities/setting-up-your-project-for-healthy-contributions/creating-a-default-community-health-file>
