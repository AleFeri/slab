#!/bin/sh
# The small repository of fixture.sh, slab 1.9 in apps, and release.sh to publish others in the folder releases.
set -e
"$(dirname "$0")/fixture.sh" "$1"
mkdir "$1/apps" "$1/releases"
cp -R build/slab.app "$1/apps/"
cat > "$1/release.sh" <<'X'
#!/bin/sh
# release.sh VERSION [BUNDLE_ID]
set -e
cd "$(dirname "$0")"
make() { # APP VERSION ID
	/usr/libexec/PlistBuddy -c "Set CFBundleShortVersionString $2" -c "Set CFBundleIdentifier $3" "$1/Contents/Info.plist"
	codesign --force --sign - "$1" 2>/dev/null
}
[ "$1" = installed ] && { make apps/slab.app 1.9 local.slab; exit; }
rm -rf new; mkdir new; cp -R apps/slab.app new/
make new/slab.app "$1" "${2:-local.slab}"
ditto -c -k --keepParent new/slab.app releases/slab.zip
sum=$(shasum -a 256 releases/slab.zip | cut -d' ' -f1)
printf '{"tag_name": "v%s", "assets": [{"name": "slab.zip", "digest": "sha256:%s", "browser_download_url": "file://%s/slab.zip"}]}' "$1" "$sum" "$SLAB_RELEASES" > releases/latest.json
X
chmod +x "$1/release.sh"
"$1/release.sh" installed
