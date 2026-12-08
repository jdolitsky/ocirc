#!/bin/sh
# `newroom` as the first argument creates a room instead of joining one.
if [ "${1:-}" = newroom ]; then
    shift
    exec /usr/bin/ocirc-newroom "$@"
fi
# Interactive sessions get rlwrap: it redraws your in-progress input line
# whenever the poller prints incoming messages, and adds readline editing.
if [ -t 0 ]; then
    exec rlwrap -C ocirc /usr/bin/ocirc "$@"
fi
exec /usr/bin/ocirc "$@"
