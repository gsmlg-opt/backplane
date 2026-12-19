# Explicit opt-in only: source this file from an interactive Bash 5.1+.
# Never reads a history file, replaces a DEBUG trap, or installs a key binding.
[[ $- == *i* ]] || return 0
[[ $- != *x* ]] || return 0
[[ -z ${CI-} && ${BACKPLANE_HISTORY_PRIVATE-0} != 1 ]] || return 0
(( BASH_VERSINFO[0] > 5 || (BASH_VERSINFO[0] == 5 && BASH_VERSINFO[1] >= 1) )) || return 0
shopt -q promptvars || return 0
[[ ${_bph_bash_installed-0} != 1 ]] || return 0
_bph_bash_attributes=$(declare -p PROMPT_COMMAND 2>/dev/null) || _bph_bash_attributes=''
_bph_bash_attributes=${_bph_bash_attributes#declare -}
[[ ${_bph_bash_attributes%% *} != *r* ]] || return 0
_bph_bash_attributes=$(declare -p PS0 2>/dev/null) || _bph_bash_attributes=''
_bph_bash_attributes=${_bph_bash_attributes#declare -}
[[ ${_bph_bash_attributes%% *} != *r* ]] || return 0
command -v "${BACKPLANE_HISTORY_CLI:-backplane-history}" >/dev/null 2>&1 || return 0

_bph_bash_session=$(python3 -c 'import secrets; print(secrets.token_hex(16))' 2>/dev/null) || return 0
[[ ${#_bph_bash_session} == 32 && $_bph_bash_session != *[!a-f0-9]* ]] || return 0
_bph_bash_seq=0
_bph_bash_empty=''
_bph_bash_seen=''

_bph_bash_allowed() {
    [[ $- == *i* && $- != *x* && -z ${CI-} && ${BACKPLANE_HISTORY_PRIVATE-0} != 1 ]] &&
        [[ -o history ]]
}

_bph_bash_history() {
    _bph_bash_allowed || return 0
    local HISTTIMEFORMAT='' item
    item=$(builtin history 1; printf '.')
    item=${item%.}
    item=${item%$'\n'}
    if [[ $item =~ ^[[:blank:]]*([0-9]+)[[:blank:]]{2}(.*)$ ]] &&
        [[ ${BASH_REMATCH[1]} != "$_bph_bash_seen" ]]; then
        # A sentinel keeps literal trailing newlines in the command intact.
        printf '%s.' "${BASH_REMATCH[2]}"
    fi
}

_bph_bash_mark_seen() {
    if ! _bph_bash_allowed; then
        _bph_bash_seen=''
        return 0
    fi
    local HISTTIMEFORMAT='' item
    item=$(builtin history 1)
    item=${item#"${item%%[![:blank:]]*}"}
    _bph_bash_seen=${item%%[[:blank:]]*}
}

_bph_bash_send() {
    # Detach inside a subshell: do not add jobs or notices to the user's shell.
    # CLI applies its short timeout and privacy policy before any persistence.
    (
        printf '%s\0' bash "$_bph_bash_session" "$_bph_bash_seq" \
            "${_bph_bash_pending%.}" "$_bph_bash_cwd" \
            "${_bph_bash_started%%.*}" "$1" "$2" |
            command nohup "${BACKPLANE_HISTORY_CLI:-backplane-history}" record >/dev/null 2>&1 &
    ) >/dev/null 2>&1
}

_bph_bash_preexec() {
    _bph_bash_allowed || return 0
    [[ -n ${_bph_bash_pending-} ]] || return 0
    local command=${_bph_bash_pending%.}
    [[ $command != [[:blank:]]* && $command != *BACKPLANE_HISTORY_PRIVATE* ]] || return 0
    _bph_bash_send '' ''
}

_bph_bash_precmd() {
    local result=$? ended=$EPOCHREALTIME elapsed='' start_us end_us command
    if _bph_bash_allowed && [[ -n ${_bph_bash_pending-} ]]; then
        command=${_bph_bash_pending%.}
        if [[ $command != [[:blank:]]* && $command != *BACKPLANE_HISTORY_PRIVATE* ]]; then
            # A backwards wall-clock adjustment makes duration unknown.
            start_us=${_bph_bash_started/./}
            end_us=${ended/./}
            if [[ $start_us != *[!0-9]* && $end_us != *[!0-9]* &&
                  ${#start_us} -ge 16 && ${#end_us} -ge 16 ]] &&
                (( 10#$end_us >= 10#$start_us )); then
                elapsed=$(( (10#$end_us - 10#$start_us) / 1000 ))
            fi
            _bph_bash_send "$result" "$elapsed"
        fi
    fi
    unset _bph_bash_pending _bph_bash_started _bph_bash_cwd
    _bph_bash_mark_seen
    return "$result"
}

backplane_history_search() {
    local result=$? selected
    _bph_bash_allowed || return "$result"
    [[ ${READLINE_LINE-} != *$'\n'* && ${READLINE_LINE-} != *$'\r'* ]] || return "$result"
    selected=$(printf '%s\n' "${READLINE_LINE-}" |
        "${BACKPLANE_HISTORY_CLI:-backplane-history}" pick 2>/dev/null) || return "$result"
    [[ -n $selected && $selected != *$'\e'* && $selected != *$'\r'* ]] || return "$result"
    READLINE_LINE=$selected
    READLINE_POINT=${#READLINE_LINE}
    return "$result"
}

backplane_history_uninstall() {
    local result=$? item
    local -a retained=()
    for item in "${PROMPT_COMMAND[@]}"; do
        [[ $item == _bph_bash_precmd ]] || retained+=("$item")
    done
    PROMPT_COMMAND=("${retained[@]}")
    if [[ ${PS0-} == "$_bph_bash_ps0"* ]]; then
        PS0=${PS0#"$_bph_bash_ps0"}
    fi
    unset _bph_bash_installed _bph_bash_pending _bph_bash_started _bph_bash_cwd
    unset -f _bph_bash_allowed _bph_bash_history _bph_bash_mark_seen \
        _bph_bash_send _bph_bash_preexec _bph_bash_precmd backplane_history_search
    return "$result"
}

# Parameter assignments run in the parent shell; the sender runs in a subshell.
# Empty substitutions emit nothing and never evaluate captured command text.
_bph_bash_ps0='${_bph_bash_empty:0:$((++_bph_bash_seq * 0))}${_bph_bash_empty//${_bph_bash_pending:=$(_bph_bash_history)}/}${_bph_bash_empty//${_bph_bash_started:=$EPOCHREALTIME}/}${_bph_bash_empty//${_bph_bash_cwd:=$PWD}/}$(_bph_bash_preexec)'
_bph_bash_mark_seen
PROMPT_COMMAND=(_bph_bash_precmd "${PROMPT_COMMAND[@]}")
PS0="$_bph_bash_ps0${PS0-}"
_bph_bash_installed=1
