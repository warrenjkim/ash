# shellcheck shell=bash
# Views, and everything ash draws. Sourced, not executed.
#
# A view is a pair of hidden sessions, one per client:
#   $ASH_VIEW<client pid>     holds the linked agent window (status off)
#   $ASH_UI<client pid>       2-pane wrapper: vertical sidebar | attached view
# The UI session's key-table is "ash", taking only the keys that switch agents.
# View session options:
#   @ash_pane         the agent pane on show
#   @ash_client       the client the popup belongs to
#   @ash_restore      "<window> <active pane> <zoomed>" before the view touched it
#   @ash_sidebar_pid  pid of the sidebar process to signal on redraw

[ -n "${ASH_VIEW_SH:-}" ] && return
ASH_VIEW_SH=1

. "$(dirname "${BASH_SOURCE[0]}")/agents.sh"

ASH_UI=_ash_ui_

ash_views() {
  tmux list-sessions -F '#{session_name}' 2> /dev/null | grep -E "^${ASH_VIEW}[0-9]+$"
}

# ash_view_of <session>: map a UI session name to its underlying view session.
ash_view_of() {
  case $1 in
    "$ASH_UI"*) printf '%s' "$ASH_VIEW${1#"$ASH_UI"}" ;;
    *) printf '%s' "$1" ;;
  esac
}

# ash_view_restore <view>: undo what showing a window changed (active pane, zoom).
ash_view_restore() {
  local win
  local active
  local zoomed
  read -r win active zoomed <<< "$(tmux show -t "$1" -qv @ash_restore)"

  [ -n "$win" ] && tmux display -p -t "$win" > /dev/null 2>&1 || return 0
  if [ "$zoomed" = 0 ] && [ "$(tmux display -p -t "$win" '#{window_zoomed_flag}')" = 1 ]; then
    tmux resize-pane -Z -t "$win"
  fi
  tmux select-pane -t "$active" 2> /dev/null
}

# ash_view_close <view>: put back what the view changed and drop it. Its popup
# then exits on its own.
ash_view_close() {
  local view=$1
  local ui=$ASH_UI${view#"$ASH_VIEW"}
  ash_view_restore "$view"
  tmux kill-session -t "=$ui" 2> /dev/null
  tmux kill-session -t "=$view" 2> /dev/null
}

# ash_view_show <view> <pane>: point the view at <pane>, alone and zoomed.
ash_view_show() {
  local view=$1
  local pane=$2

  local win=$(tmux display -p -t "$pane" '#{window_id}')
  ash_view_restore "$view"

  # A view holds one window. Link the new one before unlinking the old (a
  # session can't be empty); -k kills the old one only if nothing else links
  # it, which is the placeholder a new view starts with.
  local idx
  local old
  read -r idx old <<< "$(tmux display -p -t "=$view:" '#{window_index} #{window_id}')"
  if [ "$win" != "$old" ]; then
    tmux link-window -s "$win" -t "=$view:"
    tmux unlink-window -k -t "=$view:$idx"
  fi

  tmux set -t "$view" @ash_pane "$pane" \; \
    set -t "$view" @ash_restore "$win $(tmux display -p -t "$win" '#{pane_id} #{window_zoomed_flag}')"

  tmux select-pane -t "$pane"
  if [ "$(tmux display -p -t "$win" '#{window_zoomed_flag}')" = 0 ] &&
    [ "$(tmux display -p -t "$win" '#{window_panes}')" -gt 1 ]; then
    tmux resize-pane -Z -t "$pane"
  fi
}

# ash_view_status <view>: nudge the view's vertical sidebar to redraw.
ash_view_status() {
  local pid=$(tmux show -t "$1" -qv @ash_sidebar_pid 2> /dev/null)
  [ -n "$pid" ] && kill -USR1 "$pid" 2> /dev/null || true
}

# ash_sidebar_render <view>: draw the vertical list of all agents for <view>.
ash_sidebar_render() {
  local view=$1
  local cur=$(tmux show -t "$view" -qv @ash_pane 2> /dev/null)
  local out=""
  local nl=$'\n'
  local pane
  local agent
  local state
  local where
  local scolor
  while IFS=$'\t' read -r pane agent state _ where; do
    case $state in
      waiting) scolor='#fabd2f' ;;
      done) scolor='#b8bb26' ;;
      *) scolor='#a89984' ;;
    esac
    if [ "$pane" = "$cur" ]; then
      out+="$(printf ' \033[1m%s● %-6s %-8s\033[0m %s%s\033[0m' \
        "$(ash_ansi "$(ash_color "$agent")")" "$agent" "$where" \
        "$(ash_ansi "$scolor")" "$state")$nl"
    else
      out+="$(printf '   \033[2m%-6s %-8s\033[0m %s%s\033[0m' \
        "$agent" "$where" \
        "$(ash_ansi "$scolor")" "$state")$nl"
    fi
  done < <(ash_agents)
  printf '\033[H\033[2J\033[?25l%s' "$out"
}

# ash_update <pane> <state> [agent]: set the pane's state, then move views
# along and redraw. Everything that changes an agent's state goes through here.
ash_update() {
  local prev=$(tmux display -p -t "$1" '#{@agent_state}' 2> /dev/null)
  ash_set_state "$@"
  ash_release "$1" "$prev"
  ash_refresh
}

# ash_release <pane> <prev>: if <pane> just left waiting/done, move any view
# showing it on to the next queued agent. If none are queued, stay open.
ash_release() {
  local pane=$1
  local prev=$2

  case $prev in
    waiting | done) ;;
    *) return ;;
  esac
  case $(tmux display -p -t "$pane" '#{@agent_state}' 2> /dev/null) in
    waiting | done) return ;;
  esac

  local view
  for view in $(ash_views); do
    [ "$(tmux show -t "$view" -qv @ash_pane)" = "$pane" ] || continue

    local next=$(ash_queue | head -1 | cut -f1)
    [ -n "$next" ] && ash_view_show "$view" "$next"
  done
}

# Rebuild the status-bar summary ("claude (2) gemini (1) ") and every view's
# sidebar, then redraw every client.
ash_refresh() {
  local summary=""
  local name
  local count
  while read -r name count; do
    summary+="#[fg=$(ash_color "$name") bold]$name ($count)#[default] "
  done < <(ash_panes | awk -F '\t' '$3 == "waiting" || $3 == "done" { n[$2]++ } END { for (a in n) print a, n[a] }' | sort)

  tmux set -g @ash_summary "$summary"

  local view
  for view in $(ash_views); do
    ash_view_status "$view"
  done
  local client
  for client in $(tmux list-clients -F '#{client_name}'); do
    tmux refresh-client -S -t "$client"
  done
}
