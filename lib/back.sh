# shellcheck shell=bash
# The back stack: where each client was before each jump, newest last, as a
# global option @ash_back_<client pid> holding pane ids. Sourced, not
# executed.

[ -n "${ASH_BACK_SH:-}" ] && return
ASH_BACK_SH=1

. "$(dirname "${BASH_SOURCE[0]}")/agents.sh"

# TODO(back-stack-leak): a detached client's @ash_back_<pid> option is never
# removed, so they accumulate. Drop options for pids no client has (on refresh).
ash_back_push() { # <client> <pane>
  local opt="@ash_back_$(ash_client "$1" '#{client_pid}')"
  tmux set -g "$opt" "$(tmux show -gqv "$opt") $2"
}

# ash_back_pop <client>: print the newest pane that still exists, dropping it
# and any dead ones above it.
ash_back_pop() {
  local opt="@ash_back_$(ash_client "$1" '#{client_pid}')"
  # shellcheck disable=SC2207 # pane ids never contain spaces
  local stack=($(tmux show -gqv "$opt"))
  while [ "${#stack[@]}" -gt 0 ]; do
    local pane=${stack[${#stack[@]} - 1]}
    unset "stack[${#stack[@]} - 1]"
    if tmux display -p -t "$pane" > /dev/null 2>&1; then
      tmux set -g "$opt" "${stack[*]}"
      printf '%s' "$pane"
      return
    fi
  done
  tmux set -gu "$opt"
}

# ash_goto <client> <pane>: send <client> to <pane>, remembering where it was.
ash_goto() {
  ash_back_push "$1" "$(ash_client "$1" '#{pane_id}')"
  tmux switch-client -c "$1" -t "$2"
}
