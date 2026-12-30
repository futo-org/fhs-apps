#!/usr/bin/env bash
set -euo pipefail

repo="repos/$GH_REPO"
run=$(jq -er '.workflow_run.id' "$GITHUB_EVENT_PATH")
attempt=$(jq -er '.workflow_run.run_attempt' "$GITHUB_EVENT_PATH")
sha=$(jq -er '.workflow_run.head_sha' "$GITHUB_EVENT_PATH")
head=$(jq -er '.workflow_run | .head_repository.owner.login + ":" + .head_branch' "$GITHUB_EVENT_PATH")
job=$(gh api "$repo/actions/runs/$run/attempts/$attempt/jobs?per_page=100" \
  | jq -r '.jobs | map(select(.name == "Upstream Compose")) | select(length == 1) | first | [.id, .conclusion] | @tsv')
read -r job_id result <<< "$job"
case "$result" in
  failure | timed_out | success | skipped) ;;
  *) exit 0 ;;
esac

pr=$(gh api --method GET "$repo/pulls" -f head="$head" | jq -r --slurpfile event "$GITHUB_EVENT_PATH" '
  $event[0].workflow_run as $run
  | map(select(.head.repo.id == $run.head_repository.id and .head.ref == $run.head_branch and .head.sha == $run.head_sha)
        | select(($run.pull_requests | length) == 0 or .number == $run.pull_requests[].number))
  | select(length == 1) | .[0].number')
[[ -n $pr ]] || exit 0

comment=$(gh api --paginate "$repo/issues/$pr/comments?per_page=100" | jq -sr '
  [.[][] | select(.user.login == "github-actions[bot]") | .id as $id
   | (.body // "") | capture("\\A<!-- fhs:upstream-compose (?<run>[0-9]+) (?<attempt>[0-9]+) -->")
   | [$id, .run, .attempt]] | first // [0, 0, 0] | @tsv')
read -r id previous retry <<< "$comment"
if ((previous > run || (previous == run && retry > attempt))); then
  exit 0
fi

case "$result" in
  failure)
    work=$(mktemp -d)
    trap 'rm -rf "$work"' EXIT
    report="$work/report.jsonl"
    if gh run download "$run" --name "upstream-compose-$attempt" --dir "$work" \
      && [[ -f $report && ! -L $report && $(wc -c < "$report") -le 1048576 ]] \
      && details=$(jq -ser -f "$(dirname "$0")/comment-upstream.jq" "$report"); then
      message=$'### Upstream Compose failed\n\n'"$details"
    else
      message="Upstream Compose failed. CI could not complete the report. Check the job log for details."
    fi
    ;;
  timed_out) message="Upstream Compose timed out. Retry the comparison." ;;
  success) message="Upstream Compose passed." ;;
  skipped) message="Upstream Compose was skipped for this commit." ;;
esac

if ((id)); then
  method=PATCH
  endpoint="$repo/issues/comments/$id"
elif [[ $result == failure || $result == timed_out ]]; then
  method=POST
  endpoint="$repo/issues/$pr/comments"
else
  exit 0
fi

url="${GITHUB_SERVER_URL:-https://github.com}/$GH_REPO/actions/runs/$run/job/$job_id"
body="<!-- fhs:upstream-compose $run $attempt -->
$message

[Upstream Compose log for \`${sha:0:7}\`]($url)"
jq -cn --arg body "$body" '{body: $body}' | gh api --method "$method" "$endpoint" --input - > /dev/null
