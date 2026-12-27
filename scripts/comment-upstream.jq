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

def table:
  "| Field | Previous upstream | New upstream | FHS |",
  "| --- | --- | --- | --- |",
  (to_entries[] | [.key, .value.before, .value.after, .value.fhs]
   | map(code) | "| \(join(" | ")) |");

def report:
  if (.app | test("\\A[a-z0-9][a-z0-9-]*\\z") | not) then error("invalid app")
  elif .error then "#### \(.app)\n\n\(.error | code)"
  elif .from and .to and .changes then
    ["#### \(.app)  \(.from | code) → \(.to | code)",
     (select(.changes != {}) | "", (.changes | table), "",
      "Check the release notes for migration steps before updating `\(.app)/latest/docker-compose.yml`."),
     "",
     "Run `mise run check-upstream \(.app)` to refresh the report.",
     (if .revision then "Record revision \(.revision | code) and explain any exceptions"
      else "Explain any intentional differences" end) + " in `.github/upstream-reviews/\(.app).json`."]
    | join("\n")
  else error("invalid report") end;

map(report) | join("\n\n") | select(utf8bytelength > 0 and utf8bytelength <= 60000)
