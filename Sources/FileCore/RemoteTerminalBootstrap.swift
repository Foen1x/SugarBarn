import Foundation

enum RemoteTerminalBootstrap {
    static func command(directory: RemotePath) -> String {
        "cd " + TerminalQuoting.word(directory.absolute) + " && " + script
    }

    private static let script = #"""
    shell=${SHELL:-/bin/sh}
    case "${shell##*/}" in
        bash|zsh|sh|dash|ash|ksh) ;;
        *) exec "$shell" -l ;;
    esac

    startup=$(mktemp -d "${TMPDIR:-/tmp}/sugarbarn-shell.XXXXXXXX") || exec "$shell" -l
    export SUGARBARN_SHELL_STARTUP="$startup"
    cat >"$startup/osc7" <<'SUGARBARN_OSC7'
    sugarbarn_cwd() {
        printf '\033]7;file:///'
        printf '%s' "${PWD#/}" | LC_ALL=C od -An -v -tx1 | awk '{ for (i = 1; i <= NF; i++) printf "%%%s", $i }'
        printf '\007'
    }
    SUGARBARN_OSC7
    case "${shell##*/}" in
        bash)
            cat >"$startup/bashrc" <<'SUGARBARN_BASH'
    . "$SUGARBARN_SHELL_STARTUP/osc7"
    command rm -f -- "$SUGARBARN_SHELL_STARTUP/osc7" "$SUGARBARN_SHELL_STARTUP/bashrc"
    command rmdir -- "$SUGARBARN_SHELL_STARTUP"
    unset SUGARBARN_SHELL_STARTUP
    if [ -r /etc/profile ]; then . /etc/profile; fi
    for file in .bash_profile .bash_login .profile .bashrc; do
        if [ -r "$HOME/$file" ]; then . "$HOME/$file"; break; fi
    done
    if [ "${BASH_VERSINFO[0]}" -ge 5 ]; then
        PROMPT_COMMAND+=(sugarbarn_cwd)
    else
        PROMPT_COMMAND="${PROMPT_COMMAND:+$PROMPT_COMMAND; }sugarbarn_cwd"
    fi
    SUGARBARN_BASH
            exec "$shell" --rcfile "$startup/bashrc" -i ;;
        zsh)
            export SUGARBARN_ORIGINAL_ZDOTDIR="${ZDOTDIR:-$HOME}"
            for event in env profile rc login; do
                printf 'sugarbarn_zsh_event=%s\n' "$event" >"$startup/.zsh$event"
                cat >>"$startup/.zsh$event" <<'SUGARBARN_ZSH'
    sugarbarn_startup="$SUGARBARN_SHELL_STARTUP"
    zshfile="$SUGARBARN_ORIGINAL_ZDOTDIR/.zsh$sugarbarn_zsh_event"
    ZDOTDIR="$SUGARBARN_ORIGINAL_ZDOTDIR"
    if [ -r "$zshfile" ]; then . "$zshfile"; fi
    SUGARBARN_ORIGINAL_ZDOTDIR="$ZDOTDIR"
    ZDOTDIR="$sugarbarn_startup"
    SUGARBARN_ZSH
            done
            cat >>"$startup/.zshrc" <<'SUGARBARN_ZSHRC'
    . "$SUGARBARN_SHELL_STARTUP/osc7"
    autoload -Uz add-zsh-hook
    add-zsh-hook precmd sugarbarn_cwd
    SUGARBARN_ZSHRC
            cat >>"$startup/.zshlogin" <<'SUGARBARN_ZSHLOGIN'
    ZDOTDIR="$SUGARBARN_ORIGINAL_ZDOTDIR"
    command rm -f -- "$SUGARBARN_SHELL_STARTUP"/.zsh{env,profile,rc,login} "$SUGARBARN_SHELL_STARTUP/osc7"
    command rmdir -- "$SUGARBARN_SHELL_STARTUP"
    unset SUGARBARN_SHELL_STARTUP SUGARBARN_ORIGINAL_ZDOTDIR
    SUGARBARN_ZSHLOGIN
            ZDOTDIR="$startup" exec "$shell" -il ;;
        *)
            export SUGARBARN_ORIGINAL_ENV="${ENV:-}"
            cat >"$startup/shrc" <<'SUGARBARN_SH'
    ENV="$SUGARBARN_ORIGINAL_ENV"
    if [ -n "$ENV" ] && [ -r "$ENV" ]; then . "$ENV"; fi
    . "$SUGARBARN_SHELL_STARTUP/osc7"
    command rm -f -- "$SUGARBARN_SHELL_STARTUP/osc7" "$SUGARBARN_SHELL_STARTUP/shrc"
    command rmdir -- "$SUGARBARN_SHELL_STARTUP"
    unset SUGARBARN_SHELL_STARTUP SUGARBARN_ORIGINAL_ENV
    PS1='$(sugarbarn_cwd)'${PS1:-'$ '}
    SUGARBARN_SH
            ENV="$startup/shrc" exec "$shell" -il ;;
    esac
    """#
}
