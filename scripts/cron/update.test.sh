#!/bin/sh
# End-to-end self-check for the update step (update_checkout) in payback-activate.sh.
# Uses real git with a local origin in a temp dir; fakes npm, xvfb-run and curl on PATH: no network, no real run.
# Run: sh scripts/cron/update.test.sh
WRAPPER="$(cd "$(dirname "$0")" && pwd)/payback-activate.sh"
FAIL=0
check() { [ "$2" = "$3" ] && echo "ok   $1" || { echo "FAIL $1: expected '$3', got '$2'"; FAIL=1; }; }

# Keep the developer's git config, hooks and hook environment out of the temp repos.
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_PREFIX
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_SYSTEM=/dev/null
export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid

# commit <repo> <file> <content>
commit() { echo "$3" > "$1/$2" && git -C "$1" add "$2" && git -C "$1" commit -qm "$2 $3"; }

# scenario <upstream setup> [<host setup>]: both run in $T after the host checkout exists at version "old".
# The wrapper is started through a symlink into the checkout, as on the host.
# Results: CODE, DEPS = version of code and node_modules the coupon run saw; NPM = npm ci calls; UPDATE, RC.
scenario() {
  T=$(mktemp -d)
  mkdir -p "$T/bin" "$T/home"
  git init -q -b main "$T/upstream"
  printf 'node_modules/\n.env.local\n' > "$T/upstream/.gitignore"
  # Padding: the shell reads 8 KiB at a time, so a short script would survive being overwritten just by luck.
  sed "/^N=/i # $(printf '%09000d' 0)" "$WRAPPER" > "$T/upstream/wrapper.sh"
  git -C "$T/upstream" add .gitignore wrapper.sh
  commit "$T/upstream" package.json old
  commit "$T/upstream" package-lock.json old
  commit "$T/upstream" code old
  git clone -q "$T/upstream" "$T/project"
  printf 'TELEGRAM_BOT_TOKEN=dummy\nTELEGRAM_CHAT_ID=42\n' > "$T/project/.env.local"
  mkdir "$T/project/node_modules" && echo old > "$T/project/node_modules/version"
  ln -s "$T/project/wrapper.sh" "$T/bin/wrapper"
  cat > "$T/bin/npm" <<EOF
#!/bin/sh
echo "\$*" >> "$T/npm-calls"
[ -e /proc/self/fd/9 ] && touch "$T/lock-leaked"
mkdir node_modules
[ -e "$T/npm-fails" ] && { echo "npm error network"; exit 1; }
cp package-lock.json node_modules/version
EOF
  cat > "$T/bin/xvfb-run" <<EOF
#!/bin/sh
cat code > "$T/seen-code"
cat node_modules/version > "$T/seen-deps"
[ -e "$T/on-run" ] && . "$T/on-run"
exit 0
EOF
  printf '#!/bin/sh\nprintf "\\n200"\n' > "$T/bin/curl"
  chmod +x "$T/bin/npm" "$T/bin/xvfb-run" "$T/bin/curl"
  (cd "$T" && eval "$1" && eval "$2") > /dev/null
  HOME="$T/home" PROJECT="$T/project" RETRY_DELAY=0 PATH="$T/bin:$PATH" sh "$T/bin/wrapper"
  RC=$?
  CODE=$(cat "$T/seen-code" 2>/dev/null)
  DEPS=$(cat "$T/seen-deps" 2>/dev/null)
  NPM=$(grep -c '^ci ' "$T/npm-calls" 2>/dev/null)
  UPDATE=$(sed -n '1s/^[^|]*| //p' "$T/home/.local/state/payback-activate/last-update.txt" 2>/dev/null)
  LEAKED=$([ -e "$T/lock-leaked" ] && echo yes || echo no)
  LEFTOVER=$([ -e "$T/project/.git/payback-update" ] && echo yes || echo no)
  rm -rf "$T"
}
NEW_CODE='commit upstream code new'
NEW_LOCK='commit upstream package-lock.json new; commit upstream code new'

# result <name> <code> <deps> <npm calls> <update status prefix>: the coupon run must always start and exit 0.
result() {
  check "$1: code/deps/npm/exit" "$CODE/$DEPS/${NPM:-0}/$RC" "$2/$3/$4/0"
  case $UPDATE in "$5"*) echo "ok   $1: status" ;; *) check "$1: status" "$UPDATE" "$5..." ;; esac
}

scenario ""
result "up to date" old old 0 "aktuell: "

scenario "$NEW_CODE"
result "code only: no install" new old 0 "aktualisiert: "

scenario "$NEW_LOCK"
result "lockfile changed: install" new new 1 "aktualisiert: "
check "lockfile changed: npm does not hold the run lock" "$LEAKED" "no"
check "lockfile changed: staging folder removed" "$LEFTOVER" "no"

scenario "$NEW_LOCK" "touch npm-fails"
result "npm ci fails: old state kept" old old 1 "fehler: npm ci"

scenario "$NEW_LOCK" "echo mine > project/code"
result "local changes: skipped" mine old 0 "uebersprungen: lokale Aenderungen"

scenario "$NEW_LOCK" "git -C project checkout -q -b feature"
result "other branch: skipped" old old 0 "uebersprungen: nicht auf main"

scenario "$NEW_LOCK" "commit project local x"
result "diverged: skipped" old old 0 "uebersprungen: kein Fast-Forward"

scenario "" "commit project local x"
result "local commits only: nothing to do" old old 0 "aktuell: "

scenario "$NEW_LOCK" "rm -rf upstream"
result "origin unreachable" old old 0 "fehler: git fetch"

# An untracked file in the way makes git refuse the merge after node_modules was swapped.
scenario "$NEW_LOCK; commit upstream extra new" "echo mine > project/extra"
result "merge refused: swap undone" old old 1 "fehler: Update zurueckgenommen"

# A previous run was killed between moving the old node_modules away and moving the new ones in.
scenario "" "mkdir project/.git/payback-update && mv project/node_modules project/.git/payback-update/old"
result "interrupted swap: node_modules restored" old old 0 "aktuell: "

# The wrapper file is overwritten in place while it runs: the running version must finish unaffected.
scenario "" "echo 'yes \"exit 99\" | head -n 5000 > wrapper.sh' > on-run"
result "wrapper changes while running" old old 0 "aktuell: "

exit $FAIL
