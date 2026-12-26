#!/usr/bin/env bash
#
# Cam Depot for CloudTAK - installer
#
# Usage, from a clone of https://github.com/dfndr13/cloudtak-plugin-cam-depot:
#     bash install.sh [--with-test-fixture] <path-to-your-CloudTAK-checkout>
#     bash install.sh --revert <path-to-your-CloudTAK-checkout>
#     bash install.sh --remove <path-to-your-CloudTAK-checkout>
#
# Install (each step is skipped if already done, so it is safe to re-run):
#   1. copies plugin/ (and this README) to app/plugins/cam-depot
#   2. copies the server route to api/stateless/routes/plugin-cam-depot.ts
#   3. removes the old picture change to CloudTAK's video pane, if an older
#      Cam Depot applied it (pictures now open in Cam Depot's own pane)
#   4. adds the .dockerignore / app/.gitignore exceptions for the plugin folder
#   5. only with --with-test-fixture: adds the plugin's routes to
#      api/test/fixtures/get_schema.json (needed only to run CloudTAK's API
#      tests; needs python3)
#
# --revert undoes the changes to files CloudTAK tracks in git (steps 3-5) and
# keeps the plugin folder and route, so `git pull` in CloudTAK works. Re-run
# the installer after the pull. --remove does the same and also deletes the
# plugin folder and route (uninstall).
#
# Files in CloudTAK this installer changes are listed in package.json
# (cloudtakMarketplace.touches).
#
# It changes files only. Rebuild CloudTAK afterwards:
#     docker compose up -d --build api
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MODE=install
FIXTURE_OPT=0
CT=""

usage() {
    echo "Usage: bash $0 [--with-test-fixture | --revert | --remove] <path-to-your-CloudTAK-checkout>" >&2
    exit 1
}

for arg in "$@"; do
    case "$arg" in
        --with-test-fixture) FIXTURE_OPT=1 ;;
        --revert) MODE=revert ;;
        --remove) MODE=remove ;;
        -h|--help) usage ;;
        -*) echo "Unknown option: $arg" >&2; usage ;;
        *) [ -z "$CT" ] || usage; CT="$arg" ;;
    esac
done

[ -n "$CT" ] || usage
CT="$(cd "$CT" && pwd)"

if [ ! -f "$CT/app/plugin.ts" ] || [ ! -d "$CT/api/stateless/routes" ]; then
    echo "ERROR: $CT does not look like a CloudTAK checkout (no app/plugin.ts)." >&2
    exit 1
fi

say() { printf '  %-28s %s\n' "$1" "$2"; }

# Only used to undo what older versions did (drop_old_picture_patch)
OLD_PATCH="$HERE/patches/floating-video-stills.patch"
VIDEO_REL="app/src/components/CloudTAK/util/FloatingVideo.vue"
VIDEO="$CT/$VIDEO_REL"
FIXTURE_REL="api/test/fixtures/get_schema.json"
FIXTURE="$CT/$FIXTURE_REL"
DEST="$CT/app/plugins/cam-depot"
ROUTE="$CT/api/stateless/routes/plugin-cam-depot.ts"

# The plugin's routes in CloudTAK's test route list. Retired routes of earlier
# versions are removed on install and revert.
fixture_py() {
    python3 - "$1" "$FIXTURE" <<'PY'
import json, sys
action, path = sys.argv[1], sys.argv[2]
raw = open(path).read()
data = json.loads(raw)
routes = {
    "GET /cam-depot/states": {"body": False, "query": False, "res": True},
    "GET /cam-depot/cameras": {"body": False, "query": True, "res": True},
    "POST /cam-depot/sync": {"body": False, "query": False, "res": True},
    "GET /cam-depot/status": {"body": False, "query": True, "res": True},
    "GET /cam-depot/search": {"body": False, "query": True, "res": True},
    "GET /cam-depot/still/:camera.jpg": {"body": False, "query": False, "res": False},
}
retired = ["GET /cam-depot/hls/:camera/:type.m3u8"]
removed = [k for k in list(routes) + retired if k in data and (action == "remove" or k in retired)]
for k in removed:
    del data[k]
added = []
if action == "add":
    added = [k for k in routes if k not in data]
    for k in added:
        data[k] = routes[k]
if added or removed:
    out = json.dumps(data, indent=4)
    if raw.endswith("\n"):
        out += "\n"
    open(path, "w").write(out)
print("changed" if (added or removed) else "unchanged")
PY
}

# Is $CT a git checkout we can compare against?
in_git() { git -C "$CT" rev-parse --verify -q HEAD >/dev/null 2>&1; }

# After an undo: if the file now matches CloudTAK's committed copy except for
# formatting, put the committed copy back byte for byte so `git pull` sees no
# change. Anything else in the file is the user's own and is left alone.
match_committed() {
    local rel="$1" kind="$2"
    in_git || return 0
    git -C "$CT" ls-files --error-unmatch -- "$rel" >/dev/null 2>&1 || return 0
    git -C "$CT" diff --quiet -- "$rel" && return 0
    local tmp
    tmp="$(mktemp)"
    git -C "$CT" show "HEAD:$rel" > "$tmp"
    if [ "$kind" = json ]; then
        if python3 -c 'import json,sys; sys.exit(json.load(open(sys.argv[1])) != json.load(open(sys.argv[2])))' "$CT/$rel" "$tmp"; then
            cat "$tmp" > "$CT/$rel"
        fi
    fi
    rm -f "$tmp"
    if ! git -C "$CT" diff --quiet -- "$rel"; then
        say "$rel" "has other local changes (kept)"
    fi
}

# Remove one exact line we appended to an ignore file.
drop_line() {
    local file="$1" line="$2"
    [ -f "$file" ] && grep -qxF -- "$line" "$file" || return 1
    local tmp
    tmp="$(mktemp)"
    grep -vxF -- "$line" "$file" > "$tmp" || true
    cat "$tmp" > "$file"
    rm -f "$tmp"
}

# Older Cam Depot versions patched CloudTAK's video pane for pictures. Reverse
# only that patch, so any other change to the file is kept. A picture change that
# is committed in the checkout (a fork) is not ours to undo.
# Returns 0 = undone, 1 = nothing to undo, 2 = cannot be undone cleanly (file kept).
drop_old_picture_patch() {
    [ -f "$VIDEO" ] || return 1
    (cd "$CT" && git ls-files --error-unmatch "$VIDEO_REL" >/dev/null 2>&1) || return 1
    (cd "$CT" && git diff -U0 -- "$VIDEO_REL" | grep '^+.*isImageLink' >/dev/null) || return 1
    (cd "$CT" && git apply -R --check "$OLD_PATCH" 2>/dev/null) || return 2
    (cd "$CT" && git apply -R "$OLD_PATCH")
}

undo_core() {
    # 3. Old picture change to the video pane (older Cam Depot versions)
    local rc=0
    drop_old_picture_patch || rc=$?
    case "$rc" in
        0) say "video pane (pictures)" "old change undone" ;;
        1) say "video pane (pictures)" "nothing to undo" ;;
        *)
            say "video pane (pictures)" "NOT UNDONE"
            # The TAK Portal CloudTAK Marketplace reads this line and restores
            # the file from CloudTAK's git checkout.
            echo "could not cleanly reverse $VIDEO_REL" >&2
            echo "    The file changed since the patch was applied. To put back" >&2
            echo "    CloudTAK's own copy: git -C $CT checkout -- $VIDEO_REL" >&2
            ;;
    esac

    # 4. Ignore-file exceptions
    if drop_line "$CT/.dockerignore" '!app/plugins/cam-depot'; then
        say ".dockerignore" "exception removed"
        match_committed .dockerignore text
    else
        say ".dockerignore" "nothing to undo"
    fi
    if drop_line "$CT/app/.gitignore" '!plugins/cam-depot/'; then
        say "app/.gitignore" "exception removed"
        match_committed app/.gitignore text
    else
        say "app/.gitignore" "nothing to undo"
    fi

    # 5. Test route list
    if [ -f "$FIXTURE" ] && command -v python3 >/dev/null 2>&1; then
        if [ "$(fixture_py remove)" = changed ]; then
            say "test route list" "routes removed"
            match_committed "$FIXTURE_REL" json
        else
            say "test route list" "nothing to undo"
        fi
    fi
}

if [ "$MODE" != install ]; then
    echo "Undoing Cam Depot's changes to CloudTAK's own files in $CT"
    undo_core
    if [ "$MODE" = remove ]; then
        rm -rf "$DEST"
        say "plugin folder" "removed"
        rm -f "$ROUTE"
        say "server route" "removed"
        echo
        echo "Done. Rebuild CloudTAK without Cam Depot:"
    else
        echo
        echo "Done. The plugin folder and route are kept. After updating CloudTAK"
        echo "(git pull), run the installer again and rebuild:"
        echo "    bash $HERE/install.sh $CT"
    fi
    echo "    cd $CT && docker compose up -d --build api"
    exit 0
fi

echo "Installing Cam Depot for CloudTAK into $CT"

# 1. Plugin folder (browser part only - the server route must not sit under
#    app/plugins, where CloudTAK's web-app type check would pick it up)
mkdir -p "$DEST"
cp -r "$HERE"/plugin/. "$DEST"/
cp "$HERE/README.md" "$DEST/README.md"
say "plugin folder" "copied"

# 2. Server route
if [ -f "$ROUTE" ] && cmp -s "$HERE/server/plugin-cam-depot.ts" "$ROUTE"; then
    say "server route" "already up to date"
else
    cp "$HERE/server/plugin-cam-depot.ts" "$ROUTE"
    say "server route" "copied"
fi

# 3. Old picture change to the video pane (older Cam Depot versions applied it)
rc=0
drop_old_picture_patch || rc=$?
case "$rc" in
    0) say "video pane (pictures)" "old change removed" ;;
    1) say "video pane (pictures)" "not needed" ;;
    *)
        say "video pane (pictures)" "old change kept"
        echo "    $VIDEO_REL has other changes, so Cam Depot's old" >&2
        echo "    picture change could not be taken out. Pictures work either way. To put" >&2
        echo "    back CloudTAK's own copy (this drops your changes to that file):" >&2
        echo "    git -C $CT checkout -- $VIDEO_REL" >&2
        ;;
esac

# 4. Ignore-file exceptions (CloudTAK leaves app/plugins/* out of the image)
if [ -f "$CT/.dockerignore" ] && grep -q '^app/plugins/\*' "$CT/.dockerignore"; then
    if grep -qx '!app/plugins/cam-depot' "$CT/.dockerignore"; then
        say ".dockerignore" "already allows the plugin"
    else
        printf '!app/plugins/cam-depot\n' >> "$CT/.dockerignore"
        say ".dockerignore" "plugin allowed"
    fi
else
    say ".dockerignore" "no change needed"
fi

if [ -f "$CT/app/.gitignore" ] && grep -q '^plugins/\*' "$CT/app/.gitignore"; then
    if grep -qx '!plugins/cam-depot/' "$CT/app/.gitignore"; then
        say "app/.gitignore" "already tracks the plugin"
    else
        printf '!plugins/cam-depot/\n' >> "$CT/app/.gitignore"
        say "app/.gitignore" "plugin tracked"
    fi
else
    say "app/.gitignore" "no change needed"
fi

# 5. API route list used by CloudTAK's tests (opt-in: a running server
#    doesn't need it, and it is the file CloudTAK changes most often)
if [ "$FIXTURE_OPT" = 1 ]; then
    if [ -f "$FIXTURE" ] && command -v python3 >/dev/null 2>&1; then
        if [ "$(fixture_py add)" = changed ]; then
            say "test route list" "routes updated"
        else
            say "test route list" "already listed"
        fi
    else
        say "test route list" "skipped (no python3 or no fixture)"
    fi
else
    say "test route list" "not changed (use --with-test-fixture to run CloudTAK's API tests)"
fi

echo
echo "Done. Rebuild CloudTAK to load it:"
echo "    cd $CT && docker compose up -d --build api"
echo "Before updating CloudTAK (git pull), run: bash $HERE/install.sh --revert $CT"
