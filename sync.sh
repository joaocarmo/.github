#!/usr/bin/env bash
# Compares the repositories in repos.json with the standard, and applies the GitHub settings.
set -euo pipefail
# Without this, a failed request inside $(...) would pass as "no differences".
shopt -s inherit_errexit
cd "$(dirname "$0")"

OWNER=joaocarmo
AUTO_MERGE=.github/workflows/dependabot-auto-merge.yml
RULESETS=(ruleset.json ruleset-tags.json)

usage() {
  cat >&2 <<'USAGE'
Usage:
  ./sync.sh check [repository]     Print every difference. Changes nothing. Exits 1 if there are any.
  ./sync.sh settings [repository]  Apply the repository settings and labels. Deletes no label.
  ./sync.sh protect <repository>   Turn on CodeQL, and make the standard rulesets and Actions policy the only ones.
                                   Open PRs must already report the required checks.
                                   Every workflow must already be in actions.lock.
  ./sync.sh self-test              Test the comparison. Needs no network.
USAGE
  exit 2
}

# Prints 1 line for each value of $1 that differs in $2. Extra keys in $2 are ignored.
# Compares arrays as a whole.
diff_json() {
  jq -rn --argjson want "$1" --argjson have "$2" '
    $want
    | paths(type != "object")
    | select(all(.[]; type == "string"))
    | . as $path
    | ($want | getpath($path)) as $w
    | ($have | getpath($path)) as $h
    | select($w != $h)
    | "\($path | join(".")): expected \($w | tojson), found \($h | tojson)"'
}

# Turns the rules array into an object, so that order does not matter and an extra rule shows.
# Takes a ruleset or an Actions policy.
normalize_ruleset() {
  jq '{name, target, enforcement, bypass_actors, conditions,
       types: ([.rules[].type] | sort),
       rules: (.rules | map({(.type): (.parameters // true)}) | add)}
      | if .rules.required_status_checks
        then .rules.required_status_checks.required_status_checks |= sort_by(.context)
        else . end
      # In a fork, GitHub adds this default to the update rule.
      | if .rules.update == {update_allows_fetch_and_merge: false} then .rules.update = true else . end'
}

# Prints a line for each Dependabot value that must be the same in every repository.
diff_dependabot() {
  local text=$1 ecosystems
  ecosystems=$(grep -c 'package-ecosystem:' <<<"$text" || true)
  [[ $(grep -cE "interval: ['\"]?weekly" <<<"$text" || true) == "$ecosystems" ]] || echo 'every ecosystem must be weekly'
  [[ $(grep -cE 'default-days: 7$' <<<"$text" || true) == "$ecosystems" ]] || echo 'every ecosystem needs a 7-day cooldown'
  [[ $(grep -cE "assignees: \[['\"]?${OWNER}['\"]?\]" <<<"$text" || true) == "$ecosystems" ]] || echo "every ecosystem must assign $OWNER"
  grep -qE "package-ecosystem: ['\"]?github-actions" <<<"$text" || echo 'github-actions is missing'
}

# Prints the id and name of each ruleset or policy in the list $1 that the given files do not define.
others() {
  jq -r --argjson names "$(jq -sc 'map(.name)' "${@:2}")" \
    '.[] | select(.name | IN($names[]) | not) | "\(.id) \(.name)"' <<<"$1"
}

# Takes a line with the name and pnpm version of each repository. Prints them all if the versions differ.
diff_versions() {
  if [[ $(cut -d' ' -f2 <<<"$1" | sort -u | wc -l) -gt 1 ]]; then echo "$1"; fi
}

# Turns the labels from the API into the shape of labels.json.
normalize_labels() { jq -c 'map({(.name): {color, description}}) | add // {}'; }

entry() { jq -ce --arg name "$1" '.[] | select(.name == $name)' repos.json; }

names() {
  if [[ -n ${1:-} ]]; then
    entry "$1" >/dev/null || { echo "$1 is not in repos.json" >&2; exit 2; }
    echo "$1"
  else
    jq -r '.[].name' repos.json
  fi
}

setting() { jq -c ".$1" settings.json; }

merge_settings_only() { [[ $(jq '.mergeSettingsOnly // false' <<<"$1") == true ]]; }

# The repository fields for 1 entry of repos.json.
wanted_repository() {
  jq -c --argjson entry "$1" \
    'if $entry.mergeSettingsOnly then .merge else .merge * .repository * ($entry.repository // {}) end' settings.json
}

# Prints a file from the default branch, or nothing if it does not exist.
file() { gh api -H 'Accept: application/vnd.github.raw' "repos/$OWNER/$1/contents/$2" 2>/dev/null || true; }

# The rulesets or Actions policies at an API path, as an array.
list() { gh api "$1" | jq -c 'if type == "array" then . else .policies end'; }

# The id of the entry in the list $1 with the same name as the file $2.
id_of() { jq -r --arg name "$(jq -r .name "$2")" '.[] | select(.name == $name) | .id' <<<"$1"; }

# Prints every difference between the rulesets or policies at the API path $1 and the given files.
diff_rules() {
  local api=$1 current file id
  current=$(list "$api")
  for file in "${@:2}"; do
    id=$(id_of "$current" "$file")
    if [[ -n $id ]]; then
      diff_json "$(normalize_ruleset <"$file")" "$(gh api "$api/$id" | normalize_ruleset)" | sed "s/^/$file /"
    else
      echo "$file is not applied"
    fi
  done
  others "$current" "${@:2}" | sed 's/^/unexpected ruleset or policy: /'
}

# Makes the given files the only rulesets or policies at the API path $1.
apply_rules() {
  local api=$1 current file id
  current=$(list "$api")
  # The standard goes in before anything else goes out, so the repository stays protected.
  for file in "${@:2}"; do
    id=$(id_of "$current" "$file")
    if [[ -n $id ]]; then
      gh api -X PUT "$api/$id" --input "$file" >/dev/null
    else
      gh api -X POST "$api" --input "$file" >/dev/null
    fi
  done
  others "$current" "${@:2}" | while read -r id _; do
    gh api -X DELETE "$api/$id"
  done
}

diff_repository() {
  local name=$1 api="repos/$OWNER/$1" entry feature
  entry=$(entry "$name")
  diff_json "$(wanted_repository "$entry")" "$(gh api "$api")"
  if merge_settings_only "$entry"; then return; fi

  diff_json "$(setting actions)" "$(gh api "$api/actions/permissions")" | sed 's/^/actions /'
  diff_json "$(setting forks)" "$(gh api "$api/actions/permissions/fork-pr-contributor-approval")" | sed 's/^/forks /'
  diff_json "$(setting workflow)" "$(gh api "$api/actions/permissions/workflow")" | sed 's/^/actions /'
  diff_json "$(setting codeql)" "$(gh api "$api/code-scanning/default-setup")" | sed 's/^/codeql /'
  for feature in automated-security-fixes private-vulnerability-reporting immutable-releases; do
    diff_json '{"enabled":true}' "$(gh api "$api/$feature")" | sed "s/^/$feature /"
  done
  gh api "$api/vulnerability-alerts" >/dev/null 2>&1 || echo 'vulnerability-alerts: off'

  diff_rules "$api/rulesets" "${RULESETS[@]}"
  diff_rules "$api/actions/policies" policy.json

  diff_json "$(<labels.json)" "$(gh api --paginate "$api/labels?per_page=100" | jq -s add | normalize_labels)" | sed 's/^/label /'

  [[ $(file "$name" .editorconfig) == "$(<.editorconfig)" ]] || echo '.editorconfig differs'
  if [[ $(jq -r '.updater // "dependabot"' <<<"$entry") == dependabot ]]; then
    [[ $(file "$name" "$AUTO_MERGE") == "$(<"$AUTO_MERGE")" ]] || echo "$AUTO_MERGE differs"
    diff_dependabot "$(file "$name" .github/dependabot.yml)" | sed 's/^/dependabot.yml: /'
  fi
}

# Prints a line with the name and pnpm version of each repository that sets one.
pnpm_versions() {
  local name
  for name in $(jq -r '.[] | select(.mergeSettingsOnly | not) | .name' repos.json); do
    file "$name" package.json | jq -r --arg name "$name" \
      '.packageManager // empty | "\($name) \(split("+")[0])"'
  done
}

check() {
  local name names differences status=0
  names=$(names "${1:-}")
  for name in $names; do
    differences=$(diff_repository "$name")
    if [[ -n $differences ]]; then
      status=1
      printf '%s\n  %s\n' "$name" "${differences//$'\n'/$'\n'  }"
    else
      echo "$name: ok"
    fi
  done
  # Dependabot does not update packageManager, so the versions drift apart.
  if [[ -z ${1:-} ]]; then
    differences=$(diff_versions "$(pnpm_versions)")
    if [[ -n $differences ]]; then
      status=1
      printf 'pnpm versions differ\n  %s\n' "${differences//$'\n'/$'\n'  }"
    fi
  fi
  return "$status"
}

settings() {
  local name names entry api feature label color description
  names=$(names "${1:-}")
  for name in $names; do
    entry=$(entry "$name")
    api="repos/$OWNER/$name"
    wanted_repository "$entry" | gh api -X PATCH "$api" --input - >/dev/null
    if ! merge_settings_only "$entry"; then
      setting actions | gh api -X PUT "$api/actions/permissions" --input -
      setting forks | gh api -X PUT "$api/actions/permissions/fork-pr-contributor-approval" --input -
      setting workflow | gh api -X PUT "$api/actions/permissions/workflow" --input -
      # Security updates depend on the alerts, so the alerts come first.
      for feature in vulnerability-alerts automated-security-fixes private-vulnerability-reporting immutable-releases; do
        gh api -X PUT "$api/$feature" >/dev/null
      done
      jq -r 'to_entries[] | [.key, .value.color, .value.description] | @tsv' labels.json |
        while IFS=$'\t' read -r label color description; do
          gh label create "$label" --color "$color" --description "$description" --force --repo "$OWNER/$name"
        done
    fi
    echo "$name: settings applied"
  done
}

protect() {
  local name=$1 entry api
  names "$name" >/dev/null
  entry=$(entry "$name")
  api="repos/$OWNER/$name"
  if merge_settings_only "$entry"; then
    echo "$name takes merge settings only" >&2
    exit 2
  fi

  jq -c --argjson entry "$entry" \
    '.codeql + (if $entry.codeqlLanguages then {languages: $entry.codeqlLanguages} else {} end)' settings.json |
    gh api -X PATCH "$api/code-scanning/default-setup" --input - >/dev/null

  apply_rules "$api/rulesets" "${RULESETS[@]}"
  apply_rules "$api/actions/policies" policy.json
  echo "$name: CodeQL, rulesets and Actions policy applied"
}

expect() {
  [[ $2 == "$3" ]] || { printf 'FAIL %s\n  expected: %s\n  found:    %s\n' "$1" "$2" "$3" >&2; exit 1; }
}

self_test() {
  local ruleset good labels
  jq empty repos.json settings.json labels.json policy.json "${RULESETS[@]}"
  expect 'equal values pass' '' "$(diff_json '{"a":{"b":false}}' '{"a":{"b":false},"c":1}')"
  expect 'false is compared' 'a: expected false, found true' "$(diff_json '{"a":false}' '{"a":true}')"
  expect 'a missing key differs' 'a.b: expected true, found null' "$(diff_json '{"a":{"b":true}}' '{}')"
  expect 'part of a string differs' 'a: expected "PR_TITLE", found "COMMIT_OR_PR_TITLE"' \
    "$(diff_json '{"a":"PR_TITLE"}' '{"a":"COMMIT_OR_PR_TITLE"}')"

  ruleset=$(normalize_ruleset <ruleset.json)
  expect 'the order of rules does not matter' '' \
    "$(diff_json "$ruleset" "$(jq '.rules |= reverse' ruleset.json | normalize_ruleset)")"
  expect 'a missing rule differs' 'rules.deletion: expected true, found null' \
    "$(diff_json "$ruleset" "$(jq 'del(.rules[] | select(.type == "deletion"))' ruleset.json | normalize_ruleset)" | grep '^rules')"
  expect 'a bypass differs' 'bypass_actors: expected [], found [1]' \
    "$(diff_json "$ruleset" "$(jq '.bypass_actors = [1]' ruleset.json | normalize_ruleset)")"

  expect 'a disabled policy differs' 'enforcement: expected "active", found "disabled"' \
    "$(diff_json "$(normalize_ruleset <policy.json)" "$(jq '.enforcement = "disabled"' policy.json | normalize_ruleset)")"
  expect 'the standard rulesets are expected' '' \
    "$(others '[{"id":1,"name":"main"},{"id":2,"name":"release-tags"}]' "${RULESETS[@]}")"
  expect 'the default a fork adds to the update rule passes' '' \
    "$(diff_json "$(normalize_ruleset <ruleset-tags.json)" "$(jq '(.rules[] | select(.type == "update")).parameters = {update_allows_fetch_and_merge: false}' ruleset-tags.json | normalize_ruleset)")"
  expect 'an update rule that allows fork syncs differs' 'rules.update: expected true, found {"update_allows_fetch_and_merge":true}' \
    "$(diff_json "$(normalize_ruleset <ruleset-tags.json)" "$(jq '(.rules[] | select(.type == "update")).parameters = {update_allows_fetch_and_merge: true}' ruleset-tags.json | normalize_ruleset)")"
  expect 'another ruleset shows' '2 old' \
    "$(others '[{"id":1,"name":"main"},{"id":2,"name":"old"}]' "${RULESETS[@]}")"

  expect 'equal pnpm versions pass' '' "$(diff_versions $'a pnpm@1.0.0\nb pnpm@1.0.0')"
  expect 'different pnpm versions show' $'a pnpm@1.0.0\nb pnpm@1.0.1' \
    "$(diff_versions $'a pnpm@1.0.0\nb pnpm@1.0.1')"

  good=$(<.github/dependabot.yml)
  expect 'the Dependabot config passes' '' "$(diff_dependabot "$good")"
  expect 'another cooldown fails' 'every ecosystem needs a 7-day cooldown' \
    "$(diff_dependabot "${good/default-days: 7/default-days: 70}")"
  expect 'a missing assignee fails' "every ecosystem must assign $OWNER" \
    "$(diff_dependabot "$(grep -v assignees <<<"$good")")"
  expect 'a missing file fails' 'github-actions is missing' "$(diff_dependabot '')"

  labels=$(jq -c 'to_entries | map({name: .key} + .value)' labels.json)
  expect 'an extra label passes' '' \
    "$(diff_json "$(<labels.json)" "$(jq '. + [{name: "extra"}]' <<<"$labels" | normalize_labels)")"
  expect 'another label color differs' 'bug.color: expected "d73a4a", found "000000"' \
    "$(diff_json "$(<labels.json)" "$(jq 'map(if .name == "bug" then .color = "000000" else . end)' <<<"$labels" | normalize_labels)")"
  expect 'a missing label differs' 'bug.color: expected "d73a4a", found null' \
    "$(diff_json "$(<labels.json)" "$(jq 'map(select(.name != "bug"))' <<<"$labels" | normalize_labels)" | grep color)"

  expect 'an entry can take merge settings only' null \
    "$(wanted_repository '{"mergeSettingsOnly":true}' | jq -c .security_and_analysis)"
  expect 'an entry can add a setting' true \
    "$(wanted_repository '{"repository":{"has_issues":true}}' | jq -c .has_issues)"
  echo 'self-test passed'
}

case ${1:-} in
  check) check "${2:-}" ;;
  settings) settings "${2:-}" ;;
  protect) if [[ -n ${2:-} ]]; then protect "$2"; else usage; fi ;;
  self-test) self_test ;;
  *) usage ;;
esac
