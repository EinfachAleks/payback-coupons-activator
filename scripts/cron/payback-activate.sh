#!/bin/sh
# Cron-Wrapper fuer den PayBack-Coupon-Job.
# - Bis zu 3 Wiederholungen mit 15 min Pause, wenn ein Lauf fehlschlaegt.
# - Telegram an den Activator-Bot (privater Chat): bei Erfolg mit neuen Coupons "<N> PAYBACK Coupons wurden aktiviert.",
#   und erst wenn alle Versuche fehlschlagen eine Fehlermeldung. Uebersprungene (nicht aktivierbare) Coupons werden
#   einmal gemeldet, nicht bei jedem stuendlichen Lauf erneut (gemeldete IDs: skipped-notified.txt neben last-run.txt).
# - Status jedes Laufs in ~/.local/state/payback-activate/last-run.txt
# - Ausgabe und Screenshot des letzten fehlgeschlagenen Versuchs: last-failure.txt und last-failure.png daneben.
# - Holt vor dem Lauf neue Commits von origin/main (nur Fast-Forward), Ergebnis in last-update.txt daneben.
#   Ein fehlgeschlagenes Update stoppt den Lauf nie.

# Die Klammer um das ganze Skript ist noetig: Der Wrapper ist ein Symlink in den Checkout, den er selbst aktualisiert.
# So liest die Shell alles ein, bevor sie startet; eine neue Version gilt erst ab dem naechsten Lauf.
{
STATE_DIR="$HOME/.local/state/payback-activate"
STATUS="$STATE_DIR/last-run.txt"
mkdir -p "$STATE_DIR"

# Nie zwei Laeufe gleichzeitig, und kein Lauf kurz nach dem letzten (PayBack-Bot-Erkennung bei schnellen Logins).
exec 9>"$STATE_DIR/lock"
flock -n 9 || exit 0
# 30 min ab dem Start des letzten Versuchs: stuendliche Laeufe gehen durch, auch nach einem spaeten Retry;
# ein Lauf kurz nach dem Boot-Nachhol-Lauf nicht.
LAST_ATTEMPT="$STATE_DIR/last-attempt"
[ -n "$(find "$LAST_ATTEMPT" -mmin -30 2>/dev/null)" ] && exit 0

TS=$(date '+%F %T')
# PROJECT und RETRY_DELAY sind nur fuer den Test ueberschreibbar.
PROJECT=${PROJECT:-/mnt/c/www/payback-coupons-activator}
MAX_ATTEMPTS=4                     # 1 Lauf + 3 Wiederholungen
RETRY_DELAY=${RETRY_DELAY:-900}    # 15 min Pause: schnelle Re-Logins loesen haertere PayBack-Bot-Pruefungen aus

# Liest Token/Chat-ID aus .env.local (nur im Projekt, nie ausgegeben).
read_env() { grep "^$1=" "$PROJECT/.env.local" | cut -d= -f2- | tr -d '"'; }

# send_telegram <chat_id> <text> -> echo HTTP code, bei Fehler mit Telegram-description: "400 (Bad Request: ...)"
send_telegram() {
  TOKEN=$(read_env TELEGRAM_BOT_TOKEN)
  R=$(curl -s -w '\n%{http_code}' -X POST "https://api.telegram.org/bot${TOKEN}/sendMessage" \
    --data-urlencode "chat_id=$1" --data-urlencode "text=$2")
  CODE=$(printf '%s\n' "$R" | tail -n1)
  [ "$CODE" = "200" ] && { echo 200; return; }
  DESC=$(printf '%s\n' "$R" | grep -o '"description":"[^"]*"' | cut -d'"' -f4)
  echo "$CODE${DESC:+ ($DESC)}"
}

# Bringt den Checkout auf origin/main. Letzte Ausgabezeile = Ergebnis, davor steht die Ausgabe von git/npm.
# Neue Abhaengigkeiten werden erst fertig neben dem Checkout installiert und dann getauscht. Geht etwas schief,
# bleiben Code und node_modules auf dem alten Stand, und der naechste Lauf versucht es erneut.
update_checkout() (
  exec 9>&-    # Hintergrundprozesse von git duerfen das Lock nicht behalten
  export GIT_TERMINAL_PROMPT=0 GIT_SSH_COMMAND="ssh -o BatchMode=yes"
  STAGE=$(git rev-parse --git-path payback-update) || { echo "fehler: kein Git-Checkout"; exit 1; }
  # Ein frueherer Lauf wurde mitten im Tausch beendet: alte node_modules zurueckholen.
  if [ ! -e node_modules ] && [ -d "$STAGE/old" ]; then mv "$STAGE/old" node_modules; fi

  [ "$(git symbolic-ref --short -q HEAD)" = main ] || { echo "uebersprungen: nicht auf main"; exit 0; }
  DIRTY=$(git status --porcelain --untracked-files=no) || { echo "fehler: git status"; exit 1; }
  [ -z "$DIRTY" ] || { echo "uebersprungen: lokale Aenderungen"; exit 0; }
  timeout -k 10 60 git fetch --quiet origin main || { echo "fehler: git fetch"; exit 1; }

  OLD=$(git rev-parse --short HEAD) && NEW=$(git rev-parse --short FETCH_HEAD) || { echo "fehler: git rev-parse"; exit 1; }
  git merge-base --is-ancestor "$NEW" "$OLD" && { echo "aktuell: $OLD"; exit 0; }
  git merge-base --is-ancestor "$OLD" "$NEW" || { echo "uebersprungen: kein Fast-Forward moeglich"; exit 0; }

  SWAPPED=""
  if ! git diff --quiet "$OLD" "$NEW" -- package-lock.json; then
    rm -rf "$STAGE"
    mkdir -p "$STAGE/new" &&
      git show "$NEW:package.json" > "$STAGE/new/package.json" &&
      git show "$NEW:package-lock.json" > "$STAGE/new/package-lock.json" &&
      (cd "$STAGE/new" && timeout -k 10 900 npm ci --ignore-scripts --no-audit --no-fund --loglevel=error) &&
      [ -d "$STAGE/new/node_modules" ] || { rm -rf "$STAGE"; echo "fehler: npm ci"; exit 1; }
    if [ -e node_modules ]; then
      mv node_modules "$STAGE/old" || { rm -rf "$STAGE/new"; echo "fehler: node_modules nicht tauschbar"; exit 1; }
    fi
    SWAPPED=1
  fi

  if { [ -z "$SWAPPED" ] || mv "$STAGE/new/node_modules" node_modules; } && git merge --quiet --ff-only "$NEW"; then
    rm -rf "$STAGE"
    echo "aktualisiert: $OLD -> $NEW${SWAPPED:+, Abhaengigkeiten installiert}"
    exit 0
  fi
  if [ -n "$SWAPPED" ]; then
    rm -rf node_modules
    if [ -d "$STAGE/old" ]; then mv "$STAGE/old" node_modules && rm -rf "$STAGE"; fi
  fi
  echo "fehler: Update zurueckgenommen"
  exit 1
)

cd "$PROJECT" || { echo "$TS | fehler: Projektpfad nicht erreichbar" > "$STATUS"; exit 1; }

UPDATE=$(update_checkout 2>&1)
{
  echo "$TS | $(printf '%s\n' "$UPDATE" | tail -n1)"
  printf '%s\n' "$UPDATE" | sed '$d'
} > "$STATE_DIR/last-update.txt"

# Bis zu MAX_ATTEMPTS Versuche. OUT_ALL sammelt die Ausgabe aller Versuche,
# denn auch ein abgebrochener Versuch kann schon Coupons aktiviert haben.
ATTEMPT=0
OUT_ALL=""
while :; do
  ATTEMPT=$((ATTEMPT + 1))
  touch "$LAST_ATTEMPT"
  OUT=$(UNATTENDED=1 xvfb-run -a npm run activatePaybackCoupons 2>&1)
  RC=$?
  OUT_ALL="$OUT_ALL
$OUT"
  if [ "$RC" -ne 0 ]; then
    # Der naechste Versuch leert test-results/, deshalb hier sichern.
    rm -f "$STATE_DIR/last-failure.png"
    { echo "$(date '+%F %T') | Versuch $ATTEMPT/$MAX_ATTEMPTS, Exit $RC"; printf '%s\n' "$OUT"; } > "$STATE_DIR/last-failure.txt"
    cp test-results/*/failure.png "$STATE_DIR/last-failure.png" 2>/dev/null
  fi
  if [ "$RC" -eq 0 ] || [ "$ATTEMPT" -ge "$MAX_ATTEMPTS" ]; then break; fi
  sleep "$RETRY_DELAY"
done

N=$(printf '%s\n' "$OUT_ALL" | grep -cE '^Coupon [0-9]+ aktiviert')

# Uebersprungene Coupons: jede ID zaehlt einmal, und nur, wenn kein Versuch sie doch noch aktiviert hat.
# SKIPPED_NEW sind die, die noch in keiner Telegram-Nachricht standen; nur sie loesen einen Hinweis aus.
count_lines() { printf '%s\n' "$1" | grep -c .; }
SKIPPED_NOTIFIED="$STATE_DIR/skipped-notified.txt"
ACTIVATED_IDS=$(printf '%s\n' "$OUT_ALL" | sed -n 's/^Coupon [0-9][0-9]* aktiviert ([^)]*): \([^ ]*\).*/\1/p')
SKIPPED=$(printf '%s\n' "$OUT_ALL" | sed -n 's/^Coupon übersprungen: \([^ ]*\).*/\1/p' | sort -u | grep -vxF -e "$ACTIVATED_IDS")
SKIPPED_NEW=$(printf '%s\n' "$SKIPPED" | grep -vxF -e "$(cat "$SKIPPED_NOTIFIED" 2>/dev/null)")
S=$(count_lines "$SKIPPED")
S_NEW=$(count_lines "$SKIPPED_NEW")
SKIP_STATUS=""
[ "$S" -gt 0 ] && SKIP_STATUS=", $S übersprungen"
SKIP_MSG=""
[ "$S_NEW" -gt 0 ] && SKIP_MSG="Nicht aktivierbare PAYBACK Coupons: $S (davon neu: $S_NEW)."

TRY="Versuch $ATTEMPT/$MAX_ATTEMPTS"
CHAT_ID=$(read_env TELEGRAM_CHAT_ID)

if [ "$RC" -ne 0 ]; then
  ERR=$(printf '%s\n' "$OUT" | grep -E 'Error' | tail -n1 | cut -c1-300)
  MSG="PAYBACK Coupon-Job: alle $MAX_ATTEMPTS Versuche fehlgeschlagen (letzter Exit $RC)."
  [ "$N" -gt 0 ] && MSG="$MSG Bis dahin $N Coupons aktiviert."
  [ -n "$ERR" ] && MSG="$MSG
Fehler: $ERR"
  [ -n "$SKIP_MSG" ] && MSG="$MSG
$SKIP_MSG"
  BOT_CODE=$(send_telegram "$CHAT_ID" "$MSG")
  # Ein abgebrochener Lauf hat evtl. nicht alle Coupons gesehen: gemeldete IDs nur ergaenzen, nicht ersetzen.
  [ "$BOT_CODE" = "200" ] && [ "$S_NEW" -gt 0 ] && printf '%s\n' "$SKIPPED_NEW" >> "$SKIPPED_NOTIFIED"
  echo "$TS | fehler: $TRY, Exit $RC, $N Coupons aktiviert$SKIP_STATUS, Bot-Nachricht HTTP $BOT_CODE" > "$STATUS"
  exit 1
fi

RESULT="keine neuen Coupons aktiviert"
[ "$N" -gt 0 ] && RESULT="$N Coupons aktiviert"
MSG=""
[ "$N" -gt 0 ] && MSG="${N} PAYBACK Coupons wurden aktiviert."
[ -n "$SKIP_MSG" ] && MSG="${MSG:+$MSG
}$SKIP_MSG"

if [ -z "$MSG" ]; then
  printf '%s\n' "$SKIPPED" > "$SKIPPED_NOTIFIED"
  echo "$TS | ok: $TRY, $RESULT$SKIP_STATUS" > "$STATUS"
  exit 0
fi

BOT_CODE=$(send_telegram "$CHAT_ID" "$MSG")
# Erst nach erfolgreichem Versand merken, sonst ginge der Hinweis verloren. Ersetzen statt ergaenzen: wer nicht mehr
# haengt, faellt raus und wird gemeldet, falls er spaeter wieder haengt.
[ "$BOT_CODE" = "200" ] && printf '%s\n' "$SKIPPED" > "$SKIPPED_NOTIFIED"
echo "$TS | ok: $TRY, $RESULT$SKIP_STATUS, Bot-Nachricht HTTP $BOT_CODE" > "$STATUS"
[ "$BOT_CODE" = "200" ] || exit 1
exit 0
}
