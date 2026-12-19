# Explicit opt-in only: source this file from an interactive Zsh.
[[ -o interactive && -z ${CI-} && ${BACKPLANE_HISTORY_PRIVATE-0} != 1 ]] || return 0
[[ ! -o xtrace ]] || return 0
[[ ${_bph_zsh_installed-0} != 1 ]] || return 0
(( $+commands[${BACKPLANE_HISTORY_CLI:-backplane-history}] )) ||
    command -v "${BACKPLANE_HISTORY_CLI:-backplane-history}" >/dev/null 2>&1 || return 0
zmodload zsh/datetime 2>/dev/null || return 0

typeset -g _bph_zsh_session
_bph_zsh_session=$(python3 -c 'import secrets; print(secrets.token_hex(16))' 2>/dev/null) || return 0
[[ $_bph_zsh_session =~ '^[a-f0-9]{32}$' ]] || return 0
typeset -gi _bph_zsh_seq=0

_bph_zsh_allowed() {
    # Zsh clamps HISTSIZE=0 and negative settings to the minimum of one.
    [[ -o interactive && ! -o xtrace && -z ${CI-} && ${BACKPLANE_HISTORY_PRIVATE-0} != 1 ]] &&
        (( ${HISTSIZE:-0} > 1 ))
}

_bph_zsh_send() {
    (
        printf '%s\0' zsh "$_bph_zsh_session" "$_bph_zsh_seq" \
            "$_bph_zsh_pending" "$_bph_zsh_cwd" "${_bph_zsh_started%%.*}" "$1" "$2" |
            command nohup "${BACKPLANE_HISTORY_CLI:-backplane-history}" record >/dev/null 2>&1 &!
    ) >/dev/null 2>&1
}

_bph_zsh_preexec() {
    local result=$?
    emulate -L zsh
    unset _bph_zsh_pending _bph_zsh_started _bph_zsh_cwd
    _bph_zsh_allowed || return "$result"
    [[ -n $1 && $1 != [[:blank:]]* && $1 != *BACKPLANE_HISTORY_PRIVATE* &&
        $1 != *HISTSIZE* ]] || return "$result"
    (( ++_bph_zsh_seq ))
    typeset -g _bph_zsh_pending=$1 _bph_zsh_cwd=$PWD _bph_zsh_started=$EPOCHREALTIME
    _bph_zsh_send '' ''
    return "$result"
}

_bph_zsh_precmd() {
    local result=$? ended=$EPOCHREALTIME elapsed=''
    local -i milliseconds
    emulate -L zsh
    if _bph_zsh_allowed && [[ -n ${_bph_zsh_pending-} ]]; then
        if (( ended >= _bph_zsh_started )); then
            (( milliseconds = (ended - _bph_zsh_started) * 1000 ))
            elapsed=$milliseconds
        fi
        _bph_zsh_send "$result" "$elapsed"
    fi
    unset _bph_zsh_pending _bph_zsh_started _bph_zsh_cwd
    return "$result"
}

backplane_history_search() {
    local result=$? selected
    emulate -L zsh
    _bph_zsh_allowed || return "$result"
    [[ $BUFFER != *$'\n'* && $BUFFER != *$'\r'* ]] || return "$result"
    selected=$(printf '%s\n' "$BUFFER" |
        "${BACKPLANE_HISTORY_CLI:-backplane-history}" pick 2>/dev/null) || return "$result"
    [[ -n $selected && $selected != *$'\e'* && $selected != *$'\r'* ]] || return "$result"
    BUFFER=$selected
    CURSOR=${#BUFFER}
    zle redisplay
    return "$result"
}

backplane_history_uninstall() {
    local result=$?
    emulate -L zsh
    preexec_functions=(${preexec_functions:#_bph_zsh_preexec})
    precmd_functions=(${precmd_functions:#_bph_zsh_precmd})
    zle -D backplane_history_search 2>/dev/null
    unset _bph_zsh_installed _bph_zsh_pending _bph_zsh_started _bph_zsh_cwd
    unfunction _bph_zsh_allowed _bph_zsh_send _bph_zsh_preexec _bph_zsh_precmd \
        backplane_history_search 2>/dev/null
    return "$result"
}

typeset -ga preexec_functions precmd_functions
preexec_functions=(_bph_zsh_preexec ${preexec_functions:#_bph_zsh_preexec})
precmd_functions=(_bph_zsh_precmd ${precmd_functions:#_bph_zsh_precmd})
zle -N backplane_history_search
typeset -g _bph_zsh_installed=1
