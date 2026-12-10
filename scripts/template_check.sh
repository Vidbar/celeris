#!/usr/bin/env bash
# Builds templates/app/ exactly as a new project would, but against this
# checkout instead of a release tarball: the template is copied under
# .zig-cache/ and its empty `.dependencies` gets `.celeris = .{ .path = "../.." }`
# (Zig only accepts paths relative to the project). An API change that breaks
# the template fails here, in Celeris, not in a freshly generated app.
#
# Usage (from the repo root): bash scripts/template_check.sh [extra zig build args]
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
work="$root/.zig-cache/template_check"

rm -rf "$work"
mkdir -p "$work"
cp -r "$root/templates/app/." "$work/"
rm -f "$work/template.json"

zon="$work/build.zig.zon"
grep -q '\.dependencies = \.{},' "$zon" || {
    echo "template_check: templates/app/build.zig.zon must declare '.dependencies = .{},'" >&2
    exit 1
}
sed -i 's|\.dependencies = \.{},|.dependencies = .{ .celeris = .{ .path = "../.." } },|' "$zon"

cd "$work"
zig build "$@"
zig build preview-install -Dpreview=Hello "$@"
# -Dpreview-file: a file in a subfolder that imports from above it.
mkdir -p src/ui
printf 'pub const label = "from above";\n' > src/label.zig
printf 'pub const preview_Nested = @import("../previews.zig").preview_Hello;\ncomptime {\n    _ = @import("../label.zig").label;\n}\n' > src/ui/nested.zig
zig build preview-install -Dpreview=Nested -Dpreview-file=src/ui/nested.zig "$@"
echo "template_check: templates/app builds against this checkout"
