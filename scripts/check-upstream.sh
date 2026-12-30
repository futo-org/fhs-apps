#!/usr/bin/env bash
set -euo pipefail

cd "$(dirname "$0")/.."
head=""
if [[ -n ${HEAD_REF:-} ]]; then
  head=$(git rev-parse --verify --end-of-options "$HEAD_REF^{commit}")
fi
base=$(git merge-base "${BASE_REF:-origin/master}" "${head:-HEAD}")
failed=0
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

if [[ -n ${UPSTREAM_REPORT:-} ]]; then
  : > "$UPSTREAM_REPORT"
fi

fail() {
  echo "error: $app: $*" >&2
  if [[ -n ${UPSTREAM_REPORT:-} ]]; then
    jq -cn --arg app "$app" --arg error "$*" '{app: $app, error: $error}' >> "$UPSTREAM_REPORT"
  fi
  exit 1
}

fetch() {
  curl -q --fail --silent --show-error --location --proto '=https' --retry 2 --max-time 30 --max-filesize 2097152 "$1"
}

compose() {
  docker compose --env-file /dev/null -p upstream -f "$1" config --no-interpolate --no-env-resolution --no-path-resolution --format json \
    | jq -e 'if .services | length > 0 then . else error("no services in Compose") end'
}

tag() {
  jq -er --argjson source "$source" '
    [.services[$source.services[]] | (.image // "") | sub("@.*"; "")
     | if test(":[a-zA-Z0-9_][a-zA-Z0-9_.-]*$") then split(":") | last else null end] | unique
    | if length == 1 and .[0] then .[0]
      else error("expected one tag for \($source.services | join(", "))") end' "$1"
}

revision() {
  local ref
  case $kind in
    release | tag)
      jq -r --arg tag "$1" '(.prefix // "") + $tag' <<< "$source"
      return
      ;;
    docs)
      if [[ $1 == "$from" ]]; then
        if git cat-file -e "$base:$review" 2> /dev/null; then
          ref=$(git show "$base:$review" | jq -er .revision)
        else
          ref=$(jq -er .baseline <<< "$source")
        fi
      else
        ref=$(fetch "https://api.github.com/repos/$repo/commits?path=$file&per_page=1" | jq -er '.[0].sha')
      fi
      ;;
    image)
      ref=$(docker buildx imagetools inspect --raw "$(jq -er .image <<< "$source"):$1" \
        | jq -er '.manifests[] | select(.platform.os == "linux" and .platform.architecture == "amd64")
          | .annotations["org.opencontainers.image.revision"]')
      ;;
    *) fail "unknown source $kind" ;;
  esac
  [[ $ref =~ ^[0-9a-f]{40}$ ]] || fail "no upstream revision for $1"
  echo "$ref"
}

extract_example() {
  awk -v heading="$(jq -r '.heading // ""' <<< "$source")" '
    !inside && /^#+ / { found = ($0 == heading); next }
    !inside && (heading == "" || found) && /^```ya?ml[[:space:]]*$/ { inside = 1; next }
    inside && /^```[[:space:]]*$/ { closed = 1; exit }
    inside { print }
    END { if (!closed) exit 1 }
  '
}

upstream() {
  local ref=$1 dir=$2 url env_file
  mkdir -p "$dir"
  url="https://raw.githubusercontent.com/$repo/$ref"
  if [[ $kind == release ]]; then
    url="https://github.com/$repo/releases/download/$ref"
  fi

  echo "  $url/$file"
  fetch "$url/$file" > "$dir/source" || fail "cannot fetch $file at $ref"
  if [[ $file == *.md ]]; then
    extract_example < "$dir/source" > "$dir/compose.yml" || fail "missing Compose example at $ref"
  else
    mv "$dir/source" "$dir/compose.yml"
  fi
  compose "$dir/compose.yml" > "$dir/config" || fail "invalid Compose at $ref"

  while read -r env_file; do
    [[ -n $env_file ]] || continue
    fetch "$url/$env_file" > "$dir/env" || fail "cannot fetch $env_file at $ref"
    jq -Rn --arg file "${env_file##*/}" '
      [inputs | sub("\\r$"; "") | select(test("^\\s*(#|$)") | not)
       | if test("^[A-Za-z_][A-Za-z_0-9]*=") then split("=")
         | {key: ($file + "." + .[0]), value: (.[1:] | join("="))}
         else error("invalid environment example in " + $file) end] | from_entries' < "$dir/env" \
      || fail "invalid $env_file at $ref"
  done <<< "$(jq -r '.env[]?' <<< "$source")" > "$dir/examples"
  jq --slurpfile examples "$dir/examples" '.examples = ($examples | add // {})' "$dir/config" > "$dir.json"
}

check_app() {
  local app=$1 path="$1/latest/docker-compose.yml" review=".github/upstream-reviews/$1.json"
  local source kind repo file from to old new pin=""
  [[ $app =~ ^[a-z0-9][a-z0-9-]*$ ]] || fail "invalid app id"
  if ! git cat-file -e "$base:$path" 2> /dev/null; then
    echo "$app has no previous release"
    return
  fi
  if git diff --quiet "$base" ${head:+"$head"} -- "$path"; then
    return
  fi

  source=$(jq -ce --arg app "$app" '.[$app]' .github/upstreams.json) || fail "missing upstream source"
  kind=$(jq -er .source <<< "$source") || fail "missing source type in .github/upstreams.json"
  repo=$(jq -er .repo <<< "$source") || fail "missing repository in .github/upstreams.json"
  file=$(jq -er .file <<< "$source") || fail "missing file in .github/upstreams.json"
  git show "$base:$path" > "$work/before.yml" || fail "cannot read published $path"
  if [[ -n $head ]]; then
    git show "$head:$path" > "$work/after.yml" || fail "cannot read proposed $path"
  else
    cp "$path" "$work/after.yml" || fail "cannot read proposed $path"
  fi
  compose "$work/before.yml" > "$work/base.json" || fail "invalid published Compose in $path"
  compose "$work/after.yml" > "$work/proposal.json" || fail "invalid proposed Compose in $path"
  from=$(tag "$work/base.json") || fail "missing or mixed published image tags"
  to=$(tag "$work/proposal.json") || fail "missing or mixed proposed image tags"
  if [[ $from == "$to" ]]; then
    echo "$app image tag unchanged"
    return
  fi

  echo "$app $from → $to"
  old=$(revision "$from")
  new=$(revision "$to")
  upstream "$old" "$work/old"
  upstream "$new" "$work/new"
  if [[ $kind == docs ]]; then
    pin=$new
  fi
  local record=/dev/null
  if [[ -n $head ]]; then
    if git cat-file -e "$head:$review" 2> /dev/null; then
      record="$work/review.json"
      git show "$head:$review" > "$record" || fail "cannot read $review"
    fi
  elif [[ -f $review ]]; then
    record=$review
  fi
  jq -ne --argjson source "$source" --arg from "$from" --arg to "$to" --arg revision "$pin" --slurpfile review "$record" \
    --slurpfile old "$work/old.json" --slurpfile new "$work/new.json" --slurpfile proposal "$work/proposal.json" \
    -f scripts/upstream.jq > "$work/report" || fail "cannot compare changes, check $review"
  jq -r 'if .lines == [] then "No upstream Compose changes" else .lines[] end' "$work/report"
  if jq -e .pending "$work/report" > /dev/null; then
    echo "Apply outstanding changes in $path. Record the reviewed revision and any exceptions in $review"
    jq .record "$work/report"
    if [[ -n ${UPSTREAM_REPORT:-} ]]; then
      jq -c --arg app "$app" '.record + {app: $app, examples} | .changes |= with_entries(select(.value.reason == ""))' \
        "$work/report" >> "$UPSTREAM_REPORT"
    fi
    failed=1
  fi
}

if (($#)); then
  check_app "$1"
else
  git diff --name-only --no-renames -z "$base" ${head:+"$head"} -- '*/latest/docker-compose.yml' ':(exclude)_*' > "$work/paths"
  while IFS= read -r -d '' path; do
    check_app "${path%%/*}"
  done < "$work/paths"
fi
exit "$failed"
