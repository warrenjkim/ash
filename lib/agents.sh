# shellcheck shell=bash
# Agent panes: their state, how to find them, and the clients watching them.
# Sourced, not executed.
#
# State lives entirely in tmux, on the agent's pane:
#   @agent_name   claude, gemini, ...
#   @agent_state  idle | working | waiting | done
#   @agent_since  epoch seconds when the pane entered @agent_state
# Unset options mean "not an agent pane". Closing a pane drops its state.

[ -n "${ASH_AGENTS_SH:-}" ] && return
ASH_AGENTS_SH=1

ASH_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)
ASH_VIEW=_ash_

# ash_color <agent>: the adapter's color= line, or the default status color.
ash_color() {
  local color=$(sed -n 's/^color=//p' "$ASH_DIR/adapters/$1" 2> /dev/null)
  printf '%s' "${color:-default}"
}

# ash_ansi <#rrggbb>: the terminal escape for that foreground color, or nothing.
ash_ansi() {
  case $1 in
    '#'??????) printf '\033[38;2;%d;%d;%dm' "0x${1:1:2}" "0x${1:3:2}" "0x${1:5:2}" ;;
  esac
}

# Every agent pane once, as tab-separated
#   <pane> <agent> <state> <since> <where>
# where <where> is its real "session:window", never a view, with ".pane" only
# when the window is split. Linked windows list a pane once per session; the
# view's copy is skipped, and any other duplicate is dropped.
ash_panes() {
  tmux list-panes -a -F '#{pane_id}	#{@agent_name}	#{@agent_state}	#{@agent_since}	#{session_name}:#{window_index}#{?#{>:#{window_panes},1},.#{pane_index},}' |
    awk -F '\t' -v v="$ASH_VIEW" '$2 != "" && index($5, v) != 1 && !seen[$1]++'
}

# ash_panes, the ones that need you first (waiting, done, working, idle), oldest
# first within each.
ash_agents() {
  ash_panes | awk -F '\t' -v OFS='\t' '{
        rank = $3 == "waiting" ? 0 : $3 == "done" ? 1 : $3 == "working" ? 2 : 3
        print rank, $0
    }' | sort -t "$(printf '\t')" -n -k1,1 -k5,5 | cut -f2-
}

# ash_discover: hooks only see an agent once it does something, so also find
# agents by process. A pane running a program named in an adapter's process=
# line is registered (idle) if untracked; a pane whose agent has exited is
# dropped unless it needs you (waiting/done).
ash_discover() {
  local adapter
  local name
  local specs=""
  for adapter in "$ASH_DIR"/adapters/*; do
    name=$(sed -n 's/^process=//p' "$adapter")
    [ -n "$name" ] && specs+="$name=${adapter##*/} "
  done
  [ -n "$specs" ] || return

  local pane
  local state
  local agent
  while read -r pane state agent; do
    ash_set_state "$pane" "$state" "$agent"
  done < <(awk -v specs="$specs" '
        BEGIN {
            n = split(specs, pairs, " ")
            for (i = 1; i <= n; i++) {
                if (split(pairs[i], kv, "=") == 2) {
                    proc[kv[1]] = kv[2]
                    tracked[kv[2]] = 1
                }
            }
        }
        # The program, or the script an interpreter runs ("node /.../claude").
        function match_agent(word,  w, k) {
            k = split(word, w, "/")
            return (w[k] in proc) ? proc[w[k]] : ""
        }
        FNR == NR {
            par[$1] = $2
            a = match_agent($3)
            if (a == "" && $4 ~ /\//) a = match_agent($4)
            if (a != "") hit[$1] = a
            next
        }
        !marked {
            # Every process with a matching descendant (or itself matching).
            for (p in hit) {
                a = hit[p]
                for (q = p; q != "" && !((q SUBSEP a) in up); q = par[q]) {
                    up[q, a] = 1
                    if (!(q in first)) first[q] = a
                }
            }
            marked = 1
        }
        $3 == "-" && ($2 in first) { print $1, "idle", first[$2] }
        ($3 in tracked) && $4 != "waiting" && $4 != "done" && !(($2 SUBSEP $3) in up) { print $1, "gone", $3 }
        ' <(ps -A -o pid= -o ppid= -o command=) \
    <(tmux list-panes -a -F '#{pane_id} #{pane_pid} #{?@agent_name,#{@agent_name},-} #{?@agent_state,#{@agent_state},-}' | sort -u))
}

# The ash_agents that need you (waiting or done), in canonical order.
ash_queue() {
  ash_agents | awk -F '\t' '$3 == "waiting" || $3 == "done"'
}

# ash_client <client> <format>: expand <format> for that client. (display -c
# only picks where output goes; it doesn't make that client's pane current.)
ash_client() {
  tmux list-clients -F "#{client_name} $2" | awk -v c="$1" '$1 == c { print $2 }'
}

# Panes some client is currently looking at: its pane, in a terminal that has
# focus (tmux knows with focus-events on). A pane selected in a terminal
# you've switched away from isn't being looked at. View sessions (_ash_*) are
# excluded to stay consistent with `ash seen` (looking through a view isn't
# addressing the agent).
ash_watched() {
  tmux list-clients -F '#{?#{m:*focused*,#{client_flags}},#{session_name}	#{pane_id},}' 2> /dev/null |
    awk -F '\t' -v v="$ASH_VIEW" 'NF == 2 && index($1, v) != 1 { print $2 }'
}

# ash_set_state <pane> <state> [agent]: <agent> names a pane becoming an
# agent; an existing one keeps its name.
ash_set_state() {
  local pane=$1
  local state=$2
  local agent=$3

  if [ "$state" = gone ]; then
    tmux set -pu -t "$pane" @agent_name \; \
      set -pu -t "$pane" @agent_state \; \
      set -pu -t "$pane" @agent_since
    return
  fi

  # A turn that ends while you're watching it needs no notification.
  if [ "$state" = "done" ] && ash_watched | grep -qxF "$pane"; then
    state=idle
  fi

  # Keep @agent_since when the state doesn't change, so queue order holds.
  [ "$(tmux display -p -t "$pane" '#{@agent_state}')" = "$state" ] && return

  tmux set -p -t "$pane" @agent_state "$state" \; \
    set -p -t "$pane" @agent_since "$(date +%s)"
  if [ -n "$agent" ]; then
    tmux set -p -t "$pane" @agent_name "$agent"
  fi
}
