#!/usr/bin/env bash
# Test the account failover, the Claude Code callbacks and the PATH shim in
# bin/claude-ctx. A fake claude on PATH prints the account and token it gets.
set -u

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
CTX="$ROOT/bin/claude-ctx"
export CTX

TMPROOT="$(mktemp -d)"
TEST_PIDS=""
cleanup() {
  for p in $TEST_PIDS; do
    kill -TERM "$p" 2>/dev/null || true
  done
  rm -rf "$TMPROOT"
}
trap cleanup EXIT

# jq is often a mise shim that needs the real HOME. Wrap it so the temporary
# HOME does not break it.
REAL_HOME="$HOME"
JQ_BIN="$(command -v jq || true)"

export HOME="$TMPROOT/home"
FAKEBIN="$TMPROOT/bin"
SECRETS="$HOME/.config/dot/claude-tokens.env"
STATE="$HOME/.local/state/claude-accounts"
LOG="$STATE/failover.log"
mkdir -p "$HOME/.config/dot" "$FAKEBIN"

cat > "$FAKEBIN/claude" <<'FAKE'
#!/usr/bin/env bash
printf 'CLAUDE_ACCOUNT=%s TOKEN=%s LEAK=%s\n' \
  "${CLAUDE_ACCOUNT:-}" "${CLAUDE_CODE_OAUTH_TOKEN:-}" "${CLAUDE_TOKEN_ULTRA:-}"
FAKE
chmod +x "$FAKEBIN/claude"
if [ -n "$JQ_BIN" ]; then
  {
    printf '#!/usr/bin/env bash\n'
    printf 'HOME=%q exec %q "$@"\n' "$REAL_HOME" "$JQ_BIN"
  } > "$FAKEBIN/jq"
  chmod +x "$FAKEBIN/jq"
fi
export PATH="$FAKEBIN:$PATH"

run_ctx() { bash "$CTX" "$@"; }

fail() { printf 'FAIL: %s\n' "$*" >&2; exit 1; }

eq() { # label expected actual
  if [ "$2" != "$3" ]; then
    printf 'FAIL: %s\n  expected: %s\n  actual:   %s\n' "$1" "$2" "$3" >&2
    exit 1
  fi
}

alive() { # pid -> true while the process runs (a zombie counts as gone)
  kill -0 "$1" 2>/dev/null || return 1
  case "$(ps -o stat= -p "$1" 2>/dev/null)" in
    Z*) return 1 ;;
  esac
  return 0
}

wait_gone() { # pid seconds
  local deadline=$(( $(date +%s) + $2 ))
  while alive "$1"; do
    [ "$(date +%s)" -lt "$deadline" ] || return 1
    sleep 0.1
  done
  return 0
}

reset() {
  unset CLAUDE_ACCOUNT CLAUDE_CODE_OAUTH_TOKEN CLAUDE_TOKEN_ULTRA CLAUDE_TOKEN_TEAM
  unset CLAUDE_CTX_PID CLAUDE_CTX_WRAPPER_PID CLAUDE_CTX_FORCE_WRAP CLAUDE_CTX_BIN
  unset CLAUDE_CTX_ACCOUNTS
  unset DOTS_SHIM_DIR
  # This test may itself run inside T3 Code; never inherit its thread id.
  unset T3CODE_THREAD_ID
  rm -rf "$STATE" "$SECRETS"
  mkdir -p "$HOME/.config/dot"
}

write_secrets() {
  printf 'CLAUDE_TOKEN_ULTRA=tok-ultra\nCLAUDE_TOKEN_TEAM=tok-team\n' > "$SECRETS"
  chmod 600 "$SECRETS"
}

drop_empty() { # colon list -> the non-empty entries, in order
  local out="" rest="$1" part
  while [ -n "$rest" ]; do
    case "$rest" in
      *:*) part="${rest%%:*}"; rest="${rest#*:}" ;;
      *) part="$rest"; rest="" ;;
    esac
    [ -n "$part" ] || continue
    out="${out:+$out:}$part"
  done
  printf '%s' "$out"
}

now=$(date +%s)

# 1. No tokens: no account, no token, plain login.
reset
eq "no tokens" "CLAUDE_ACCOUNT= TOKEN= LEAK=" "$(run_ctx)"

# 2. Both tokens in claude-tokens.env: the primary (team) wins and tokens do not leak.
reset
write_secrets
eq "claude-tokens.env -> team" "CLAUDE_ACCOUNT=team TOKEN=tok-team LEAK=" "$(run_ctx)"

# 3. Primary limited in the future: fail over to the fallback (ultra).
reset
write_secrets
mkdir -p "$STATE"
printf '%s\n' "$((now + 3600))" > "$STATE/team.limited"
eq "team limited -> ultra" "CLAUDE_ACCOUNT=ultra TOKEN=tok-ultra LEAK=" "$(run_ctx)"

# 4. Expired limit: the primary comes back.
reset
write_secrets
mkdir -p "$STATE"
printf '%s\n' "$((now - 60))" > "$STATE/team.limited"
eq "expired limit -> team" "CLAUDE_ACCOUNT=team TOKEN=tok-team LEAK=" "$(run_ctx)"

# 5. Primary rate limit at 100% with a future reset: fail over to ultra.
reset
write_secrets
mkdir -p "$STATE"
printf '{"five_hour":{"used_percentage":100,"resets_at":%s},"seven_day":{"used_percentage":10,"resets_at":%s}}\n' \
  "$((now + 3600))" "$((now + 7200))" > "$STATE/team.rate.json"
eq "team five_hour 100% -> ultra" "CLAUDE_ACCOUNT=ultra TOKEN=tok-ultra LEAK=" "$(run_ctx)"

# 6. Both limited: pick the account that resets first.
reset
write_secrets
mkdir -p "$STATE"
printf '%s\n' "$((now + 9000))" > "$STATE/team.limited"
printf '%s\n' "$((now + 3000))" > "$STATE/ultra.limited"
eq "both limited -> ultra first" "CLAUDE_ACCOUNT=ultra TOKEN=tok-ultra LEAK=" "$(run_ctx)"

# 7. A caller-set token is respected.
reset
write_secrets
export CLAUDE_CODE_OAUTH_TOKEN=caller-token
eq "caller token kept" "CLAUDE_ACCOUNT= TOKEN=caller-token LEAK=" "$(run_ctx)"
unset CLAUDE_CODE_OAUTH_TOKEN

# 8. __limit without rate.json records now + 1800.
reset
export CLAUDE_ACCOUNT=ultra
printf '{"hook_event_name":"StopFailure"}\n' | run_ctx __limit
unset CLAUDE_ACCOUNT
[ -r "$STATE/ultra.limited" ] || fail "__limit wrote no ultra.limited"
limit_end=$(cat "$STATE/ultra.limited")
if [ "$limit_end" -lt "$((now + 1780))" ] || [ "$limit_end" -gt "$((now + 1820))" ]; then
  fail "__limit wrote $limit_end, expected about $((now + 1800))"
fi

# 8b. __limit uses the window at 100%, else the earliest reset (not the weekly one).
reset
export CLAUDE_ACCOUNT=team
mkdir -p "$STATE"
printf '{"five_hour":{"used_percentage":100,"resets_at":%s},"seven_day":{"used_percentage":40,"resets_at":%s}}\n' "$((now + 300))" "$((now + 86400))" > "$STATE/team.rate.json"
run_ctx __limit </dev/null >/dev/null
eq "__limit 5h at 100%" "$((now + 300))" "$(cat "$STATE/team.limited")"
printf '{"five_hour":{"used_percentage":1,"resets_at":%s},"seven_day":{"used_percentage":0,"resets_at":%s}}\n' "$((now + 300))" "$((now + 86400))" > "$STATE/team.rate.json"
run_ctx __limit </dev/null >/dev/null
eq "__limit none at 100% -> earliest" "$((now + 300))" "$(cat "$STATE/team.limited")"
printf '{"five_hour":{"used_percentage":20,"resets_at":%s},"seven_day":{"used_percentage":100,"resets_at":%s}}\n' "$((now + 300))" "$((now + 86400))" > "$STATE/team.rate.json"
run_ctx __limit </dev/null >/dev/null
eq "__limit 7d at 100%" "$((now + 86400))" "$(cat "$STATE/team.limited")"
unset CLAUDE_ACCOUNT

# 8c. __stop: at a usage limit Claude Code can end the turn normally, with a
# note in the transcript and no StopFailure. The last usage-limit note decides.
TRANSCRIPT="$TMPROOT/transcript.jsonl"
export TRANSCRIPT
note() { # kind uuid -> one transcript record with a usage-limit note
  printf '{"type":"user","isMeta":true,"usageLimitNote":"%s","uuid":"%s","message":{"role":"user","content":"[note]"}}\n' "$1" "$2"
}
run_stop() {
  printf '{"hook_event_name":"Stop","session_id":"abc","transcript_path":"%s"}\n' "$TRANSCRIPT" |
    run_ctx __stop
}
reset
export CLAUDE_ACCOUNT=team
# The words of the note in a prompt, a tool result or an assistant record are not a note.
{
  printf '{"type":"user","uuid":"u1","message":{"role":"user","content":"[Usage limit reached; this is a prompt]"}}\n'
  printf '{"type":"user","uuid":"u2","message":{"role":"user","content":[{"type":"tool_result","content":"\\"usageLimitNote\\":\\"wrap_up\\" [Usage limit reached"}]}}\n'
  printf '{"type":"assistant","uuid":"u3","usageLimitNote":"wrap_up","message":{"role":"assistant","content":[]}}\n'
} > "$TRANSCRIPT"
run_stop
[ ! -e "$STATE/team.limited" ] || fail "__stop found a note where there is none"
# A wrap-up note marks the account. Outside T3 Code and the wrapper, nothing is killed.
note wrap_up n1 >> "$TRANSCRIPT"
run_stop
[ -r "$STATE/team.limited" ] || fail "__stop wrote no team.limited"
grep -q 'usage-limit note kind=wrap_up' "$LOG" || fail "log has no usage-limit note line"
grep -q 'no kill: not t3/terminal' "$LOG" || fail "__stop log has no no-kill reason"
# The same note decides one time only.
rm -f "$STATE/team.limited"
run_stop
[ ! -e "$STATE/team.limited" ] || fail "__stop handled the same note two times"
# A release note after a wrap-up note cancels it.
note wrap_up n2 >> "$TRANSCRIPT"
note release n3 >> "$TRANSCRIPT"
run_stop
[ ! -e "$STATE/team.limited" ] || fail "__stop ignored the release note"
# A near-limit note is a limit too.
note near_limit n4 >> "$TRANSCRIPT"
run_stop
[ -r "$STATE/team.limited" ] || fail "__stop ignored the near_limit note"
# Without the field, the text of the wrap-up note is enough.
rm -f "$STATE/team.limited"
printf '{"type":"user","isMeta":true,"uuid":"n5","message":{"role":"user","content":"[Usage limit reached; a short grace allowance remains]"}}\n' >> "$TRANSCRIPT"
run_stop
[ -r "$STATE/team.limited" ] || fail "__stop ignored the text of the wrap-up note"

# 8d. __stop does not end claude when no other account can take over.
rm -f "$LOG"
printf '%s\n' "$((now + 3600))" > "$STATE/ultra.limited"
note wrap_up n6 >> "$TRANSCRIPT"
run_stop
grep -q 'no kill: no other account is available' "$LOG" || fail "__stop did not check the other account"
rm -f "$LOG" "$STATE/ultra.limited"
note wrap_up n7 >> "$TRANSCRIPT"
CLAUDE_CTX_ACCOUNTS=team run_stop
grep -q 'no kill: no other account is available' "$LOG" || fail "__stop counted an account that has no token"
unset CLAUDE_ACCOUNT

# 8e. __limit takes the reset time of the failed request from the transcript.
# Claude Code writes it as quotaLimits.resetsAt (and apiErrorParams) in the
# error record of the request that the server rejected.
iso() { # epoch -> ISO 8601 UTC
  date -u -d "@$1" +%Y-%m-%dT%H:%M:%SZ 2>/dev/null || date -u -r "$1" +%Y-%m-%dT%H:%M:%SZ
}
touch_stamp() { # epoch -> touch -t stamp, local time
  date -d "@$1" +%Y%m%d%H%M.%S 2>/dev/null || date -r "$1" +%Y%m%d%H%M.%S
}
LT="$TMPROOT/limit-transcript.jsonl"
export LT
rec() { # timestamp-json quota-reset-json params-reset-json error -> one error record
  printf '{"parentUuid":"p1","isSidechain":false,"type":"assistant","uuid":"r-%s","timestamp":%s,"message":{"id":"m1","model":"<synthetic>","role":"assistant","stop_reason":"stop_sequence","type":"message","content":[{"type":"text","text":"You hit your weekly limit"}]},"requestId":"req_1","apiError":"usage_limit_reached","apiErrorParams":{"rate_limit_info":{"status":"rejected","resetsAt":%s,"rateLimitType":"seven_day","overageStatus":"rejected","isUsingOverage":false}},"quotaLimits":{"status":"rejected","resetsAt":%s,"unifiedRateLimitFallbackAvailable":false,"rateLimitType":"seven_day","overageStatus":"rejected","isUsingOverage":false},"error":"%s","isApiErrorMessage":true,"apiErrorStatus":429,"apiErrorType":"rate_limit_error","sessionId":"abc","version":"2.1.325"}\n' \
    "$RANDOM" "$1" "$3" "$2" "$4"
}
fresh_rec() { # quota-reset params-reset [error] -> a record from 5 seconds ago
  rec "\"$(iso "$(( $(date +%s) - 5 ))")\"" "$1" "$2" "${3:-rate_limit}"
}
plain_rec() { printf '{"type":"user","uuid":"u-%s","message":{"role":"user","content":"hi"}}\n' "$RANDOM"; }
limit_payload() { # transcript-path [error]
  printf '{"hook_event_name":"StopFailure","session_id":"abc","transcript_path":"%s","error":"%s","error_details":"429","last_assistant_message":"You hit your weekly limit"}\n' \
    "$1" "${2:-rate_limit}"
}
run_limit() { # [error] -> runs __limit on $LT; status in limit_status
  limit_payload "$LT" "${1:-rate_limit}" | run_ctx __limit >/dev/null 2>&1
  limit_status=$?
}
clean_team() {
  rm -f "$STATE/team.limited" "$STATE/team.rate.json" "$LOG"
  mkdir -p "$STATE"
}
expect_reset() { # label value
  eq "$1" "$2" "$(cat "$STATE/team.limited" 2>/dev/null)"
  eq "$1: exit status" "0" "$limit_status"
}
expect_default() { # label: now + 1800, the existing fallback
  local v n
  v=$(cat "$STATE/team.limited" 2>/dev/null)
  n=$(date +%s)
  case "$v" in
    ''|*[!0-9]*) fail "$1: team.limited is '$v', expected about now + 1800" ;;
  esac
  if [ "$v" -lt "$((n + 1770))" ] || [ "$v" -gt "$((n + 1810))" ]; then
    fail "$1: team.limited is $v, expected about $((n + 1800))"
  fi
  eq "$1: exit status" "0" "$limit_status"
}
reset
export CLAUDE_ACCOUNT=team
R=$(( $(date +%s) + 5 * 86400 ))
R2=$(( $(date +%s) + 3 * 86400 ))

# T1 (B1, B9): a fresh rate_limit record and no rate.json -> its reset.
clean_team
{ plain_rec; fresh_rec "$R" "$R"; } > "$LT"
run_limit
expect_reset "T1 transcript reset" "$R"
grep -q "limit account=team until=$(iso "$R") source=transcript" "$LOG" ||
  fail "T1: log has no source=transcript line"

# T1b (B1): the transcript wins over a rate.json at 100%.
clean_team
printf '{"five_hour":{"used_percentage":100,"resets_at":%s}}\n' "$(( $(date +%s) + 300 ))" > "$STATE/team.rate.json"
{ fresh_rec "$R" "$R"; } > "$LT"
run_limit
expect_reset "T1b transcript over rate.json" "$R"

# T1c (B2): field order and validity.
clean_team
fresh_rec null "$R2" > "$LT"
run_limit
expect_reset "T1c only apiErrorParams" "$R2"
clean_team
fresh_rec "$R" "$R2" > "$LT"
run_limit
expect_reset "T1c quotaLimits first" "$R"
clean_team
fresh_rec "$(( $(date +%s) - 10 ))" "$R2" > "$LT"
run_limit
expect_default "T1c invalid first field, second not tried"

# T2 (B2): invalid reset values fall back.
for bad in '"1796583600"' 0 "$(( $(date +%s) - 10 ))" "$(( $(date +%s) + 691260 ))" 1.5 true; do
  clean_team
  fresh_rec "$bad" null > "$LT"
  run_limit
  expect_default "T2 reset $bad"
done

# T3 (B3): freshness of the record.
clean_team
rec "\"$(iso "$(( $(date +%s) - 601 ))")\"" "$R" "$R" rate_limit > "$LT"
run_limit
expect_default "T3 record older than 600 s"
for ts in null '"not a time"' '17'; do
  clean_team
  rec "$ts" "$R" "$R" rate_limit > "$LT"
  run_limit
  expect_default "T3 timestamp $ts"
done
clean_team
rec "\"$(iso "$(( $(date +%s) - 30 ))" | sed 's/Z$/.261Z/')\"" "$R" "$R" rate_limit > "$LT"
run_limit
expect_reset "T3 fractional timestamp" "$R"
clean_team
rec "\"$(iso "$(( $(date +%s) - 30 ))")\"" "$R" "$R" rate_limit > "$LT"
run_limit
expect_reset "T3 whole-second timestamp" "$R"

# T4 (B4, s1-1): the payload and the last error record must both be rate_limit.
clean_team
fresh_rec "$R" "$R" > "$LT"
run_limit billing_error
expect_default "T4a payload billing_error with a fresh rate_limit record"
clean_team
printf '{"hook_event_name":"StopFailure","session_id":"abc","transcript_path":"%s"}\n' "$LT" |
  run_ctx __limit >/dev/null 2>&1
limit_status=$?
expect_default "T4 payload without error"
clean_team
printf '{"hook_event_name":"StopFailure","error":"rate_limit"}\n' | run_ctx __limit >/dev/null 2>&1
limit_status=$?
expect_default "T4 no transcript_path"
clean_team
limit_payload "$TMPROOT/missing.jsonl" | run_ctx __limit >/dev/null 2>&1
limit_status=$?
expect_default "T4 missing transcript"
clean_team
mkdir -p "$TMPROOT/dir.jsonl"
limit_payload "$TMPROOT/dir.jsonl" | run_ctx __limit >/dev/null 2>&1
limit_status=$?
expect_default "T4 transcript is a directory"
clean_team
printf 'not json {\n' | run_ctx __limit >/dev/null 2>&1
limit_status=$?
expect_default "T4 payload not JSON"
clean_team
{ fresh_rec "$R" "$R"; fresh_rec null null billing_error; } > "$LT"
run_limit
expect_default "T4 last error record is billing_error"
clean_team
{ fresh_rec "$R" "$R"; plain_rec; } > "$LT"
run_limit
expect_reset "T4 a later plain record does not hide the error record" "$R"

# T4c (B4): no jq on PATH, and a transcript that cannot be read.
NOJQ="$TMPROOT/nojq"
mkdir -p "$NOJQ"
for d in /usr/bin /bin; do
  for f in "$d"/*; do
    n="${f##*/}"
    [ "$n" = jq ] && continue
    [ -e "$NOJQ/$n" ] || ln -s "$f" "$NOJQ/$n" 2>/dev/null
  done
done
clean_team
fresh_rec "$R" "$R" > "$LT"
limit_payload "$LT" > "$TMPROOT/payload.json"
PATH="$NOJQ" /bin/bash "$CTX" __limit < "$TMPROOT/payload.json" >/dev/null 2>&1
limit_status=$?
PATH="$NOJQ" /bin/bash -c "command -v jq" >/dev/null 2>&1 && fail "T4c: jq is still on the test PATH"
expect_default "T4c no jq"
clean_team
fresh_rec "$R" "$R" > "$LT"
chmod 000 "$LT"
if [ -r "$LT" ]; then
  printf 'skip: T4c unreadable transcript (this user can read mode 000 files)\n'
else
  run_limit
  expect_default "T4c unreadable transcript"
fi
chmod 644 "$LT"

# T4d (B1): the payload must be exactly one JSON object.
clean_team
fresh_rec "$R" "$R" > "$LT"
{ limit_payload "$LT"; printf 'null\n'; } | run_ctx __limit >/dev/null 2>&1
limit_status=$?
expect_default "T4d payload object followed by null"
clean_team
{ printf '{}\n'; limit_payload "$LT"; } | run_ctx __limit >/dev/null 2>&1
limit_status=$?
expect_default "T4d payload {} followed by an object"

# T4b (B4): jq fails on the transcript but works for rate.json.
JQFAIL="$TMPROOT/jqfail"
mkdir -p "$JQFAIL"
{
  printf '#!/usr/bin/env bash\n'
  printf 'real=%q\n' "$FAKEBIN/jq"
  cat <<'JQ'
in=$(mktemp)
if [ -t 0 ]; then : > "$in"; else cat > "$in"; fi
hit=0
grep -q isApiErrorMessage "$in" 2>/dev/null && hit=1
for a in "$@"; do
  [ -f "$a" ] && grep -q isApiErrorMessage "$a" 2>/dev/null && hit=1
done
if [ "$hit" = 1 ]; then
  rm -f "$in"
  printf '1796583600\n'
  exit 1
fi
"$real" "$@" < "$in"
s=$?
rm -f "$in"
exit "$s"
JQ
} > "$JQFAIL/jq"
chmod +x "$JQFAIL/jq"
clean_team
RATE_RESET=$(( $(date +%s) + 7200 ))
printf '{"five_hour":{"used_percentage":100,"resets_at":%s}}\n' "$RATE_RESET" > "$STATE/team.rate.json"
fresh_rec "$R" "$R" > "$LT"
limit_payload "$LT" | PATH="$JQFAIL:$PATH" run_ctx __limit >/dev/null 2>&1
limit_status=$?
expect_reset "T4b jq fails on the transcript -> rate.json" "$RATE_RESET"

# T5 (B5): the inspected window.
clean_team
{ fresh_rec "$R" "$R"; i=0; while [ "$i" -lt 400 ]; do plain_rec; i=$((i + 1)); done; } > "$LT"
run_limit
expect_default "T5 record 401 lines from the end"
clean_team
{ fresh_rec "$R" "$R"; i=0; while [ "$i" -lt 399 ]; do plain_rec; i=$((i + 1)); done; } > "$LT"
run_limit
expect_reset "T5 record 400 lines from the end" "$R"
BIG=$(head -c 1100000 /dev/zero | tr '\0' 'a')
clean_team
{ printf '{"type":"user","pad":"%s"}\n' "$BIG"; fresh_rec "$R" "$R"; } > "$LT"
run_limit
expect_reset "T5 record after a line larger than 1 MiB" "$R"
clean_team
{ printf '{"pad":"%s",' "$BIG"; fresh_rec "$R" "$R" | sed 's/^{//'; } > "$LT"
[ "$(wc -l < "$LT" | tr -d ' ')" = 1 ] && [ "$(wc -c < "$LT" | tr -d ' ')" -gt 1048576 ] ||
  fail "T5: the fixture is not one line larger than 1 MiB"
jq -e '.quotaLimits.resetsAt' "$LT" >/dev/null 2>&1 || fail "T5: the large fixture is not a valid record"
run_limit
expect_default "T5 record inside a last line larger than 1 MiB"
clean_team
{ printf 'garbage line\n{"broken":\n'; fresh_rec "$R" "$R"; printf '\x00\x01 not json\n'; } > "$LT"
run_limit
expect_reset "T5 garbage lines around the record" "$R"
unset BIG

# T6 (B6, B9, B11): a later recorded reset is kept.
clean_team
fresh_rec "$R" "$R" > "$LT"
run_limit
rm -f "$LOG"
printf '{"hook_event_name":"StopFailure","error":"rate_limit"}\n' | run_ctx __limit >/dev/null 2>&1
limit_status=$?
expect_reset "T6 fallback __limit keeps the weekly reset" "$R"
grep -q "limit account=team until=$(iso "$R") source=limited-file" "$LOG" ||
  fail "T6: log has no source=limited-file line"
note wrap_up "t6-$RANDOM" > "$TRANSCRIPT"
run_stop >/dev/null 2>&1
limit_status=$?
expect_reset "T6 __stop keeps the weekly reset" "$R"
clean_team
printf '%s\n' "$(( $(date +%s) - 60 ))" > "$STATE/team.limited"
printf '{"hook_event_name":"StopFailure","error":"rate_limit"}\n' | run_ctx __limit >/dev/null 2>&1
limit_status=$?
expect_default "T6 an expired value is replaced"
clean_team
printf '%s\n' "$R2" > "$STATE/team.limited"
fresh_rec "$R" "$R" > "$LT"
run_limit
expect_reset "T6 a later candidate replaces an earlier value" "$R"

# T6b (B8): the per-account lock is a flock on <account>.lock.
hold_lock() { # seconds -> a background process that holds the lock; pid in holder
  perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or exit 2; flock($f, LOCK_EX) or exit 3; open(my $r, ">", $ARGV[2]); close $r; sleep $ARGV[1]' \
    "$STATE/team.lock" "$1" "$TMPROOT/holding" &
  holder=$!
  TEST_PIDS="$TEST_PIDS $holder"
  wait_file "$TMPROOT/holding" 5 || fail "the test could not take the lock"
  rm -f "$TMPROOT/holding"
}
lock_free() { # -> true when nobody holds the lock
  perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or exit 2; exit(flock($f, LOCK_EX | LOCK_NB) ? 0 : 1)' "$STATE/team.lock"
}
lock_free_soon() { # -> true when the lock is free within 1 s (the mv test
  # wrapper can leave its sleep child running for up to 0.1 s)
  local n=0
  while [ "$n" -lt 10 ]; do
    lock_free && return 0
    sleep 0.1
    n=$((n + 1))
  done
  return 1
}
wait_file() { # path seconds
  local n=0
  while [ ! -e "$1" ] && [ "$n" -lt $(( $2 * 10 )) ]; do sleep 0.1; n=$((n + 1)); done
  [ -e "$1" ]
}
clean_team
printf '%s\n' "$R2" > "$STATE/team.limited"
fresh_rec "$R" "$R" > "$LT"
hold_lock 30
t0=$(date +%s)
run_limit
t1=$(date +%s)
expect_reset "T6b held lock: value unchanged" "$R2"
[ "$((t1 - t0))" -ge 1 ] || fail "T6b: __limit did not wait for the lock"
[ "$((t1 - t0))" -le 5 ] || fail "T6b: __limit waited $((t1 - t0)) s for the lock"
grep -q 'lock timeout account=team' "$LOG" || fail "T6b: log has no lock timeout line"
if grep -q 'limit account=team' "$LOG"; then
  fail "T6b: a limit line was logged after a lock timeout"
fi
kill -KILL "$holder" 2>/dev/null
wait "$holder" 2>/dev/null
run_limit
expect_reset "T6b the lock of a killed holder is free" "$R"
lock_free || fail "T6b: the lock is held after a normal run"

# T6d (B8): without perl the lock cannot be taken: nothing is written, and
# the end_claude decision still runs.
NOPERL="$TMPROOT/noperl"
mkdir -p "$NOPERL"
for d in /usr/bin /bin; do
  for f in "$d"/*; do
    n="${f##*/}"
    case "$n" in
      perl|perl[0-9]*) continue ;;
    esac
    [ -e "$NOPERL/$n" ] || ln -s "$f" "$NOPERL/$n" 2>/dev/null
  done
done
PATH="$FAKEBIN:$NOPERL" /bin/bash -c "command -v perl" >/dev/null 2>&1 && fail "T6d: perl is still on the test PATH"
clean_team
printf '%s\n' "$R2" > "$STATE/team.limited"
fresh_rec "$R" "$R" > "$LT"
limit_payload "$LT" > "$TMPROOT/payload.json"
PATH="$FAKEBIN:$NOPERL" /bin/bash "$CTX" __limit < "$TMPROOT/payload.json" >/dev/null 2>&1
limit_status=$?
expect_reset "T6d no perl: value unchanged" "$R2"
grep -q 'lock timeout account=team' "$LOG" || fail "T6d: log has no lock timeout line"
if grep -q 'limit account=team' "$LOG"; then
  fail "T6d: a limit line was logged without the lock"
fi
grep -q 'no kill: not t3/terminal' "$LOG" || fail "T6d: the end_claude decision did not run"

# A mv first on PATH that pauses or fails the publication of a .limited file.
REAL_MV=$(command -v mv)
MVDIR="$TMPROOT/mvwrap"
mkdir -p "$MVDIR"
export MV_GO="$TMPROOT/mv.go" MV_PID="$TMPROOT/mv.pid" MV_MODE=""
{
  printf '#!/usr/bin/env bash\n'
  printf 'real=%q\n' "$REAL_MV"
  cat <<'MV'
last=""
for a in "$@"; do last="$a"; done
case "$last" in
  *.limited)
    case "${MV_MODE:-}" in
      fail) exit 1 ;;
      pause)
        printf '%s\n' "$$" > "$MV_PID"
        n=0
        while [ ! -e "$MV_GO" ] && [ "$n" -lt 150 ]; do sleep 0.1; n=$((n + 1)); done
        ;;
    esac
    ;;
esac
exec "$real" "$@"
MV
} > "$MVDIR/mv"
chmod +x "$MVDIR/mv"
only_state_files() { # label: no temp files or lock left in the state dir
  local f extra=""
  for f in "$STATE"/* "$STATE"/.[!.]*; do
    [ -e "$f" ] || continue
    case "${f##*/}" in
      failover.log|team.limited|team.rate.json|team.lock|notes.seen) ;;
      *) extra="$extra ${f##*/}" ;;
    esac
  done
  [ -z "$extra" ] || fail "$1: left in the state dir:$extra"
}

# T6c (B6, B8): a fallback writer that times out does not undo a weekly writer.
clean_team
rm -f "$MV_GO" "$MV_PID"
fresh_rec "$R" "$R" > "$LT"
limit_payload "$LT" | MV_MODE=pause PATH="$MVDIR:$PATH" run_ctx __limit >/dev/null 2>&1 &
weekly=$!
TEST_PIDS="$TEST_PIDS $weekly"
wait_file "$MV_PID" 5 || fail "T6c: the weekly writer did not reach publication"
printf '{"hook_event_name":"StopFailure","error":"rate_limit"}\n' | run_ctx __limit >/dev/null 2>&1
limit_status=$?
eq "T6c: fallback exit status" "0" "$limit_status"
[ ! -e "$STATE/team.limited" ] || fail "T6c: the fallback writer published under a held lock"
lock_free && fail "T6c: the weekly writer lost its lock"
: > "$MV_GO"
wait "$weekly" 2>/dev/null
limit_status=$?
expect_reset "T6c weekly value remains" "$R"
only_state_files "T6c"
lock_free || fail "T6c: the lock is held after both writers ended"

# T7 (B7): a kill before publication leaves the old value whole.
clean_team
rm -f "$MV_GO" "$MV_PID"
printf '%s\n' "$R2" > "$STATE/team.limited"
fresh_rec "$R" "$R" > "$LT"
limit_payload "$LT" | MV_MODE=pause PATH="$MVDIR:$PATH" run_ctx __limit >/dev/null 2>&1 &
hook=$!
TEST_PIDS="$TEST_PIDS $hook"
wait_file "$MV_PID" 5 || fail "T7: the hook did not reach publication"
eq "T7 readers see the old value during the write" "$R2" "$(cat "$STATE/team.limited")"
kill -TERM "$hook" "$(cat "$MV_PID")" 2>/dev/null
for p in $(pgrep -P "$hook" 2>/dev/null); do kill -TERM "$p" 2>/dev/null; done
wait "$hook" 2>/dev/null
eq "T7 old value after the kill" "$R2" "$(cat "$STATE/team.limited")"
run_limit
expect_reset "T7 a new run publishes" "$R"
[ "$(wc -l < "$STATE/team.limited" | tr -d ' ')" = 1 ] || fail "T7: team.limited is not one line"

# T7c (B10, B8): TERM or HUP during the write: exit 0, old value whole,
# temporary file removed, lock free. The hook is a direct child here.
for sig in TERM HUP; do
  clean_team
  rm -f "$MV_GO" "$MV_PID"
  printf '%s\n' "$R2" > "$STATE/team.limited"
  fresh_rec "$R" "$R" > "$LT"
  limit_payload "$LT" > "$TMPROOT/payload.json"
  MV_MODE=pause PATH="$MVDIR:$PATH" bash "$CTX" __limit < "$TMPROOT/payload.json" >/dev/null 2>&1 &
  hook=$!
  TEST_PIDS="$TEST_PIDS $hook"
  wait_file "$MV_PID" 5 || fail "T7c $sig: the hook did not reach publication"
  kill -"$sig" "$hook" 2>/dev/null
  kill -"$sig" "$(cat "$MV_PID")" 2>/dev/null
  wait "$hook" 2>/dev/null
  limit_status=$?
  expect_reset "T7c $sig keeps the old value" "$R2"
  only_state_files "T7c $sig"
  lock_free_soon || fail "T7c $sig: the lock is held after the hook ended"
done

# T7d (B8): SIGKILL to the hook alone while its mv is paused. That mv still
# holds the lock, so no other writer gets in before it ends.
clean_team
rm -f "$MV_GO" "$MV_PID"
printf '%s\n' "$R2" > "$STATE/team.limited"
fresh_rec "$R" "$R" > "$LT"
limit_payload "$LT" > "$TMPROOT/payload.json"
MV_MODE=pause PATH="$MVDIR:$PATH" bash "$CTX" __limit < "$TMPROOT/payload.json" >/dev/null 2>&1 &
hook=$!
TEST_PIDS="$TEST_PIDS $hook"
wait_file "$MV_PID" 5 || fail "T7d: the hook did not reach publication"
mvpid=$(cat "$MV_PID")
kill -KILL "$hook" 2>/dev/null
wait "$hook" 2>/dev/null
alive "$mvpid" || fail "T7d: the paused mv did not survive the hook"
R3=$(( $(date +%s) + 6 * 86400 ))
fresh_rec "$R3" "$R3" > "$LT"
run_limit
expect_reset "T7d no write while the killed hook's mv holds the lock" "$R2"
grep -q 'lock timeout account=team' "$LOG" || fail "T7d: log has no lock timeout line"
: > "$MV_GO"
n=0
while alive "$mvpid" && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
eq "T7d the paused mv publishes when it ends" "$R" "$(cat "$STATE/team.limited")"
fresh_rec "$R3" "$R3" > "$LT"
run_limit
expect_reset "T7d a later candidate publishes after that mv" "$R3"
lock_free_soon || fail "T7d: the lock is held after every writer ended"

# T7b (B7, B8): a failed publication keeps the old value and cleans up.
clean_team
printf '%s\n' "$R2" > "$STATE/team.limited"
fresh_rec "$R" "$R" > "$LT"
limit_payload "$LT" | MV_MODE=fail PATH="$MVDIR:$PATH" run_ctx __limit >/dev/null 2>&1
limit_status=$?
expect_reset "T7b failed mv keeps the old value" "$R2"
only_state_files "T7b"
lock_free || fail "T7b: the lock is held after a failed publication"
unset MV_GO MV_PID MV_MODE
unset CLAUDE_ACCOUNT

# T9 (B12): the docs describe what T3 does after a limit.
for doc in README.md docs/agent-workflow.md; do
  if grep -qi 'reopens the thread' "$ROOT/$doc"; then
    fail "T9: $doc still says T3 reopens the thread"
  fi
  grep -qi 'next message' "$ROOT/$doc" || fail "T9: $doc does not name the next message"
  grep -qi 'same account' "$ROOT/$doc" || fail "T9: $doc does not say it can be the same account"
  grep -qi 'transcript' "$ROOT/$doc" || fail "T9: $doc does not name the transcript as a reset source"
  # shellcheck disable=SC2016  # literal backticks of the Markdown text
  tr '\n' ' ' < "$ROOT/$doc" | grep -q '`__stop` uses `rate.json`, then 30 minutes' ||
    fail "T9: $doc does not give the __stop source order"
done

# T9b (B13): CI runs these tests on macOS too.
awk '/^  stow-macos:/{m=1} m' "$ROOT/.github/workflows/ci.yml" | grep -q 'test-claude-ctx.sh' ||
  fail "T9b: the stow-macos job does not run test-claude-ctx.sh"

# 9. __statusline stores rate_limits and prints one line.
reset
export CLAUDE_ACCOUNT=ultra
line=$(printf '%s' '{"rate_limits":{"five_hour":{"used_percentage":42.4,"resets_at":1},"seven_day":{"used_percentage":13,"resets_at":2}}}' | run_ctx __statusline)
unset CLAUDE_ACCOUNT
eq "__statusline output" "ultra · 5h 42% · 7d 13%" "$line"
[ -r "$STATE/ultra.rate.json" ] || fail "__statusline wrote no ultra.rate.json"
jq -e '.five_hour.used_percentage == 42.4 and .seven_day.used_percentage == 13' \
  "$STATE/ultra.rate.json" >/dev/null 2>&1 ||
  fail "__statusline stored the wrong rate_limits"

# 10. The debug log records the pick and never a token value.
reset
write_secrets
run_ctx >/dev/null
[ -r "$LOG" ] || fail "no failover.log"
grep -q 'pick=' "$LOG" || fail "log has no pick= line"
if grep -qE 'tok-(ultra|team)' "$LOG"; then
  fail "log contains a token value"
fi

if [ "$(uname -s)" != "Linux" ]; then
  printf 'skip: process, wrapper and shim tests need Linux (11-16)\n'
else
  # 11. T3 exec mode: __limit ends the claude PID it exported.
  reset
  write_secrets
  PROCDIR="$TMPROOT/proc-t3"
  mkdir -p "$PROCDIR"
  cat > "$PROCDIR/claude" <<'PROC'
#!/usr/bin/env bash
"$CTX" __limit <<<'{}'
exec sleep 30
PROC
  chmod +x "$PROCDIR/claude"
  T3CODE_THREAD_ID=test PATH="$PROCDIR:$PATH" bash "$CTX" </dev/null >/dev/null 2>&1 &
  pid=$!
  TEST_PIDS="$TEST_PIDS $pid"
  wait_gone "$pid" 4 || fail "__limit did not end claude under T3 Code"
  wait "$pid" 2>/dev/null || true
  [ -r "$STATE/team.limited" ] || fail "__limit wrote no team.limited"
  grep -q 'kill pid=' "$LOG" || fail "log has no kill decision"

  # 11b. (T8, B10) T3 exec mode with a real transcript payload: the reset of
  # the failed request is stored, and claude still ends.
  reset
  write_secrets
  R=$(( $(date +%s) + 5 * 86400 ))
  fresh_rec "$R" "$R" > "$LT"
  export LT
  PROCDIR="$TMPROOT/proc-t3-transcript"
  mkdir -p "$PROCDIR"
  cat > "$PROCDIR/claude" <<'PROC'
#!/usr/bin/env bash
printf '{"hook_event_name":"StopFailure","session_id":"abc","transcript_path":"%s","error":"rate_limit"}\n' "$LT" |
  "$CTX" __limit
exec sleep 30
PROC
  chmod +x "$PROCDIR/claude"
  T3CODE_THREAD_ID=test PATH="$PROCDIR:$PATH" bash "$CTX" </dev/null >/dev/null 2>&1 &
  pid=$!
  TEST_PIDS="$TEST_PIDS $pid"
  wait_gone "$pid" 4 || fail "11b: __limit did not end claude under T3 Code"
  wait "$pid" 2>/dev/null || true
  eq "11b: stored reset" "$R" "$(cat "$STATE/team.limited" 2>/dev/null)"

  # 12. Exec mode outside T3 and without a wrapper: nothing is killed.
  reset
  write_secrets
  PROCDIR="$TMPROOT/proc-plain"
  mkdir -p "$PROCDIR"
  cat > "$PROCDIR/claude" <<'PROC'
#!/usr/bin/env bash
"$CTX" __limit <<<'{}'
exec sleep 30
PROC
  chmod +x "$PROCDIR/claude"
  PATH="$PROCDIR:$PATH" bash "$CTX" </dev/null >/dev/null 2>&1 &
  pid=$!
  TEST_PIDS="$TEST_PIDS $pid"
  sleep 2
  alive "$pid" || fail "__limit killed claude outside T3 Code and the wrapper"
  kill -TERM "$pid" 2>/dev/null || true
  wait "$pid" 2>/dev/null || true
  [ -r "$STATE/team.limited" ] || fail "__limit wrote no team.limited (plain)"
  grep -q 'no kill: not t3/terminal' "$LOG" || fail "log has no no-kill reason"

  # 13. Wrapper mode relaunches on the other account with --resume.
  reset
  write_secrets
  export COUNTER="$TMPROOT/counter" ACCOUNT_OUT="$TMPROOT/account" ARGS_OUT="$TMPROOT/args"
  PROCDIR="$TMPROOT/proc-wrap"
  mkdir -p "$PROCDIR"
  cat > "$PROCDIR/claude" <<'PROC'
#!/usr/bin/env bash
n=0
[ -f "$COUNTER" ] && n=$(cat "$COUNTER")
n=$((n + 1))
printf '%s' "$n" > "$COUNTER"
if [ "$n" -eq 1 ]; then
  "$CTX" __limit <<<'{"session_id":"abc"}'
  exec sleep 30
fi
printf '%s\n' "${CLAUDE_ACCOUNT:-}" > "$ACCOUNT_OUT"
printf '%s\n' "$@" > "$ARGS_OUT"
exit 0
PROC
  chmod +x "$PROCDIR/claude"
  PATH="$PROCDIR:$PATH" CLAUDE_CTX_FORCE_WRAP=1 timeout 20 \
    bash "$CTX" --model x --continue hello </dev/null >/dev/null 2>&1
  status=$?
  eq "wrapper exit status" "0" "$status"
  eq "wrapper relaunch account" "ultra" "$(cat "$ACCOUNT_OUT" 2>/dev/null)"
  eq "wrapper relaunch args" \
    "$(printf '%s\n' --model x --resume abc)" \
    "$(sed -n 1,4p "$ARGS_OUT" 2>/dev/null)"
  grep -q 'different subscription account' "$ARGS_OUT" ||
    fail "relaunch on ultra has no resume prompt"
  eq "wrapper relaunch count" "2" "$(cat "$COUNTER" 2>/dev/null)"
  grep -q 'relaunch #1 --resume abc on ultra' "$LOG" || fail "log has no relaunch line"

  # 13b. A wrap-up note at a normal turn end relaunches in the same way. The
  # resumed session still has the note, and it must not relaunch again.
  reset
  write_secrets
  rm -f "$COUNTER" "$ACCOUNT_OUT" "$ARGS_OUT"
  note wrap_up w1 > "$TRANSCRIPT"
  PROCDIR="$TMPROOT/proc-stop"
  mkdir -p "$PROCDIR"
  cat > "$PROCDIR/claude" <<'PROC'
#!/usr/bin/env bash
n=0
[ -f "$COUNTER" ] && n=$(cat "$COUNTER")
n=$((n + 1))
printf '%s' "$n" > "$COUNTER"
printf '{"session_id":"abc","transcript_path":"%s"}\n' "$TRANSCRIPT" | "$CTX" __stop
if [ "$n" -eq 1 ]; then
  exec sleep 30
fi
printf '%s\n' "${CLAUDE_ACCOUNT:-}" > "$ACCOUNT_OUT"
printf '%s\n' "$@" > "$ARGS_OUT"
exit 0
PROC
  chmod +x "$PROCDIR/claude"
  PATH="$PROCDIR:$PATH" CLAUDE_CTX_FORCE_WRAP=1 timeout 20 \
    bash "$CTX" --model x </dev/null >/dev/null 2>&1
  eq "__stop relaunch account" "ultra" "$(cat "$ACCOUNT_OUT" 2>/dev/null)"
  eq "__stop relaunch args" \
    "$(printf '%s\n' --model x --resume abc)" \
    "$(sed -n 1,4p "$ARGS_OUT" 2>/dev/null)"
  grep -q 'different subscription account' "$ARGS_OUT" ||
    fail "__stop relaunch has no resume prompt"
  eq "__stop relaunch count" "2" "$(cat "$COUNTER" 2>/dev/null)"
  [ -r "$STATE/team.limited" ] || fail "__stop relaunch wrote no team.limited"
  [ ! -e "$STATE/ultra.limited" ] || fail "__stop marked the new account for the old note"

  # 13c. With one account only, a rate limit relaunches on the same account,
  # and the prompt does not say that the limit is gone.
  reset
  printf 'CLAUDE_TOKEN_TEAM=tok-team\n' > "$SECRETS"
  rm -f "$COUNTER" "$ACCOUNT_OUT" "$ARGS_OUT"
  PATH="$TMPROOT/proc-wrap:$PATH" CLAUDE_CTX_FORCE_WRAP=1 timeout 20 \
    bash "$CTX" </dev/null >/dev/null 2>&1
  eq "same-account relaunch account" "team" "$(cat "$ACCOUNT_OUT" 2>/dev/null)"
  eq "same-account relaunch args" \
    "$(printf '%s\n' --resume abc continue)" \
    "$(cat "$ARGS_OUT" 2>/dev/null)"
  unset COUNTER ACCOUNT_OUT ARGS_OUT

  # 13d. (T8, B10) Wrapper mode with a real transcript payload: the reset is
  # stored before the relaunch, and the wrapper resumes the same session.
  reset
  write_secrets
  R=$(( $(date +%s) + 5 * 86400 ))
  fresh_rec "$R" "$R" > "$LT"
  export LT COUNTER="$TMPROOT/counter-t" ACCOUNT_OUT="$TMPROOT/account-t" ARGS_OUT="$TMPROOT/args-t"
  export LIMITED_OUT="$TMPROOT/limited-t"
  PROCDIR="$TMPROOT/proc-wrap-transcript"
  mkdir -p "$PROCDIR"
  cat > "$PROCDIR/claude" <<'PROC'
#!/usr/bin/env bash
n=0
[ -f "$COUNTER" ] && n=$(cat "$COUNTER")
n=$((n + 1))
printf '%s' "$n" > "$COUNTER"
if [ "$n" -eq 1 ]; then
  printf '{"hook_event_name":"StopFailure","session_id":"abc","transcript_path":"%s","error":"rate_limit"}\n' "$LT" |
    "$CTX" __limit
  exec sleep 30
fi
cat "$HOME/.local/state/claude-accounts/team.limited" > "$LIMITED_OUT" 2>/dev/null
printf '%s\n' "${CLAUDE_ACCOUNT:-}" > "$ACCOUNT_OUT"
printf '%s\n' "$@" > "$ARGS_OUT"
exit 0
PROC
  chmod +x "$PROCDIR/claude"
  PATH="$PROCDIR:$PATH" CLAUDE_CTX_FORCE_WRAP=1 timeout 20 \
    bash "$CTX" --model x </dev/null >/dev/null 2>&1
  eq "13d: stored reset before the relaunch" "$R" "$(cat "$LIMITED_OUT" 2>/dev/null)"
  eq "13d: relaunch account" "ultra" "$(cat "$ACCOUNT_OUT" 2>/dev/null)"
  eq "13d: relaunch args" \
    "$(printf '%s\n' --model x --resume abc)" \
    "$(sed -n 1,4p "$ARGS_OUT" 2>/dev/null)"
  unset COUNTER ACCOUNT_OUT ARGS_OUT LIMITED_OUT

  # 14. A caller token never wraps or relaunches.
  reset
  write_secrets
  export COUNTER="$TMPROOT/counter2"
  PROCDIR="$TMPROOT/proc-caller"
  mkdir -p "$PROCDIR"
  cat > "$PROCDIR/claude" <<'PROC'
#!/usr/bin/env bash
printf 'TOKEN=%s\n' "${CLAUDE_CODE_OAUTH_TOKEN:-}"
n=0
[ -f "$COUNTER" ] && n=$(cat "$COUNTER")
printf '%s' "$((n + 1))" > "$COUNTER"
"$CTX" __limit <<<'{"session_id":"abc"}'
exit 0
PROC
  chmod +x "$PROCDIR/claude"
  out=$(CLAUDE_CODE_OAUTH_TOKEN=caller-token PATH="$PROCDIR:$PATH" CLAUDE_CTX_FORCE_WRAP=1 \
    bash "$CTX" </dev/null 2>/dev/null)
  eq "wrapper caller token" "TOKEN=caller-token" "$out"
  eq "wrapper caller token runs once" "1" "$(cat "$COUNTER" 2>/dev/null)"
  unset COUNTER

  # 15. The PATH shim routes claude through claude-ctx.
  reset
  write_secrets
  SHIMA="$TMPROOT/shimA/bin/shims"
  SHIMB="$TMPROOT/shimB"
  mkdir -p "$SHIMA" "$SHIMB"
  cp "$ROOT/bin/shims/claude" "$SHIMA/claude"
  chmod +x "$SHIMA/claude"
  cp "$FAKEBIN/claude" "$SHIMB/claude"
  chmod +x "$SHIMB/claude"
  out=$(PATH="$SHIMA:$SHIMB:$PATH" DOTS_SHIM_DIR="$SHIMA" CLAUDE_CTX_BIN="$CTX" \
    "$SHIMA/claude" </dev/null)
  eq "shim routes to claude-ctx" "CLAUDE_ACCOUNT=team TOKEN=tok-team LEAK=" "$out"

  # 16. Without DOTS_SHIM_DIR the shim is not stripped: fail, do not loop.
  err=$(timeout 5 env -u DOTS_SHIM_DIR PATH="$SHIMA:$SHIMB:$PATH" CLAUDE_CTX_BIN="$CTX" \
    "$SHIMA/claude" </dev/null 2>&1 >/dev/null)
  status=$?
  eq "shim loop guard status" "127" "$status"
  case "$err" in
    *"real claude not found on PATH"*) ;;
    *) fail "shim loop guard printed: $err" ;;
  esac
fi

# 17. Relaunch args keep option values and drop only the prompt.
eval "$(sed -n '/^build_relaunch_args()/,/^}/p' "$CTX")"
relaunch() { build_relaunch_args "$@"; printf '%s|' "${RELAUNCH_ARGS[@]}"; }
eq "relaunch keeps --model value" "--model|opus|" "$(relaunch --model opus)"
eq "relaunch drops prompt" "--model|opus|" "$(relaunch --model opus "fix it")"
eq "relaunch drops resume" "--model=opus|" "$(relaunch --resume abc --model=opus hi)"
eq "relaunch stops at --" "--verbose|" "$(relaunch --verbose -- "a prompt")"
eq "relaunch keeps every variadic value" \
  "--disallowedTools|Bash|Edit|--add-dir|/first|/second|" \
  "$(relaunch --disallowedTools Bash Edit --add-dir /first /second -- task)"
eq "relaunch variadic stops at --" "--allowedTools|Bash|" \
  "$(relaunch --allowedTools Bash -- "a prompt")"
eq "relaunch variadic then more options" "--file|a.png|b.png|--model|opus|" \
  "$(relaunch --file a.png b.png --model opus hi)"

# 18. A caller with its own endpoint or key gets no subscription token,
# not even one inherited from a parent claude, and keeps ANTHROPIC_API_KEY.
reset
write_secrets
eq "caller auth: no token" "CLAUDE_ACCOUNT= TOKEN= LEAK=" \
  "$(ANTHROPIC_AUTH_TOKEN=router CLAUDE_CODE_OAUTH_TOKEN=parent CLAUDE_ACCOUNT=team run_ctx)"
grep -q 'pick=caller-auth' "$LOG" || fail "log has no caller-auth line"
KEYBIN="$TMPROOT/keybin"
mkdir -p "$KEYBIN"
cat > "$KEYBIN/claude" <<'KEY'
#!/usr/bin/env bash
printf 'KEY=%s' "${ANTHROPIC_API_KEY:-}"
KEY
chmod +x "$KEYBIN/claude"
eq "caller auth keeps api key" "KEY=k" \
  "$(PATH="$KEYBIN:$PATH" ANTHROPIC_BASE_URL=https://router.example ANTHROPIC_API_KEY=k run_ctx)"
eq "no caller auth drops api key" "KEY=" "$(PATH="$KEYBIN:$PATH" ANTHROPIC_API_KEY=k run_ctx)"

# 19. A broken npx install of Claude Code fails loudly instead of running
# another claude; other npx tools that call claude still work.
reset
write_secrets
NPXA="$TMPROOT/npm/_npx/aaa"
mkdir -p "$NPXA/node_modules/.bin" "$NPXA/node_modules/@anthropic-ai/claude-code"
err=$(PATH="$NPXA/node_modules/.bin:$PATH" run_ctx --version 2>&1 >/dev/null)
eq "broken npx status" "1" "$?"
case "$err" in
  *"remove $NPXA"*) ;;
  *) fail "broken npx printed: $err" ;;
esac
NPXB="$TMPROOT/npm/_npx/bbb"
mkdir -p "$NPXB/node_modules/.bin"
eq "other npx tool runs claude" "CLAUDE_ACCOUNT=team TOKEN=tok-team LEAK=" \
  "$(PATH="$NPXB/node_modules/.bin:$PATH" run_ctx)"

# 20. The symlink that dots install makes works without DOTS_SHIM_DIR. T3
# Code copies PATH from the login shell but not DOTS_SHIM_DIR.
reset
write_secrets
TREPO="$TMPROOT/repo"
mkdir -p "$TREPO/bin/shims" "$HOME/.local/bin" "$TMPROOT/realbin"
cp "$ROOT/bin/claude-ctx" "$TREPO/bin/claude-ctx"
cp "$ROOT/bin/shims/claude" "$TREPO/bin/shims/claude"
chmod +x "$TREPO/bin/claude-ctx" "$TREPO/bin/shims/claude"
ln -s ../../../repo/bin/claude-ctx "$HOME/.local/bin/claude-ctx"
[ "$HOME/.local/bin/claude-ctx" -ef "$TREPO/bin/claude-ctx" ] ||
  fail "the claude-ctx symlink does not resolve to the test repo"
cat > "$TMPROOT/realbin/claude" <<'REAL'
#!/usr/bin/env bash
printf 'CLAUDE_ACCOUNT=%s TOKEN=%s LEAK=%s\n' \
  "${CLAUDE_ACCOUNT:-}" "${CLAUDE_CODE_OAUTH_TOKEN:-}" "${CLAUDE_TOKEN_ULTRA:-}"
if [ -n "${FAKE_CLAUDE_PATH_FILE:-}" ]; then
  printf '%s' "${PATH:-}" > "$FAKE_CLAUDE_PATH_FILE"
else
  printf 'PATH=%s\n' "${PATH:-}"
fi
exit "${FAKE_CLAUDE_STATUS:-0}"
REAL
chmod +x "$TMPROOT/realbin/claude"
shim_path="$TREPO/bin/shims:$TMPROOT/realbin:$PATH"
account="CLAUDE_ACCOUNT=team TOKEN=tok-team LEAK="

out=$(env -u DOTS_SHIM_DIR -u CLAUDE_CTX_BIN PATH="$shim_path" \
  "$HOME/.local/bin/claude-ctx" </dev/null)
status=$?
eq "symlink without DOTS_SHIM_DIR status" "0" "$status"
eq "symlink without DOTS_SHIM_DIR" "$account" "$(printf '%s\n' "$out" | sed -n 1p)"

# 21. claude-ctx exits with the status of the real claude.
FAKE_CLAUDE_STATUS=23 env -u DOTS_SHIM_DIR -u CLAUDE_CTX_BIN PATH="$shim_path" \
  "$HOME/.local/bin/claude-ctx" </dev/null >/dev/null
eq "real claude exit status" "23" "$?"

# 22. The real path, bash and (on macOS) bash 3.2 as the caller work the same way.
out=$(env -u DOTS_SHIM_DIR -u CLAUDE_CTX_BIN PATH="$shim_path" \
  "$TREPO/bin/claude-ctx" </dev/null)
eq "real path" "$account" "$(printf '%s\n' "$out" | sed -n 1p)"
out=$(env -u DOTS_SHIM_DIR -u CLAUDE_CTX_BIN PATH="$shim_path" \
  bash "$HOME/.local/bin/claude-ctx" </dev/null)
eq "bash caller" "$account" "$(printf '%s\n' "$out" | sed -n 1p)"
if [ "$(uname -s)" = "Darwin" ]; then
  out=$(env -u DOTS_SHIM_DIR -u CLAUDE_CTX_BIN PATH="$shim_path" \
    /bin/bash "$HOME/.local/bin/claude-ctx" </dev/null)
  eq "bash 3.2 caller" "$account" "$(printf '%s\n' "$out" | sed -n 1p)"
fi

# 23. The shim execs claude-ctx, which still finds the real claude.
out=$(env -u DOTS_SHIM_DIR -u CLAUDE_CTX_BIN PATH="$shim_path" \
  "$TREPO/bin/shims/claude" </dev/null)
eq "shim routes to claude-ctx" "$account" "$(printf '%s\n' "$out" | sed -n 1p)"

# 24. claude-ctx drops every entry whose claude is its own shim, and keeps
# every other non-empty entry in its original order.
mkdir -p "$TMPROOT/keep1" "$TMPROOT/keep2"
ln -s "$TREPO/bin/shims" "$TMPROOT/shimalias"
path_file="$TMPROOT/full-path"
FAKE_CLAUDE_PATH_FILE="$path_file" env -u DOTS_SHIM_DIR -u CLAUDE_CTX_BIN \
  PATH="$TREPO/bin/shims:$TMPROOT/keep1:$TMPROOT/shimalias:$TMPROOT/realbin:$TREPO/bin/shims:$TMPROOT/keep2:$PATH" \
  "$HOME/.local/bin/claude-ctx" </dev/null >/dev/null
eq "PATH keeps every other entry in order" \
  "$TMPROOT/keep1:$TMPROOT/realbin:$TMPROOT/keep2:$(drop_empty "$PATH")" \
  "$(cat "$path_file" 2>/dev/null)"

# 25. A chain of relative symlinks resolves to the repo.
ln -s claude-ctx "$HOME/.local/bin/claude-ctx-chain"
out=$(env -u DOTS_SHIM_DIR -u CLAUDE_CTX_BIN PATH="$shim_path" \
  "$HOME/.local/bin/claude-ctx-chain" </dev/null)
eq "relative symlink chain" "$account" "$(printf '%s\n' "$out" | sed -n 1p)"
if [ "$(uname -s)" = "Darwin" ]; then
  out=$(env -u DOTS_SHIM_DIR -u CLAUDE_CTX_BIN PATH="$shim_path" \
    /bin/bash "$HOME/.local/bin/claude-ctx-chain" </dev/null)
  eq "relative symlink chain with bash 3.2" "$account" \
    "$(printf '%s\n' "$out" | sed -n 1p)"
fi

# 26. With no slash in the path, claude-ctx finds itself in the current folder.
out=$(cd "$TREPO/bin" && env -u DOTS_SHIM_DIR -u CLAUDE_CTX_BIN PATH="$shim_path" \
  bash claude-ctx </dev/null)
eq "run from its own folder" "$account" "$(printf '%s\n' "$out" | sed -n 1p)"
if [ "$(uname -s)" = "Darwin" ]; then
  out=$(cd "$TREPO/bin" && env -u DOTS_SHIM_DIR -u CLAUDE_CTX_BIN PATH="$shim_path" \
    /bin/bash claude-ctx </dev/null)
  eq "run from its own folder with bash 3.2" "$account" \
    "$(printf '%s\n' "$out" | sed -n 1p)"
fi

# 27. A newline in a PATH entry must not cut off the entries after it.
nl_dir="$TMPROOT/new"$'\n'"line"
mkdir -p "$nl_dir"
nl_file="$TMPROOT/newline-path"
FAKE_CLAUDE_PATH_FILE="$nl_file" env -u DOTS_SHIM_DIR -u CLAUDE_CTX_BIN \
  PATH="$nl_dir:$TMPROOT/realbin:$PATH" \
  "$HOME/.local/bin/claude-ctx" </dev/null >"$TMPROOT/newline-out"
case "$(cat "$nl_file" 2>/dev/null)" in
  *"$TMPROOT/realbin"*) ;;
  *) fail "newline in PATH dropped the entries after it" ;;
esac
eq "newline in PATH keeps the account" "$account" "$(sed -n 1p "$TMPROOT/newline-out")"

# 28. A client context sets ANTHROPIC_BASE_URL and ANTHROPIC_API_KEY. The
# caller-auth decision must come after the context, so claude keeps that key
# and gets no subscription token.
reset
write_secrets
mkdir -p "$HOME/.config/zsh" "$HOME/.config/dot/ctx"
cp "$ROOT/stow/common/zsh/.config/zsh/contexts.bash" "$HOME/.config/zsh/contexts.bash"
cat > "$HOME/.config/dot/ctx/skit.zsh" <<'CTXZ'
export ANTHROPIC_BASE_URL='https://client.example'
export ANTHROPIC_API_KEY='client-key'
CTXZ
printf 'ANTHROPIC_BASE_URL\nANTHROPIC_API_KEY\n' > "$HOME/.config/dot/ctx/skit.names"
CTXREPO="$TMPROOT/skit-repo"
git init -q "$CTXREPO"
git -C "$CTXREPO" remote add origin 'git@github.com:skit-ai/app.git'
AUTHBIN="$TMPROOT/authbin"
mkdir -p "$AUTHBIN"
cat > "$AUTHBIN/claude" <<'AUTH'
#!/usr/bin/env bash
printf 'KEY=%s TOKEN=%s ACCOUNT=%s\n' \
  "${ANTHROPIC_API_KEY:-}" "${CLAUDE_CODE_OAUTH_TOKEN:-}" "${CLAUDE_ACCOUNT:-}"
AUTH
chmod +x "$AUTHBIN/claude"
out=$(cd "$CTXREPO" && env -u BASH_ENV -u DOT_CTX -u DOT_CTX_PIN \
  -u CLAUDECODE -u T3CODE_THREAD_ID -u CODEX_THREAD_ID -u CODEX_SANDBOX -u OPENCODE \
  -u ANTHROPIC_AUTH_TOKEN -u ANTHROPIC_BASE_URL \
  HOME="$HOME" DOTFILES="$ROOT" ANTHROPIC_API_KEY=inherited \
  PATH="$AUTHBIN:$PATH" bash "$CTX" </dev/null 2>/dev/null)
eq "client context decides caller auth" "KEY=client-key TOKEN= ACCOUNT=" "$out"
rm -rf "$HOME/.config/zsh" "$HOME/.config/dot/ctx" "$CTXREPO" "$AUTHBIN"

printf 'ok: all claude-ctx tests passed\n'
