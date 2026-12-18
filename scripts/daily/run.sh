#!/bin/bash
# vet402 daily runner, started by launchd (scripts/daily/launchd/). One fixed order, no judgment calls:
#
#   scripts/daily/run.sh am       10:17 JST  Solana, then Tempo: remeasure (one purchase per payTo), then publish (with keeta-enabled, Keeta after the publish)
#   scripts/daily/run.sh pm       22:17 JST  Solana only, the second purchase per payTo (--per-payto 2), then publish
#   scripts/daily/run.sh records  09:05 JST  every closed UTC day with purchases and no anchored root, oldest first
#                                            (at most 3 a run): build-receipts --day, verify-receipt on every record,
#                                            publish-records --day, anchor-receipts --day --send, then one publish.
#                                            Nothing until the daily-records code is on main; a dry run until
#                                            ~/.config/vet402-daily/records-enabled exists.
#                                            With ~/.config/vet402-daily/tempo-anchor-enabled, the same root is also
#                                            written on Tempo (anchor-receipts-tempo --day --send) after the Solana anchor.
#                                            Then the root goes into the observation-roots program on Solana
#                                            (anchor-receipts --day --post-root --send, posting key
#                                            .keys/mainnet/roots-poster.json); a failure there is alerted and the
#                                            records are still published.
#                                            Every records run also reads each EVM lane's purchases (Robinhood Chain,
#                                            Arbitrum and its Base side) against its chain (scripts/evm-chaincheck.ts:
#                                            eth_getLogs and eth_getBlockByNumber only, nothing signed) and makes the
#                                            lane pages (scripts/evm-publish.ts); a failure there is alerted and the
#                                            rest is published, and unchanged pages publish nothing.
#                                            With ~/.config/vet402-daily/evm-roots-enabled, each closed UTC day with
#                                            purchases on the Robinhood Chain or Arbitrum lane (results/evm/, bought
#                                            on some days only) also gets its root written into DeliveryRoots on that
#                                            chain (scripts/evm-anchor.ts --send, key .keys/evm-roots-poster.json)
#                                            and published in data/evm/roots/<lane>.json; a day with no purchase
#                                            writes nothing, and a failure is alerted while the rest is published.
#   scripts/daily/run.sh board    19:05 JST  watches kzmttkc/vet402-algorand's board workflow from outside: when
#                                            today's board/<UTC day>.json on main has no completedAt and no board
#                                            run is queued or running, it starts board.yml (mode=daily) once.
#                                            The workflow itself buys once per UTC day, so a later run only checks.
#   scripts/daily/run.sh proxy-alerts  :02 and :32   reads the open proxy-buy ALERTs (api/alerts.ts, with the cron
#                                            secret) and writes each new one, or one still open a day later, to the
#                                            alert file with a notification (scripts/daily/proxy-alerts.ts). Its own
#                                            lock, so it never waits on or blocks a paying run; pays nothing.
#   scripts/daily/run.sh publish  by hand   publish today's results again without paying (after a stop that a
#                                            person has resolved, for example a new allow-list entry)
#   scripts/daily/run.sh catchup  :12 and :42  runs once a scheduled am, pm, records or board run that stopped for
#                                            lack of network (its marker missed-<mode>-<UTC day> in the state folder),
#                                            when all of these hold: the network answers now, it is still that UTC
#                                            day, am and pm are inside the pay window, that mode has not ended well
#                                            that day (done-<mode>-<UTC day>), and no other daily run holds the lock.
#                                            Its own lock; pays nothing itself.
#   add --dry-run (or VET402_DAILY_DRY=1): remeasure --dry-run only, the anchor only simulated, records built in a
#   scratch copy, the data commit made in the publish worktree and checked by the pre-push hook, never pushed.
#
# Before paying: main is pulled, the published tree passes the secret gate, no other remeasure or anchor is in
# flight, and the dry run of the same chain fits the run cap, the month and the balance (scripts/daily/steps.ts).
# Publishing: result files are copied into data/ through the secret gate (known shapes redacted with the wording
# data/ already uses, and an unclear value inside a seller's answer, rows[N].detail, redacted and said in a notice,
# not a stop; anything else it finds stops the commit), data/manifest.json is updated, rank and site are
# rebuilt, typecheck and npm test run, and one commit with data/ and site/ only is pushed (the pre-push review gate
# lets data-only commits through). Then the Pages run for that commit is awaited.
#
# Network first: am, pm, records, board and publish check, before git fetch, that github.com and the RPC hosts the
# mode uses (Solana: SOLANA_RPC_URL or its default; Tempo for am, and for records with tempo-anchor-enabled) resolve
# and answer over HTTPS (only the host is asked, never the path or query, which may hold a key). Without an answer
# the run waits, one log line, checking every VET402_NET_WAIT_STEP seconds up to VET402_NET_WAIT_MAX (wall clock, so
# time asleep counts), then stops with a "no network" alert line and, for a scheduled mode, the catch-up marker.
# am and pm check the pay window again after a wait: a wait that ends outside it pays nothing. proxy-alerts does not
# wait (it runs every 30 minutes anyway).
#
# Any failure, cap, refusal or unknown secret stops the run without paying again: one line goes to the alert
# file and a macOS notification is shown. A stop after money could have moved, or a refused plan, also writes
# HALT-<lane> in the state folder, and later runs of that lane stop until a person has looked and removed it.
# A refused plan (over a cap) still publishes what the chains before it bought; a failed or stopped --pay run
# publishes nothing.
# Only one run at a time (lockf on the state folder's lock). The jobs have no end date: they go on until a person
# sets one. VET402_DAILY_END stops am, pm and publish from that JST day; set VET402_RECORDS_END to the day after it,
# so the last purchase day is still recorded, published and anchored the next morning; VET402_BOARD_END stops board.
# What bounds the money is not a date but the caps in src/remeasure/constants.ts (per run, per day, per month).
# A run that ends at the month cap is said (a notice), not halted; buying resumes on the first of the next month.
# A Tempo purchase key that cannot sign (an access key past its expiry, src/tempo/access-key.ts) leaves Tempo out
# for the day (said, not halted) while Solana buys and publishes; three days before its expiry it is said daily.
# With keeta-enabled, Keeta buys on mainnet after Solana and Tempo are published (am only). Without the flag it does not run.
#
# Settings: KEY=value lines in ~/.config/vet402-daily/env (outside the repository). Without that file, or without
# VET402_ALERTS_FILE in it, nothing runs: the stop is logged and shown as a notification.
#   VET402_REPO          checkout on main that pays and anchors (keys in .keys/)  default ~/vet402-solana
#   VET402_PUBLISH_WT    worktree the data commits are made in (created detached)  default ~/vet402-solana-publish
#   VET402_RECEIPTS      signed records, the one place anchor-receipts reads     default ~/vet402-solana-receipt/results/receipts
#   VET402_ALERTS_FILE   file that gets one line per stop                         required
#   ~/.config/vet402-daily/records-enabled  present: records sends the anchor; absent: records runs as a dry run
#   ~/.config/vet402-daily/tempo-anchor-enabled  present: records also writes each root on Tempo; absent (default): Solana only
#   ~/.config/vet402-daily/evm-roots-enabled  present: records also writes the EVM lanes' daily roots; absent (default): not
#   ~/.config/vet402-daily/keeta-enabled  present: am also buys on Keeta (keeta:21378) after the other chains are published. Absent (default): not
#   VET402_DAILY_LOGS    default ~/Library/Logs/vet402-daily
#   VET402_DAILY_STATE   lock, HALT files, plans                                  default ~/.local/state/vet402-daily
#   VET402_DAILY_END     first JST day with no am/pm/publish runs (YYYY-MM-DD)    default none (no end)
#   VET402_RECORDS_END   first JST day with no records runs                       default none (no end)
#   VET402_BOARD_END     first JST day with no board runs                         default none (no end)
#   VET402_PROXY_ALERTS_URL     https://<host>/api/alerts (unset: proxy-alerts reads nothing)
#   VET402_PROXY_ALERTS_SECRET  the deployment's read-only alerts secret, not the cron's (never printed)
#   VET402_PROXY_ALERTS_END     first JST day with no proxy-alerts runs                default 2026-12-31
#   VET402_DAILY_NOTIFY  0 turns the macOS notification off
#   VET402_NET_WAIT_MAX  seconds to wait for the network before a stop               default 1800
#   VET402_NET_WAIT_STEP seconds between two network checks while waiting           default 60
#   VET402_KEETA_MAX_SECONDS  wall-clock limit for one keeta-lane invocation (dry run or --pay)  default 600
#   VET402_DAILY_NOW     epoch seconds to use as now (tests)

# Everything runs inside main(), read in full before it starts, so a git pull that rewrites this file
# mid-run changes nothing until the next run.
main() {
  set -uo pipefail
  umask 077
  export PATH="/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
  : "${HOME:=$(cd ~ && pwd)}"
  export HOME
  local SELF_DIR
  SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  SELF="$SELF_DIR/$(basename "${BASH_SOURCE[0]}")"

  MODE="${1:-}"
  shift || true
  DRY="${VET402_DAILY_DRY:-0}"
  local a
  for a in "$@"; do
    case "$a" in
      --dry-run) DRY=1 ;;
      *) echo "usage: run.sh am|pm|records|board|proxy-alerts|publish|catchup [--dry-run]" >&2; return 2 ;;
    esac
  done
  # What was asked, before records turns itself into a dry run: only a run not asked as a dry run counts as done.
  ASKED_DRY="$DRY"
  case "$MODE" in
    am | pm | publish) LANE=pay ;;
    records) LANE=records ;;
    board) LANE=board ;;
    proxy-alerts) LANE=proxyalerts ;;
    catchup) LANE=catchup ;;
    *) echo "usage: run.sh am|pm|records|board|proxy-alerts|publish|catchup [--dry-run]" >&2; return 2 ;;
  esac

  CONF="$HOME/.config/vet402-daily"
  local envfile="$CONF/env"
  if [ -f "$envfile" ]; then
    set -a
    # shellcheck disable=SC1090
    . "$envfile"
    set +a
  fi
  REPO="${VET402_REPO:-$HOME/vet402-solana}"
  PUB="${VET402_PUBLISH_WT:-$HOME/vet402-solana-publish}"
  RECEIPTS="${VET402_RECEIPTS:-$HOME/vet402-solana-receipt/results/receipts}"
  RMDIR="$HOME/vet402-solana/results/remeasure" # RM_PROD_DIR (src/remeasure/constants.ts), fixed in code
  KEYS="${VET402_KEYS:-$REPO/.keys}"
  BRANCH="${VET402_REPO_BRANCH:-main}"   # another branch only for a dry run of unmerged code
  BASE="${VET402_PUBLISH_BASE:-origin/main}"
  LOGDIR="${VET402_DAILY_LOGS:-$HOME/Library/Logs/vet402-daily}"
  STATE="${VET402_DAILY_STATE:-$HOME/.local/state/vet402-daily}"
  ALERTS="${VET402_ALERTS_FILE:-}"
  # No default end for am/pm/publish, records and board: an empty value means the job goes on (see the header).
  END_DAY="${VET402_DAILY_END:-}"
  [ "$MODE" = records ] && END_DAY="${VET402_RECORDS_END:-}"
  [ "$MODE" = board ] && END_DAY="${VET402_BOARD_END:-}"
  [ "$MODE" = proxy-alerts ] && END_DAY="${VET402_PROXY_ALERTS_END:-2026-12-31}"
  [ "$MODE" = catchup ] && END_DAY="" # each run it starts checks its own end
  NOW="${VET402_DAILY_NOW:-$(/bin/date +%s)}"
  GIT=/usr/bin/git
  CURL="${VET402_CURL:-/usr/bin/curl}"
  NODE=/opt/homebrew/bin/node
  NPM=/opt/homebrew/bin/npm
  GH="${VET402_GH:-/opt/homebrew/bin/gh}"
  BOARD_REPO="kzmttkc/vet402-algorand"
  TSX="${VET402_TSX:-$REPO/node_modules/.bin/tsx}"  # never npx: it could fetch a package
  GH_REPO="kzmttkc/vet402-delivery"
  mkdir -p "$LOGDIR" "$STATE"
  LOG="$LOGDIR/$(TZ=Asia/Tokyo /bin/date -r "$NOW" +%Y-%m-%d)-$MODE.log"
  exec >>"$LOG" 2>&1

  # Stops must reach the alert file: without the settings file that names it, nothing runs.
  if [ ! -f "$envfile" ] || [ -z "$ALERTS" ]; then
    log "STOP: $envfile is missing or has no VET402_ALERTS_FILE; nothing ran"
    notify "$MODE did not run: $envfile is missing or has no VET402_ALERTS_FILE"
    return 3
  fi

  JST_DAY="$(TZ=Asia/Tokyo /bin/date -r "$NOW" +%Y-%m-%d)"
  UTC_DAY="$(/bin/date -u -r "$NOW" +%Y-%m-%d)"
  UTC_HM="$(/bin/date -u -r "$NOW" +%H%M)"

  # An end that is not a date stops the job (and says so): a typo must not mean "no end". The shape, then the day
  # itself read back (date -j -f rolls 2026-02-30 over to 2026-03-02 and refuses 2026-13-01).
  if [ -n "$END_DAY" ] && { ! [[ "$END_DAY" =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]] || [ "$(/bin/date -j -f %Y-%m-%d "$END_DAY" +%Y-%m-%d 2>/dev/null)" != "$END_DAY" ]; }; then
    ALERTED=0
    alert "the end date for $MODE is '$END_DAY', not a day in YYYY-MM-DD (VET402_DAILY_END, VET402_RECORDS_END, VET402_BOARD_END in $envfile); nothing ran"
    return 1
  fi
  if [ -n "$END_DAY" ] && [[ "$JST_DAY" > "$END_DAY" || "$JST_DAY" == "$END_DAY" ]]; then
    log "JST $JST_DAY is on or after $END_DAY: nothing runs"
    # proxy-alerts is a watch: its end is said once, not only logged.
    if [ "$MODE" = proxy-alerts ] && [ ! -f "$STATE/proxy-alerts-ended" ]; then
      mkdir -p "$STATE"
      printf '%s\n' "$JST_DAY" >"$STATE/proxy-alerts-ended"
      ALERTED=0
      alert "proxy-alerts ended on $END_DAY (VET402_PROXY_ALERTS_END): the deployed proxy buy's alerts are no longer read"
    fi
    return 0
  fi

  # One run at a time. lockf holds a kernel lock for the child's whole life; a crash releases it.
  local LOCK="$STATE/run.lock"
  # proxy-alerts only reads: its own lock, so it never waits on a paying run nor makes one wait.
  [ "$MODE" = proxy-alerts ] && LOCK="$STATE/proxy-alerts.lock"
  # catchup: its own lock too; the run it starts takes the daily lock as any run does.
  [ "$MODE" = catchup ] && LOCK="$STATE/catchup.lock"
  if [ "${VET402_DAILY_LOCKED:-}" != "$LOCK" ]; then
    log "start $MODE$([ "$DRY" = 1 ] && echo ' (dry run)')"
    local args=("$MODE")
    [ "$DRY" = 1 ] && args+=(--dry-run)
    VET402_DAILY_LOCKED="$LOCK" VET402_DAILY_NOW="$NOW" VET402_DAILY_DRY="$DRY" /usr/bin/lockf -k -t 0 "$LOCK" /bin/bash "$SELF" "${args[@]}"
    local rc=$?
    if [ $rc -eq 75 ]; then
      if [ "$MODE" = proxy-alerts ]; then
        # Said (once until a run gets through again), not only logged: a reader stuck on its lock reads nothing.
        if [ ! -f "$STATE/proxy-alerts-locked" ]; then
          /bin/date -u +%Y-%m-%dT%H:%M:%SZ >"$STATE/proxy-alerts-locked"
          alert "proxy-alerts: the previous run still holds $LOCK; the deployed proxy buy's alerts were not read this time"
        else
          log "the previous proxy-alerts run still holds $LOCK: this one did nothing (said before)"
        fi
        rc=0
      elif [ "$MODE" = catchup ]; then
        log "the previous catchup run still holds $LOCK: this one did nothing"
        rc=0
      else
        # A run pushed out by another (often a catch-up) is caught up the same UTC day like a run the network missed.
        held=""
        if [ "$ASKED_DRY" != 1 ] && is_caught_up_mode "$MODE"; then
          printf '%s %s\n' "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)" "the daily lock was held" >"$STATE/missed-$MODE-$UTC_DAY"
          held=". The catch-up job runs $MODE once later on UTC $UTC_DAY ($STATE/missed-$MODE-$UTC_DAY)"
        fi
        alert "another daily run holds $LOCK; this $MODE run did nothing$held"
      fi
    fi
    log "end $MODE rc=$rc"
    return $rc
  fi

  if [ -f "$STATE/HALT-$LANE" ]; then
    alert "the $LANE lane is halted since an earlier stop ($STATE/HALT-$LANE: $(head -c 300 "$STATE/HALT-$LANE" | tr '\n' ' ')). Look, then remove the file"
    return 1
  fi

  ALERTED=0
  local rc=0
  case "$MODE" in
    am) pay_lane 1 "solana tempo" || rc=$? ;;
    publish) publish_lane || rc=$? ;;
    pm) pay_lane 2 "solana" || rc=$? ;;
    records) records_lane || rc=$? ;;
    board) board_lane || rc=$? ;;
    proxy-alerts) proxy_alerts_lane || rc=$? ;;
    catchup) catchup_lane || rc=$? ;;
  esac
  # A scheduled run that ended well marks its UTC day done, and its catch-up marker (if any) is no longer needed.
  if [ $rc -eq 0 ] && [ "$ASKED_DRY" != 1 ] && is_caught_up_mode "$MODE"; then
    : >"$STATE/done-$MODE-$UTC_DAY"
    if [ -f "$STATE/missed-$MODE-$UTC_DAY" ]; then
      rm -f "$STATE/missed-$MODE-$UTC_DAY"
      log "$MODE of UTC $UTC_DAY ended well: its catch-up marker is removed"
    fi
  fi
  # Fail loud: a stop that did not say why still says that it stopped.
  if [ $rc -ne 0 ] && [ "$ALERTED" = 0 ]; then
    alert "stopped at a step that gave no reason (exit $rc); see the log" halt
  fi
  return $rc
}

log() { printf '%s %s\n' "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)" "$*"; }

notify() {
  [ "${VET402_DAILY_NOTIFY:-1}" = 1 ] || return 0
  /usr/bin/osascript -e 'on run argv' -e 'display notification (item 1 of argv) with title "vet402 daily"' -e 'end run' "$1" >/dev/null 2>&1 || true
}

# alert <message> [halt]: one line in the alert file, a notification, and for halt the lane's HALT file.
alert() {
  local when line
  when="$(TZ=Asia/Tokyo /bin/date '+%Y-%m-%d %H:%M')"
  line="## ⚠️ [$when] [vet402_daily] $MODE stopped$([ "$DRY" = 1 ] && echo ' (dry run)'): $1 (log: $LOG)"
  log "STOP: $1"
  ALERTED=1
  mkdir -p "$(dirname "$ALERTS")"
  printf '\n%s\n' "$line" >>"$ALERTS"
  notify "$MODE stopped: $1"
  if [ "${2:-}" = halt ]; then
    printf '%s\n' "$line" >"$STATE/HALT-$LANE"
  fi
}

# continues <step> <message>: a step failed but the run goes on and still publishes: alert line + notification,
# no HALT, and the run is not counted as stopped.
continues() {
  local when
  when="$(TZ=Asia/Tokyo /bin/date '+%Y-%m-%d %H:%M')"
  log "CONTINUES: $1 failed: $2"
  mkdir -p "$(dirname "$ALERTS")"
  printf '\n%s\n' "## ⚠️ [$when] [vet402_daily] $MODE$([ "$DRY" = 1 ] && echo ' (dry run)'): $1 failed, publish continues: $2 (log: $LOG)" >>"$ALERTS"
  notify "$MODE: $1 failed, publish continues: $2"
}

# notice <message>: something was done that a person should know about (not a stop): alert line + notification.
notice() {
  local when
  when="$(TZ=Asia/Tokyo /bin/date '+%Y-%m-%d %H:%M')"
  log "NOTICE: $1"
  mkdir -p "$(dirname "$ALERTS")"
  printf '\n%s\n' "## ⚠️ [$when] [vet402_daily] $MODE: $1 (log: $LOG)" >>"$ALERTS"
  notify "$MODE: $1"
}

# run <what> <command...>: log the command's output; nonzero exit is returned.
run() {
  local what="$1"
  shift
  log "> $what"
  "$@"
}

in_repo() { (cd "$REPO" && "$@"); }
in_pub() { (cd "$PUB" && "$@"); }
# The gate and the decisions always run from REPO's code (main), whatever the publish worktree holds.
gate() { in_repo "$TSX" scripts/daily/secret-gate.ts "$@" --keys-dir "$KEYS"; }
daily_steps() { in_repo "$TSX" scripts/daily/steps.ts "$@"; }

# ---------- preflight (nothing paid yet: a stop here does not halt) ----------

preflight_repo() {
  local branch
  branch="$($GIT -C "$REPO" symbolic-ref --short HEAD 2>/dev/null)"
  [ "$branch" = "$BRANCH" ] || { alert "$REPO is on '$branch', not $BRANCH"; return 1; }
  [ -z "$($GIT -C "$REPO" status --porcelain --untracked-files=no)" ] || { alert "$REPO has uncommitted changes to tracked files"; return 1; }
  run "git fetch" $GIT -C "$REPO" fetch -q origin || { alert "git fetch in $REPO failed"; return 1; }
  if [ "$BRANCH" = main ]; then
    run "git pull main" $GIT -C "$REPO" pull -q --ff-only origin main || { alert "git pull --ff-only in $REPO failed"; return 1; }
    [ "$($GIT -C "$REPO" rev-parse HEAD)" = "$($GIT -C "$REPO" rev-parse origin/main)" ] || { alert "$REPO main is not origin/main after the pull"; return 1; }
  else
    [ "$DRY" = 1 ] || { alert "VET402_REPO_BRANCH=$BRANCH is for dry runs only"; return 1; }
    log "dry run from branch $BRANCH at $($GIT -C "$REPO" rev-parse --short HEAD): no pull"
  fi
}

preflight_pub() {
  if [ ! -d "$PUB" ]; then
    run "create the publish worktree" $GIT -C "$REPO" worktree add -q --detach "$PUB" "$BASE" || { alert "could not create $PUB"; return 1; }
  fi
  [ -z "$($GIT -C "$PUB" status --porcelain)" ] || { alert "$PUB is not clean (an earlier run left changes)"; return 1; }
  run "publish worktree to $BASE" $GIT -C "$PUB" checkout -q --detach "$BASE" || { alert "checkout in $PUB failed"; return 1; }
  local want have
  want="$(/usr/bin/shasum -a 256 "$PUB/package-lock.json" | cut -c1-64)"
  have="$(cat "$PUB/node_modules/.daily-lock-sha" 2>/dev/null || true)"
  if [ "$want" != "$have" ]; then
    run "npm ci in $PUB" in_pub $NPM ci --no-audit --no-fund || { alert "npm ci in $PUB failed"; return 1; }
    mkdir -p "$PUB/node_modules" && echo "$want" >"$PUB/node_modules/.daily-lock-sha" || { alert "could not stamp $PUB/node_modules"; return 1; }
  fi
}

# The whole public tree, before any money moves: a publish that could not pass must not be paid for.
gate_tree() {
  run "secret gate on $PUB (data, site, results)" gate scan "$PUB" data site results || {
    alert "secret gate: the public tree in $PUB has findings that are not allowed (see log)" ${1:-}
    return 1
  }
}

no_inflight() {
  local f
  for f in "$RMDIR"/solana.lock "$RMDIR"/tempo.lock; do
    [ -e "$f" ] && { alert "a remeasure lock is present ($f): another --pay run, or one that was killed"; return 1; }
  done
  for f in "$RECEIPTS"/*/anchor-sent.json; do
    [ -f "$f" ] || continue
    if grep -q '"status": *"sending"' "$f"; then
      alert "an anchor is in flight ($f is at \"sending\"): run anchor-receipts --resume by hand"
      return 1
    fi
  done
}

# Payments must start and end inside one UTC day, before the records run reads it (00:05 UTC).
# pay_window [why]: why is said after the time (after a wait for the network).
pay_window() {
  if [ "$UTC_HM" -lt 0030 ] || [ "$UTC_HM" -ge 2200 ]; then
    alert "UTC $UTC_HM is outside the pay window 00:30-22:00 UTC${1:-}; nothing paid"
    return 1
  fi
}

# ---------- network (before git fetch; nothing paid yet, so a stop here does not halt) ----------

# The scheduled modes a stop for lack of network marks for the catch-up job.
is_caught_up_mode() { case "$1" in am | pm | records | board) return 0 ;; *) return 1 ;; esac; }

# rpc_origin <url>: scheme://host[:port] of an http(s) URL. The path and the query are dropped: they may hold a key.
rpc_origin() {
  local u="$1" scheme
  case "$u" in https://* | http://*) ;; *) return 0 ;; esac
  scheme="${u%%://*}"
  u="${u#*://}"
  u="${u%%[/?#]*}"
  u="${u##*@}"
  [ -n "$u" ] && printf '%s://%s\n' "$scheme" "$u"
  return 0
}

# net_targets <mode>: what that mode reaches first: GitHub (git fetch, gh) and the RPC hosts its own steps read.
net_targets() {
  local tempo_const
  echo "https://github.com"
  case "$1" in
    am | pm | records) rpc_origin "${SOLANA_RPC_URL:-https://api.mainnet-beta.solana.com}" ;;
  esac
  tempo_const="$(/usr/bin/sed -n 's/^export const TEMPO_RPC_URL = "\(https:[^"]*\)";.*/\1/p' "$REPO/src/tempo/constants.ts" 2>/dev/null | head -1)"
  # remeasure buys on Tempo through the constant; the records' Tempo anchor reads TEMPO_RPC_URL first.
  if [ "$1" = am ]; then
    rpc_origin "${tempo_const:-https://rpc.tempo.xyz}"
  elif [ "$1" = records ] && [ -f "$CONF/tempo-anchor-enabled" ]; then
    rpc_origin "${TEMPO_RPC_URL:-${tempo_const:-https://rpc.tempo.xyz}}"
  fi
}

# net_ready <origin...>: each resolves and answers over HTTPS (any HTTP status is an answer). The first that does
# not is in NET_WHY.
net_ready() {
  local o rc
  for o in "$@"; do
    rc=0
    "$CURL" -s -o /dev/null --connect-timeout 10 --max-time 20 "$o/" || rc=$?
    [ $rc -eq 0 ] && continue
    case $rc in
      6) NET_WHY="${o#*://} does not resolve" ;;
      7) NET_WHY="no connection to ${o#*://}" ;;
      28) NET_WHY="no answer from ${o#*://} within 20s" ;;
      *) NET_WHY="${o#*://} unreachable (curl exit $rc)" ;;
    esac
    return 1
  done
  return 0
}

# net_wait: returns at once when the network answers; else one log line, a check every VET402_NET_WAIT_STEP
# seconds until VET402_NET_WAIT_MAX seconds have passed on the wall clock (a Mac asleep meanwhile counts), and then
# a stop that says "no network", with the catch-up marker for a scheduled mode. NET_WAITED: seconds waited.
NET_WAITED=0
net_wait() {
  local max="${VET402_NET_WAIT_MAX:-1800}" step="${VET402_NET_WAIT_STEP:-60}" targets t0 t left marked=""
  if ! [[ "$max" =~ ^[0-9]+$ ]] || ! [[ "$step" =~ ^[1-9][0-9]*$ ]]; then
    alert "VET402_NET_WAIT_MAX ('$max') and VET402_NET_WAIT_STEP ('$step') are not whole seconds (the step at least 1); nothing ran"
    return 1
  fi
  targets="$(net_targets "$MODE")"
  # shellcheck disable=SC2086
  net_ready $targets && return 0
  t0="$(/bin/date +%s)"
  log "network: $NET_WHY; waiting up to ${max}s for $(echo $targets | /usr/bin/sed 's#[a-z]*://##g') (a check every ${step}s)"
  while :; do
    t="$(/bin/date +%s)"
    left=$((max - (t - t0)))
    [ "$left" -gt 0 ] || break
    sleep $((step < left ? step : left))
    # shellcheck disable=SC2086
    if net_ready $targets; then
      NET_WAITED=$(($(/bin/date +%s) - t0))
      log "network: back after ${NET_WAITED}s"
      return 0
    fi
  done
  NET_WAITED=$(($(/bin/date +%s) - t0))
  if [ "$ASKED_DRY" != 1 ] && is_caught_up_mode "$MODE"; then
    printf '%s %s\n' "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)" "$NET_WHY" >"$STATE/missed-$MODE-$UTC_DAY"
    marked=". The catch-up job runs $MODE once when the network is back on UTC $UTC_DAY$([ "$LANE" = pay ] && echo ' inside the pay window') ($STATE/missed-$MODE-$UTC_DAY)"
  fi
  alert "no network: $NET_WHY, still after waiting ${NET_WAITED}s (VET402_NET_WAIT_MAX=$max); nothing ran, nothing paid$marked"
  return 1
}

# ---------- am / pm ----------

pay_lane() {
  local per="$1" chains="$2" c
  pay_window || return 1
  net_wait || return 1
  # After a wait, the window again with the time that has passed: a run that would start late pays nothing.
  if [ "$NET_WAITED" -gt 0 ]; then
    local later=$((NOW + NET_WAITED))
    UTC_HM="$(/bin/date -u -r "$later" +%H%M)"
    if [ "$(/bin/date -u -r "$later" +%Y-%m-%d)" != "$UTC_DAY" ]; then
      alert "UTC day $UTC_DAY ended while waiting ${NET_WAITED}s for the network; nothing paid"
      return 1
    fi
    pay_window " after waiting ${NET_WAITED}s for the network" || return 1
  fi
  preflight_repo || return 1
  preflight_pub || return 1
  gate_tree || return 1
  no_inflight || return 1
  local rc=0
  for c in $chains; do
    remeasure "$c" "$per" || { rc=$?; break; }
  done
  # 1: a chain's plan was refused before paying: no more payments, but what earlier chains bought is published.
  # 2: a --pay run failed or stopped: nothing more, not even the publish, until a person has looked.
  [ $rc -eq 2 ] && return 2
  publish_remeasure || return $?
  if [ "$per" = 1 ]; then
    if [ -f "$CONF/keeta-enabled" ]; then
      if [ $rc -ne 0 ] || [ -f "$STATE/HALT-pay" ]; then
        notice "keeta: not buying today, the other chains stopped this run (HALT-pay or a refused plan)"
      else
        keeta_lane || true
      fi
    fi
  fi
  return $rc
}

# keeta_limited <command...>: run a keeta-lane command under a wall-clock cap (VET402_KEETA_MAX_SECONDS).
keeta_limited() {
  local limit="${VET402_KEETA_MAX_SECONDS:-600}" pid start now elapsed child
  case "$limit" in
    ''|*[!0-9]*) limit=600 ;;
  esac
  if [ "$limit" -lt 1 ] 2>/dev/null; then limit=600; fi
  # exec makes $! the command itself (env execs tsx), and the node body is its child, stopped through pgrep -P.
  (cd "$REPO" && exec "$@") &
  pid=$!
  KEETA_LIMITED_LAST_PID=$pid
  start="$(/bin/date +%s)"
  while kill -0 "$pid" 2>/dev/null; do
    now="$(/bin/date +%s)"
    elapsed=$((now - start))
    if [ "$elapsed" -ge "$limit" ]; then
      for child in $(/usr/bin/pgrep -P "$pid" 2>/dev/null); do
        kill -TERM "$child" 2>/dev/null || true
      done
      kill -TERM "$pid" 2>/dev/null || true
      sleep 5
      for child in $(/usr/bin/pgrep -P "$pid" 2>/dev/null); do
        if kill -0 "$child" 2>/dev/null; then kill -KILL "$child" 2>/dev/null || true; fi
      done
      if kill -0 "$pid" 2>/dev/null; then kill -KILL "$pid" 2>/dev/null || true; fi
      wait "$pid" 2>/dev/null || true
      return 124
    fi
    sleep 1
  done
  wait "$pid"
  return $?
}

# keeta_halt <message>: Keeta alone stops, and other chains are unaffected. One alert line and HALT-keeta (no HALT-pay, no ALERTED).
keeta_halt() {
  local when line
  when="$(TZ=Asia/Tokyo /bin/date '+%Y-%m-%d %H:%M')"
  line="## ⚠️ [$when] [vet402_daily] $MODE$([ "$DRY" = 1 ] && echo ' (dry run)'): keeta lane stopped, other chains unaffected: $1 (log: $LOG)"
  log "KEETA HALT: $1"
  mkdir -p "$(dirname "$ALERTS")"
  printf '\n%s\n' "$line" >>"$ALERTS"
  notify "$MODE: keeta lane stopped: $1"
  printf '%s\n' "$line" >"$STATE/HALT-keeta"
}

keeta_lane() {
  local plan="$STATE/plan-keeta" start rc verdict file
  if [ ! -f "$CONF/keeta-enabled" ]; then
    return 0
  fi
  if [ -e "$RMDIR/keeta.lock" ]; then
    keeta_halt "keeta.lock is present ($RMDIR/keeta.lock): another Keeta --pay run, or one that was killed"
    return 0
  fi
  if [ -f "$STATE/HALT-keeta" ]; then
    continues "keeta lane" "Keeta is halted ($STATE/HALT-keeta); remove the file after a person has looked"
    return 0
  fi
  if [ ! -f "$REPO/scripts/keeta-lane.ts" ]; then
    continues "keeta lane" "scripts/keeta-lane.ts is not on $BRANCH"
    return 0
  fi
  rm -rf "$plan" && mkdir -p "$plan"
  local klimit="${VET402_KEETA_MAX_SECONDS:-600}"
  case "$klimit" in
    ''|*[!0-9]*) klimit=600 ;;
  esac
  if [ "$klimit" -lt 1 ] 2>/dev/null; then klimit=600; fi
  run "keeta dry run" keeta_limited "$TSX" scripts/keeta-lane.ts --dry-run --out "$plan"
  local kdr=$?
  if [ "$kdr" -eq 124 ]; then
    keeta_halt "keeta-lane (dry run) ran over ${klimit}s and was stopped (pid ${KEETA_LIMITED_LAST_PID:-?})"
    return 0
  fi
  if [ "$kdr" -ne 0 ]; then
    continues "keeta lane" "keeta-lane --dry-run failed"
    return 0
  fi
  file="$(ls "$plan"/keeta-*.dry-run.json 2>/dev/null | tail -1)"
  [ -n "$file" ] || { continues "keeta lane" "keeta dry run wrote no plan"; return 0; }
  verdict="$(daily_steps check-plan "$file" --chain keeta --day "$UTC_DAY" --per-payto 1 --ledger "$RMDIR/budget-keeta-${UTC_DAY%-*}.json")"
  rc=$?
  log "keeta plan: $verdict"
  local warn
  warn="$(printf '%s\n' "$verdict" | /usr/bin/sed -n 's/^WARN: //p' | head -1)"
  [ -n "$warn" ] && notice "$warn"
  if [ $rc -eq 10 ]; then return 0; fi
  if [ $rc -eq 11 ]; then
    continues "keeta lane" "$(printf '%s\n' "$verdict" | head -1). Nothing paid on keeta today"
    return 0
  fi
  if [ $rc -ne 0 ]; then
    log "keeta: not paying: $verdict"
    keeta_halt "$verdict"
    return 0
  fi
  if [ "$DRY" = 1 ]; then
    log "dry run: would pay now (keeta-lane --pay)"
    return 0
  fi
  start="$(/bin/date -u +%Y-%m-%dT%H:%M:%S.000Z)"
  run "keeta --pay" keeta_limited env VET402_KEETA_PAY=1 "$TSX" scripts/keeta-lane.ts --pay --plan "$file"
  rc=$?
  if [ "$rc" -eq 124 ]; then
    keeta_halt "keeta-lane (--pay) ran over ${klimit}s and was stopped (pid ${KEETA_LIMITED_LAST_PID:-?})"
    return 0
  fi
  local out kverdict kvc kvnotice
  out="$(daily_steps run-outcome "$RMDIR/keeta-$UTC_DAY.json" --since "$start")"
  local orc=$?
  log "keeta outcome: $out"
  kverdict="$(run "keeta lane verdict" keeta_limited "$TSX" scripts/keeta-lane.ts --lane-verdict --result "$RMDIR/keeta-$UTC_DAY.json" --since "$start" --pay-rc "$rc")"
  kvc=$?
  kvnotice="$(printf '%s\n' "$kverdict" | /usr/bin/sed -n 's/^NOTICE: //p' | head -1)"
  [ -n "$kvnotice" ] && notice "$kvnotice"
  if [ $kvc -eq 0 ]; then
    return 0
  fi
  log "keeta lane verdict: $(printf '%s\n' "$kverdict" | /usr/bin/sed -n 's/^HALT: //p' | head -1) (run-outcome exit $orc, pay exit $rc)"
  keeta_halt "keeta --pay exit $rc: $(printf '%s\n' "$kverdict" | /usr/bin/sed -n 's/^HALT: //p' | head -1; printf '%s\n' "$out" | head -1)"
  return 0
}

remeasure() {
  local chain="$1" per="$2" plan="$STATE/plan" start rc verdict
  rm -rf "$plan" && mkdir -p "$plan"
  run "remeasure $chain dry run" in_repo $NPM run -s remeasure -- --chain "$chain" --dry-run --per-payto "$per" --out "$plan" || {
    alert "remeasure --chain $chain --dry-run failed; nothing paid"
    return 1
  }
  local file
  file="$(ls "$plan"/"$chain"-*.dry-run.json 2>/dev/null | tail -1)"
  [ -n "$file" ] || { alert "remeasure $chain wrote no plan; nothing paid"; return 1; }
  local ledger="$RMDIR/tempo-ledger-$UTC_DAY.json"
  [ "$chain" = solana ] && ledger="$RMDIR/budget-solana-${UTC_DAY%-*}.json"
  verdict="$(daily_steps check-plan "$file" --chain "$chain" --day "$UTC_DAY" --per-payto "$per" --ledger "$ledger")"
  rc=$?
  log "plan: $verdict"
  local warn
  warn="$(printf '%s\n' "$verdict" | /usr/bin/sed -n 's/^WARN: //p' | head -1)"
  [ -n "$warn" ] && notice "$warn"
  if [ $rc -eq 10 ]; then return 0; fi
  # This chain is left out today (the Tempo purchase key cannot sign, or the payer balance is short); the other chains buy and publish.
  if [ $rc -eq 11 ]; then
    continues "remeasure $chain" "$(printf '%s\n' "$verdict" | head -1). Nothing paid on $chain today; the next run pays once this is fixed"
    return 0
  fi
  if [ $rc -ne 0 ]; then
    alert "not paying: $verdict" halt
    return 1
  fi
  if [ "$DRY" = 1 ]; then
    log "dry run: would pay now (remeasure --chain $chain --pay --per-payto $per)"
    return 0
  fi
  start="$(/bin/date -u +%Y-%m-%dT%H:%M:%S.000Z)"
  run "remeasure $chain --pay" in_repo $NPM run -s remeasure -- --chain "$chain" --pay --per-payto "$per"
  rc=$?
  local out
  out="$(daily_steps run-outcome "$RMDIR/$chain-$UTC_DAY.json" --since "$start")"
  local orc=$?
  log "outcome: $out"
  # The month cap reached: the run bought what fit and ended; it is published, and buying resumes next month.
  if [ $rc -eq 0 ] && [ $orc -eq 5 ]; then
    notice "remeasure $chain reached the month cap: $out. Published; $chain buys again from the first of the next month (UTC)"
    return 0
  fi
  if [ $rc -ne 0 ] || [ $orc -ne 0 ]; then
    alert "remeasure $chain --pay exit $rc: $out. Not paying again, not publishing" halt
    return 2
  fi
}

# Closed UTC days of the last 7 whose remeasure result is in $RMDIR but whose copy is not in the publish tree, or whose
# copy has fewer rows than the result (am published, pm stopped before publish, 2026-11-10). A pay run that stopped
# before its publish leaves its day there when the stop is cleared on a later UTC day, and the records run then refuses
# that day ("payment tx is not a purchase in data/", 2026-11-08). Oldest first.
unpublished_days() {
  local f d c since pub
  since="$(/bin/date -u -r "$((NOW - 7 * 86400))" +%Y-%m-%d)"
  for f in "$RMDIR"/solana-????-??-??.json "$RMDIR"/tempo-????-??-??.json; do
    [ -f "$f" ] || continue
    d="$(basename "$f" .json)"
    c="${d%%-*}"
    d="${d#*-}"
    [[ "$d" < "$UTC_DAY" ]] || continue
    [[ "$d" < "$since" ]] && continue
    pub="$PUB/data/remeasure/$c-$d.json"
    [ -f "$pub" ] || echo "$d"
    [ -f "$pub" ] && $NODE -e 'const fs=require("fs");const n=p=>((JSON.parse(fs.readFileSync(p,"utf8"))).rows||[]).length;process.exit(n(process.argv[1])>n(process.argv[2])?0:1)' "$f" "$pub" && echo "$d"
  done | sort -u
}

# copy_day <day>: each chain's result for that day through the secret gate into the publish tree, with its manifest
# entry. Appends to the caller's copied_days, redacted (day:chain) and unclear_shas (day:sha) lists.
copy_day() {
  local day="$1" c src copied_any=0
  for c in solana tempo; do
    src="$RMDIR/$c-$day.json"
    if [ "$DRY" = 1 ] && [ "$day" = "$UTC_DAY" ] && [ ! -f "$src" ]; then
      # Nothing was paid today: a made-up copy of the newest day, dated today, goes through the same publish
      # (gate, manifest, rank, site, typecheck, tests) so a new day's publish is tried before a real one.
      local newest
      newest="$(ls "$RMDIR"/"$c"-????-??-??.json 2>/dev/null | sort | tail -1)"
      [ -n "$newest" ] || continue
      mkdir -p "$STATE/sim"
      local nday
      nday="$(basename "$newest" .json)"
      nday="${nday#"$c"-}"
      sed "s/$nday/$UTC_DAY/g" "$newest" >"$STATE/sim/$c-$UTC_DAY.json"
      src="$STATE/sim/$c-$UTC_DAY.json"
      log "dry run: $c has no result for $UTC_DAY; publishing a made-up copy of $nday dated $UTC_DAY"
    fi
    [ -f "$src" ] || continue
    local res
    res="$(gate copy "$src" "$PUB/data/remeasure/$c-$day.json")" || {
      alert "secret gate stopped the copy of $(basename "$src") (see log); nothing published" halt
      return 1
    }
    log "copied $(basename "$src"): $res"
    local reds counts n_other shas sha
    reds="$(printf '%s' "$res" | $NODE -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>console.log(JSON.stringify(JSON.parse(s).redactions)))')"
    # "<other redactions> <sha256 prefixes of the unclear values, comma-separated>": an unclear value in a seller's
    # answer is said apart (gateCopy), counted once however many places it stood in.
    counts="$(printf '%s' "$reds" | $NODE -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{const r=JSON.parse(s);const u=r.filter(x=>x.what==="unclear-value");console.log(`${r.length-u.length} ${u.map(x=>x.sha256).join(",")}`)})')"
    n_other="${counts%% *}"
    shas="${counts#* }"
    [ "$n_other" != 0 ] && redacted+=("$day:$c")
    if [ -n "$shas" ]; then
      for sha in $(printf '%s' "$shas" | tr ',' ' '); do unclear_shas+=("$day:$sha"); done
      unclear_in+=("$(basename "$src")")
    fi
    run "manifest for $c-$day" daily_steps manifest "$PUB/data" --file "remeasure/$c-$day.json" --day "$day" --redactions "$reds" || {
      alert "manifest update for $c-$day failed" halt
      return 1
    }
    copied_any=1
  done
  [ "$copied_any" = 1 ] && copied_days+=("$day")
  return 0
}

# day_message <day>: the data commit subject for one day, from that day's own redactions.
day_message() {
  local d="$1" e chains="" unclear
  for e in "${redacted[@]:-}"; do [ "${e%%:*}" = "$d" ] && chains="${chains:+$chains,}${e#*:}"; done
  unclear="$(for e in "${unclear_shas[@]:-}"; do [ "${e%%:*}" = "$d" ] && echo "${e#*:}"; done | sort -u | grep -c . || true)"
  daily_steps message "$PUB/data" --day "$d" --redacted "$chains" --unclear "$unclear"
}

publish_remeasure() {
  local copied_days=() redacted=() unclear_shas=() unclear_in=() back d
  # Days a stopped run left unpublished first, so the manifest ends on today.
  back="$(unpublished_days)"
  for d in $back; do
    local need=0 miss=""
    for c in solana tempo; do
      if [ ! -f "$PUB/data/remeasure/$c-$d.json" ] && [ -f "$RMDIR/$c-$d.json" ]; then
        need=1
        miss="${miss:+$miss, }$c"
      elif [ -f "$PUB/data/remeasure/$c-$d.json" ] && [ -f "$RMDIR/$c-$d.json" ] &&
        $NODE -e 'const fs=require("fs");const n=p=>((JSON.parse(fs.readFileSync(p,"utf8"))).rows||[]).length;process.exit(n(process.argv[1])>n(process.argv[2])?0:1)' "$RMDIR/$c-$d.json" "$PUB/data/remeasure/$c-$d.json"; then
        need=1
      fi
    done
    if [ "$need" = 1 ]; then
      if [ -n "$miss" ]; then
        log "$d: its remeasure result was never published (a stop before its publish); published now"
      else
        log "$d: the published remeasure copy has fewer rows than the result; published now"
      fi
      copy_day "$d" || return 1
    fi
  done
  copy_day "$UTC_DAY" || return 1
  if [ ${#copied_days[@]} -eq 0 ]; then
    log "no remeasure result for $UTC_DAY: nothing to publish"
    return 0
  fi
  # The subject is the newest day's; each earlier day follows as its own paragraph.
  local msg="" one i
  for ((i = ${#copied_days[@]} - 1; i >= 0; i--)); do
    one="$(day_message "${copied_days[$i]}")" || {
      alert "could not write the commit message" halt
      return 1
    }
    msg="${msg:+$msg

}$one"
  done
  local unclear
  unclear="$(for d in "${unclear_shas[@]:-}"; do [ -n "$d" ] && echo "$d"; done | sort -u | grep -c . || true)"
  # Not a stop: said so a person can look at what was left out of the public copy (paths and sha256 prefixes in the log).
  [ "$unclear" -gt 0 ] && notice "secret gate redacted $unclear unclear value(s) in seller answers instead of stopping ($(IFS=,; echo "${unclear_in[*]}"); paths, kinds and sha256 prefixes in the log)"
  publish "$msg"
}

# By hand: publish today's results again, paying nothing.
publish_lane() {
  net_wait || return 1
  preflight_repo || return 1
  preflight_pub || return 1
  gate_tree || return 1
  publish_remeasure
}

# ---------- publish (shared): rank, site, gate, checks, one data/ + site/ commit, push, Pages ----------

publish() {
  local msg="$1" mdate rankdir="$STATE/rank"
  mdate="$($NODE -p 'require(process.argv[1]).date' "$PUB/data/manifest.json")"
  rm -rf "$rankdir"
  run "rank from data/" in_pub $NPM run -s rank -- --data data --offline --out "$rankdir" || { alert "rank failed" halt; return 1; }
  run "build site/" in_pub "$TSX" scripts/build-site.ts --report "$rankdir/rank-$mdate.json" --out site || { alert "build-site failed" halt; return 1; }
  gate_tree halt || return 1
  local changed others
  changed="$($GIT -C "$PUB" status --porcelain)"
  others="$(printf '%s\n' "$changed" | grep -v '^$' | grep -Ev '^.. (data|site)/' || true)"
  [ -z "$others" ] || { alert "the build changed files outside data/ and site/: $others" halt; return 1; }
  # The same checks as a real publish, in a dry run too, so a failing test shows before money moves.
  run "typecheck" in_pub $NPM run -s typecheck || { checks_failed "typecheck failed on the data commit"; return 1; }
  run "npm test" in_pub $NPM test --silent || { checks_failed "npm test failed on the data commit"; return 1; }
  if [ -z "$($GIT -C "$PUB" status --porcelain -- data)" ]; then
    log "data/ unchanged: nothing to publish"
    $GIT -C "$PUB" checkout -q -- site 2>/dev/null
    $GIT -C "$PUB" clean -qfd -- site 2>/dev/null
    return 0
  fi
  run "git add data site" $GIT -C "$PUB" add -- data site || { alert "git add failed" halt; return 1; }
  run "git commit" $GIT -C "$PUB" commit -q -m "$msg" || { alert "git commit failed" halt; return 1; }
  local sha base bad
  sha="$($GIT -C "$PUB" rev-parse HEAD)"
  base="$($GIT -C "$PUB" rev-parse origin/main)"
  bad="$($GIT -C "$PUB" diff-tree --no-commit-id --name-only -r "$sha" | grep -Ev '^(data|site)/' || true)"
  [ -z "$bad" ] || { alert "the commit touches files outside data/ and site/: $bad" halt; return 1; }
  local hook
  hook="$($GIT -C "$PUB" rev-parse --path-format=absolute --git-common-dir)/hooks/pre-push"
  [ -x "$hook" ] || { alert "the pre-push review gate is not installed ($hook)" halt; return 1; }
  log "> pre-push review gate on $base..$sha"
  printf 'refs/heads/main %s refs/heads/main %s\n' "$sha" "$base" | (cd "$PUB" && "$hook" origin "https://github.com/$GH_REPO.git") || {
    alert "the pre-push review gate refuses $sha" halt
    return 1
  }
  log "pre-push review gate: pass (data/ and site/ only)"
  log "commit $sha: $msg"
  if [ "$DRY" = 1 ]; then
    log "dry run: not pushed; $PUB back to $BASE"
    $GIT -C "$PUB" checkout -q --detach "$BASE"
    return 0
  fi
  run "push" $GIT -C "$PUB" push -q origin "$sha:refs/heads/main" || { alert "git push of $sha failed (not retried)" halt; return 1; }
  if [ "$BRANCH" = main ]; then
    run "pull main" $GIT -C "$REPO" pull -q --ff-only origin main || alert "pushed $sha, but $REPO did not fast-forward"
  fi
  wait_pages "$sha"
}

# checks_failed <message>: typecheck or npm test failed on the built data/ and site/. The lane halts as before, but
# the publish worktree goes back to $BASE first, so the run after a person removes the HALT file does not stop on
# "not clean". Nothing is lost: the results stay in $RMDIR and the records in $RECEIPTS. run.sh publish on the same
# UTC day publishes the results again, and the next records run publishes a day that is anchored but not on main.
checks_failed() {
  if $GIT -C "$PUB" checkout -q -f --detach "$BASE" && $GIT -C "$PUB" clean -qfd -- data site &&
    [ -z "$($GIT -C "$PUB" status --porcelain)" ]; then
    alert "$1; $PUB is back at $BASE, clean" halt
  else
    alert "$1; $PUB could not be put back at $BASE and is not clean" halt
  fi
}

wait_pages() {
  local sha="$1" i status conclusion
  for i in $(seq 1 40); do
    sleep "${VET402_PAGES_POLL:-30}"
    read -r status conclusion < <($GH run list --repo "$GH_REPO" --workflow pages.yml --commit "$sha" --json status,conclusion \
      --jq 'if length == 0 then "none none" else (.[0].status + " " + (.[0].conclusion // "none")) end' 2>/dev/null || echo "error error")
    if [ "$status" = completed ]; then
      if [ "$conclusion" = success ]; then
        log "Pages rebuilt for $sha"
        return 0
      fi
      alert "the Pages run for $sha ended $conclusion (data is pushed; the site may be stale)"
      return 1
    fi
  done
  alert "no finished Pages run for $sha after 20 minutes (last: $status)"
  return 1
}

# ---------- records ----------

# Closed UTC days with remeasure purchases whose root is not anchored yet, or not published yet, oldest first.
open_record_days() {
  local f d since
  since="$(/bin/date -u -r "$((NOW - 7 * 86400))" +%Y-%m-%d)"
  for f in "$RMDIR"/solana-????-??-??.json "$RMDIR"/tempo-????-??-??.json; do
    [ -f "$f" ] || continue
    d="$(basename "$f" .json)"
    echo "${d#*-}"
  done | sort -u | while read -r d; do
    [[ "$d" < "$UTC_DAY" ]] || continue
    # Done = anchored and on main. Anchored but not published (the publish failed): published again, not re-anchored.
    if [ -f "$RECEIPTS/$d/anchor-sent.json" ] && grep -q '"status": *"sent"' "$RECEIPTS/$d/anchor-sent.json" && [ -d "$REPO/data/records/$d" ]; then continue; fi
    # A day whose purchases are not on main yet (its pay run stopped before the publish) is recorded after the next
    # pay run publishes it (unpublished_days): publish-records would refuse every one of its records. A copy on main with
    # fewer rows than the result (am published, pm stopped before publish) waits the same way, but only inside the last
    # 7 closed days (unpublished_days): older days are not held for a republish that may never come.
    local c waits="" pub
    for c in solana tempo; do
      [ -f "$RMDIR/$c-$d.json" ] || continue
      pub="$REPO/data/remeasure/$c-$d.json"
      if [ ! -f "$pub" ]; then
        waits="${waits:+$waits, }$c"
      elif [[ ! "$d" < "$since" ]] &&
        $NODE -e 'const fs=require("fs");const n=p=>((JSON.parse(fs.readFileSync(p,"utf8"))).rows||[]).length;process.exit(n(process.argv[1])>n(process.argv[2])?0:1)' "$RMDIR/$c-$d.json" "$pub"; then
        waits="${waits:+$waits, }$c"
      fi
    done
    if [ -n "$waits" ]; then
      log "$d: its $waits purchases are not in data/remeasure on main yet; recorded after the next pay run publishes them" >&2
      continue
    fi
    echo "$d"
  done
}

records_lane() {
  net_wait || return 1
  preflight_repo || return 1
  if ! grep -q "assertDaySourcesCurrent" "$REPO/src/receipt/sources.ts" 2>/dev/null; then
    log "the daily-records code (src/receipt/sources.ts) is not on main yet: nothing to do"
    return 0
  fi
  if [ "$UTC_HM" -lt 0005 ]; then
    alert "UTC $UTC_HM: yesterday may not be closed yet"
    return 1
  fi
  # Until a person has run the records once by hand and created the flag, nothing is sent: a dry run instead.
  if [ "$DRY" != 1 ] && [ ! -f "$CONF/records-enabled" ]; then
    log "$CONF/records-enabled is absent: records run as a dry run (no anchor sent, nothing pushed)"
    DRY=1
  fi
  local days evm_days evm_lanes
  days="$(open_record_days | head -3)"
  evm_days="$(evm_root_days)"
  evm_lanes="$(evm_page_lanes)"
  if [ -z "$days" ] && [ -z "$evm_days" ] && [ -z "$evm_lanes" ]; then
    log "no closed day with purchases waits for its records"
    return 0
  fi
  [ -z "$days" ] || log "days to record (oldest first, at most 3): $(echo $days)"
  [ -z "$evm_days" ] || log "EVM daily roots to write or publish: $(echo $evm_days | tr '\n' ' ')"
  no_inflight || return 1
  preflight_pub || return 1
  gate_tree || return 1

  local R="$RECEIPTS" anchor_from=()
  if [ "$DRY" = 1 ]; then
    # Never touch the real records in a dry run: build and simulate in a copy.
    R="$STATE/dry-receipts"
    rm -rf "$R" && mkdir -p "$R"
    [ -d "$RECEIPTS" ] && cp -R "$RECEIPTS"/. "$R"/
    anchor_from=(--from "$R")
  fi
  local day msg=""
  for day in $days; do
    record_day "$day" "$R" ${anchor_from[@]+"${anchor_from[@]}"} || return 1
  done
  [ -z "$days" ] || msg="records: $(echo $days | tr ' ' ',') delivery records and each day's root$([ "$DRY" = 1 ] && echo ' (simulated anchor)' || echo ', anchored on Solana')"
  [ -z "$evm_lanes" ] || evm_pages "$evm_lanes"
  # A lane page made in this run can withhold what the roots file on main shows (evm_root_days, when it runs, judges that
  # file against the pages on main). So the roots file is written again against this run's pages before the site is
  # built: with evm-roots-enabled, and also without it when data/evm/roots is on main (evm-roots-publish only writes
  # files, it sends nothing; a lane with no sent day in results/evm/anchors gets no roots file from it).
  if [ -z "$evm_days" ] && [ -n "$evm_lanes" ] && { [ -f "$CONF/evm-roots-enabled" ] || [ -d "$PUB/data/evm/roots" ]; }; then
    evm_roots "refresh -"
    [ -z "$($GIT -C "$PUB" status --porcelain -- data/evm/roots)" ] || msg="${msg:+$msg; }$([ -z "$msg" ] && echo 'records: ')EVM daily roots judged again with today's rules"
  fi
  if [ -n "$evm_days" ]; then
    evm_roots "$evm_days"
    if [ "$evm_days" = "refresh -" ]; then
      msg="${msg:+$msg; }$([ -z "$msg" ] && echo 'records: ')EVM daily roots judged again with today's rules"
    else
      msg="${msg:+$msg; }$([ -z "$msg" ] && echo 'records: ')EVM daily roots $(printf '%s\n' "$evm_days" | tr ' ' ':' | paste -sd, -)$([ "$DRY" = 1 ] && echo ' (simulated)')"
    fi
  fi
  if [ -n "$evm_lanes" ] && [ -n "$($GIT -C "$PUB" status --porcelain -- data/evm)" ]; then
    msg="${msg:+$msg; }$([ -z "$msg" ] && echo 'records: ')EVM lane pages read again on chain"
  fi
  if [ -z "$msg" ]; then
    log "no closed day with purchases waits for its records, and the EVM lane pages are unchanged"
    return 0
  fi
  publish "$msg"
}

# ---------- EVM lane pages (Robinhood Chain, Arbitrum One) ----------

# evm_page_lanes: the lanes that have bought (results/evm/<lane>-purchases.jsonl in the checkout).
evm_page_lanes() {
  local lane
  for lane in robinhood arbitrum; do
    [ -f "$REPO/results/evm/$lane-purchases.jsonl" ] && printf '%s\n' "$lane"
  done
  return 0
}

# evm_pages <lanes>: every records run, with or without evm-roots-enabled. First each purchase is read against its
# chain (scripts/evm-chaincheck.ts, read-only: eth_getLogs and eth_getBlockByNumber; results/evm/*-chaincheck.jsonl
# in the checkout, which git ignores); the Arbitrum page also needs its Base side. Then the lane page is made into
# the publish worktree (scripts/evm-publish.ts); its exit 3: the page is written but some line of the lane's records
# did not parse (those purchases are withheld), said as it is. Exit 3 of the chain check: a transfer without a purchase, or a
# purchase ambiguous or still pending (its file is written). Every failure is alerted and the run goes on; a page
# that cannot be made stays as on main.
evm_pages() {
  local lane l rc
  for lane in $1; do
    for l in $lane $([ "$lane" = arbitrum ] && [ -f "$REPO/results/evm/base-compare-purchases.jsonl" ] && echo base-compare); do
      rc=0
      run "chain check $l" in_repo env EVM_KEY_DIR="$KEYS" "$TSX" scripts/evm-chaincheck.ts --lane "$l" || rc=$?
      if [ "$rc" -eq 3 ]; then
        continues "EVM chain check" "evm-chaincheck --lane $l: a transfer out of the payer without a purchase, or a purchase ambiguous or still pending (see log); the page uses what the chain check decided"
      elif [ "$rc" -ne 0 ]; then
        continues "EVM chain check" "evm-chaincheck --lane $l exited $rc (an RPC error?): the $lane page is made from the previous chain check, if any"
      fi
    done
    rc=0
    run "data/evm/$lane.json" in_repo "$TSX" scripts/evm-publish.ts --lane "$lane" --data "$PUB/data" || rc=$?
    if [ "$rc" -eq 3 ]; then
      # The page is written; some line of the lane's records did not parse (its purchases are withheld). No HALT.
      notice "EVM lane page: $(cat "$REPO/results/evm/$lane-publish-alert.txt" 2>/dev/null || echo "wrote data/evm/$lane.json with unreadable line(s) in the lane's records (see log)")"
    elif [ "$rc" -ne 0 ]; then
      continues "EVM lane page" "evm-publish --lane $lane failed: data/evm/$lane.json stays as on main, and data/evm/roots/$lane.json shows nothing it withholds"
    fi
  done
}

# ---------- EVM daily roots (Robinhood Chain, Arbitrum One) ----------

# evm_root_days: "<lane> <day>" for each closed UTC day with purchases on the lane whose root is not written into
# DeliveryRoots yet, or not in data/evm/roots/<lane>.json on main. The lanes buy on some days only; a day with no
# purchase is never listed. Off unless $CONF/evm-roots-enabled exists and scripts/evm-anchor.ts on main knows it.
# With nothing to write, "refresh -" when data/evm/roots on main is not what today's rules make of it (a verdict
# changed: the leaves are facts and never change, the published verdicts and what is withheld can).
evm_root_days() {
  local lane out all="" rc=0
  [ -f "$CONF/evm-roots-enabled" ] || return 0
  grep -q -- "--open-days" "$REPO/scripts/evm-anchor.ts" 2>/dev/null || return 0
  for lane in robinhood arbitrum; do
    [ -f "$REPO/results/evm/$lane-purchases.jsonl" ] || continue
    if ! out="$(in_repo env VET402_DAILY_NOW="$NOW" "$TSX" scripts/evm-anchor.ts --lane "$lane" --open-days --data "$REPO/data")"; then
      continues "EVM root" "evm-anchor --lane $lane --open-days failed: no $lane root this run" >&2
      continue
    fi
    all="$all$(printf '%s\n' "$out" | while read -r d; do [ -z "$d" ] || echo "$lane $d"; done)"$'\n'
  done
  all="$(printf '%s' "$all" | grep -v '^$' || true)"
  if [ -n "$all" ]; then
    printf '%s\n' "$all"
    return 0
  fi
  in_repo "$TSX" scripts/evm-roots-publish.ts --data "$REPO/data" --check >&2 || rc=$?
  if [ "$rc" -eq 10 ]; then
    echo "refresh -"
  elif [ "$rc" -ne 0 ]; then
    continues "EVM root" "evm-roots-publish --check exited $rc: data/evm/roots is not judged again this run" >&2
  fi
}

# evm_roots <"lane day" lines>: plan and write each day's root (scripts/evm-anchor.ts), then write
# data/evm/roots/*.json into the publish worktree. Every failure is alerted and the run goes on: the Solana
# records are published either way, and a day not written is listed again by the next run.
evm_roots() {
  local lane day rc
  while read -r lane day; do
    [ -n "$day" ] || continue
    [ "$lane" != refresh ] || continue
    if [ "$DRY" = 1 ]; then
      run "EVM root $lane $day (plan, scratch)" in_repo "$TSX" scripts/evm-anchor.ts --lane "$lane" --day "$day" --anchors-dir "$STATE/dry-evm-anchors" ||
        continues "EVM root" "the plan for $lane $day did not pass (dry run)"
      continue
    fi
    if [ ! -f "$KEYS/evm-roots-poster.json" ]; then
      continues "EVM root" "no DeliveryRoots key at $KEYS/evm-roots-poster.json: the $lane $day root is not written"
      continue
    fi
    rc=0
    run "EVM root $lane $day (plan)" in_repo "$TSX" scripts/evm-anchor.ts --lane "$lane" --day "$day" || rc=$?
    if [ "$rc" -ne 0 ]; then
      continues "EVM root" "evm-anchor --lane $lane --day $day (plan) exited $rc: nothing sent"
      continue
    fi
    run "EVM root $lane $day --send" in_repo env VET402_ANCHOR_SEND="$lane" EVM_KEY_DIR="$KEYS" "$TSX" scripts/evm-anchor.ts --lane "$lane" --day "$day" --send || rc=$?
    [ "$rc" -eq 0 ] || continues "EVM root" "evm-anchor --lane $lane --day $day --send exited $rc (not retried; look at results/evm/anchors/$lane-$day.sent.json)"
  done <<<"$1"
  # The lane pages are made before this (evm_pages); the roots file never shows what a lane page withholds.
  if ! run "data/evm/roots" in_repo "$TSX" scripts/evm-roots-publish.ts --data "$PUB/data"; then
    # A new lane page next to an old roots file could withhold what the old file shows: both go back to main.
    $GIT -C "$PUB" checkout -q -- data/evm 2>/dev/null
    $GIT -C "$PUB" clean -qfd -- data/evm 2>/dev/null
    continues "EVM root" "evm-roots-publish failed: data/evm (lane pages and roots) stays as on main this run"
  fi
}

# record_day <day> <receipts dir> [--from <dir>]: build, verify every record, publish-records, anchor, publish-records.
record_day() {
  local day="$1" R="$2"
  shift 2
  if [ -f "$R/$day/sources.json" ]; then
    log "$day is already built in $R"
  else
    # Only the lanes that ran that day: a day whose Tempo run never happened (2026-10-25: am stopped before Tempo,
    # pm is Solana only) has no tempo-<day>.json, and asking for it failed the whole day.
    # A Tempo ledger without its result file means a Tempo run that did not finish writing: stop, do not drop it.
    if [ -f "$RMDIR/tempo-ledger-$day.json" ] && [ ! -f "$RMDIR/tempo-$day.json" ]; then
      alert "build-receipts --day $day: tempo-ledger-$day.json is there without tempo-$day.json" halt
      return 1
    fi
    local chains=""
    [ -f "$RMDIR/solana-$day.json" ] && chains="solana"
    [ -f "$RMDIR/tempo-$day.json" ] && chains="${chains:+$chains,}tempo"
    if [ -z "$chains" ]; then
      log "$day has no remeasure result on Solana or Tempo: nothing to build"
      return 0
    fi
    run "build-receipts $day ($chains)" in_repo "$TSX" scripts/build-receipts.ts --key "$KEYS/attest.json" --out "$R" --day "$day" --chains "$chains" --remeasure-dir "$RMDIR" || {
      alert "build-receipts --day $day failed" halt
      return 1
    }
  fi
  local f n=0
  for f in "$R/$day"/obs_*.json; do
    [ -f "$f" ] || continue
    n=$((n + 1))
    in_repo "$TSX" scripts/verify-receipt.ts "$f" >>"$STATE/verify-$day.log" 2>&1 || {
      alert "verify-receipt failed on $(basename "$f") (see $STATE/verify-$day.log)" halt
      return 1
    }
  done
  log "verify-receipt: $n records of $day pass"
  run "publish-records $day (before the anchor)" in_repo "$TSX" scripts/publish-records.ts --from "$R" --data "$PUB/data" --day "$day" || {
    alert "publish-records --day $day refused" halt
    return 1
  }
  if [ -f "$R/$day/anchor-sent.json" ]; then
    grep -q '"status": *"sent"' "$R/$day/anchor-sent.json" || { alert "$day anchor-sent.json is not \"sent\": resume by hand" halt; return 1; }
    log "$day root already anchored"
  elif [ "$DRY" = 1 ]; then
    run "anchor $day (simulate)" in_repo "$TSX" scripts/anchor-receipts.ts --day "$day" "$@" || { alert "anchor simulation for $day failed" halt; return 1; }
  else
    run "anchor $day --send" in_repo "$TSX" scripts/anchor-receipts.ts --day "$day" --send || { alert "anchor-receipts --day $day --send failed (not retried)" halt; return 1; }
  fi
  tempo_anchor_day "$day" "$R" "$@"
  program_root_day "$day" "$R" "$@"
  run "publish-records $day" in_repo "$TSX" scripts/publish-records.ts --from "$R" --data "$PUB/data" --day "$day" || {
    alert "publish-records --day $day refused after the anchor" halt
    return 1
  }
}

# tempo_anchor_day <day> <receipts dir> [--from <dir>]: the same root on Tempo too (scripts/anchor-receipts-tempo.ts).
# Off unless $CONF/tempo-anchor-enabled exists. A failure is alerted but does not stop the records: the Solana
# anchor stands, the records are published without a Tempo entry, and the day is resumed by hand.
tempo_anchor_day() {
  local day="$1" R="$2"
  shift 2
  [ -f "$CONF/tempo-anchor-enabled" ] || return 0
  if [ ! -f "$REPO/scripts/anchor-receipts-tempo.ts" ]; then
    continues "Tempo anchor" "$CONF/tempo-anchor-enabled is set but scripts/anchor-receipts-tempo.ts is not on $BRANCH; no Tempo anchor for $day"
    return 0
  fi
  if [ -f "$R/$day/anchor-tempo-sent.json" ]; then
    if grep -q '"status": *"sent"' "$R/$day/anchor-tempo-sent.json"; then
      log "$day root already on Tempo"
    else
      continues "Tempo anchor" "$day anchor-tempo-sent.json is not \"sent\": resume by hand (scripts/anchor-receipts-tempo.ts --day $day --resume)"
    fi
  elif [ "$DRY" = 1 ]; then
    run "anchor $day on Tempo (simulate)" in_repo "$TSX" scripts/anchor-receipts-tempo.ts --day "$day" --key "$KEYS/tempo-anchor.json" "$@" ||
      continues "Tempo anchor" "the simulation for $day did not pass (the Solana anchor stands)"
  else
    run "anchor $day on Tempo --send" in_repo "$TSX" scripts/anchor-receipts-tempo.ts --day "$day" --key "$KEYS/tempo-anchor.json" --send ||
      continues "Tempo anchor" "anchor-receipts-tempo --day $day --send exited non-zero (not retried; the Solana anchor stands)"
  fi
  return 0
}

# program_root_day <day> <receipts dir> [--from <dir>]: the same root in the observation-roots program
# (scripts/anchor-receipts.ts --post-root). Only for a day whose memo is on chain. anchor-receipts reads the
# day's account first: a day already posted is not sent again, it is only recorded in
# <day>/anchor-program-sent.json, which publish-records puts in data/records/index.json (days[].programRoot).
# Exit 3 = the posting key holds too little SOL for one day, nothing signed. Any failure is alerted and the
# records are published without a programRoot; the day is resumed by hand (--post-root --send is safe to rerun).
program_root_day() {
  local day="$1" R="$2" rc=0
  shift 2
  if ! grep -q -- "--post-root" "$REPO/scripts/anchor-receipts.ts" 2>/dev/null; then
    log "anchor-receipts --post-root is not on $BRANCH: no program root for $day"
    return 0
  fi
  if [ -f "$R/$day/anchor-program-sent.json" ] && grep -q '"status": *"posted"' "$R/$day/anchor-program-sent.json"; then
    log "$day root already in the observation-roots program"
    return 0
  fi
  if ! { [ -f "$R/$day/anchor-sent.json" ] && grep -q '"status": *"sent"' "$R/$day/anchor-sent.json"; }; then
    log "$day memo is not on chain$([ "$DRY" = 1 ] && echo ' (dry run)'): no program root"
    return 0
  fi
  if [ "$DRY" = 1 ]; then
    run "post_root $day (simulate)" in_repo "$TSX" scripts/anchor-receipts.ts --day "$day" --post-root "$@" ||
      continues "post_root" "the simulation for $day did not pass (the memo stands)"
    return 0
  fi
  if [ ! -f "$REPO/.keys/mainnet/roots-poster.json" ]; then
    continues "post_root" "no posting key at $REPO/.keys/mainnet/roots-poster.json: the $day root is not in the observation-roots program (the memo stands)"
    return 0
  fi
  run "post_root $day --send" in_repo "$TSX" scripts/anchor-receipts.ts --day "$day" --post-root --send || rc=$?
  if [ "$rc" -eq 3 ]; then
    continues "post_root" "the posting key Ew2RYGSWQygVoPTgp1kQzQUcyAfsQ6n5RPZYr2B7CsxW holds too little SOL for one day: the $day root is not in the observation-roots program (nothing signed; the memo stands)"
  elif [ "$rc" -ne 0 ]; then
    continues "post_root" "anchor-receipts --day $day --post-root --send exited $rc (the memo stands; rerun by hand, a posted day is not sent twice)"
  fi
  return 0
}

# ---------- proxy-alerts (the deployed proxy buy's open ALERTs) ----------

# once_alert <stamp> <message>: an alert the first time only (until the stamp is removed); a watch that cannot
# watch says so instead of stopping quietly, without a line every 30 minutes.
once_alert() {
  if [ ! -f "$STATE/$1" ]; then
    /bin/date -u +%Y-%m-%dT%H:%M:%SZ >"$STATE/$1"
    alert "$2"
  else
    log "$2 (said before; remove $STATE/$1 to hear it again)"
  fi
}

proxy_alerts_lane() {
  if [ -z "${VET402_PROXY_ALERTS_URL:-}" ] || [ -z "${VET402_PROXY_ALERTS_SECRET:-}" ]; then
    once_alert proxy-alerts-unconfigured "proxy-alerts: VET402_PROXY_ALERTS_URL or VET402_PROXY_ALERTS_SECRET is not set in the env file: the deployed proxy buy's alerts are not read"
    return 0
  fi
  rm -f "$STATE/proxy-alerts-unconfigured"
  if [ ! -f "$REPO/scripts/daily/proxy-alerts.ts" ]; then
    once_alert proxy-alerts-missing "proxy-alerts: scripts/daily/proxy-alerts.ts is not in $REPO: the deployed proxy buy's alerts are not read"
    return 0
  fi
  rm -f "$STATE/proxy-alerts-missing"
  rm -f "$STATE/proxy-alerts-locked"
  local out n=0 line when
  out="$(in_repo "$TSX" scripts/daily/proxy-alerts.ts --state "$STATE/proxy-alerts.json")" || {
    alert "proxy-alerts: the reader stopped (see the log); open proxy-buy alerts were not checked"
    return 1
  }
  when="$(TZ=Asia/Tokyo /bin/date '+%Y-%m-%d %H:%M')"
  mkdir -p "$(dirname "$ALERTS")"
  while IFS= read -r line; do
    [ -n "$line" ] || continue
    printf '\n%s\n' "## ⚠️ [$when] $line" >>"$ALERTS"
    n=$((n + 1))
  done <<<"$out"
  if [ "$n" -gt 0 ]; then
    notify "proxy buy: $n alert line(s) written to $(basename "$ALERTS")"
  fi
  log "proxy-alerts: $n line(s) written"
  return 0
}

# ---------- catchup (a scheduled run that stopped for lack of network, run once later the same UTC day) ----------

catchup_lane() {
  local f base day mode rc why
  # Done stamps of earlier days are no longer read.
  for f in "$STATE"/done-*-????-??-??; do
    [ -f "$f" ] || continue
    [[ "${f: -10}" < "$UTC_DAY" ]] && rm -f "$f"
  done
  for f in "$STATE"/missed-*-????-??-??; do
    [ -f "$f" ] || continue
    base="${f##*/missed-}"
    day="${base: -10}"
    mode="${base%-"$day"}"
    if ! is_caught_up_mode "$mode"; then
      log "catch-up: $f names no mode that is caught up: left as it is"
      continue
    fi
    if [ "$day" != "$UTC_DAY" ]; then
      why="$(head -c 200 "$f" | tr '\n' ' ')"
      rm -f "$f"
      notice "$mode of UTC $day was not caught up: no run could start that UTC day (network: $why)"
      continue
    fi
    if [ -f "$STATE/done-$mode-$day" ]; then
      rm -f "$f"
      log "catch-up: $mode of $day has ended well since: marker removed, nothing run"
      continue
    fi
    if { [ "$mode" = am ] || [ "$mode" = pm ]; } && { [ "$UTC_HM" -lt 0030 ] || [ "$UTC_HM" -ge 2200 ]; }; then
      log "catch-up: $mode of $day waits: UTC $UTC_HM is outside the pay window"
      continue
    fi
    # shellcheck disable=SC2046
    if ! net_ready $(net_targets "$mode"); then
      log "catch-up: $mode of $day waits: $NET_WHY"
      continue
    fi
    if ! /usr/bin/lockf -k -t 0 "$STATE/run.lock" /usr/bin/true; then
      log "catch-up: $mode of $day waits: another daily run holds $STATE/run.lock"
      continue
    fi
    why="lack of network"
    grep -q "the daily lock was held" "$f" 2>/dev/null && why="another daily run holding the lock"
    rm -f "$f"
    notice "running $mode of UTC $day once, missed for $why (it stops as usual on any other cause)"
    rc=0
    /bin/bash "$SELF" "$mode" $([ "$DRY" = 1 ] && echo --dry-run) || rc=$?
    if [ $rc -eq 75 ]; then
      # Another run took the lock between the check and the start: nothing ran, the marker goes back.
      printf '%s %s\n' "$(/bin/date -u +%Y-%m-%dT%H:%M:%SZ)" "the daily lock was held" >"$f"
    fi
    log "catch-up: $mode of $day ended rc=$rc"
  done
  return 0
}

# ---------- board (kzmttkc/vet402-algorand) ----------

# 1: board/<day>.json on main has a valid completedAt; 0: it has none; 2: unreadable.
board_completed() {
  printf '%s' "$1" | $NODE -e 'let s="";process.stdin.on("data",d=>s+=d).on("end",()=>{let j;try{j=JSON.parse(s)}catch{process.exit(2)}
    const c=j&&j.completedAt;process.exit(typeof c==="string"&&Number.isFinite(Date.parse(c))?1:0)})'
}

board_lane() {
  local day="$UTC_DAY" body rc running err="$STATE/board-gh.err"
  local stamp="$STATE/board-dispatched-$day"
  if [ -f "$stamp" ]; then
    log "board: already started once for $day ($(cat "$stamp")): nothing more"
    return 0
  fi
  net_wait || return 1
  body="$("$GH" api -H "Accept: application/vnd.github.raw" "repos/$BOARD_REPO/contents/board/$day.json?ref=main" 2>"$err")"
  rc=$?
  if [ $rc -ne 0 ]; then
    if grep -q "HTTP 404" "$err"; then
      body=""
      log "board: board/$day.json is not on main yet"
    else
      alert "could not read board/$day.json on $BOARD_REPO main ($(head -c 200 "$err" | tr '\n' ' ')); nothing started"
      return 1
    fi
  fi
  if [ -n "$body" ]; then
    board_completed "$body"
    rc=$?
    if [ $rc -eq 1 ]; then
      log "board: $day has completedAt on main: nothing to do"
      return 0
    elif [ $rc -ne 0 ]; then
      alert "board/$day.json on main is not JSON; nothing started"
      return 1
    fi
    log "board: board/$day.json on main has no completedAt (a run stopped early, or it is still running)"
  fi
  running="$("$GH" run list -R "$BOARD_REPO" --workflow board.yml --limit 20 --json status --jq '[.[] | select(.status != "completed")] | length' 2>"$err")" || {
    alert "could not list board runs ($(head -c 200 "$err" | tr '\n' ' ')); nothing started"
    return 1
  }
  if ! [ "$running" -ge 0 ] 2>/dev/null; then
    alert "unexpected run count '$running'; nothing started"
    return 1
  fi
  if [ "$running" -gt 0 ]; then
    log "board: $running board run(s) queued or running: nothing to do"
    return 0
  fi
  if [ "$DRY" = 1 ]; then
    log "dry run: would run gh workflow run board.yml -R $BOARD_REPO --ref main -f mode=daily"
    return 0
  fi
  run "gh workflow run board.yml (mode=daily)" "$GH" workflow run board.yml -R "$BOARD_REPO" --ref main -f mode=daily || {
    alert "gh workflow run board.yml failed; not retried"
    return 1
  }
  /bin/date -u +%Y-%m-%dT%H:%M:%SZ >"$stamp"
  notice "$day had no completedAt on main and no board run in progress; started board.yml (mode=daily) once"
}

main "$@"; exit $?
