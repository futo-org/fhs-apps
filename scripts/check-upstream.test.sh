#!/usr/bin/env bash
set -euo pipefail

source "$(dirname "$0")/testing.sh"

registry="$scripts_dir/../.github/upstreams.json"
assert_equal "every store app has an upstream source" \
  "$(jq -r 'keys[]' "$registry")" "$(jq -r '.apps[].id' "$scripts_dir/../catalog.json" | sort)"

store=$(new_store)
cd "$store"
mkdir -p .github/upstream-reviews "$test_root/bin" "$test_root/web"
export PATH="$test_root/bin:$PATH" WEB="$test_root/web" BASE_REF=base
cat > "$test_root/bin/curl" << 'CURL'
#!/usr/bin/env bash
set -eu
url=${!#}
case $url in
  https://github.com/example/app/releases/download/*) file=${url#*/download/} ;;
  https://raw.githubusercontent.com/example/app/*) file=${url#*/example/app/} ;;
  https://api.github.com/repos/example/app/commits\?path=docs.md\&per_page=1) file=commits ;;
  *) echo "unexpected request $url" >&2; exit 99 ;;
esac
echo "$file" >> "$WEB/requests"
cat "$WEB/$file"
CURL
chmod +x "$test_root/bin/curl"
cat > .github/upstreams.json << 'JSON'
{"whoami":{"repo":"example/app","source":"release","services":["whoami"],"file":"compose.yml","env":["example.env"]}}
JSON
for tag in v1.10.1 v1.11.0; do
  mkdir "$WEB/$tag"
  echo 'TZ=UTC' > "$WEB/$tag/example.env"
done
cat > "$WEB/v1.10.1/compose.yml" << 'YAML'
services:
  whoami:
    image: example/server:release
    environment:
      MODE: v2
  database:
    image: example/postgres:14
  redis:
    image: example/valkey:9@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
YAML
cat > "$WEB/v1.11.0/compose.yml" << 'YAML'
services:
  whoami:
    image: example/server:release
    volumes:
      - ./cache:/cache
  database:
    image: example/postgres:19
  redis:
    image: example/valkey:9@sha256:bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
YAML
sed -i '/^    environment:/a\      MODE: v2' whoami/latest/docker-compose.yml
cat >> whoami/latest/docker-compose.yml << 'YAML'
  database:
    image: example/postgres:14
  redis:
    image: example/valkey:9@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
YAML
release "$store"
commit "$store" published
git branch base
sed -i 's/v1.10.1/v1.11.0/' whoami/latest/docker-compose.yml
commit "$store" update

tick() {
  run env BODY=$'<!-- release -->\n* [x] Release, can skip\n<!-- /release -->' scripts/release-pr.sh
}

tick
assert_equal "a release box cannot publish an image bump missing upstream changes" "$status $(jq '.releases|length' whoami/manifest.json)" "3 1"

report="$test_root/report.jsonl"
run env UPSTREAM_REPORT="$report" scripts/check-upstream.sh
assert_equal "an unreviewed update fails" "$status" 1
assert_equal "the PR receives the four outstanding changes with both versions" \
  "$(jq -cr '[.app,.from,.to,(.changes | keys)]' "$report" 2> /dev/null)" \
  '["whoami","v1.10.1","v1.11.0",["database.image","redis.image","whoami.environment.MODE","whoami.volumes./cache"]]'
for field in database.image redis.image whoami.environment.MODE whoami.volumes./cache; do
  assert_equal "flags $field" "$(grep -Fc "review $field " <<< "$output")" 1
done

review=.github/upstream-reviews/whoami.json
record_review() {
  sed -n '/^{$/,$p' <<< "$output" | jq '(.changes[].reason) = "Keep the current setting for this release"' > "$review"
}

record_review
run scripts/check-upstream.sh whoami
assert_equal "accepts an explanation for each exact difference" "$status" 0
run env HEAD_REF=HEAD scripts/check-upstream.sh
assert_equal "replaying a PR ignores a local review outside that PR" "$status $(grep -Fc 'review database.image ' <<< "$output")" '1 1'
run env HEAD_REF=base scripts/check-upstream.sh
assert_equal "replaying an unchanged branch ignores the local update" "$status $output" "0 "
run env HEAD_REF=missing scripts/check-upstream.sh
assert_equal "a missing ref cannot pass as unchanged" "$((status != 0))" 1
edit_json "$review" '.changes["database.image"].reason = " "'
run env UPSTREAM_REPORT="$report" scripts/check-upstream.sh
assert_equal "blank reasons do not count" "$status" 1
assert_equal "the refreshed report drops accepted differences" "$(jq -r '.changes | keys[]' "$report" 2> /dev/null)" database.image
record_review
sed -i 's/postgres:14/postgres:15/' whoami/latest/docker-compose.yml
run scripts/check-upstream.sh
assert_equal "changing the proposed value invalidates its review" "$status" 1
sed -i 's/postgres:15/postgres:19/' whoami/latest/docker-compose.yml
run scripts/check-upstream.sh
assert_equal "carried changes need no explanation" "$(grep -Fc 'applied database.image ' <<< "$output")" 1
assert_equal "a partial fix and reasons for the rest pass" "$status" 0

echo 'TZ=CET' > "$WEB/v1.11.0/example.env"
run env UPSTREAM_REPORT="$report" scripts/check-upstream.sh
assert_equal "changed environment defaults require review" "$status $(grep -Fc 'review example.env.TZ ' <<< "$output")" '1 1'
assert_equal "the report distinguishes example settings from Compose fields" "$(jq -c .examples "$report")" '["example.env.TZ"]'
edit_json .github/upstreams.json '.whoami.versionVariable = "example.env.VERSION"'
echo 'VERSION=v1.11' >> "$WEB/v1.11.0/example.env"
run scripts/check-upstream.sh
assert_equal "the pinned images carry the example's version" "$(grep -Fc 'applied example.env.VERSION ' <<< "$output")" 1
echo 'VERSION=v1.1' > "$WEB/v1.11.0/example.env"
run scripts/check-upstream.sh
assert_equal "version matching respects component boundaries" "$(grep -Fc 'review example.env.VERSION ' <<< "$output")" 1
git restore .github/upstreams.json
rm "$WEB/v1.11.0/example.env"
run env UPSTREAM_REPORT="$report" scripts/check-upstream.sh
assert_equal "unavailable environment file fails closed" "$status" 1
assert_equal "a fetch failure names the missing file in the report" \
  "$(jq -r '.error' "$report" 2> /dev/null)" "cannot fetch example.env at v1.11.0"
cp "$WEB/v1.10.1/example.env" "$WEB/v1.11.0/example.env"
multiple=$(new_store)
mkdir -p "$multiple/.github/upstream-reviews"
jq '.second = .whoami' .github/upstreams.json > "$multiple/.github/upstreams.json"
cp -r "$multiple/whoami" "$multiple/second"
commit "$multiple" published
sed -i 's/v1.10.1/v1.11.0/' "$multiple"/{second,whoami}/latest/docker-compose.yml
echo '{' > "$multiple/.github/upstream-reviews/whoami.json"
run env BASE_REF=HEAD UPSTREAM_REPORT="$report" "$multiple/scripts/check-upstream.sh"
assert_equal "a broken review reports the failing app alongside earlier findings" \
  "$status $(jq -sc '[.[0].app, .[0].changes["database.image"].after, .[1].app, .[1].error]' "$report")" \
  '1 ["second","example/postgres:19","whoami","cannot compare changes, check .github/upstream-reviews/whoami.json"]'
echo 'services: [' > "$multiple/whoami/latest/docker-compose.yml"
run env BASE_REF=HEAD UPSTREAM_REPORT="$report" "$multiple/scripts/check-upstream.sh"
assert_equal "a broken working copy names the file to fix" \
  "$status $(jq -sr '.[1].error' "$report")" "1 invalid proposed Compose in whoami/latest/docker-compose.yml"
echo 'INVALID' > "$WEB/v1.11.0/example.env"
run env UPSTREAM_REPORT="$report" scripts/check-upstream.sh
assert_equal "an invalid upstream example names the file and version" \
  "$status $(jq -r .error "$report")" "1 invalid example.env at v1.11.0"
cp "$WEB/v1.10.1/example.env" "$WEB/v1.11.0/example.env"
echo 'services: [' > "$WEB/v1.11.0/compose.yml"
run scripts/check-upstream.sh
assert_equal "malformed compose fails closed" "$status" 1
rm "$WEB/v1.11.0/compose.yml"
run scripts/check-upstream.sh
assert_equal "missing compose fails closed" "$status" 1

cat > "$WEB/v1.11.0/compose.yml" << 'YAML'
services:
  redis:
    image: example/valkey:9@sha256:aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
  database:
    image: example/postgres:14
  whoami:
    image: example/server:release
    environment: ["MODE=v2"]
YAML
run scripts/check-upstream.sh
assert_equal "service order and equivalent environment syntax do not flag existing FHS differences" "$status" 0
tick
assert_equal "the checkbox still releases when upstream is unchanged" "$status $(jq '.releases|length' whoami/manifest.json)" "0 2"

git restore whoami/latest whoami/manifest.json
edit_json .github/upstreams.json '.whoami.services = ["whoami","worker"]'
run scripts/check-upstream.sh
assert_equal "missing grouped image fails" "$status" 1
edit_json .github/upstreams.json '.whoami.services = ["whoami","database"]'
run scripts/check-upstream.sh
assert_equal "mixed versions cannot pick a single source" "$status" 1
git restore .github/upstreams.json
git restore --source=base whoami/latest/docker-compose.yml
: > "$WEB/requests"
run scripts/check-upstream.sh
assert_equal "does not fetch anything for an unchanged app" "$status $(wc -l < "$WEB/requests")" "0 0"

git show base:whoami/latest/docker-compose.yml | sed 's/:v1.10.1/:1.10.1/' > whoami/latest/docker-compose.yml
rm "$review"
edit_json .github/upstreams.json '.whoami.source = "tag" | .whoami.prefix = "v"'
commit "$store" tag
export BASE_REF=HEAD
sed -i 's/:1.10.1/:1.11.0/' whoami/latest/docker-compose.yml
run scripts/check-upstream.sh
assert_equal "uses a prefixed upstream Git tag" "$status" 0

for ref in 1.10.1 1.11.0; do
  mkdir "$WEB/$ref"
  cat > "$WEB/$ref/docs.md" << 'MD'
```yaml
unrelated: true
```
### Docker Compose
```yaml
services:
  whoami:
    image: example/app
```
MD
done
echo '{"whoami":{"repo":"example/app","source":"tag","services":["whoami"],"file":"docs.md","heading":"### Docker Compose"}}' > .github/upstreams.json
run scripts/check-upstream.sh
assert_equal "reads the Compose section of a tagged README" "$status" 0
sed -i 's/### Docker Compose/### Other/' "$WEB/1.11.0/docs.md"
run scripts/check-upstream.sh
assert_equal "does not silently pick a different markdown example" "$status" 1
echo '### Docker Compose' > "$WEB/1.11.0/docs.md"
echo '### Other' >> "$WEB/1.11.0/docs.md"
sed '/^### Docker Compose/d' "$WEB/1.10.1/docs.md" >> "$WEB/1.11.0/docs.md"
run scripts/check-upstream.sh
assert_equal "a YAML block under another heading cannot pass for Compose" "$status" 1

old=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa
new=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb
cp -r "$WEB/1.10.1" "$WEB/$old"
cp -r "$WEB/1.10.1" "$WEB/$new"
echo "[{\"sha\":\"$new\"}]" > "$WEB/commits"
sed -i '/^    image:/a\    stop_grace_period: 60s' "$WEB/$new/docs.md"
edit_json .github/upstreams.json ".whoami.source = \"docs\" | .whoami.baseline = \"$old\""
run scripts/check-upstream.sh
assert_equal "a changed unversioned example is compared to its last review" "$status $(grep -Fc 'review whoami.stop_grace_period ' <<< "$output")" '1 1'
sed -i '/^    image: docker.io/a\    stop_grace_period: 60s' whoami/latest/docker-compose.yml
run scripts/check-upstream.sh
assert_equal "carrying a docs change still requires pinning the reviewed revision" "$status $(grep -Fc 'applied whoami.stop_grace_period ' <<< "$output")" '1 1'
sed -i '/stop_grace_period/d' whoami/latest/docker-compose.yml
run scripts/check-upstream.sh
record_review
run scripts/check-upstream.sh
assert_equal "the accepted record pins the new docs revision" "$status $(jq -r .revision "$review")" "0 $new"
commit "$store" reviewed
run env BASE_REF=HEAD^ HEAD_REF=HEAD scripts/check-upstream.sh whoami
assert_equal "a replay reads the reviewed docs revision from the PR" "$status $(grep -Fc 'accepted whoami.stop_grace_period ' <<< "$output")" "0 1"
sed -i 's/:1.11.0/:1.12.0/' whoami/latest/docker-compose.yml
run scripts/check-upstream.sh
assert_equal "the next update does not ask again for the same docs change" "$status" 0

echo '{"whoami":{"repo":"example/app","source":"image","services":["whoami"],"image":"docker.io/traefik/whoami","file":"compose.yml"}}' > .github/upstreams.json
cp "$WEB/v1.10.1/compose.yml" "$WEB/$old/compose.yml"
cp "$WEB/v1.11.0/compose.yml" "$WEB/$new/compose.yml"
cat > "$test_root/bin/docker" << 'DOCKER'
#!/usr/bin/env bash
if [[ $1 == compose ]]; then exec "$REAL_DOCKER" "$@"; fi
case "$*" in
  "buildx imagetools inspect --raw docker.io/traefik/whoami:1.11.0") ref=aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa ;;
  "buildx imagetools inspect --raw docker.io/traefik/whoami:1.12.0") ref=bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb ;;
  *) exit 99 ;;
esac
jq -n --arg ref "$ref" '{manifests:[{platform:{os:"linux",architecture:"amd64"},annotations:{"org.opencontainers.image.revision":$ref}}]}'
DOCKER
export REAL_DOCKER
REAL_DOCKER=$(command -v docker)
chmod +x "$test_root/bin/docker"
run scripts/check-upstream.sh
assert_equal "uses the Docker image source revisions" "$status" 0
sed -i 's/amd64/arm64/' "$test_root/bin/docker"
run scripts/check-upstream.sh
assert_equal "refuses an image without an amd64 revision" "$status" 1

finish_tests
