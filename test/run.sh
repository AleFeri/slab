#!/bin/sh
# Builds a debug version and runs the scripts next to this file, in parallel.
cd "$(dirname "$0")/.." && { [ "$SLAB_BUILT" ] || ./build.sh debug; } || exit 1
export GIT_EDITOR=false GIT_SEQUENCE_EDITOR=false # the app has to bring its own
tmp=$(mktemp -d); trap 'rm -rf "$tmp"' EXIT
# "test/run.sh remote" does the same through remote.py, as if the folders were on another computer
export SLAB_SSH="$PWD/test/ssh.sh"
prefix=; [ "$1" = remote ] && prefix=ssh://test@here
all="edit marks keys dividers git conflicts files replace repos changes nested remote windows update"
for t in $all; do (
	folder=/work; case $t in nested) folder=;; windows) folder=/work/shop;; esac
	fixture=test/fixture.sh; case $t in repos|changes|nested|remote|windows) fixture=test/fixture-repos.sh;; update) fixture=test/fixture-update.sh;; esac
	$fixture "$tmp/slab-fixture-$t" 2>&1
	mkdir "$tmp/state-$t"
	set -- "$prefix$tmp/slab-fixture-$t$folder"
	[ $t = remote ] && echo "test@here:$tmp/slab-fixture-$t/work" >"$tmp/state-$t/remotes" && set -- # opens it itself
	script=test/$t.txt
	app=build/slab.app; [ $t = update ] && app="$tmp/slab-fixture-update/apps/slab.app" # a copy, it gets replaced
	if [ "$prefix" ]; then # there is no Finder on the other side
		script="$tmp/$t.txt"; sed 's/Reveal in Finder, //; s/^\(expect-menu Reveal\) on/\1 off/' test/$t.txt >"$script"
	fi
	SLAB_RELEASES="$tmp/slab-fixture-$t/releases" SLAB_STATE="$tmp/state-$t" "$app/Contents/MacOS/slab" --script "$script" "$@" >"$tmp/$t.log" 2>&1
	echo $? >"$tmp/$t.code"
) & done; wait
status=0
test/contrast.py || status=1
for t in $all; do
	echo "== $t"; cat "$tmp/$t.log"
	[ "$(cat "$tmp/$t.code")" = 0 ] || status=1
done
exit $status
