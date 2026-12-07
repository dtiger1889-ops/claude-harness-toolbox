#!/usr/bin/env bash
# ~/.claude/hooks/orient_gate.sh -- PreToolUse orientation gate (Mac/Linux).
# Mirrors orient_gate.ps1: blocks (exit 2) every world-changing action of a session until the
# NEAREST CHECKPOINT.md (at or above cwd) has been read this session. Read only counts when each
# Read call got a successful tool_result and the Reads' line ranges together cover the whole
# file, after the session's last /clear (a Read before a compaction still counts). A Read's range
# is the lines its tool_result actually returned, not the offset/limit it asked for, so a cut-off
# result (stops before the end of the file, or carries an "Output too large" / persisted-output
# notice) does not count. Re-issuing a
# blocked call does not pass; set ORIENT_GATE_BLOCK_ONCE=1 for the older block-once behaviour.
# Fails OPEN on any error.
# NOTE: a port of the maintainer's Windows-tested PowerShell version; it has NOT been verified
# on macOS/Linux hardware. Test before relying on it (see harness_me.txt Section 6, checklist
# item 5). Requires jq; fails open if jq is missing.
raw="$(cat)"; [ -z "$raw" ] && exit 0
command -v jq >/dev/null 2>&1 || exit 0          # no jq -> fail open

field() { printf '%s' "$raw" | jq -r "$1" 2>/dev/null; }
tool="$(field '.tool_name // empty')"
cwd="$( field '.cwd // empty')"
tp="$(  field '.transcript_path // empty')"
sid="$( field '.session_id // empty')"

# Gate only world-changing / external tools; read-only tools pass straight through.
gated=0
case "$tool" in
  Write|Edit|MultiEdit|NotebookEdit|Bash|WebSearch|WebFetch) gated=1 ;;
  mcp__*)
    method="${tool##*__}"
    printf '%s' "$method" | grep -Eq '^(create|update|delete|add|send|set|fill|apply|save|submit|publish|archive|log|rebuild|respond|upload|insert|remove|patch|write|draft|move|copy)(_|$)' && gated=1 ;;
esac
[ "$gated" = 1 ] || exit 0

# Nearest CHECKPOINT.md at or above cwd (case-exact: a lower-case checkpoint.md is a note).
# None -> nothing to orient against -> never block.
dir="$cwd"; cp=""
while [ -n "$dir" ]; do
  if [ -f "$dir/CHECKPOINT.md" ] && ls -1A "$dir" 2>/dev/null | grep -qx 'CHECKPOINT.md'; then
    cp="$dir/CHECKPOINT.md"; break
  fi
  parent="$(dirname "$dir")"; [ "$parent" = "$dir" ] && break; dir="$parent"
done
[ -n "$cp" ] || exit 0

# Absolute, symlink-resolved form of a path whose folder exists ("" otherwise).
canon() { d="$(dirname -- "$1")"; b="$(basename -- "$1")"; (cd -- "$d" 2>/dev/null && printf '%s/%s' "$(pwd -P)" "$b"); }

oriented=0
if [ -n "$tp" ] && [ -f "$tp" ]; then
  want="$(canon "$cp")"
  # One "path<TAB>first<TAB>last<TAB>total" row per contiguous run of numbered lines that a Read
  # tool_use after the last /clear returned, when its tool_result exists, is not an error and
  # carries no persisted-output notice ("N<tab>" or the older "N<arrow>" form; a gap leaves the
  # missing lines unread; none -> 1 and 0), total is toolUseResult.file.totalLines (the file's
  # length when read; 0 when absent).
  reads="$(jq -R -s -r '
    [split("\n")[] | (try fromjson catch null)] as $rows
    | ([$rows | to_entries[]
        | select(.value != null and (.value | type) == "object" and .value.type == "user" and .value.isMeta != true
                 and ((.value.message.content | type) == "string")
                 and (.value.message.content | contains("<command-name>/clear</command-name>")))
        | .key] | if length == 0 then 0 else (last + 1) end) as $start
    | def blocks: if (type != "object") then []
                  elif .type == "tool_use" or .type == "tool_result" then [.]
                  elif ((.message.content? | type) == "array") then .message.content
                  else [] end;
      def numre: "^\\s*(?<n>[0-9]+)(\t|→)";
      ([$rows[$start:][] | select(. != null) | . as $row | blocks[]
        | select(type == "object" and .type == "tool_result")
        | {key: ((.tool_use_id // "") | tostring),
           value: (if .is_error == true then null else
             ((if (.content | type) == "string" then .content
               elif (.content | type) == "array" then ([.content[] | select(type == "object" and .type == "text") | (.text // "")] | join("\n"))
               else "" end) | split("\n")) as $ls
             | ([$ls[] | (capture(numre) // empty) | .n | tonumber]) as $nums
             | ((($row.toolUseResult? // {}) | .file? // {} | .totalLines? // 0) | tonumber? // 0) as $t
             | if any($ls[]; (test(numre) | not) and (ascii_downcase | contains("<persisted-output>") or contains("output too large"))) then null
               elif ($nums | length) == 0 then [{s: 1, e: 0, t: $t}]
               else reduce $nums[] as $n ([]; if length > 0 and .[length - 1].e + 1 == $n
                                               then .[length - 1].e = $n else . + [{s: $n, e: $n, t: $t}] end) end
           end)}] | from_entries) as $res
    | $rows[$start:][] | select(. != null) | blocks[]
    | select(type == "object" and .type == "tool_use" and .name == "Read")
    | . as $u | ($res[(.id // "") | tostring] // null) as $rrs
    | select($rrs != null) | $rrs[]
    | [($u.input.file_path // ""), (.s | tostring), (.e | tostring), (.t | tostring)]
    | @tsv' "$tp" 2>/dev/null)"
  ranges=""
  while IFS="$(printf '\t')" read -r fp s e t; do
    [ -n "$fp" ] || continue
    case "$fp" in *[Cc][Hh][Ee][Cc][Kk][Pp][Oo][Ii][Nn][Tt].[Mm][Dd]) ;; *) continue ;; esac
    [ "$(canon "$fp")" = "$want" ] || continue
    case "$s" in ''|*[!0-9]*) continue ;; esac
    case "$e" in ''|*[!0-9]*) continue ;; esac
    case "$t" in ''|*[!0-9]*) t=0 ;; esac
    ranges="$ranges$s $e $t
"
  done <<EOF
$reads
EOF
  if [ -n "$ranges" ]; then
    total="$(awk 'END { print NR }' "$cp")"
    next=1                                            # first line not yet covered
    while read -r s e t; do
      [ -n "$s" ] || continue
      [ "$s" -gt "$next" ] && break
      # End of file = its length when that Read ran (a later edit that grows the file does not
      # un-orient the session); the current length when the result does not say.
      eof="$total"; [ "${t:-0}" -gt 0 ] && eof="$t"
      if [ "$e" -ge "$eof" ]; then next=$((total + 1)); break; fi
      [ "$e" -ge "$next" ] && next=$((e + 1))
    done <<EOF
$(printf '%s' "$ranges" | sort -n -k1,1)
EOF
    [ "$next" -gt "$total" ] && oriented=1
  fi
fi
[ "$oriented" = 1 ] && exit 0

safe_sid="$(printf '%s' "$sid" | tr -c 'A-Za-z0-9_-' '_')"
flag="${TMPDIR:-/tmp}/orient_gate_${safe_sid}.flag"
if [ "${ORIENT_GATE_BLOCK_ONCE:-}" = 1 ]; then
  [ -f "$flag" ] && exit 0
  : > "$flag" 2>/dev/null
  echo "ORIENTATION GATE: this session has not read CHECKPOINT.md and you are about to run a world-changing action ($tool). FIRST Read the project's CHECKPOINT.md to EOF and follow its Open threads / Next step. If you have genuinely judged this a pre-oriented one-shot, just re-issue this exact call -- the gate fires only once per session." >&2
  exit 2
fi
# Record the blocked call's key (tool|target), as the PowerShell version does.
target="$(field '[.tool_input.file_path, .tool_input.notebook_path, .tool_input.command, .tool_input.url, .tool_input.query] | map(select(. != null and . != "")) | (.[0] // "")')"
printf '%s|%s' "$tool" "$target" | cut -c1-400 > "$flag" 2>/dev/null
echo "ORIENTATION GATE: this session has not read CHECKPOINT.md and you are about to run a world-changing action ($tool). FIRST Read the project's CHECKPOINT.md to EOF (every line, with as many offset/limit Reads as it takes) and follow its pointers (Open threads, Files that matter, Next step). There is no exemption and re-issuing does not pass: this gate blocks every such call until that Read." >&2
exit 2
