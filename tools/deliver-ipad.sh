#!/bin/bash
# Deliver one release of the app to the iPad as a NEW Swift Playgrounds project name.
#   tools/deliver-ipad.sh [<git ref>] [--no-icloud] [--no-push] [--dry-run]
# Needs a clean working tree (ipad-releases.json is a local, untracked counter file). See docs/RELEASING.md.
# Env overrides: ICLOUD_PLAYGROUNDS, BACKUP_OLD, STAGE_DIR, IPAD_REPO, KEEP_ICLOUD (2), KEEP_REPO (3).
set -euo pipefail

export PATH="$HOME/.local/bin:$PATH"
ROOT=$(cd "$(dirname "$0")/.." && pwd)
cd "$ROOT"

ICLOUD_PLAYGROUNDS=${ICLOUD_PLAYGROUNDS:-/mnt/c/Users/bekah/iCloudDrive/Playgrounds}
BACKUP_OLD=${BACKUP_OLD:-$HOME/maths-master-icloud-backup-2026-11-24/Playgrounds/old-versions}
STAGE_DIR=${STAGE_DIR:-/mnt/c/Users/bekah/.mm-ipad-stage}   # same drive as iCloud Drive, so the final mv is a rename
IPAD_REPO=${IPAD_REPO:-DarkInTheNight/MathsMaster-ipad}
KEEP_ICLOUD=${KEEP_ICLOUD:-2}
KEEP_REPO=${KEEP_REPO:-3}
BASE_ID=com.darkinthenight.mathsmaster
RELEASES=ipad-releases.json

REF=HEAD; DO_ICLOUD=1; DO_PUSH=1; DRY=0
for a in "$@"; do
  case "$a" in
    --no-icloud) DO_ICLOUD=0 ;;
    --no-push) DO_PUSH=0 ;;
    --dry-run) DRY=1; DO_ICLOUD=0; DO_PUSH=0 ;;
    -h|--help) sed -n 2,5p "$0"; exit 0 ;;
    -*) echo "unknown option $a" >&2; exit 2 ;;
    *) REF=$a ;;
  esac
done
die() { echo "ERROR: $*" >&2; exit 1; }

SHA=$(git rev-parse --verify "$REF^{commit}") || die "bad ref $REF"
[ -z "$(git status --porcelain --untracked-files=normal -- . ":!$RELEASES")" ] || die "working tree is not clean"

# ---- 1. next version number --------------------------------------------------------------
[ -f "$RELEASES" ] || echo '{"counter": 0, "releases": []}' > "$RELEASES"
COUNTER=$(python3 -I -c 'import json,sys;print(json.load(open(sys.argv[1]))["counter"])' "$RELEASES")
MAXSEEN=$COUNTER
# Never reuse a number that already exists anywhere (counter file not committed, etc.)
for d in "$ICLOUD_PLAYGROUNDS" "$BACKUP_OLD"; do
  for p in "$d"/MathsMaster-v0.*.swiftpm; do
    [ -e "$p" ] || continue
    n=${p##*MathsMaster-v0.}; n=${n%%.swiftpm*}; [[ $n =~ ^[0-9]+$ ]] && [ "$n" -gt "$MAXSEEN" ] && MAXSEEN=$n
  done
done
N=$((MAXSEEN + 1))
VERSION="0.$N"
NAME="MathsMaster-v$VERSION"            # project folder (without .swiftpm)
APPNAME="MathsMaster v$VERSION"         # display name (product name)
PKGNAME="MathsMaster-v0-$N"
BUNDLE="$BASE_ID.v0-$N"                 # '-' not '_': bundle IDs allow only letters, digits, '-' and '.'
echo "Releasing $NAME from ${SHA:0:9} (bundle $BUNDLE)"

# ---- 2. build the project from the ref and rewrite its identity ---------------------------
WORK=$(mktemp -d); trap 'rm -rf "$WORK"' EXIT
mkdir "$WORK/orig" "$WORK/new"
SRC=$(git ls-tree --name-only "$SHA" | grep '\.swiftpm$' || true)
[ "$(echo "$SRC" | grep -c .)" = 1 ] || die "expected exactly one *.swiftpm folder in $REF, found: ${SRC:-none}"
git archive "$SHA" "$SRC" | tar -x -C "$WORK/orig"
git archive "$SHA" "$SRC" | tar -x -C "$WORK/new"
mv "$WORK/new/$SRC" "$WORK/new/$NAME.swiftpm"; mv "$WORK/orig/$SRC" "$WORK/orig/$NAME.swiftpm"
python3 -I - "$WORK/new/$NAME.swiftpm/Package.swift" "$PKGNAME" "$APPNAME" "$BUNDLE" "$VERSION" "$N" <<'PY'
import re, sys
path, pkg, app, bundle, ver, build = sys.argv[1:]
s = open(path).read()
def sub(pattern, repl):
    global s
    s, n = re.subn(pattern, repl, s, flags=re.M)
    if n != 1: sys.exit(f"Package.swift: pattern {pattern!r} matched {n} times, expected 1")
sub(r'^(let package = Package\(\n    name: )"[^"]*"', rf'\1"{pkg}"')
sub(r'^(\s+name: )"[^"]*"(,\n\s+targets: \["AppModule"\])', rf'\1"{app}"\2')
sub(r'(bundleIdentifier: )"[^"]*"', rf'\1"{bundle}"')
sub(r'(displayVersion: )"[^"]*"', rf'\1"{ver}"')
sub(r'(bundleVersion: )"[^"]*"', rf'\1"{build}"')
open(path, "w").write(s)
PY

# ---- 3. verify against git ----------------------------------------------------------------
NEW="$WORK/new/$NAME.swiftpm"
[ "$(ls -A "$WORK/new" | wc -l)" = 1 ] || die "stray entries next to the project"
if find "$NEW" \( -name '.DS_Store' -o -name '* (1)*' -o -name '*.icloud' -o -name '.build' -o -name '.swiftpm' \) | grep -q .; then die "stray files in project"; fi
DIFF=$(diff -r "$WORK/orig/$NAME.swiftpm" "$NEW" || true)
# only Package.swift may differ, and only on the five identity lines
echo "$DIFF" | grep -E '^diff ' | grep -vq 'Package.swift' && die "unexpected differences:\n$DIFF" || true
CHANGED=$(diff "$WORK/orig/$NAME.swiftpm/Package.swift" "$NEW/Package.swift" | grep -E '^[<>]' | grep -vE 'name: "|bundleIdentifier:|displayVersion:|bundleVersion:' || true)
[ -z "$CHANGED" ] || die "non-identity lines changed in Package.swift: $CHANGED"
# file list must equal git's list for the ref
diff <(git ls-tree -r --name-only "$SHA" -- "$SRC" | sed "s#^$SRC/##" | sort) <(cd "$NEW" && find . -type f | sed 's#^\./##' | sort) >/dev/null || die "file list differs from git"
grep -q "\"$BUNDLE\"" "$NEW/Package.swift" || die "bundle ID missing"
echo "Verified: $NAME.swiftpm = $SRC at ${SHA:0:9} apart from the identity lines."

# ---- what changed since the last version ----------------------------------------------------
PREV_REF=$(python3 -I -c 'import json,sys;r=json.load(open(sys.argv[1]))["releases"];print(r[-1]["ref"] if r else "")' "$RELEASES")
PREV_NAME=$(python3 -I -c 'import json,sys;r=json.load(open(sys.argv[1]))["releases"];print(r[-1]["name"] if r else "")' "$RELEASES")
if [ -n "$PREV_REF" ] && git cat-file -e "$PREV_REF^{commit}" 2>/dev/null; then
  COUNT=$(git rev-list --count "$PREV_REF..$SHA")
  LOG=$(git log --no-merges --format=%s "$PREV_REF..$SHA" | head -5 | paste -sd';' | cut -c1-300)
  CHANGES="since $PREV_NAME: $COUNT commits: ${LOG:-no code changes}"
else
  CHANGES="first versioned release; head: $(git log -1 --format=%s "$SHA" | cut -c1-200)"
fi

if [ "$DRY" = 1 ]; then
  echo "Dry run: nothing delivered, counter not changed."
  printf '%s\n' "New project: $NAME.swiftpm (app \"$APPNAME\", $BUNDLE)" "Version: $VERSION from ${SHA:0:9}" "Where: (dry run)" "Changes: $CHANGES"
  exit 0
fi

# ---- 4a. iCloud Drive: write once, outside Playgrounds first, then move in whole -------------
WHERE=""
if [ "$DO_ICLOUD" = 1 ]; then
  [ -d "$(dirname "$ICLOUD_PLAYGROUNDS")" ] || die "iCloud Drive not found at $(dirname "$ICLOUD_PLAYGROUNDS")"
  [ ! -e "$ICLOUD_PLAYGROUNDS/$NAME.swiftpm" ] || die "$ICLOUD_PLAYGROUNDS/$NAME.swiftpm already exists; never modified"
  mkdir -p "$ICLOUD_PLAYGROUNDS" "$STAGE_DIR"
  STAGED="$STAGE_DIR/$NAME.swiftpm.tmp-$$"
  cp -a "$NEW" "$STAGED"
  diff -r "$NEW" "$STAGED" >/dev/null || die "staged copy differs"
  mv "$STAGED" "$ICLOUD_PLAYGROUNDS/$NAME.swiftpm"
  WHERE="iCloud Drive > Playgrounds > $NAME"
  # retire: keep newest $KEEP_ICLOUD versions, MOVE the rest (never delete)
  mkdir -p "$BACKUP_OLD"
  mapfile -t OLD < <(ls -1 "$ICLOUD_PLAYGROUNDS" | grep -E '^MathsMaster-v0\.[0-9]+\.swiftpm$' | sort -t. -k2 -n -r | tail -n +$((KEEP_ICLOUD + 1)))
  for o in "${OLD[@]:-}"; do
    [ -n "$o" ] || continue
    dest="$BACKUP_OLD/$o"; [ ! -e "$dest" ] || dest="$dest.$(date +%Y%m%d%H%M%S)"
    mv "$ICLOUD_PLAYGROUNDS/$o" "$dest"; echo "Retired $o -> $dest"
  done
fi

# ---- 4b. MathsMaster-ipad: one new top-level folder, keep the latest $KEEP_REPO -------------
if [ "$DO_PUSH" = 1 ]; then
  CLONE="$WORK/ipad"
  GITPUSH=(env -u GH_TOKEN -u GITHUB_TOKEN git -c credential.helper= -c "credential.helper=!gh auth git-credential")
  "${GITPUSH[@]}" clone -q "https://github.com/$IPAD_REPO.git" "$CLONE"
  [ ! -e "$CLONE/$NAME.swiftpm" ] || die "$NAME.swiftpm already exists in $IPAD_REPO"
  cp -a "$NEW" "$CLONE/$NAME.swiftpm"
  (
    cd "$CLONE"
    git config user.name DarkInTheNight; git config user.email 65918974+DarkInTheNight@users.noreply.github.com
    # versions beyond the latest $KEEP_REPO (counting the new one), plus the retired unversioned project
    mapfile -t DROP < <( { ls -1d MathsMaster-v0.*.swiftpm | sort -t. -k2 -n -r | tail -n +$((KEEP_REPO + 1)); ls -1d MathsMaster2.swiftpm 2>/dev/null || true; } )
    mkdir -p "$BACKUP_OLD/from-ipad-repo"
    for o in "${DROP[@]:-}"; do
      [ -n "$o" ] || continue
      cp -a "$o" "$BACKUP_OLD/from-ipad-repo/$o.$(date +%Y%m%d%H%M%S)"; git rm -rq "$o"; echo "Moved $o out of $IPAD_REPO (copy in $BACKUP_OLD/from-ipad-repo)"
    done
    git add -A
    git commit -q -m "Add $NAME.swiftpm (${SHA:0:9})${DROP[0]:+; remove ${DROP[*]}}"
    "${GITPUSH[@]}" push -q origin HEAD:main
  )
  WHERE="${WHERE:+$WHERE; }$IPAD_REPO main > $NAME.swiftpm (Pull in Working Copy)"
fi

# ---- record the release (commit ipad-releases.json) -----------------------------------------
python3 -I - "$RELEASES" "$N" "$NAME" "$VERSION" "$BUNDLE" "$SHA" <<'PY'
import json, sys, datetime
p, n, name, ver, bundle, sha = sys.argv[1:]
d = json.load(open(p))
d["counter"] = int(n)
d["releases"].append({"version": ver, "name": name, "bundleID": bundle, "ref": sha,
                      "date": datetime.datetime.now(datetime.timezone.utc).strftime("%Y-%m-%dT%H:%M:%SZ")})
open(p, "w").write(json.dumps(d, indent=2) + "\n")
PY
echo "Recorded in $RELEASES (local file, not committed)."
echo
printf '%s\n' "New project: $NAME.swiftpm (app \"$APPNAME\", bundle $BUNDLE)" "Version: $VERSION, built from ${SHA:0:9}" "Where: ${WHERE:-nowhere (no delivery flags)}" "Changes: $CHANGES"
