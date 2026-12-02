#!/bin/zsh
# Builds EdgeToEdge outside of iCloud and installs it to /Applications. Double-click in Finder is enough.
#
# Why the detour: ~/Documents is managed by iCloud's file provider. iCloud re-creates an app
# bundle after build.sh deletes it (ghost copies in Spotlight) and stamps com.apple.FinderInfo
# onto the bundle, which makes codesign fail. Building in a plain local folder has neither problem.
# Override the paths with EDGETOEDGE_WORK / EDGETOEDGE_APPS.
set -euo pipefail

SRC="${0:A:h}"
WORK="${EDGETOEDGE_WORK:-$HOME/Developer/EdgeToEdge}"
APPS="${EDGETOEDGE_APPS:-/Applications}"
TARGET="$APPS/EdgeToEdge.app"

LSREGISTER=/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister

# Started by double-click, Terminal closes the window as soon as the script ends - an error
# would flash by unread. Pause instead whenever a terminal is attached.
pause_before_exit() {
	ret=$?
	(( ret )) && { echo; echo "Aborted (exit code $ret)." >&2; }
	if [[ -t 0 ]]; then
		echo
		print -n "Press Enter to close... "
		read -r _ || true
	fi
}
trap pause_before_exit EXIT

case "$WORK" in
	"$HOME/Documents"/*|"$HOME/Desktop"/*)
		echo "Abort: $WORK is inside the iCloud-synced folders itself." >&2
		exit 1 ;;
esac

echo "Repo:         $SRC"
echo "Build folder: $WORK"
echo "Install to:   $TARGET"
if command -v git >/dev/null 2>&1 && git -C "$SRC" rev-parse --git-dir >/dev/null 2>&1; then
	echo "Revision:     $(git -C "$SRC" log -1 --format='%h %cd %s' --date=format:'%d.%m.%Y %H:%M' 2>/dev/null || echo '(no commit yet)')"
	git -C "$SRC" diff --quiet 2>/dev/null && git -C "$SRC" diff --cached --quiet 2>/dev/null \
		|| echo "              (with local, uncommitted changes)"
fi
echo

if ! xcrun --find swiftc >/dev/null 2>&1; then
	echo "Abort: no Swift compiler found. Run once in Terminal:  xcode-select --install" >&2
	exit 1
fi

# --- 1. Remove a leftover build inside the checkout --------------------------------------
# Nothing builds in the iCloud folder any more; a bundle left there only produces duplicate
# Spotlight rows.
if [[ -d "$SRC/build" ]]; then
	echo "· removing the old build inside the repo folder"
	"$LSREGISTER" -u "$SRC/build/EdgeToEdge.app" >/dev/null 2>&1 || true
	rm -rf "$SRC/build"
fi

# --- 2. Copy the sources (exact mirror, .git stays behind) ---------------------------------
echo "· copying sources"
mkdir -p "$WORK"
rsync -a --delete \
	--exclude '.git/' \
	--exclude '.DS_Store' \
	--exclude 'build/' \
	"$SRC/" "$WORK/"
xattr -cr "$WORK" 2>/dev/null || true

# --- 3. Build ------------------------------------------------------------------------------
# The marker has to exist before the bundle does: Spotlight indexes on creation.
mkdir -p "$WORK/build"
touch "$WORK/build/.metadata_never_index"
( cd "$WORK" && ./build.sh )

# --- 4. Stop the running copy (a running bundle cannot be replaced cleanly) -----------------
# Only after a successful build, so a failed build leaves the running EdgeToEdge alone. It keeps
# no unsaved state, so pkill is enough (an AppleScript "quit" would need Automation permission).
# It's started again after the installation.
was_running=0
if pgrep -x EdgeToEdge >/dev/null 2>&1; then
	echo "· quitting running EdgeToEdge"
	was_running=1
	pkill -x EdgeToEdge 2>/dev/null || true
	for _ in {1..20}; do pgrep -x EdgeToEdge >/dev/null 2>&1 || break; sleep 0.25; done
fi

# --- 5. Install ----------------------------------------------------------------------------
# ditto instead of cp: it copies the bundle including its code signature intact.
echo "· installing to $TARGET"
mkdir -p "$APPS"
rm -rf "$TARGET"
ditto "$WORK/build/EdgeToEdge.app" "$TARGET"
"$LSREGISTER" -f "$TARGET" >/dev/null 2>&1 || true

# Drop the intermediate bundle so Spotlight only ever sees one EdgeToEdge.app.
rm -rf "$WORK/build/EdgeToEdge.app"
"$LSREGISTER" -u "$WORK/build/EdgeToEdge.app" >/dev/null 2>&1 || true

echo
echo "Done. Installed: $TARGET"
codesign --verify "$TARGET" 2>/dev/null || echo "Warning: the signature is invalid." >&2
# Without an Apple Development certificate build.sh signs ad hoc, which changes with every build.
codesign -dv "$TARGET" 2>&1 | grep -q '^Authority=' \
	|| echo "Signed ad hoc: macOS may ask again for the Photos, Automation and Device Control permissions."
if (( was_running )); then
	open "$TARGET"
	echo "Started EdgeToEdge again."
fi
