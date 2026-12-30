def environment:
  if type == "array" then
    map(split("=") | {key: .[0], value: (if length == 1 then null else .[1:] | join("=") end)})
  else to_entries end;

def fields:
  [(.services | to_entries[] | .key as $service | .value | to_entries[]
    | ($service + "." + .key) as $key
    | if .key == "environment" then
        .value | environment[] | {key: ($key + "." + .key), value}
      elif .key == "volumes" then
        .value[] | {key: ($key + "." + .target), value: del(.target)}
      else {key: $key, value}
      end),
   (del(.name, .services, .examples) | to_entries[] | .key = ("compose." + .key))]
  | from_entries;

def at($map; $key):
  if $map | has($key) then $map[$key] else {absent: true} end;

def version_matches($key; $value):
  $key == $source.versionVariable and ($value | type == "string")
    and ($to == $value or ($to | startswith($value + ".")));

($old[0] | fields) + $old[0].examples as $before
| ($new[0] | fields) + $new[0].examples as $after
| ($old[0].examples + $new[0].examples) as $examples
| ($proposal[0] | fields) as $fhs
| {from: $from, to: $to} + (if $revision == "" then {} else {revision: $revision} end) as $identity
| ($review[0] // {}) as $record
| (($record | del(.changes)) == $identity) as $current
| [($before + $after | keys[]) as $key
   | at($before; $key) as $was
   | at($after; $key) as $now
   | select($was != $now)
   | (if $key == $source.versionVariable then $to else at($fhs; $key) end) as $ours
   | {before: $was, after: $now, fhs: $ours} as $change
   | $record.changes[$key] as $choice
   | (if version_matches($key; $now) or ($ours == $now and ($examples | has($key) | not)) then "applied"
      elif $current and ($choice | del(.reason)) == $change
        and ($choice.reason | type == "string" and test("\\S")) then "accepted"
      else "review" end) as $status
   | {key: $key, status: $status, value: ($change + {reason: (if $status == "accepted" then $choice.reason else "" end)})}
  ] as $changes
| {lines: [$changes[] | "\(.status) \(.key) \(.value.before|tojson) → \(.value.after|tojson)  FHS \(.value.fhs|tojson)"],
   examples: [$changes[] | select(.status == "review") | .key | select(in($examples))],
   pending: (any($changes[]; .status == "review") or ($revision != "" and $changes != [] and ($current | not))),
   record: ($identity + {changes: ([$changes[] | select(.status != "applied")] | from_entries)})}
