#!/bin/bash
# One-step release: wait for CI, squash-merge, build + deliver to the iPad, print a timing report.
#   tools/release.sh [PR-number|git ref] [--dry-run]
# PR number: waits for CI (re-runs macOS jobs lost to runner capacity, max 3x), merges (squash), then delivers origin/main.
# git ref / nothing: delivers that ref as is (no CI wait or merge). Log: ~/.mathsmaster-release-times.log (override RELEASE_LOG).
# Uses tools/deliver-ipad.sh, which never touches iCloudDrive/MathsMaster or My App.swiftpm. See docs/RELEASING.md.
set -euo pipefail
export PATH="$HOME/.local/bin:$PATH"
cd "$(cd "$(dirname "$0")/.." && pwd)"
LOG=${RELEASE_LOG:-$HOME/.mathsmaster-release-times.log}
GH=(env -u GH_TOKEN -u GITHUB_TOKEN gh)   # the owner's gh login
DRY=0; TARGET=""
for a in "$@"; do case "$a" in
  --dry-run) DRY=1 ;; -h|--help) sed -n 2,5p "$0"; exit 0 ;; -*) echo "unknown option $a" >&2; exit 2 ;; *) TARGET=$a ;;
esac; done
die() { echo "ERROR: $*" >&2; exit 1; }
run() { if [ "$DRY" = 1 ]; then echo "[dry-run] $*"; else "$@"; fi; }
T0=$SECONDS; T_CI=0; T_MERGE=0; T_BUILD=0; T_DELIVER=0
REF=HEAD
if [[ $TARGET =~ ^[0-9]+$ ]]; then
  PR=$TARGET
  STATE=$("${GH[@]}" pr view "$PR" --json state -q .state) || die "cannot read PR $PR"
  [ "$STATE" != CLOSED ] || die "PR $PR is closed, not merged"
  if [ "$STATE" = OPEN ]; then
    # ---- 1. CI ----
    t=$SECONDS
    if [ "$DRY" = 1 ]; then echo "[dry-run] would wait for CI on PR $PR (re-run capacity failures up to 3x), refuse if red"
    else
      for try in 0 1 2 3; do
        "${GH[@]}" pr checks "$PR" --watch --interval 20 >/dev/null 2>&1 && break
        # failed: find failed runs; only capacity failures may be re-run
        mapfile -t RUNS < <("${GH[@]}" pr checks "$PR" --json state,link -q '.[]|select(.state=="FAILURE")|.link' | grep -oE 'runs/[0-9]+' | cut -d/ -f2 | sort -u)
        [ "${#RUNS[@]}" -gt 0 ] || die "CI is red on PR $PR (no failed run found); refusing to merge"
        [ "$try" -lt 3 ] || die "CI still failing after 3 re-runs; refusing to merge"
        for r in "${RUNS[@]}"; do
          "${GH[@]}" run view "$r" --log-failed 2>&1 | grep -qiE 'not acquired|runner.*(lost|shut ?down)|no runner|capacity' \
            || die "CI is red on PR $PR (real failure in run $r); refusing to merge"
        done
        echo "Runner capacity failure; re-run $((try+1))/3"
        for r in "${RUNS[@]}"; do "${GH[@]}" run rerun "$r" --failed; done
        sleep 20
      done
      "${GH[@]}" pr checks "$PR" >/dev/null || die "CI not green on PR $PR"
    fi
    T_CI=$((SECONDS-t))
    # ---- 2. merge ----
    t=$SECONDS
    run "${GH[@]}" pr merge "$PR" --squash
    T_MERGE=$((SECONDS-t))
  else echo "PR $PR already merged; skipping CI and merge."; fi
  run git fetch -q origin main
  REF=origin/main
elif [ -n "$TARGET" ]; then REF=$TARGET; fi

# ---- 3+4. build and deliver (stage times split at deliver-ipad.sh's "Verified:" line) ----
t=$SECONDS; TBF=$(mktemp); trap 'rm -f "$TBF"' EXIT
DARGS=("$REF"); [ "$DRY" = 1 ] && DARGS+=(--dry-run)
tools/deliver-ipad.sh "${DARGS[@]}" 2>&1 | while IFS= read -r line; do
  echo "$line"; if [[ $line == Verified:* ]]; then echo "$SECONDS" > "$TBF"; fi
done   # pipefail: a failed delivery aborts here, nothing is logged
tb=$(cat "$TBF"); [ -n "$tb" ] || die "no build stage seen in deliver-ipad.sh output"
T_BUILD=$((tb-t)); T_DELIVER=$((SECONDS-tb))
TOTAL=$((SECONDS-T0))
VER=$(python3 -I -c 'import json;print(json.load(open("ipad-releases.json"))["releases"][-1]["version"])' 2>/dev/null || echo "?")
[ "$DRY" = 1 ] && VER="(dry-run)"
LINE="$VER $(date -u +%F) ci=${T_CI}s merge=${T_MERGE}s build=${T_BUILD}s deliver=${T_DELIVER}s total=${TOTAL}s"
echo; echo "Timing report: CI wait ${T_CI}s | merge ${T_MERGE}s | build ${T_BUILD}s | deliver ${T_DELIVER}s | total ${TOTAL}s"
if [ "$DRY" = 1 ]; then echo "[dry-run] would append to $LOG: $LINE"; else echo "$LINE" >> "$LOG"; echo "Appended to $LOG: $LINE"; fi
