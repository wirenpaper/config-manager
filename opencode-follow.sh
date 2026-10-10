#!/bin/sh
# Mirror opencode's light/dark mode onto the rest of the desktop.
#
# theme.sh already drives opencode when you type `light` or `dark` in a
# terminal. This is the other direction: opencode's own command palette
# ("Switch to dark mode" / "Switch to light mode") changes kv.json, and this
# picks that up and runs the same theme switch for everything else.
#
# Polling, because opencode has no way to tell us: no signal, no socket, no
# hook. Half a second is well inside "instant" for a human and costs a grep.
#
# The condition for acting is *agreement*, not change. kv.json is what opencode
# thinks its mode is, current-st-theme is what the desktop actually is, and any
# difference between them is something to fix. That still cannot feed itself:
# theme.sh writes current-st-theme *before* it touches opencode, so a run we
# started ourselves leaves the two agreeing before kv.json can move underneath
# it.
#
# The guard used to be "did kv.json change since last time", which is not the
# same thing and was quietly broken. A transition-only guard fires once and then
# goes blind, so the moment the desktop and kv.json disagreed and stopped
# moving, this loop had nothing left to do and sat there for the rest of the
# session -- opencode would switch and the terminals would not, which is the
# exact failure this service exists to prevent. Two ways in, both verified on a
# live session: the seed below took last from kv.json and ignored the desktop,
# so a service that started up already desynced never reconciled; and theme.sh
# writes current-st-theme at line 36 but does not touch kv.json until line 58,
# so anything that died in between left the two disagreeing with last already
# set to the new value. Reconciling on disagreement removes both, and makes the
# follower self-healing instead of merely self-triggered.
#
# Run by systemd as opencode-theme-follow.service.

CM="$HOME/.config/config-manager"
STATE="$HOME/.local/state/opencode/kv.json"

# Returns through $mode_out rather than stdout, and that detail is the whole
# point. This loop runs twice a second for as long as the session lasts, and
# `$(read_mode)` forks a subshell to capture stdout -- so making the body
# cheaper does nothing on its own. Measured in voluntary context switches:
#
#   grep | head | sed, captured via $( )      5.70 wakeups/sec  (492k/day)
#   fork-free body, still captured via $( )   6.00 wakeups/sec  (518k/day)
#   fork-free body, returned via $mode_out    2.00 wakeups/sec  (173k/day)
#   bare sleep 0.5, no read at all            2.00 wakeups/sec  (173k/day)
#
# The second row is the trap: same fork-free body, more wakeups than the
# pipeline, because the pipeline was never where the forks came from. The last
# row is the floor a 0.5s poll can reach, and this now sits on it, so the read
# costs nothing measurable and only the sleeps wake the CPU.
#
# On a laptop the wakeup count is the number that matters. 4.1 minutes of CPU a
# day is not worth optimising; half a million forced wakeups is what stops the
# machine settling into a deep idle state.
#
# kv.json is written atomically -- opencode writes a tmp file and renames it --
# so inotify would work here too and would cut this to zero. That needs a
# resident process (Python, or inotify-tools added to the system) to hold the
# watch, which is a worse trade than two wakeups a second for a few KB of shell.
mode_out=
read_mode() {
    mode_out=
    [ -r "$STATE" ] || return 0
    if [ -n "${BASH_VERSION:-}" ]; then
        # $(< file) is bash's fork-free whole-file read and =~ is a builtin, so
        # this is one syscall. It matches whether the value sits on its own line
        # or inside a single-line document.
        local content
        content=$(< "$STATE")
        if [[ $content =~ \"theme_mode\"[[:space:]]*:[[:space:]]*\"([a-z]+)\" ]]; then
            mode_out="${BASH_REMATCH[1]}"
        fi
        return 0
    fi
    # grep fallback, for the unlikely day /bin/sh is not bash.
    v=$(grep -o '"theme_mode"[[:space:]]*:[[:space:]]*"[^"]*"' "$STATE" 2>/dev/null | head -1)
    [ -n "$v" ] || return 0
    mode_out=$(printf '%s' "$v" | sed 's/.*"\([a-z]*\)"$/\1/')
}

read_desktop_theme() {
    cat "$CM/current-st-theme" 2>/dev/null
}

# True when no theme.sh is running. flock exits 0 when it took the lock and its
# -E conflict code when it could not, so a plain success test is "free".
theme_lock_free() {
    flock -n -E 1 "$CM/theme.lock" -c : 2>/dev/null
}

# Seed nothing. An earlier version seeded last from kv.json, falling back to
# current-st-theme only when kv.json was unreadable, which meant a service that
# started while the two already disagreed inherited the disagreement and then
# had no way to notice it. The loop below reads both every pass, so there is no
# seed to get wrong.
tries=0
while :; do
    read_mode
    cur=$mode_out
    if [ -n "$cur" ] && [ "$cur" != "$(read_desktop_theme)" ]; then
        # Retry budget. Reconciling on disagreement means a theme.sh that can
        # never succeed -- an unparseable palette, a missing st_colors file --
        # would otherwise re-run emacsclient, gsettings and pkill twice a second
        # for the rest of the session. Five attempts at the poll interval, then
        # a slow re-check that still self-heals if the cause is fixed later.
        #
        # The busy check is not optional. A disagreement is also what a switch
        # that is *mid-flight* looks like: theme.sh writes current-st-theme
        # before it reaches opencode-theme.sh, and that gap is 0.9s of a 0.9s
        # run. Acting on it meant the follower launched a second theme.sh inside
        # somebody's `theme light`, which pressed ctrl+alt+m again and put
        # everything back -- so the command appeared to do nothing and had to
        # be typed twice. Skipping while the lock is held costs nothing when
        # there is nothing to skip for, since the next poll is 0.5s away.
        if [ "$tries" -lt 5 ] && theme_lock_free; then
            tries=$((tries + 1))
            "$CM/theme.sh" "$cur" >/dev/null 2>&1 || true
        fi
        read_mode
        [ "$mode_out" = "$(read_desktop_theme)" ] || sleep 30
    else
        tries=0
    fi
    sleep 0.5
done
