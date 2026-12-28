# shellcheck shell=bash

# shellcheck disable=SC2317
if [ -z "${SF_ROOT:-}" ]; then
  export SF_ROOT="$$"
elif [ "$$" != "$SF_ROOT" ]; then
  return 0 2>/dev/null || exit 0
fi

[ -n "${SF_CTL:-}" ] || return 0 2>/dev/null || exit 0

SF_MODE="${SF_MODE:-reference}"
if [ -n "${SF_SEED:-}" ]; then
  RANDOM="$SF_SEED"
fi

__sf_crash_id=""
__sf_crash_sig=""
__sf_fired=0
__sf_end_armed=0
__sf_user_exit=""
__sf_fail_name=""
__sf_fail_k=0
__sf_fail_kind=""
__sf_fail_status=1
__sf_fail_paths=""
case "${SF_FAULT:-}" in
  crash:*:*)
    __sf_crash_sig="${SF_FAULT##*:}"
    __sf_crash_id="${SF_FAULT#crash:}"
    __sf_crash_id="${__sf_crash_id%:*}"
    ;;
  fail:*:*:*:*:*)
    # fail:<name>:<call>:<before|after>:<status>:<path>,<path>...
    __sf_rest="${SF_FAULT#fail:}"
    __sf_fail_name="${__sf_rest%%:*}"
    __sf_rest="${__sf_rest#*:}"
    __sf_fail_k="${__sf_rest%%:*}"
    __sf_rest="${__sf_rest#*:}"
    __sf_fail_kind="${__sf_rest%%:*}"
    __sf_rest="${__sf_rest#*:}"
    __sf_fail_status="${__sf_rest%%:*}"
    __sf_fail_paths="${__sf_rest#*:}"
    unset __sf_rest
    ;;
esac

SF_TRACE_FD="${SF_TRACE_FD:-87}"
eval "exec $SF_TRACE_FD>>\"\$SF_CTL/trace.log\""

__sf_self="${BASH_SOURCE[0]}"
__sf_depth=0
__sf_prefix=""
__sf_n=0
__sf_id=""
__sf_prev_arg=""

__sf_reserved=" ! [[ ]] case do done elif else esac fi for function if in select then time until while { } coproc "
__sf_builtins=" "
while read -r __sf_line; do
  __sf_bname="${__sf_line##* }"
  if [ -n "$__sf_bname" ]; then
    __sf_builtins="${__sf_builtins}${__sf_bname} "
  fi
done < <(enable -a)
unset __sf_line __sf_bname

trap() {
  local __sf_has_debug=0
  local __sf_is_query=0
  local __sf_has_exit=0
  local __sf_arg
  for __sf_arg in "$@"; do
    case "$__sf_arg" in
      -p|-l) __sf_is_query=1 ;;
      DEBUG|debug) __sf_has_debug=1 ;;
      EXIT|exit|SIGEXIT|0) __sf_has_exit=1 ;;
    esac
  done
  if [ "$__sf_has_debug" -eq 1 ] && [ "$__sf_is_query" -eq 0 ]; then
    eval "printf 'W\\t%s\\t%s\\t%s\\tdebug-trap-replaced\\n' \
      \"\$__sf_id\" \"\${BASH_SOURCE[1]}\" \"\${BASH_LINENO[0]}\" >&\$SF_TRACE_FD 2>/dev/null" || :
  fi
  if [ "$__sf_end_armed" -eq 1 ] && [ "$__sf_has_exit" -eq 1 ] && [ "$__sf_is_query" -eq 0 ]; then
    __sf_set_traps "$@"
    return
  fi
  # shellcheck disable=SC2064
  builtin trap "$@"
}

# Sets traps like the trap builtin, but keeps the end-point hook in front of any EXIT handler.
__sf_set_traps() {
  if [ "$1" = "--" ]; then
    shift
  fi
  local __sf_action
  local __sf_reset=0
  if [ "$#" -eq 1 ] || [ "$1" = "-" ]; then
    __sf_reset=1
  else
    case "$1" in
      *[!0-9]*) ;;
      *) __sf_reset=1 ;;
    esac
  fi
  if [ "$__sf_reset" -eq 1 ]; then
    __sf_action="-"
    if [ "$1" = "-" ]; then
      shift
    fi
  else
    __sf_action="$1"
    shift
  fi
  local __sf_others=()
  local __sf_sig
  for __sf_sig in "$@"; do
    case "$__sf_sig" in
      EXIT|exit|SIGEXIT|0)
        if [ "$__sf_action" = "-" ]; then
          __sf_user_exit=""
        else
          __sf_user_exit="$__sf_action"
        fi
        ;;
      *) __sf_others[${#__sf_others[@]}]="$__sf_sig" ;;
    esac
  done
  # shellcheck disable=SC2064
  builtin trap "__sf_exit_hook${__sf_user_exit:+; $__sf_user_exit}" EXIT
  if [ "${#__sf_others[@]}" -gt 0 ]; then
    builtin trap -- "$__sf_action" "${__sf_others[@]}"
  fi
}

# Writes the fault record, tells the engine the fault fired, and signals the run's process group.
__sf_fire_crash() {
  __sf_fired=1
  eval "printf 'F\\t%s\\tcrash\\t%s\\n' \"\$__sf_id\" \"\$__sf_crash_sig\" >&\$SF_TRACE_FD 2>/dev/null" || :
  printf '%s\n' "$__sf_id" 2>/dev/null >| "$SF_CTL/fault" || :
  kill -s "$__sf_crash_sig" 0
}

# Runs first in the EXIT trap while the end point is armed, and keeps the exit status. The E record names
# the boundary the DEBUG trap gave this call, so the engine can drop it, and marks where the script's own
# commands end and its EXIT handlers begin. After a fault has fired, the run is exiting from inside the
# preload, where the DEBUG trap records nothing, so there is no such boundary and no E record.
__sf_exit_hook() {
  local __sf_s=$?
  if [ "$__sf_fired" -eq 0 ]; then
    eval "printf 'E\\t%s\\t%s\\n' \"\$__sf_id\" \"\$BASH_SUBSHELL\" >&\$SF_TRACE_FD 2>/dev/null" || :
  fi
  if [ "$__sf_crash_id" = "end" ] && [ "$__sf_fired" -eq 0 ] && [ "$BASH_SUBSHELL" -eq 0 ]; then
    __sf_id="end"
    __sf_fire_crash
  fi
  return "$__sf_s"
}

# Runs a command for a failure wrapper: its stub when it has one, the real command otherwise.
__sf_call_through() {
  local __sf_base="${1##*/}"
  if declare -F "__sf_stub__$__sf_base" >/dev/null 2>&1; then
    shift
    "__sf_stub__$__sf_base" "$@"
  else
    command "$@"
  fi
}

# Stands in for the target command during a failure trial. Calls are counted in a file, so calls made in
# subshells count too; call k fails, every other call runs the real command.
__sf_fail_call() {
  local __sf_name="$1"
  shift
  local __sf_n=0
  if [ -f "$SF_CTL/fail-count" ]; then
    read -r __sf_n < "$SF_CTL/fail-count" || __sf_n=0
  fi
  __sf_n=$((__sf_n + 1))
  printf '%s\n' "$__sf_n" 2>/dev/null >| "$SF_CTL/fail-count" || :
  if [ "$__sf_n" -ne "$__sf_fail_k" ]; then
    __sf_call_through "$__sf_name" "$@"
    return
  fi
  __sf_fired=1
  local __sf_fargs=""
  local __sf_fa
  local __sf_fq
  for __sf_fa in "$@"; do
    printf -v __sf_fq '%q' "$__sf_fa"
    __sf_fargs="${__sf_fargs:+$__sf_fargs }$__sf_fq"
  done
  __sf_fargs="${__sf_fargs//$'\t'/ }"
  __sf_fargs="${__sf_fargs//$'\n'/ }"
  eval "printf 'F\\t%s\\tfail\\t%s\\t%s\\t%s\\t%s\\t%s\\n' \"\$__sf_id\" \"\$__sf_fail_name\" \"\$__sf_fail_k\" \"\$__sf_fail_kind\" \"\$__sf_fail_status\" \"\$__sf_fargs\" >&\$SF_TRACE_FD 2>/dev/null" || :
  if [ "$__sf_fail_kind" = "after" ]; then
    __sf_call_through "$__sf_name" "$@"
  else
    printf 'shellfault: injected failure of %s\n' "$__sf_name" >&2
  fi
  return "$__sf_fail_status"
}

# Appends one call of a stubbed command to the effects journal: command, arguments quoted for Bash,
# working directory and a checksum of its stdin.
__sf_journal() {
  local __sf_jcmd="$1"
  shift
  local __sf_jargs=""
  local __sf_a
  local __sf_q
  for __sf_a in "$@"; do
    printf -v __sf_q '%q' "$__sf_a"
    __sf_jargs="${__sf_jargs:+$__sf_jargs }$__sf_q"
  done
  local __sf_h="-"
  # Only piped input is read, the way a command that takes input would read it. Reading a terminal or a
  # file on stdin could take input a later command of the script expects.
  if [ -p /dev/stdin ]; then
    __sf_h="$(command cksum 2>/dev/null)" || __sf_h="-"
    __sf_h="${__sf_h%% *}"
  fi
  printf '%s\t%s\t%s\t%s\n' "$__sf_jcmd" "$__sf_jargs" "$PWD" "$__sf_h" 2>/dev/null >> "$SF_CTL/effects.log" || :
}

# The default behaviour of a stub: record the call, print the scenario's output, return its status.
__sf_stub_run() {
  local __sf_sname="$1"
  shift
  __sf_journal "$__sf_sname" "$@"
  if [ -f "$SF_STUBS_DIR/$__sf_sname.stdout" ]; then
    command cat "$SF_STUBS_DIR/$__sf_sname.stdout"
  fi
  local __sf_st=0
  if [ -f "$SF_STUBS_DIR/$__sf_sname.status" ]; then
    read -r __sf_st < "$SF_STUBS_DIR/$__sf_sname.status" || __sf_st=0
  fi
  return "$__sf_st"
}

# Whether a conditional stub applies: "remote" when an argument names a host (host:path), or a
# subcommand that must be the first argument that is not an option (git push).
__sf_stub_applies() {
  local __sf_cond="$1"
  shift
  local __sf_a
  case "$__sf_cond" in
    "") return 0 ;;
    remote)
      for __sf_a in "$@"; do
        case "$__sf_a" in
          -*) ;;
          *:*) return 0 ;;
        esac
      done
      return 1
      ;;
    *)
      # The subcommand is the first argument that is not an option. -C and -c take a value (git -C dir).
      local __sf_skip=0
      for __sf_a in "$@"; do
        if [ "$__sf_skip" -eq 1 ]; then
          __sf_skip=0
          continue
        fi
        case "$__sf_a" in
          -C|-c) __sf_skip=1; continue ;;
          -*) continue ;;
        esac
        [ "$__sf_a" = "$__sf_cond" ] && return 0
        return 1
      done
      return 1
      ;;
  esac
}

# Replaces a command with its stub, under its name and every path PATH resolves it to. A default stub is
# defined only when the command is installed, so a script that checks for it (`type -p brew`) takes the
# branch it would take without shellfault. A scenario's stub (it has a file in SF_STUBS_DIR) is always
# defined.
__sf_def_stub() {
  local __sf_name="$1"
  local __sf_cond="$2"
  case "$__sf_name" in
    ''|*[!A-Za-z0-9_.+-]*) return 0 ;;
  esac
  if [ ! -f "$SF_STUBS_DIR/$__sf_name.scenario" ] && [ ! -f "$SF_STUBS_DIR/$__sf_name.bash" ] &&
    [ ! -f "$SF_STUBS_DIR/$__sf_name.stdout" ] && [ ! -f "$SF_STUBS_DIR/$__sf_name.status" ] &&
    ! type -P "$__sf_name" >/dev/null 2>&1; then
    return 0
  fi
  if [ -f "$SF_STUBS_DIR/$__sf_name.bash" ]; then
    # shellcheck disable=SC1090
    . "$SF_STUBS_DIR/$__sf_name.bash"
    declare -F "$__sf_name" >/dev/null 2>&1 || return 0
    local __sf_body
    __sf_body="$(declare -f "$__sf_name")"
    eval "__sf_user_stub__$__sf_name${__sf_body#"$__sf_name"}"
    eval "__sf_stub__$__sf_name() { local __sf_in_stub=1; __sf_journal '$__sf_name' \"\$@\"; __sf_user_stub__$__sf_name \"\$@\"; }"
  else
    eval "__sf_stub__$__sf_name() { local __sf_in_stub=1; if __sf_stub_applies '$__sf_cond' \"\$@\"; then __sf_stub_run '$__sf_name' \"\$@\"; else command '$__sf_name' \"\$@\"; fi; }"
  fi
  eval "$__sf_name() { __sf_stub__$__sf_name \"\$@\"; }"
  local __sf_path
  while IFS= read -r __sf_path; do
    case "$__sf_path" in
      ''|*[!A-Za-z0-9_./+-]*) continue ;;
    esac
    eval "$__sf_path() { __sf_stub__$__sf_name \"\$@\"; }"
  done < <(type -a -P "$__sf_name" 2>/dev/null)
}

__sf_def_fail_wrapper() {
  case "$1" in
    ''|*[!A-Za-z0-9_./+-]*) return 0 ;;
  esac
  eval "$1() { __sf_fail_call '$1' \"\$@\"; }"
}

# Records an external command the script runs through command, exec, env, xargs or find -exec. A failure
# wrapper cannot catch those calls, so the engine lists them instead of failing them.
__sf_unwrappable() {
  local __sf_uid="$1"
  local __sf_via="$2"
  shift 2
  local __sf_t=""
  case "$__sf_via" in
    command|exec)
      while [ "$#" -gt 0 ]; do
        case "$1" in
          -v|-V) return 0 ;;
          -a) shift; [ "$#" -gt 0 ] && shift; continue ;;
          -*) shift; continue ;;
          *) __sf_t="$1"; break ;;
        esac
      done
      ;;
    env)
      while [ "$#" -gt 0 ]; do
        case "$1" in
          -u|-C|-S) shift; [ "$#" -gt 0 ] && shift; continue ;;
          -*|*=*) shift; continue ;;
          *) __sf_t="$1"; break ;;
        esac
      done
      ;;
    xargs)
      while [ "$#" -gt 0 ]; do
        case "$1" in
          -I|-n|-P|-L|-s|-d|-E|-a) shift; [ "$#" -gt 0 ] && shift; continue ;;
          -*) shift; continue ;;
          *) __sf_t="$1"; break ;;
        esac
      done
      ;;
    find)
      while [ "$#" -gt 0 ]; do
        case "$1" in
          -exec|-execdir|-ok|-okdir) __sf_t="${2:-}"; break ;;
        esac
        shift
      done
      ;;
  esac
  case "$__sf_t" in
    ''|*\$*|*\'*|*\"*|*\;*|*\|*|*\&*|*\>*|*\<*) return 0 ;;
  esac
  # A builtin, keyword or function behind command or exec is not an external call.
  case " $__sf_reserved $__sf_builtins " in
    *" $__sf_t "*) return 0 ;;
  esac
  if declare -F "$__sf_t" >/dev/null 2>&1; then
    return 0
  fi
  eval "printf 'U\\t%s\\t%s\\t%s\\n' \"\$__sf_uid\" \"\$__sf_via\" \"\$__sf_t\" >&\$SF_TRACE_FD 2>/dev/null" || :
}

__sf_trap() {
  if [ "${BASH_SOURCE[1]}" = "$__sf_self" ]; then
    return 0
  fi
  case "$BASH_COMMAND" in
    __sf_*) return 0 ;;
  esac
  if [ -n "${SF_STUBS_DIR:-}" ]; then
    case "${BASH_SOURCE[1]}" in
      "$SF_STUBS_DIR"/*) return 0 ;;
    esac
  fi

  local __sf_sub="$BASH_SUBSHELL" || :
  if [ "$__sf_sub" -gt "$__sf_depth" ]; then
    __sf_prefix="${__sf_id:-0}" || :
    __sf_n=0 || :
    __sf_depth="$__sf_sub" || :
  fi
  __sf_n=$((__sf_n + 1)) || :
  if [ -n "$__sf_prefix" ]; then
    __sf_id="${__sf_prefix}/${__sf_n}" || :
  else
    __sf_id="$__sf_n" || :
  fi

  local __sf_funcs="" || :
  local __sf_i || :
  for (( __sf_i = 1; __sf_i < ${#FUNCNAME[@]}; __sf_i++ )); do
    local __sf_fn="${FUNCNAME[$__sf_i]}" || :
    if [ "$__sf_fn" = "main" ] || [ "$__sf_fn" = "source" ]; then
      continue
    fi
    if [ -z "$__sf_funcs" ]; then
      __sf_funcs="$__sf_fn" || :
    else
      __sf_funcs="${__sf_funcs},${__sf_fn}" || :
    fi
  done

  local __sf_cmd="$BASH_COMMAND" || :
  local __sf_esc="$__sf_cmd" || :
  __sf_esc="${__sf_esc//\\/\\\\}" || :
  __sf_esc="${__sf_esc//$'\t'/\\t}" || :
  __sf_esc="${__sf_esc//$'\n'/\\n}" || :

  local __sf_src="${BASH_SOURCE[1]}" || :
  local __sf_lineno="${BASH_LINENO[0]}" || :

  eval "printf 'B\\t%s\\t%s\\t%s\\t%s\\t%s\\n' \
    \"\$__sf_id\" \"\$__sf_src\" \"\$__sf_lineno\" \"\$__sf_funcs\" \"\$__sf_esc\" >&\$SF_TRACE_FD 2>/dev/null" || :

  if [ "$__sf_fired" -eq 0 ] && [ "$__sf_id" = "$__sf_crash_id" ]; then
    __sf_fire_crash
  fi

  local __sf_rem="$__sf_cmd" || :
  while [[ "$__sf_rem" =~ ^[[:space:]]+(.*)$ ]]; do
    __sf_rem="${BASH_REMATCH[1]}" || :
  done
  local __sf_word="" || :
  while [ -n "$__sf_rem" ]; do
    # A value made by a command substitution can hold spaces without quotes. Its commands are boundaries
    # of their own, so there is no command word to find here.
    if [[ "$__sf_rem" =~ ^[a-zA-Z_][a-zA-Z0-9_]*=[^[:space:]]*(\$\(|\`) ]]; then
      break
    elif [[ "$__sf_rem" =~ ^[a-zA-Z_][a-zA-Z0-9_]*=\"[^\"]*\"(.*)$ ]]; then
      __sf_rem="${BASH_REMATCH[1]}" || :
    elif [[ "$__sf_rem" =~ ^[a-zA-Z_][a-zA-Z0-9_]*=\'[^\']*\'(.*)$ ]]; then
      __sf_rem="${BASH_REMATCH[1]}" || :
    elif [[ "$__sf_rem" =~ ^[a-zA-Z_][a-zA-Z0-9_]*=[^[:space:]]*(.*)$ ]]; then
      __sf_rem="${BASH_REMATCH[1]}" || :
    else
      if [[ "$__sf_rem" =~ ^([^[:space:]]+) ]]; then
        __sf_word="${BASH_REMATCH[1]}" || :
      fi
      break
    fi
    while [[ "$__sf_rem" =~ ^[[:space:]]+(.*)$ ]]; do
      __sf_rem="${BASH_REMATCH[1]}" || :
    done
  done

  # A command word in plain quotes, such as "/usr/bin/cp", names the same command without them.
  case "$__sf_word" in
    \"*\"|\'*\')
      if [ "${#__sf_word}" -gt 2 ]; then
        __sf_word="${__sf_word:1:${#__sf_word}-2}" || :
      fi
      ;;
  esac

  if [ -n "$__sf_word" ]; then
    case "$__sf_word" in
      *\$*)
        eval "printf 'X\\t%s\\t?\\n' \"\$__sf_id\" >&\$SF_TRACE_FD 2>/dev/null" || :
        ;;
      *)
        local __sf_is_ext=0
        if declare -F "__sf_stub__$__sf_word" >/dev/null 2>&1; then
          __sf_is_ext=1
        fi
        case " $__sf_reserved " in
          *" $__sf_word "*) ;;
          *)
            if [ "$__sf_is_ext" -eq 0 ] && ! declare -F "$__sf_word" >/dev/null 2>&1; then
              case " $__sf_builtins " in
                *" $__sf_word "*) ;;
                *)
                  if [[ "$__sf_word" == */* ]]; then
                    if [ -f "$__sf_word" ] && [ -x "$__sf_word" ]; then
                      __sf_is_ext=1
                    fi
                  elif command -v "$__sf_word" >/dev/null 2>&1; then
                    __sf_is_ext=1
                  fi
                  ;;
              esac
            fi
            ;;
        esac
        if [ "$__sf_is_ext" -eq 1 ]; then
          eval "printf 'X\\t%s\\t%s\\n' \"\$__sf_id\" \"\$__sf_word\" >&\$SF_TRACE_FD 2>/dev/null" || :
        fi
        case "$__sf_word" in
          command|exec|env|xargs|find)
            local __sf_noglob=0
            case "$-" in
              *f*) __sf_noglob=1 ;;
            esac
            set -f
            # shellcheck disable=SC2086
            __sf_unwrappable "$__sf_id" $__sf_rem
            if [ "$__sf_noglob" -eq 0 ]; then
              set +f
            fi
            ;;
        esac
        ;;
    esac
  fi
}

# `command NAME` skips functions, so it would reach the real command past its stub. This routes it to the
# stub. `command -v NAME` prints the path the command has without its stub (the name when it is not
# installed, so the script still finds the stub). Inside a stub, `command` reaches the real command, so a
# Bash stub can wrap it.
command() {
  if [ -z "${__sf_in_stub:-}" ]; then
    if [ "$#" -eq 2 ] && [ "$1" = "-v" ] && declare -F "__sf_stub__${2##*/}" >/dev/null 2>&1; then
      case "$2" in
        */*) printf '%s\n' "$2" ;;
        *) builtin type -P "$2" 2>/dev/null || printf '%s\n' "$2" ;;
      esac
      return 0
    fi
    local __sf_cn="${1-}" __sf_cs=1
    if [ "$__sf_cn" = "-p" ]; then
      __sf_cn="${2-}"
      __sf_cs=2
    fi
    case "$__sf_cn" in
      ''|-*) ;;
      *)
        if declare -F "__sf_stub__${__sf_cn##*/}" >/dev/null 2>&1; then
          shift "$__sf_cs"
          "__sf_stub__${__sf_cn##*/}" "$@"
          return
        fi
        ;;
    esac
  fi
  builtin command "$@"
}

if [ -n "${SF_STUBS:-}" ] && [ -n "${SF_STUBS_DIR:-}" ]; then
  for __sf_entry in $SF_STUBS; do
    case "$__sf_entry" in
      *:*) __sf_def_stub "${__sf_entry%%:*}" "${__sf_entry#*:}" ;;
      *) __sf_def_stub "$__sf_entry" "" ;;
    esac
  done
  unset __sf_entry
fi

if [ -n "$__sf_fail_name" ]; then
  __sf_def_fail_wrapper "$__sf_fail_name"
  __sf_p="$__sf_fail_paths"
  while [ -n "$__sf_p" ]; do
    __sf_def_fail_wrapper "${__sf_p%%,*}"
    case "$__sf_p" in
      *,*) __sf_p="${__sf_p#*,}" ;;
      *) __sf_p="" ;;
    esac
  done
  unset __sf_p
fi

if [ "$__sf_crash_id" = "end" ] || [ "${SF_MARK_END:-}" = "1" ]; then
  __sf_end_armed=1
  builtin trap '__sf_exit_hook' EXIT
fi

set -T
builtin trap '__sf_prev_arg="$_"; __sf_trap; : "$__sf_prev_arg"' DEBUG
