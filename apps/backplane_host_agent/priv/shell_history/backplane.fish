# Explicit opt-in only: source this file from an interactive Fish 3.6+.
status is-interactive; or return
set -q CI; and return
test "$BACKPLANE_HISTORY_PRIVATE" = 1; and return
test -n "$fish_trace"; and return
test -n "$fish_private_mode"; and return
if set -q fish_history; and test -z "$fish_history"
    return
end
set -q _bph_fish_installed; and return
set -q BACKPLANE_HISTORY_CLI; or set -g BACKPLANE_HISTORY_CLI backplane-history
command -sq "$BACKPLANE_HISTORY_CLI"; or return

set -g _bph_fish_session (python3 -c 'import secrets; print(secrets.token_hex(16))' 2>/dev/null)
string match -rq '^[a-f0-9]{32}$' -- "$_bph_fish_session"; or return
set -g _bph_fish_seq 0

function _bph_fish_allowed
    status is-interactive; or return 1
    set -q CI; and return 1
    test "$BACKPLANE_HISTORY_PRIVATE" = 1; and return 1
    test -n "$fish_trace"; and return 1
    test -n "$fish_private_mode"; and return 1
    if set -q fish_history; and test -z "$fish_history"
        return 1
    end
    return 0
end

function _bph_fish_send
    # Background pipeline; its input contains only this command's eight fields.
    # Never create a raw fallback file when the bounded local CLI is unavailable.
    printf '%s\0' fish "$_bph_fish_session" "$_bph_fish_seq" \
        "$_bph_fish_pending" "$_bph_fish_cwd" "$_bph_fish_started" "$argv[1]" "$argv[2]" |
        command nohup "$BACKPLANE_HISTORY_CLI" record >/dev/null 2>&1 &
    disown $last_pid 2>/dev/null
end

function _bph_fish_preexec --on-event fish_preexec
    set -l result $status
    set -e _bph_fish_pending
    _bph_fish_allowed; or return $result
    test -n "$argv[1]"; or return $result
    string match -rq '^[ \t]|BACKPLANE_HISTORY_PRIVATE|fish_private_mode|fish_history' -- "$argv[1]"; and return $result
    set -g _bph_fish_seq (math $_bph_fish_seq + 1)
    set -g _bph_fish_pending "$argv[1]"
    set -g _bph_fish_cwd "$PWD"
    set -g _bph_fish_started (date +%s)
    _bph_fish_send '' ''
    return $result
end

function _bph_fish_postexec --on-event fish_postexec
    set -l result $status
    set -l elapsed $CMD_DURATION
    if _bph_fish_allowed; and set -q _bph_fish_pending
        _bph_fish_send "$result" "$elapsed"
    end
    set -e _bph_fish_pending
    set -e _bph_fish_cwd
    set -e _bph_fish_started
    return $result
end

function backplane_history_search
    set -l result $status
    _bph_fish_allowed; or return $result
    set -l query (commandline --current-buffer | string collect)
    string match -rq '[\n\r]' -- "$query"; and return $result
    set -l selected (printf '%s\n' "$query" | "$BACKPLANE_HISTORY_CLI" pick 2>/dev/null | string collect)
    test $pipestatus[2] -eq 0; or return $result
    test -n "$selected"; or return $result
    string match -rq '[\e\r]' -- "$selected"; and return $result
    commandline --replace -- "$selected"
    commandline --cursor (string length -- "$selected")
    return $result
end

function backplane_history_uninstall
    set -l result $status
    functions --erase _bph_fish_allowed _bph_fish_send _bph_fish_preexec \
        _bph_fish_postexec backplane_history_search
    set -e _bph_fish_installed
    set -e _bph_fish_pending
    set -e _bph_fish_cwd
    set -e _bph_fish_started
    return $result
end

set -g _bph_fish_installed 1
