#!/bin/bash
# Make a clean copy of the source for a public repository: current files only,
# no git history, nothing gitignored, minus maintainer-only files. It never
# pushes, never touches this repo's history, and never creates a remote.
#
#   scripts/export-public-source.sh [target-dir]      (default: ../mango-loom-public)
#
# Review the result, then in the target: git init && git add -A && git commit
set -euo pipefail
cd "$(dirname "$0")/.."
SRC="$(pwd)"
TARGET="${1:-$SRC/../mango-loom-public}"

# Maintainer-only / internal files that stay private.
EXCLUDE_RE='^(MANGO_LOOM_SPEC\.md|release\.sh|local\.env.*|\.updates-repo/.*)$'

if [ -e "$TARGET" ] && [ -n "$(ls -A "$TARGET" 2>/dev/null)" ]; then
    echo "✗ $TARGET exists and is not empty. Choose an empty directory." >&2
    exit 1
fi
mkdir -p "$TARGET"

# Tracked + untracked-but-not-ignored files (respects every .gitignore).
git ls-files -z --cached --others --exclude-standard \
  | tr '\0' '\n' \
  | grep -Ev "$EXCLUDE_RE" \
  | while IFS= read -r f; do
        [ -f "$f" ] || continue          # skip deleted-but-tracked paths
        mkdir -p "$TARGET/$(dirname "$f")"
        cp -p "$f" "$TARGET/$f"
    done

# Refuse obvious mistakes.
bad="$(cd "$TARGET" && find . -type f \( -name '*.p12' -o -name '*.cer' -o -name '*.mobileprovision' \
        -o -name '.dev.vars*' -o -name 'local.env*' -o -name '*.mov' -o -name '*.mp4' -o -name '*.dmg' \) | head -5)"
if [ -n "$bad" ]; then
    echo "✗ Refusing: sensitive or media files ended up in the export:" >&2; echo "$bad" >&2; exit 1
fi
if grep -rIlE 'ntfy\.sh/[A-Za-z0-9_-]{6,}|BEGIN [A-Z ]*PRIVATE KEY' "$TARGET" >/dev/null 2>&1; then
    echo "✗ Refusing: a private endpoint or key pattern was found in the export (run a scan)." >&2; exit 1
fi

echo "✓ Exported $(cd "$TARGET" && find . -type f | wc -l | tr -d ' ') files to $TARGET (no history)."
echo "  Next: review it, then: cd \"$TARGET\" && git init && git add -A && git commit -m 'Initial public release'"
