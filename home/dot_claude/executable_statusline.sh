#!/bin/bash
# Claude Code status line: context, 5-hour session and weekly usage as Nerd Font progress bars.
#
# Context, Session and Week come from the JSON Claude Code passes on stdin. Model-specific weekly
# limits (Fable) are not in there, so they come from a cache that a background job refreshes through
# the CLI's undocumented `get_usage` request. If that stops working, only those meters disappear.
#
# Runs on the stock macOS bash 3.2 and jq. Colours are ANSI palette only, to follow the Herdr theme.

refresh_every=300 # seconds between attempts to refresh the cache
cache_max_age=3600 # ignore the cache once it is older than this
lock_max_age=120 # a refresh lock older than this was left by a killed job

cache_dir="${XDG_CACHE_HOME:-$HOME/.cache}/claude-statusline"
cache="$cache_dir/usage.json"
attempt="$cache_dir/last-attempt"
lock="$cache_dir/lock"
now=$(date +%s)

# Seconds since a path was modified; very large when it does not exist.
age() {
  local modified
  modified=$(/usr/bin/stat -f %m "$1" 2>/dev/null) || modified=0
  echo $((now - modified))
}

refresh_cache() {
  local claude
  tmp= # not local: the exit trap runs after this function has returned
  mkdir -p "$cache_dir" || return
  if [ -d "$lock" ] && [ "$(age "$lock")" -gt "$lock_max_age" ]; then
    rmdir "$lock"
  fi
  mkdir "$lock" || return
  trap 'rm -f "$tmp"; rmdir "$lock"' EXIT

  # Another session may have refreshed between our check and taking the lock.
  now=$(date +%s)
  [ "$(age "$attempt")" -ge "$refresh_every" ] || return
  touch "$attempt"

  claude=$(command -v claude) || claude=/opt/homebrew/bin/claude
  tmp=$(mktemp "$cache_dir/usage.XXXXXX") || return
  cd "$cache_dir" || return

  # macOS has no `timeout`; the alarm survives the exec and kills a hung CLI.
  printf '%s\n' '{"type":"control_request","request_id":"statusline","request":{"subtype":"get_usage","skip_behaviors":true}}' |
    /usr/bin/perl -e 'alarm 30; exec @ARGV' "$claude" -p --safe-mode --no-session-persistence \
      --input-format stream-json --output-format stream-json --verbose |
    /usr/bin/jq -ce 'select(.type == "control_response") | .response.response.rate_limits
      | select((.limits | type) == "array") | {limits}' >"$tmp" &&
    mv -f "$tmp" "$cache"
}

if [ "$(age "$attempt")" -ge "$refresh_every" ]; then
  # Job control gives the refresh its own process group, so it outlives a cancelled status line.
  set -m
  (refresh_cache) </dev/null >/dev/null 2>&1 &
  set +m
fi

usable_cache=/dev/null
if [ -r "$cache" ] && [ "$(age "$cache")" -lt "$cache_max_age" ]; then
  usable_cache=$cache
fi

# Claude Code needs four columns of its own.
width=$((${COLUMNS:-120} - 4))

/usr/bin/jq -Rsr --rawfile cache "$usable_cache" --argjson now "$now" --argjson width "$width" '
  def parse: (try fromjson catch null | objects) // {};
  def number_or($default): if type == "number" then . else $default end;
  def spaces($n): if $n > 0 then " " * $n else "" end;

  def sgr($code): "\u001b[\($code)m";
  def paint($code): sgr($code) + . + sgr("0");
  def muted: paint("90");

  def icon: {
    context: "󰍛", # nf-md-memory
    session: "󰔟", # nf-md-timer_sand
    week: "󰃭", # nf-md-calendar
    reset: "󰑐" # nf-md-refresh
  };

  def severity: if . >= 90 then "31" elif . >= 75 then "33" else "32" end;

  # U+EE00-EE02 are the empty left, middle and right cells; U+EE03-EE05 the filled ones.
  def bar($cells):
    . as $percent
    | ($percent * $cells / 100 | round) as $rounded
    | (if $percent <= 0 then 0 elif $percent >= 100 then $cells
       else [[$rounded, 1] | max, $cells - 1] | min end) as $filled
    | [range($cells) | if . == 0 then 0 elif . == $cells - 1 then 2 else 1 end] as $shape
    | ($shape[:$filled] | map(["", "", ""][.]) | join("") | paint($percent | severity))
      + ($shape[$filled:] | map(["", "", ""][.]) | join("") | muted);

  def countdown:
    ((. - $now) / 60 | ceil) as $minutes
    | ($minutes / 60 | floor) as $hours
    | if $hours >= 24 then "\($hours / 24 | floor)d\($hours % 24)h"
      elif $hours > 0 then "\($hours)h\($minutes % 60)m"
      else "\($minutes)m" end;

  def meter($glyph; $label; $resets_at):
    (number_or(0) | round | [., 0] | max) as $percent
    | {icon: $glyph, label: $label, percent: $percent,
       reset: (if $resets_at then "\(icon.reset) \($resets_at | countdown)" else "" end)};

  # Columns used by everything except the label and the bar: icon, gaps, percentage and reset.
  def width_of($cells): 1 + 1 + (.label | length) + 1 + $cells + 1 + 4
    + (if .reset == "" then 0 else 1 + (.reset | length) end);

  def draw($cells; $label_width):
    "\(.icon | paint("36")) \(.label | muted)\(spaces($label_width - (.label | length))) "
    + (.percent | bar($cells)) + " "
    + ((.percent | severity) as $color | "\(.percent)%" | spaces(4 - length) + paint($color))
    + (if .reset == "" then "" else " " + (.reset | muted) end);

  # Lays the meters out in rows of $per_row, with labels and columns lined up between rows.
  def layout($per_row; $cells):
    . as $meters
    | [range(0; length; $per_row) as $i | $meters[$i:$i + $per_row]] as $rows
    | [range($per_row) as $column
       | [$rows[][$column] | values] | select(length > 0)
       | (map(.label | length) | max) as $label
       | {label: $label,
          width: (map(width_of($cells) + $label - (.label | length)) | max)}] as $columns
    | {width: (($columns | map(.width) | add) + 3 * (($columns | length) - 1)),
       lines: [$rows[] | . as $row | [range(length) as $c | $row[$c]
         | draw($cells; $columns[$c].label)
           + (if $c == ($row | length) - 1 then ""
              else spaces($columns[$c].width - width_of($cells) - $columns[$c].label + (.label | length)) end)]
         | join("   ")]};

  # Cached limits, minus those that have reset since. A window not started yet has no reset time.
  parse as $input
  | ($cache | parse | [.limits[]? | objects
      | . + {resets_at: (try (.resets_at | sub("(\\.[0-9]+)?(Z|\\+00:00)$"; "Z") | fromdateiso8601) catch null)}
      | select((.percent | type) == "number" and (.resets_at == null or .resets_at > $now))]) as $limits

  # A window as stdin reports it, else the same one from the cache.
  | def window($name; $kind):
      ($input.rate_limits[$name]? // null
        | select(type == "object" and (.resets_at | type) == "number" and .resets_at > $now)
        | {percent: .used_percentage, resets_at})
      // ([$limits[] | select(.kind == $kind)][0]);

  [ ($input.context_window.used_percentage? | meter(icon.context; "Context"; null)),
    (window("five_hour"; "session") | values | .resets_at as $at | .percent | meter(icon.session; "Session"; $at)),
    (window("seven_day"; "weekly_all") | values | .resets_at as $at | .percent | meter(icon.week; "Week"; $at)),
    ($limits[] | select(.kind == "weekly_scoped") | (.scope.model.display_name? | strings) as $name
      | .resets_at as $at | .percent | meter(icon.week; $name; $at))
  ]
  | . as $meters
  # The roomiest layout that fits, or the smallest one when none does.
  | [[length, 10], [length, 6], [2, 10], [2, 6], [1, 10], [1, 6]]
  | map(. as [$per_row, $cells] | $meters | layout($per_row; $cells))
  | (map(select(.width <= $width))[0] // .[-1])
  | .lines[] | sgr("0") + .
' 2>/dev/null

exit 0
