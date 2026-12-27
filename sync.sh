#!/usr/bin/env bash
# Compares the repositories in repos.json with the standard, and applies the GitHub settings.
set -euo pipefail
# Without this, a failed request inside $(...) would pass as "no differences".
shopt -s inherit_errexit
cd "$(dirname "$0")"

OWNER=joaocarmo
AUTO_MERGE=.github/workflows/dependabot-auto-merge.yml

usage() {
  cat >&2 <<'USAGE'
Usage:
  ./sync.sh check [repository]     Print every difference. Changes nothing. Exits 1 if there are any.
  ./sync.sh settings [repository]  Apply the repository settings and labels. Deletes no label.
  ./sync.sh protect <repository>   Turn on CodeQL and make ruleset.json the only ruleset.
                                   Open PRs must already report the required checks.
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
normalize_ruleset() {
  jq '{name, target, enforcement, bypass_actors, conditions,
       types: ([.rules[].type] | sort),
       rules: (.rules | map({(.type): (.parameters // true)}) | add)}
      | if .rules.required_status_checks
        then .rules.required_status_checks.required_status_checks |= sort_by(.context)
        else . end'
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

diff_repository() {
  local name=$1 api="repos/$OWNER/$1" entry feature ids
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

  ids=$(gh api "$api/rulesets" --jq '.[].id')
  if [[ $(wc -w <<<"$ids") -eq 1 ]]; then
    diff_json "$(normalize_ruleset <ruleset.json)" "$(gh api "$api/rulesets/$ids" | normalize_ruleset)" | sed 's/^/ruleset /'
  else
    echo "rulesets: expected 1, found $(wc -w <<<"$ids" | tr -d ' ')"
  fi

  diff_json "$(<labels.json)" "$(gh api --paginate "$api/labels?per_page=100" | jq -s add | normalize_labels)" | sed 's/^/label /'

  [[ $(file "$name" .editorconfig) == "$(<.editorconfig)" ]] || echo '.editorconfig differs'
  if [[ $(jq -r '.updater // "dependabot"' <<<"$entry") == dependabot ]]; then
    [[ $(file "$name" "$AUTO_MERGE") == "$(<"$AUTO_MERGE")" ]] || echo "$AUTO_MERGE differs"
    diff_dependabot "$(file "$name" .github/dependabot.yml)" | sed 's/^/dependabot.yml: /'
  fi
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
  local name=$1 entry api rulesets current id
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

  # The standard ruleset goes in before any other goes out, so the branch stays protected.
  rulesets=$(gh api "$api/rulesets")
  current=$(jq -r '.[] | select(.name == "main") | .id' <<<"$rulesets")
  if [[ -n $current ]]; then
    gh api -X PUT "$api/rulesets/$current" --input ruleset.json >/dev/null
  else
    gh api -X POST "$api/rulesets" --input ruleset.json >/dev/null
  fi
  for id in $(jq -r '.[] | select(.name != "main") | .id' <<<"$rulesets"); do
    gh api -X DELETE "$api/rulesets/$id"
  done
  echo "$name: CodeQL and ruleset applied"
}

expect() {
  [[ $2 == "$3" ]] || { printf 'FAIL %s\n  expected: %s\n  found:    %s\n' "$1" "$2" "$3" >&2; exit 1; }
}

self_test() {
  local ruleset good labels
  jq empty repos.json settings.json labels.json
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
