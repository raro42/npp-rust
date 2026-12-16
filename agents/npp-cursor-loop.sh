#!/usr/bin/env bash
# npp-rust agent loop — CI → logs → quality → flush → pickup → code → test → handoff → overnight research.
# Run from repo root:
#   ./agents/npp-cursor-loop.sh once
#   ./agents/npp-cursor-loop.sh loop
#
# Env:
#   NPP_GH_REPO=raro42/npp-rust
#   AGENT_LOOP_SLEEP_MINUTES=15
#   AGENT_LOOP_BUSY_SLEEP_SECONDS=15
#   AGENT_USE_CURSOR=1|0
#   AGENT_CI_WATCH_FORCE=1
#   AGENT_QUALITY_FORCE=1
#   AGENT_GIT_FLUSH_FORCE=1
#   AGENT_AUTORESEARCH=1|0
#   AGENT_AUTORESEARCH_FORCE=1
#   AGENT_AUTORESEARCH_INTERVAL_SECONDS=1200

set -euo pipefail

SCRIPTDIR="$(cd "$(dirname "$0")" && pwd)"
REPO_ROOT="$(cd "${SCRIPTDIR}/.." && pwd)"
TASKDIR="${SCRIPTDIR}/tasks"
DONEDIR="${TASKDIR}/done"
STATEDIR="${SCRIPTDIR}/state"
GH_REPO="${NPP_GH_REPO:-raro42/npp-rust}"
sleepminutes="${AGENT_LOOP_SLEEP_MINUTES:-15}"
sleepseconds=$((sleepminutes * 60))
busy_sleep_seconds="${AGENT_LOOP_BUSY_SLEEP_SECONDS:-15}"
autoresearch_interval="${AGENT_AUTORESEARCH_INTERVAL_SECONDS:-1200}"
# Cursor-agent spawn lock (one coder/tester at a time).
CURSOR_LOCK="${STATEDIR}/cursor.pid"
# Single-instance loop lock (PID file). Prevents duplicate `loop` processes.
LOOP_LOCK="${STATEDIR}/loop.pid"

export PATH="${HOME}/.local/bin:/usr/local/bin:${PATH}"
cd "$REPO_ROOT"

if [[ -z "${AGENT_USE_CURSOR+x}" ]]; then
  if command -v cursor-agent >/dev/null 2>&1; then
    AGENT_USE_CURSOR=1
  else
    AGENT_USE_CURSOR=0
  fi
fi

ensure_gh_auth_env() {
  command -v gh >/dev/null 2>&1 || return 0
  if [[ -z "${GITHUB_TOKEN:-}${GH_TOKEN:-}" ]]; then
    return 0
  fi
  if gh api user -q .login >/dev/null 2>&1; then
    return 0
  fi
  echo "----- gh: invalid env token — unsetting so keyring can work" >&2
  unset GITHUB_TOKEN GH_TOKEN
}
ensure_gh_auth_env

mkdir -p "$TASKDIR" "$DONEDIR" "${SCRIPTDIR}/001-issue-reviewer" "$STATEDIR" \
  "${SCRIPTDIR}/workspace" "${SCRIPTDIR}/006-log-monitor" "${SCRIPTDIR}/007-quality"

tick() {
  echo "AGENT_LOOP_TICK {\"at\":\"$(date -u +%Y-%m-%dT%H:%M:%SZ)\",\"msg\":\"$*\"}"
}

pid_is_alive() {
  local pid="$1"
  [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null
}

pid_is_our_loop() {
  local pid="$1"
  local cmd
  cmd="$(ps -p "$pid" -o command= 2>/dev/null || true)"
  [[ "$cmd" == *npp-cursor-loop.sh* ]]
}

# True if another loop holds LOOP_LOCK with a live matching process.
loop_lock_held() {
  local old
  [[ -f "$LOOP_LOCK" ]] || return 1
  old="$(tr -d ' \n' <"$LOOP_LOCK" 2>/dev/null || true)"
  if pid_is_alive "$old" && pid_is_our_loop "$old"; then
    echo "$old"
    return 0
  fi
  return 1
}

release_loop_lock() {
  local old
  [[ -f "$LOOP_LOCK" ]] || return 0
  old="$(tr -d ' \n' <"$LOOP_LOCK" 2>/dev/null || true)"
  if [[ "$old" == "$$" ]]; then
    rm -f "$LOOP_LOCK"
  fi
}

acquire_loop_lock() {
  local old
  mkdir -p "$STATEDIR"
  if old="$(loop_lock_held)"; then
    echo "----- loop lock held by pid $old — refuse duplicate loop" >&2
    echo "----- already running. Log: /tmp/npp-agent-loop.log" >&2
    echo "----- force restart: AGENT_LOOP_FORCE_RESTART=1 ./agents/start-unattended.command" >&2
    return 1
  fi
  # Stale lock (dead pid or wrong process).
  rm -f "$LOOP_LOCK"
  # Atomic create: fail if another starter won the race.
  if ! (set -o noclobber; echo "$$" >"$LOOP_LOCK") 2>/dev/null; then
    old="$(tr -d ' \n' <"$LOOP_LOCK" 2>/dev/null || true)"
    if pid_is_alive "$old" && pid_is_our_loop "$old"; then
      echo "----- loop lock race lost to pid $old — refuse duplicate" >&2
      return 1
    fi
    echo "$$" >"$LOOP_LOCK"
  fi
  # Re-check we still own it.
  old="$(tr -d ' \n' <"$LOOP_LOCK" 2>/dev/null || true)"
  if [[ "$old" != "$$" ]]; then
    echo "----- loop lock stolen by pid $old — exit" >&2
    return 1
  fi
  echo "----- loop lock acquired pid $$ ($LOOP_LOCK)"
  return 0
}

acquire_cursor_lock() {
  local old
  if [[ -f "$CURSOR_LOCK" ]]; then
    old="$(tr -d ' \n' <"$CURSOR_LOCK" 2>/dev/null || true)"
    if pid_is_alive "$old"; then
      echo "----- cursor lock held by pid $old — skip cursor spawn"
      return 1
    fi
  fi
  echo $$ >"$CURSOR_LOCK"
  return 0
}

release_cursor_lock() {
  local old
  [[ -f "$CURSOR_LOCK" ]] || return 0
  old="$(tr -d ' \n' <"$CURSOR_LOCK" 2>/dev/null || true)"
  # Lock stores the loop pid while cursor-agent runs under it.
  if [[ "$old" == "$$" ]]; then
    rm -f "$CURSOR_LOCK"
  fi
}

# Back-compat names used below.
acquire_agent_lock() { acquire_cursor_lock; }
release_agent_lock() { release_cursor_lock; }

run_cursor() {
  local role="$1"
  local prompt="$2"
  if [[ "${AGENT_USE_CURSOR}" != "1" ]] || ! command -v cursor-agent >/dev/null 2>&1; then
    echo "----- ${role}: cursor-agent off (AGENT_USE_CURSOR=${AGENT_USE_CURSOR})"
    return 0
  fi
  if ! acquire_agent_lock; then
    return 0
  fi
  echo "----- ${role}: starting cursor-agent (model=${AGENT_CURSOR_MODEL:-auto})"
  cursor-agent --model "${AGENT_CURSOR_MODEL:-auto}" -p --force --trust --workspace "$REPO_ROOT" "$prompt" || {
    echo "----- ${role}: cursor-agent exited $?" >&2
  }
  release_agent_lock
  return 0
}

sync_main() {
  if [[ "${AGENT_GIT_SYNC:-1}" != "1" ]]; then
    echo "----- git sync skipped (AGENT_GIT_SYNC=${AGENT_GIT_SYNC:-})"
    return 0
  fi
  if git rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    if [[ -n "$(git status --porcelain 2>/dev/null || true)" ]]; then
      echo "----- git sync skipped (dirty tree; refuse autostash)"
      return 0
    fi
    git fetch origin 2>/dev/null || true
    if git show-ref --verify --quiet refs/heads/main; then
      git checkout main 2>/dev/null || true
      git pull --rebase --autostash origin main 2>/dev/null || true
    fi
  fi
}

github_issue_is_open() {
  local n="$1"
  local state
  state="$(gh issue view "$n" --repo "$GH_REPO" --json state -q .state 2>/dev/null || true)"
  [[ "$state" == "OPEN" ]]
}

closed_issue_cache="${STATEDIR}/github-closed-issues.txt"

issue_cached_closed() {
  local n="$1"
  [[ -f "$closed_issue_cache" ]] && grep -qx "$n" "$closed_issue_cache"
}

remember_issue_closed() {
  local n="$1"
  mkdir -p "$STATEDIR"
  if ! issue_cached_closed "$n"; then
    echo "$n" >>"$closed_issue_cache"
  fi
}

# True when a DONE file still needs 004: not deferred, and either no
# Handoff: complete, or a numbered GitHub issue is still open.
done_awaiting_handoff() {
  local f="$1"
  local base n
  python3 "${REPO_ROOT}/scripts/handoff_gate.py" pending "$f" || return 1
  base="$(basename "$f")"
  n="$(issue_num_from_task "$base")"
  if [[ "$n" =~ ^[0-9]+$ ]]; then
    if issue_cached_closed "$n"; then
      return 1
    fi
    if github_issue_is_open "$n"; then
      return 0
    fi
    remember_issue_closed "$n"
    return 1
  fi
  return 0
}

close_github_issue_for_task() {
  local n="$1"
  local task_base="$2"
  echo "----- 004: closing GitHub issue #${n}"
  gh label create "agent:done" --repo "$GH_REPO" --color "5319E7" --description "agent:done" >/dev/null 2>&1 || true
  gh issue edit "$n" --repo "$GH_REPO" --add-label "agent:done" 2>/dev/null || true
  gh issue edit "$n" --repo "$GH_REPO" --remove-label "agent:wip" 2>/dev/null || true
  gh issue edit "$n" --repo "$GH_REPO" --remove-label "agent:planned" 2>/dev/null || true
  ./scripts/gh-safe.sh issue comment "$n" --body "Agent 004: handoff complete (\`${task_base}\`). Closing." 2>/dev/null || true
  gh issue close "$n" --repo "$GH_REPO" --reason completed
}

queue_has_live_work() {
  compgen -G "${TASKDIR}/FEAT-*.md" >/dev/null && return 0
  compgen -G "${TASKDIR}/WIP-*.md" >/dev/null && return 0
  compgen -G "${TASKDIR}/TEST-*.md" >/dev/null && return 0
  local f
  for f in $(ls -1 "$DONEDIR"/DONE-*.md 2>/dev/null || true); do
    if done_awaiting_handoff "$f"; then
      return 0
    fi
  done
  return 1
}

overnight_window() {
  local h
  h="$(date +%H)"
  h=$((10#$h))
  [[ "$h" -ge 20 || "$h" -lt 6 ]]
}

cycle_sleep_seconds() {
  if queue_has_live_work; then
    echo "$busy_sleep_seconds"
  else
    echo "$sleepseconds"
  fi
}

issue_num_from_task() {
  local base="$1"
  echo "$base" | sed -E 's/^(FEAT|WIP|TEST|DONE)-([0-9]+)-.*/\2/'
}

stamp_day_file() {
  local name="$1"
  echo "$(date -u +%Y-%m-%d)" >"${STATEDIR}/${name}"
}

stamp_is_today() {
  local name="$1"
  local f="${STATEDIR}/${name}"
  [[ -f "$f" ]] && [[ "$(cat "$f" 2>/dev/null | head -c 10)" == "$(date -u +%Y-%m-%d)" ]]
}

stamp_week_file() {
  local name="$1"
  echo "$(date -u +%Y-W%V)" >"${STATEDIR}/${name}"
}

stamp_is_this_week() {
  local name="$1"
  local f="${STATEDIR}/${name}"
  [[ -f "$f" ]] && [[ "$(cat "$f" 2>/dev/null)" == "$(date -u +%Y-W%V)" ]]
}

step_005_ci_watch() {
  echo "===== 005 CI watch ($(date -u +%Y-%m-%dT%H:%M:%SZ)) repo=$GH_REPO"
  local rc=0
  set +e
  if [[ "${AGENT_CI_WATCH_FORCE:-0}" == "1" ]]; then
    python3 "${REPO_ROOT}/scripts/ci-watch.py" --force
  else
    python3 "${REPO_ROOT}/scripts/ci-watch.py"
  fi
  rc=$?
  set -e
  if [[ "$rc" -eq 2 ]]; then
    echo "----- 005: queued CI fix FEAT"
    run_cursor "005" \
      "Follow agents/005-ci-watcher.md and agents/002-coder.md. Read agents/workspace/lessons.md and agents/workspace/ci-status.md. Fix GitHub CI using ./scripts/ci-local.sh. Commit and push origin/main. Optionally: gh workflow run ci.yml --ref main. Rename WIP to TEST when ready. Obey privacy rules."
  elif [[ "$rc" -eq 0 ]]; then
    echo "----- 005: CI watch OK (see agents/workspace/ci-status.md)"
  else
    echo "----- 005: CI red but task exists (or gh error); see agents/workspace/ci-status.md"
  fi
  return 0
}

step_006_log_monitor() {
  echo "===== 006 log monitor ($(date -u +%Y-%m-%dT%H:%M:%SZ))"
  local rc=0
  set +e
  python3 "${REPO_ROOT}/scripts/scan_panic_log.py" --write-finding
  rc=$?
  set -e
  if [[ "$rc" -eq 2 ]]; then
    echo "----- 006: queued panic FEAT"
    run_cursor "006" \
      "Follow agents/006-log-monitor/PROMPT.md and agents/002-coder.md. A FEAT-log-*-panic.md was created. Investigate without putting home paths in commits. Run ./scripts/ci-local.sh before push."
  elif [[ "$rc" -eq 0 ]]; then
    echo "----- 006: no new panic signatures (or no log)"
  else
    echo "----- 006: new signatures seen (no write) or scan soft-fail"
  fi
  return 0
}

step_007_quality() {
  echo "===== 007 quality ($(date -u +%Y-%m-%dT%H:%M:%SZ))"
  if [[ "${AGENT_QUALITY_FORCE:-0}" != "1" ]] && stamp_is_this_week "quality.stamp"; then
    echo "----- 007: already ran this UTC week"
    return 0
  fi
  local rc=0
  set +e
  python3 "${REPO_ROOT}/scripts/scan_repo_quality.py"
  rc=$?
  set -e
  stamp_week_file "quality.stamp"
  if [[ "$rc" -ne 0 ]]; then
    echo "----- 007: quality fails — spawn fixer"
    run_cursor "007" \
      "Follow agents/007-quality/PROMPT.md. Run python3 scripts/scan_repo_quality.py, fix fails, commit and push origin/main. Read agents/workspace/lessons.md. Obey privacy rules."
  else
    echo "----- 007: quality OK"
  fi
  return 0
}

step_008_git_flush() {
  echo "===== 008 git flush ($(date -u +%Y-%m-%dT%H:%M:%SZ))"
  if [[ "${AGENT_GIT_FLUSH:-1}" != "1" ]]; then
    echo "----- 008: disabled (AGENT_GIT_FLUSH=${AGENT_GIT_FLUSH:-})"
    return 0
  fi
  if [[ "${AGENT_GIT_FLUSH_FORCE:-0}" != "1" ]] && stamp_is_today "git-flush.stamp"; then
    echo "----- 008: already flushed today"
    return 0
  fi
  set +e
  python3 "${REPO_ROOT}/scripts/git_flush.py"
  set -e
  stamp_day_file "git-flush.stamp"
  return 0
}

step_001_issues() {
  echo "===== 001 issue pickup ($(date -u +%Y-%m-%dT%H:%M:%SZ)) repo=$GH_REPO"
  NPP_GH_REPO="$GH_REPO" python3 "${SCRIPTDIR}/issue_checker.py"
}

step_002_coder() {
  local feat wip task base issue_n
  # When idle, promote the lowest-numbered queued FEAT (P0 before P1 by issue #).
  if ! compgen -G "${TASKDIR}/FEAT-*.md" >/dev/null && ! compgen -G "${TASKDIR}/WIP-*.md" >/dev/null; then
    local q
    q="$(ls -1 "$TASKDIR"/queued/FEAT-*.md 2>/dev/null | sort -t- -k2,2n | head -n 1 || true)"
    if [[ -n "$q" ]]; then
      mv "$q" "$TASKDIR/$(basename "$q")"
      echo "----- 002: promoted from queued $(basename "$q")"
    fi
  fi
  # Lowest issue number wins (FEAT-9 before FEAT-10). BSD/GNU sort -k2 can mis-order.
  pick_lowest() {
    local kind="$1"
    ls -1 "$TASKDIR"/${kind}-*.md 2>/dev/null | while read -r f; do
      local base n
      base="$(basename "$f")"
      n="$(echo "$base" | sed -E "s/^${kind}-([0-9]+)-.*/\1/")"
      [[ "$n" =~ ^[0-9]+$ ]] || continue
      printf '%s %s\n' "$n" "$f"
    done | sort -n | head -n 1 | awk '{print $2}'
  }
  feat="$(pick_lowest FEAT || true)"
  wip="$(pick_lowest WIP || true)"
  if [[ -n "$feat" && -n "$wip" ]]; then
    local fn wn
    fn="$(basename "$feat" | sed -E 's/^FEAT-([0-9]+)-.*/\1/')"
    wn="$(basename "$wip" | sed -E 's/^WIP-([0-9]+)-.*/\1/')"
    if [[ "$wn" -lt "$fn" ]]; then
      task="$wip"
    else
      task="$feat"
    fi
  else
    task="${feat:-$wip}"
  fi
  if [[ -z "$task" ]]; then
    echo "----- 002: no FEAT or WIP tasks"
    return 0
  fi

  base="$(basename "$task")"
  if [[ "$base" == FEAT-* ]]; then
    local wip_name="${base/FEAT-/WIP-}"
    mv "$task" "$TASKDIR/$wip_name"
    task="$TASKDIR/$wip_name"
    base="$wip_name"
    echo "----- 002: promoted to $(basename "$task")"
  fi
  issue_n="$(issue_num_from_task "$base")"
  if [[ -n "$issue_n" ]] && [[ "$issue_n" =~ ^[0-9]+$ ]]; then
    echo "----- 002: GitHub issue #${issue_n} → agent:wip"
    gh issue edit "$issue_n" --repo "$GH_REPO" --add-label "agent:wip" 2>/dev/null || true
    gh issue edit "$issue_n" --repo "$GH_REPO" --remove-label "agent:planned" 2>/dev/null || true
    ./scripts/gh-safe.sh issue comment "$issue_n" --body "Agent 002: coding (\`$(basename "$task")\`). Will hand to tester as TEST- when the batch is ready." 2>/dev/null || true
  fi

  echo "----- 002: pending $(basename "$task")"
  run_cursor "002" \
    "Follow agents/002-coder.md. Read agents/workspace/lessons.md and agents/workspace/todo.md first. Implement the oldest FEAT or WIP under agents/tasks/ (lowest issue number). Before push run ./scripts/ci-local.sh (fmt+clippy+test). Commit and push origin/main. Rename WIP- to TEST- when ready. Do not close the issue. Obey privacy rules."
}

step_003_tester() {
  local task base issue_n
  task="$(ls -1 "$TASKDIR"/TEST-*.md 2>/dev/null | head -n 1 || true)"
  if [[ -z "$task" ]]; then
    echo "----- 003: no TEST tasks"
    return 0
  fi
  base="$(basename "$task")"
  issue_n="$(issue_num_from_task "$base")"
  echo "----- 003: testing $(basename "$task")"
  if [[ -n "$issue_n" ]] && [[ "$issue_n" =~ ^[0-9]+$ ]]; then
    ./scripts/gh-safe.sh issue comment "$issue_n" --body "Agent 003: testing (\`$(basename "$task")\`)." 2>/dev/null || true
  fi
  run_cursor "003" \
    "Follow agents/003-tester.md. Read agents/workspace/lessons.md. Test the oldest TEST- task. Prefer ./scripts/ci-local.sh. On pass: DONE under agents/tasks/done/. On fail: back to WIP- with notes. Do not close the issue. Obey privacy rules."
}

step_009_autoresearch() {
  echo "===== 009 autoresearch ($(date -u +%Y-%m-%dT%H:%M:%SZ))"
  if [[ "${AGENT_AUTORESEARCH:-1}" != "1" ]]; then
    echo "----- 009: disabled (AGENT_AUTORESEARCH=${AGENT_AUTORESEARCH:-})"
    return 0
  fi
  if [[ "${AGENT_AUTORESEARCH_FORCE:-0}" != "1" ]] && ! overnight_window; then
    echo "----- 009: skip (daytime; overnight is 20:00-06:00 local)"
    return 0
  fi
  if queue_has_live_work; then
    echo "----- 009: skip (live FEAT/WIP/TEST/handoff in queue)"
    return 0
  fi
  local last now
  last="$(cat "${STATEDIR}/autoresearch.last" 2>/dev/null || echo 0)"
  now="$(date +%s)"
  if [[ "${AGENT_AUTORESEARCH_FORCE:-0}" != "1" ]] && [[ "$((now - last))" -lt "$autoresearch_interval" ]]; then
    echo "----- 009: skip (interval ${autoresearch_interval}s; last ${last})"
    return 0
  fi
  echo "$now" >"${STATEDIR}/autoresearch.last"
  export NPP_AUTORESEARCH_ALLOW_RESET=1
  echo "----- 009: spawn cursor-agent"
  run_cursor "009" \
    "Follow agents/009-autoresearch.md and docs/autoresearch/program.md. Read agents/workspace/lessons.md and docs/autoresearch/standing_backlog.md. One keep-or-discard experiment. Run python3 scripts/autoresearch_ratchet.py verify. On fail discard with NPP_AUTORESEARCH_ALLOW_RESET=1. On pass run ./scripts/ci-local.sh then commit and push origin/main. Obey privacy rules. Do not ask the operator."
  unset NPP_AUTORESEARCH_ALLOW_RESET
  return 0
}

step_004_handoff() {
  local task base issue_n already_complete
  task=""
  local f
  for f in $(ls -1 "$DONEDIR"/DONE-*.md 2>/dev/null || true); do
    if done_awaiting_handoff "$f"; then
      task="$f"
      break
    fi
  done
  if [[ -z "$task" ]]; then
    echo "----- 004: no DONE tasks awaiting handoff"
    return 0
  fi
  base="$(basename "$task")"
  issue_n="$(issue_num_from_task "$base")"
  already_complete=0
  grep -qE '^[[:space:]]*-?[[:space:]]*Handoff:[[:space:]]*complete' "$task" && already_complete=1
  echo "----- 004: handoff ${base}"
  # Cursor-agent may write Handoff: complete without closing GitHub.
  # If it already claimed complete, only close the issue (do not re-run 004).
  if [[ "$already_complete" -ne 1 ]]; then
    if [[ -n "$issue_n" ]] && [[ "$issue_n" =~ ^[0-9]+$ ]]; then
      ./scripts/gh-safe.sh issue comment "$issue_n" --body "Agent 004: handoff review + changelog (\`${base}\`)." 2>/dev/null || true
    fi
    run_cursor "004" \
      "Follow agents/004-handoff.md. Review oldest DONE awaiting handoff. Update docs/changelog.md, commit push origin/main. Do not write Handoff: complete until GitHub is closed. If the goal is only partial, write Handoff: deferred. Obey privacy rules."
  else
    echo "----- 004: task already marked complete; closing GitHub if still open"
  fi
  if grep -qE '^[[:space:]]*-?[[:space:]]*Handoff:[[:space:]]*deferred' "$task" 2>/dev/null; then
    echo "----- 004: deferred; leaving issue open"
    return 0
  fi
  if [[ -n "$issue_n" ]] && [[ "$issue_n" =~ ^[0-9]+$ ]]; then
    if github_issue_is_open "$issue_n"; then
      if ! close_github_issue_for_task "$issue_n" "$base"; then
        echo "----- 004: close failed for #${issue_n}; will retry" >&2
        return 0
      fi
    fi
    remember_issue_closed "$issue_n"
  fi
  python3 "${REPO_ROOT}/scripts/handoff_gate.py" stamp-closed "$task"
}

run_once() {
  tick "cycle_start"
  echo "===== cycle start ($(date -u +%Y-%m-%dT%H:%M:%SZ))"
  sync_main
  step_005_ci_watch
  step_006_log_monitor
  step_007_quality
  step_008_git_flush
  step_001_issues
  # Code before handoff so stale DONE files cannot block FEAT/WIP work.
  step_002_coder
  step_003_tester
  step_004_handoff
  step_003_tester
  step_004_handoff
  step_009_autoresearch
  # If a release build left target/release behind (ci-local), reclaim disk.
  if [[ -d "${REPO_ROOT}/target/release" ]]; then
    local hk="${HOME}/backoffice/scripts/rust_target_housekeep.py"
    if [[ -f "$hk" ]]; then
      echo "----- rust target housekeep (post-release)"
      python3 "$hk" --only npp --only-if-release || true
    fi
  fi
  echo "===== cycle done ($(date -u +%Y-%m-%dT%H:%M:%SZ))"
  tick "cycle_done"
}

cmd="${1:-once}"
case "$cmd" in
  once) run_once ;;
  loop)
    if ! acquire_loop_lock; then
      exit 1
    fi
    trap 'release_loop_lock' EXIT INT TERM
    echo "===== npp loop start AGENT_USE_CURSOR=${AGENT_USE_CURSOR} idle_sleep=${sleepminutes}m busy_sleep=${busy_sleep_seconds}s pid=$$"
    while true; do
      run_once || true
      wait_s="$(cycle_sleep_seconds)"
      echo "AGENT_LOOP_SLEEP {\"seconds\":${wait_s}}"
      echo "----- sleep ${wait_s}s"
      sleep "$wait_s"
    done
    ;;
  status)
    if old="$(loop_lock_held)"; then
      echo "loop running pid=$old lock=$LOOP_LOCK"
      exit 0
    fi
    echo "loop not running"
    exit 1
    ;;
  001) sync_main; step_001_issues ;;
  002) sync_main; step_002_coder ;;
  003) sync_main; step_003_tester ;;
  004) sync_main; step_004_handoff ;;
  005) sync_main; step_005_ci_watch ;;
  006) sync_main; step_006_log_monitor ;;
  007) sync_main; step_007_quality ;;
  008) sync_main; AGENT_GIT_FLUSH_FORCE=1 step_008_git_flush ;;
  009) sync_main; AGENT_AUTORESEARCH_FORCE=1 step_009_autoresearch ;;
  *)
    echo "usage: $0 [once|loop|status|001|002|003|004|005|006|007|008|009]" >&2
    exit 2
    ;;
esac
