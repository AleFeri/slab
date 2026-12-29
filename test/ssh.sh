#!/bin/sh
# Stands in for ssh in the tests: runs the command here.
case "$*" in *@nowhere*) echo "ssh: Could not resolve hostname nowhere" >&2; exit 255;; esac
for command; do :; done
exec /bin/sh -c "$command"
