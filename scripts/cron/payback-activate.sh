#!/bin/sh
# Cron-Wrapper fuer den PayBack-Coupon-Job.
# - Bis zu 3 Wiederholungen mit 15 min Pause, wenn ein Lauf fehlschlaegt.
# - Telegram an den Activator-Bot (privater Chat): bei Erfolg mit neuen Coupons "<N> PAYBACK Coupons wurden aktiviert.",
#   und erst wenn alle Versuche fehlschlagen eine Fehlermeldung. Uebersprungene (nicht aktivierbare) Coupons werden
#   einmal gemeldet, nicht bei jedem stuendlichen Lauf erneut (gemeldete IDs: skipped-notified.txt neben last-run.txt).
# - Status jedes Laufs in ~/.local/state/payback-activate/last-run.txt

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

cd "$PROJECT" || { echo "$TS | fehler: Projektpfad nicht erreichbar" > "$STATUS"; exit 1; }

# Bis zu MAX_ATTEMPTS Versuche. OUT_ALL sammelt die Ausgabe aller Versuche,
# denn auch ein abgebrochener Versuch kann schon Coupons aktiviert haben.
ATTEMPT=0
OUT_ALL=""
while :; do
  ATTEMPT=$((ATTEMPT + 1))
  touch "$LAST_ATTEMPT"
  OUT=$(xvfb-run -a npm run activatePaybackCoupons 2>&1)
  RC=$?
  OUT_ALL="$OUT_ALL
$OUT"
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
