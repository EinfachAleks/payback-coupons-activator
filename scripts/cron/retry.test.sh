#!/bin/sh
# End-to-end self-check for the retry logic in payback-activate.sh.
# Fakes xvfb-run and curl on PATH, uses a temp HOME and a temp PROJECT with a dummy token: no network, no real run.
# Run: sh scripts/cron/retry.test.sh
WRAPPER="$(dirname "$0")/payback-activate.sh"
FAIL=0
check() { [ "$2" = "$3" ] && echo "ok   $1" || { echo "FAIL $1: expected '$3', got '$2'"; FAIL=1; }; }

# scenario <name> <plan> [<setup>]: plan = one line per attempt, "<exit code> <number of activated coupons> [<skipped id>...]";
# setup runs inside the wrapper state dir before the wrapper starts. BOT_HTTP sets the HTTP code of the fake Telegram API.
scenario() {
  T=$(mktemp -d)
  mkdir -p "$T/bin" "$T/home" "$T/project"
  printf 'TELEGRAM_BOT_TOKEN=dummy\nTELEGRAM_CHAT_ID=42\n' > "$T/project/.env.local"
  printf '%s\n' "$2" > "$T/plan"
  cat > "$T/bin/xvfb-run" <<EOF
#!/bin/sh
n=\$(( \$(cat "$T/count" 2>/dev/null || echo 0) + 1 )); echo \$n > "$T/count"
set -- \$(sed -n "\${n}p" "$T/plan")
i=0; while [ \$i -lt \$2 ]; do i=\$((i + 1)); echo "Coupon \$i aktiviert (0 übrig): id\$i"; done
rc=\$1; shift 2
for id; do echo "Coupon übersprungen: \$id — locator.click: Timeout 10000ms exceeded." >&2; done
[ -n "\$UNATTENDED" ] || echo "Error: UNATTENDED not set"
rm -rf test-results
[ \$rc -ne 0 ] && mkdir -p test-results/run && echo "shot \$n" > test-results/run/failure.png
[ \$rc -ne 0 ] && echo "Error: Timeout waiting for password step (attempt \$n)"
exit \$rc
EOF
  cat > "$T/bin/curl" <<EOF
#!/bin/sh
for a; do case \$a in text=*) printf '%s\n' "\${a#text=}" >> "$T/messages";; esac; done
printf '{}\n${BOT_HTTP:-200}'
EOF
  chmod +x "$T/bin/xvfb-run" "$T/bin/curl"
  SD="$T/home/.local/state/payback-activate"
  [ -n "$3" ] && { mkdir -p "$SD" && (cd "$SD" && eval "$3"); }
  HOME="$T/home" PROJECT="$T/project" RETRY_DELAY=0 PATH="$T/bin:$PATH" sh "$WRAPPER"
  RC=$?
  ATTEMPTS=$(cat "$T/count" 2>/dev/null || echo 0)
  MESSAGES=$(cat "$T/messages" 2>/dev/null)
  STATUS=$(cat "$SD/last-run.txt" 2>/dev/null)
  NOTIFIED=$(cat "$SD/skipped-notified.txt" 2>/dev/null)
  FAILURE_LOG=$(cat "$SD/last-failure.txt" 2>/dev/null)
  FAILURE_SHOT=$(cat "$SD/last-failure.png" 2>/dev/null)
  rm -rf "$T"
}

scenario "all fail" "1 0
1 2
1 0
1 0"
check "all fail: 4 attempts" "$ATTEMPTS" "4"
check "all fail: exit 1" "$RC" "1"
check "all fail: one failure message with total and last error" "$MESSAGES" "PAYBACK Coupon-Job: alle 4 Versuche fehlgeschlagen (letzter Exit 1). Bis dahin 2 Coupons aktiviert.
Fehler: Error: Timeout waiting for password step (attempt 4)"
check "all fail: status" "${STATUS#* | }" "fehler: Versuch 4/4, Exit 1, 2 Coupons aktiviert, Bot-Nachricht HTTP 200"

scenario "second succeeds" "1 3
0 5"
check "retry ok: stops after 2 attempts" "$ATTEMPTS" "2"
check "retry ok: failed attempt's screenshot survives the retry" "$FAILURE_SHOT" "shot 1"
check "retry ok: failed attempt's output is kept, run is marked unattended" "$(printf '%s\n' "$FAILURE_LOG" | grep Error)" "Error: Timeout waiting for password step (attempt 1)"
check "retry ok: exit 0" "$RC" "0"
check "retry ok: success message counts both attempts, no failure message" "$MESSAGES" "8 PAYBACK Coupons wurden aktiviert."
check "retry ok: status" "${STATUS#* | }" "ok: Versuch 2/4, 8 Coupons aktiviert, Bot-Nachricht HTTP 200"

scenario "first ok, nothing to do" "0 0"
check "no coupons: 1 attempt" "$ATTEMPTS" "1"
check "no coupons: no message" "$MESSAGES" ""
check "no coupons: status" "${STATUS#* | }" "ok: Versuch 1/4, keine neuen Coupons aktiviert"

# A late retry ended a few minutes ago, but its attempt started 40 min ago: the hourly run must not be skipped.
scenario "late retry before" "0 0" "touch last-run.txt; touch -d '-40 min' last-attempt"
check "late retry: hourly run starts" "$ATTEMPTS" "1"

# The boot catch-up run started 10 min ago: the next hourly run is skipped.
scenario "recent attempt" "0 0" "touch -d '-10 min' last-attempt"
check "recent attempt: skipped" "$ATTEMPTS" "0"
check "recent attempt: exit 0" "$RC" "0"

scenario "only skipped" "0 0 a b a"
check "only skipped: message counts distinct coupons" "$MESSAGES" "Nicht aktivierbare PAYBACK Coupons: 2 (davon neu: 2)."
check "only skipped: status" "${STATUS#* | }" "ok: Versuch 1/4, keine neuen Coupons aktiviert, 2 übersprungen, Bot-Nachricht HTTP 200"
check "only skipped: ids remembered" "$NOTIFIED" "a
b"

scenario "same skipped again" "0 0 a b" "printf 'a\nb\n' > skipped-notified.txt"
check "same skipped: no message" "$MESSAGES" ""
check "same skipped: status still counts them" "${STATUS#* | }" "ok: Versuch 1/4, keine neuen Coupons aktiviert, 2 übersprungen"
check "same skipped: ids kept" "$NOTIFIED" "a
b"

scenario "same skipped, others activated" "0 3 a" "echo a > skipped-notified.txt"
check "known skipped + activated: only the success message" "$MESSAGES" "3 PAYBACK Coupons wurden aktiviert."
check "known skipped + activated: status" "${STATUS#* | }" "ok: Versuch 1/4, 3 Coupons aktiviert, 1 übersprungen, Bot-Nachricht HTTP 200"

scenario "one more skipped" "0 3 a b" "printf 'a\nold\n' > skipped-notified.txt"
check "new skipped + activated: one message with both" "$MESSAGES" "3 PAYBACK Coupons wurden aktiviert.
Nicht aktivierbare PAYBACK Coupons: 2 (davon neu: 1)."
check "new skipped + activated: unstuck id forgotten" "$NOTIFIED" "a
b"

# id1 is skipped in the first attempt and activated in the second.
scenario "activated on retry" "1 0 id1 a
0 1 a"
check "activated on retry: not counted as skipped" "$MESSAGES" "1 PAYBACK Coupons wurden aktiviert.
Nicht aktivierbare PAYBACK Coupons: 1 (davon neu: 1)."

scenario "all fail with skipped" "1 0 b
1 0
1 0
1 0" "echo a > skipped-notified.txt"
check "all fail, skipped: failure message plus notice" "$MESSAGES" "PAYBACK Coupon-Job: alle 4 Versuche fehlgeschlagen (letzter Exit 1).
Fehler: Error: Timeout waiting for password step (attempt 4)
Nicht aktivierbare PAYBACK Coupons: 1 (davon neu: 1)."
check "all fail, skipped: status" "${STATUS#* | }" "fehler: Versuch 4/4, Exit 1, 0 Coupons aktiviert, 1 übersprungen, Bot-Nachricht HTTP 200"
check "all fail, skipped: known ids kept" "$NOTIFIED" "a
b"

BOT_HTTP=500
scenario "notice not delivered" "0 0 a"
unset BOT_HTTP
check "not delivered: exit 1" "$RC" "1"
check "not delivered: not remembered, next run retries" "$NOTIFIED" ""

exit $FAIL
