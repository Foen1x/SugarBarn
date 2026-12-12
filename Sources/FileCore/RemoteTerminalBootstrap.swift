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

    startup=$(mktemp -d "${TMPDIR:-/tmp}/macosplorer-shell.XXXXXXXX") || exec "$shell" -l
    export MACOSPLORER_SHELL_STARTUP="$startup"
    cat >"$startup/osc7" <<'MACOSPLORER_OSC7'
    macosplorer_cwd() {
        printf '\033]7;file:///'
        printf '%s' "${PWD#/}" | LC_ALL=C od -An -v -tx1 | awk '{ for (i = 1; i <= NF; i++) printf "%%%s", $i }'
        printf '\007'
    }
    MACOSPLORER_OSC7
    case "${shell##*/}" in
        bash)
            cat >"$startup/bashrc" <<'MACOSPLORER_BASH'
    . "$MACOSPLORER_SHELL_STARTUP/osc7"
    command rm -f -- "$MACOSPLORER_SHELL_STARTUP/osc7" "$MACOSPLORER_SHELL_STARTUP/bashrc"
    command rmdir -- "$MACOSPLORER_SHELL_STARTUP"
    unset MACOSPLORER_SHELL_STARTUP
    if [ -r /etc/profile ]; then . /etc/profile; fi
    for file in .bash_profile .bash_login .profile .bashrc; do
        if [ -r "$HOME/$file" ]; then . "$HOME/$file"; break; fi
    done
    if [ "${BASH_VERSINFO[0]}" -ge 5 ]; then
        PROMPT_COMMAND+=(macosplorer_cwd)
    else
        PROMPT_COMMAND="${PROMPT_COMMAND:+$PROMPT_COMMAND; }macosplorer_cwd"
    fi
    MACOSPLORER_BASH
            exec "$shell" --rcfile "$startup/bashrc" -i ;;
        zsh)
            export MACOSPLORER_ORIGINAL_ZDOTDIR="${ZDOTDIR:-$HOME}"
            for event in env profile rc login; do
                printf 'macosplorer_zsh_event=%s\n' "$event" >"$startup/.zsh$event"
                cat >>"$startup/.zsh$event" <<'MACOSPLORER_ZSH'
    macosplorer_startup="$MACOSPLORER_SHELL_STARTUP"
    zshfile="$MACOSPLORER_ORIGINAL_ZDOTDIR/.zsh$macosplorer_zsh_event"
    ZDOTDIR="$MACOSPLORER_ORIGINAL_ZDOTDIR"
    if [ -r "$zshfile" ]; then . "$zshfile"; fi
    MACOSPLORER_ORIGINAL_ZDOTDIR="$ZDOTDIR"
    ZDOTDIR="$macosplorer_startup"
    MACOSPLORER_ZSH
            done
            cat >>"$startup/.zshrc" <<'MACOSPLORER_ZSHRC'
    . "$MACOSPLORER_SHELL_STARTUP/osc7"
    autoload -Uz add-zsh-hook
    add-zsh-hook precmd macosplorer_cwd
    MACOSPLORER_ZSHRC
            cat >>"$startup/.zshlogin" <<'MACOSPLORER_ZSHLOGIN'
    ZDOTDIR="$MACOSPLORER_ORIGINAL_ZDOTDIR"
    command rm -f -- "$MACOSPLORER_SHELL_STARTUP"/.zsh{env,profile,rc,login} "$MACOSPLORER_SHELL_STARTUP/osc7"
    command rmdir -- "$MACOSPLORER_SHELL_STARTUP"
    unset MACOSPLORER_SHELL_STARTUP MACOSPLORER_ORIGINAL_ZDOTDIR
    MACOSPLORER_ZSHLOGIN
            ZDOTDIR="$startup" exec "$shell" -il ;;
        *)
            export MACOSPLORER_ORIGINAL_ENV="${ENV:-}"
            cat >"$startup/shrc" <<'MACOSPLORER_SH'
    ENV="$MACOSPLORER_ORIGINAL_ENV"
    if [ -n "$ENV" ] && [ -r "$ENV" ]; then . "$ENV"; fi
    . "$MACOSPLORER_SHELL_STARTUP/osc7"
    command rm -f -- "$MACOSPLORER_SHELL_STARTUP/osc7" "$MACOSPLORER_SHELL_STARTUP/shrc"
    command rmdir -- "$MACOSPLORER_SHELL_STARTUP"
    unset MACOSPLORER_SHELL_STARTUP MACOSPLORER_ORIGINAL_ENV
    PS1='$(macosplorer_cwd)'${PS1:-'$ '}
    MACOSPLORER_SH
            ENV="$startup/shrc" exec "$shell" -il ;;
    esac
    """#
}
