#!/bin/sh
# Builds slab, copies it to /Applications and adds the "slab" command. Run again to update.
set -e
cd "$(dirname "$0")"; ./build.sh
rm -rf /Applications/slab.app
cp -R build/slab.app /Applications/
mkdir -p ~/.local/bin
cat > ~/.local/bin/slab <<'S'
#!/bin/sh
# slab [folder or file, or user@host:folder]; without one, what was open last. Installed by install.sh in the slab repo.
app=/Applications/slab.app
[ $# = 0 ] && exec open -a $app
case "$1" in
ssh://*) path=$1;;
*@*:/*) path="ssh://${1%%:*}${1#*:}";;
*@*:*) path=${1#*:}; path="ssh://${1%%:*}/~/${path#\~/}";;
*) path=$(realpath "$1") || exit 1;;
esac
# A running app gets the path as an event; a new one as an argument, so it starts on the right folder.
if pgrep -qf "^$app/Contents/MacOS/slab"; then
	case "$path" in ssh://*) path=$(printf %s "$path" | sed 's/ /%20/g');; esac
	exec open -a $app "$path"
else exec open -a $app --args "$path"
fi
S
chmod +x ~/.local/bin/slab
echo "installed /Applications/slab.app and ~/.local/bin/slab"
