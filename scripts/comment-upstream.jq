def code:
  if . == {absent: true} then "*absent*"
  elif . == "" then "`\"\"`"
  else
    tostring
    | gsub("[[:cntrl:]]"; " ")
    | gsub("`"; "ʼ") | gsub("<"; "‹") | gsub(">"; "›")
    | gsub("\\\\"; "\\\\") | gsub("\\|"; "\\|")
    | "`\(.)`"
  end;

def short_image:
  sub("(?<prefix>sha256:[0-9a-f]{12})[0-9a-f]{52}$"; "\(.prefix)…") | code;

def image_action($service; $ours; $new):
  ($ours | split("@")) as $from | ($new | split("@")) as $to
  | if $from[0] == $to[0] and $from[1] and $to[1] then
      "Update the \($to[0] | code) digest for \($service | code) from \($from[1] | short_image) to \($to[1] | short_image)."
    else
      "Verify the upgrade path for \($service | code) before changing its image from \($ours | short_image) to \($new | short_image)."
    end;

def action($examples):
  .key as $key | .value.fhs as $ours | .value.after as $new
  | ($key | split(".volumes.")) as $mount
  | ($key | split(".environment.")) as $env
  | if $examples | index($key) then
      "Explain how FHS handles the change to \($key | code) in the review record."
    elif ($mount | length) == 2 then
      if $new == {absent:true} then "Remove the mount at \($mount[1] | code) from \($mount[0] | code)."
      elif $ours == {absent:true} then "Add a mount at \($mount[1] | code) to \($mount[0] | code)."
      else "Update the mount at \($mount[1] | code) in \($mount[0] | code)." end
    elif ($env | length) == 2 then
      if $new == {absent:true} then "Remove \($env[1] | code) from \($env[0] | code)."
      else "Set \($env[1] | code) to \($new | code) in \($env[0] | code)." end
    elif ($key | endswith(".image")) and ($ours | type) == "string" and ($new | type) == "string" then
      image_action($key | rtrimstr(".image"); $ours; $new)
    elif $new == {absent:true} then "Remove \($key | code)."
    elif $ours == {absent:true} then "Add \($key | code) with value \($new | code)."
    else "Update \($key | code) to \($new | code)." end;

def table:
  "<details><summary>Full comparison</summary>", "",
  "| Field | Previous upstream | New upstream | FHS |",
  "| --- | --- | --- | --- |",
  (.[] | [.key, .value.before, .value.after, .value.fhs]
   | map(code) | "| \(join(" | ")) |"), "", "</details>";

def report:
  if (.app | test("\\A[a-z0-9][a-z0-9-]*\\z") | not) then error("invalid app")
  elif .error then "#### \(.app)\n\n\(.error | code)\n\nCheck the job log and retry `mise run check-upstream \(.app)`."
  elif .from and .to and .changes then
    (.changes | to_entries | sort_by(.key)) as $changes
    | (.examples // []) as $examples
    | "`.github/upstream-reviews/\(.app).json`" as $record
    | ["#### \(.app)  \(.from | code) → \(.to | code)",
     (select($changes != []) | "", "**Actions to review**", "",
      ($changes[] | "* \(action($examples))")),
     "", "Check the release notes for required stops. CI does not verify migrations.",
     "", "**How to pass**", "",
     (select(any($changes[]; .key as $key | ($examples | index($key)) == null))
      | "1. Update `\(.app)/latest/docker-compose.yml` for the changes that apply to FHS."),
     "1. Run `mise run check-upstream \(.app)`.",
     (if .revision then "1. Save the printed JSON to \($record) with revision \(.revision | code), even if all changes are applied."
        + (if $changes != [] then " For intentional differences, fill in each `reason`." else "" end)
      else "1. If differences remain, copy the printed JSON to \($record) and fill in each `reason`." end),
     "1. Run the check again. When it passes, commit and push your changes.",
     (select($changes != []) | "", ($changes | table))]
    | join("\n")
  else error("invalid report") end;

map(report) | join("\n\n") | select(utf8bytelength > 0 and utf8bytelength <= 60000)
