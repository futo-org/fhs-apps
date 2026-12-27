#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "$0")/testing.sh"

export FIXTURES="$test_root" PATH="$test_root:$PATH" GH_REPO=example/apps GITHUB_EVENT_PATH="$test_root/event"
cat > "$test_root/gh" << 'GH'
#!/usr/bin/env bash
set -eu
cd "$FIXTURES"
case "$*" in
  "api repos/example/apps/actions/runs/123/attempts/"[12]"/jobs?per_page=100") cat jobs ;;
  "api --method GET repos/example/apps/pulls -f head=owner:renovate/immich") cat pulls ;;
  "api --paginate repos/example/apps/issues/51/comments?per_page=100") cat comments ;;
  "run download 123 --name upstream-compose-2 --dir "*)
    [[ -f report ]] || exit 1
    cp report "${!#}/report.jsonl"
    ;;
  "api --method POST repos/example/apps/issues/51/comments --input -" | "api --method PATCH repos/example/apps/issues/comments/17 --input -")
    echo "$3 $4" >> writes
    jq -er .body > body
    ;;
  *) echo "unexpected request $*" >&2; exit 99 ;;
esac
GH
chmod +x "$test_root/gh"
cd "$test_root"
cat > event << 'JSON'
{"workflow_run":{"id":123,"run_attempt":2,"head_sha":"abcdef1234","head_branch":"renovate/immich","head_repository":{"id":7,"owner":{"login":"owner"}},"pull_requests":[]}}
JSON
echo '[{"number":51,"head":{"sha":"abcdef1234","ref":"renovate/immich","repo":{"id":7}}}]' > pulls
echo '{"jobs":[{"id":456,"name":"Upstream Compose","conclusion":"failure"}]}' > "jobs"
echo '[{"id":3,"user":{"login":"someone"},"body":"<!-- fhs:upstream-compose 123 1 -->"},{"id":4,"user":{"login":"github-actions[bot]"},"body":"Released"}]' > comments
cat > report << 'JSON'
{"app":"immich","from":"v3.4.2","to":"v4.0.0","changes":{"database.image":{"before":"postgres:14","after":"postgres:19","fhs":"postgres:14"},"server.volumes./cache":{"before":{"absent":true},"after":{"source":"./cache","type":"bind"},"fhs":{"absent":true}}}}
{"app":"second","error":"cannot fetch compose.yml at v2"}
JSON

post() {
  : > writes
  : > body
  run bash "$scripts_dir/comment-upstream.sh"
  assert_equal "$1" "$status $(cat writes)" "0 $2"
}

post "a fork failure creates a comment without touching other comments" 'POST repos/example/apps/issues/51/comments'
assert_equal "the comment identifies the commit" "$(grep -Fc 'abcdef1' body)" 1
assert_equal "the PR shows the actual upstream and packaged values" "$(grep -F 'database.image' body)" $'| `database.image` | `postgres:14` | `postgres:19` | `postgres:14` |'
assert_equal "the comment names a missing mount" "$(grep -Fc 'server.volumes./cache' body)" 1
assert_equal "the missing mount shows what to add" "$(grep -Fc './cache' body)" 1
assert_equal "the comment links directly to the failed job" "$(grep -Fc 'https://github.com/example/apps/actions/runs/123/job/456' body)" 1
assert_equal "the comment tells the author how to check a fix" "$(grep -Fc 'mise run check-upstream immich' body)" 1
assert_equal "a second app can report a fetch error" "$(grep -Fc 'cannot fetch compose.yml at v2' body)" 1
assert_equal "the comment shows the review record path" "$(grep -Fc '.github/upstream-reviews/immich.json' body)" 1

jq -n --rawfile body body '[{id:17,user:{login:"github-actions[bot]"},body:$body}]' >> comments
echo '{"app":"immich","from":"v3","to":"v4","changes":{},"revision":"abcd1234"}' > report
post "reruns update the bot comment even on another page" 'PATCH repos/example/apps/issues/comments/17'
assert_equal "a docs change asks to record the reviewed revision" "$(grep -Fc 'abcd1234' body)" 1
printf '%s\n' '{"app":"immich","error":"bad `\n@team <img src=x> | details"}' > report
post "untrusted text stays inside the comment" 'PATCH repos/example/apps/issues/comments/17'
assert_equal "untrusted data cannot insert a tag or a new line" "$(grep -Ec '<img|^@team' body || true)" 0
echo '{' > report
post "an unreadable report still links to the failed run" 'PATCH repos/example/apps/issues/comments/17'
assert_equal "the fallback links to the failed run" "$(grep -Fc 'https://github.com/example/apps/actions/runs/123' body)" 1
jq -nc '{app:"immich",error:("a"*70000)}' > report
post "a report larger than a GitHub comment still points to the run" 'PATCH repos/example/apps/issues/comments/17'
assert_equal "an oversized report falls back to the CI link" "$(grep -Fc 'could not complete' body)" 1
rm report
post "a failed job without a report still points to the run" 'PATCH repos/example/apps/issues/comments/17'
assert_equal "the fallback identifies a failed comparison" "$(grep -Fc 'could not complete' body)" 1
edit_json jobs '.jobs[0].conclusion = "timed_out"'
post "a timeout reports the interrupted comparison" 'PATCH repos/example/apps/issues/comments/17'
assert_equal "the author sees the reason for a timeout" "$(grep -Fc 'timed out' body)" 1

edit_json jobs '.jobs[0].conclusion = "success"'
post "a passing check resolves the previous comment" 'PATCH repos/example/apps/issues/comments/17'
assert_equal "resolving removes obsolete findings" "$(grep -c 'database.image' body || true) $(grep -c 'passed' body)" '0 1'
edit_json jobs '.jobs[0].conclusion = "skipped"'
post "removing the Compose diff clears the old findings" 'PATCH repos/example/apps/issues/comments/17'
assert_equal "a skipped check does not claim to have passed" "$(grep -c 'skipped' body)" 1
edit_json jobs '.jobs[0].conclusion = "cancelled"'
post "a cancelled check never resolves a failure" ''
edit_json jobs '.jobs[0].conclusion = "failure"'
edit_json pulls '.[0].head.sha = "newer"'
post "a stale commit never publishes results" ''
edit_json pulls '.[0].head.sha = "abcdef1234"'
edit_json pulls '.[0].head.repo.id = 8'
post "a matching commit from a different fork is ignored" ''
edit_json pulls '.[0].head.repo.id = 7 | . + [.[0] + {number:52}]'
post "an ambiguous source branch never posts to the wrong PR" ''
edit_json pulls '.[0:1]'
edit_json event '.workflow_run.pull_requests = [{number:50}]'
post "reusing a closed PR branch cannot send the old report to a new PR" ''
edit_json event '.workflow_run.pull_requests = [{number:51}]'
post "the associated PR receives the update" 'PATCH repos/example/apps/issues/comments/17'
edit_json event '.workflow_run.run_attempt = 1'
post "an earlier attempt cannot overwrite a later comment" ''
edit_json event '.workflow_run.run_attempt = 2'
sed -i 's/compose 123 2/compose 124 1/' comments
post "an older run cannot overwrite a newer comment" ''
edit_json jobs '.jobs[0].conclusion = "success"'
echo '[]' > comments
post "a clean PR gets no comment" ''
finish_tests
