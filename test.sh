#!/usr/bin/env bash
# GoogleTest-style test suite for ash on an isolated tmux server.
# Run: bash ash/test.sh [filter]
set -u

DIR=$(cd "$(dirname "$0")" && pwd)
SOCK=ash-test
HARNESS=ash-harness
TMP=$(mktemp -d)
CONF=$TMP/tmux.conf

t() { tmux -L "$SOCK" "$@"; }
h() { tmux -L "$HARNESS" -f /dev/null "$@"; }

cleanup() {
  t kill-server 2> /dev/null
  h kill-server 2> /dev/null
  rm -rf "$TMP"
}
trap cleanup EXIT
cleanup
mkdir -p "$TMP"

# --- test framework --------------------------------------------------------
case_fails=0
tests_run=0
tests_failed=0
failed_names=""

EXPECT_EQ() { # EXPECT_EQ <expected> <actual> [message]
  if [ "$1" != "$2" ]; then
    echo "  FAILURE: ${3:-EXPECT_EQ}: expected '$1', got '$2'"
    case_fails=$((case_fails + 1))
  fi
}

EXPECT_MATCH() { # EXPECT_MATCH <ere> <actual> [message]
  if ! printf '%s\n' "$2" | grep -qE "$1"; then
    echo "  FAILURE: ${3:-EXPECT_MATCH}: pattern '$1' not found in '$2'"
    case_fails=$((case_fails + 1))
  fi
}

FILTER=${1:-}
FILTER=${FILTER#--gtest_filter=}

run_test() { # run_test <Suite.Case> <func>
  local name=$1
  local fn=$2
  if [ -n "$FILTER" ]; then
    case $name in *"$FILTER"*) ;; *) return ;; esac
  fi

  tests_run=$((tests_run + 1))
  case_fails=0
  echo "[ RUN      ] $name"
  reset_fixture
  "$fn"
  if [ "$case_fails" -eq 0 ]; then
    echo "[       OK ] $name"
  else
    echo "[  FAILED  ] $name ($case_fails failed assertions)"
    tests_failed=$((tests_failed + 1))
    failed_names+="$name"$'\n'
  fi
}

# --- tmux helpers ----------------------------------------------------------
av() { TMUX=$(t display -p '#{socket_path},#{pid},0') "$DIR/bin/ash" "$@"; }
event() { # event <pane> <agent> <event>
  TMUX=$(t display -p '#{socket_path},#{pid},0') TMUX_PANE=$1 \
    "$DIR/bin/ash-event" "$2" "$3" < /dev/null
}
state() { t display -p -t "$1" '#{@agent_state}'; }
summary() { t show -gv @ash_summary; }
settle() { sleep 0.3; }
views() { t list-sessions -F '#{session_name}' | grep -cE '^_ash_[0-9]+$'; }
uis() { t list-sessions -F '#{session_name}' | grep -c '^_ash_ui_'; }
view_session() { t list-sessions -F '#{session_name}' | grep -E '^_ash_[0-9]+$'; }
ui_session() { t list-sessions -F '#{session_name}' | grep '^_ash_ui_'; }
showing() { t show -t "$(view_session)" -qv @ash_pane; }
at() { t list-clients -F '#{client_name} #{pane_id}' | awk -v c="$CL" '$1 == c { print $2 }'; }
key() {
  h send-keys -t h "$@"
  settle
}
focus() {
  h send-keys -t h -H 1b 5b "$([ "$1" = in ] && echo 49 || echo 4f)"
  settle
}

# --- server setup & per-test reset -----------------------------------------
cat > "$CONF" << EOF
set -s escape-time 10
set -g status-right "#{@ash_summary}|"
run-shell $DIR/ash.tmux
EOF

t -f "$CONF" new -d -s main -x 120 -y 30 'sleep 1000'
h new -d -s h -x 120 -y 30 "tmux -L $SOCK attach -t main"
h set -g prefix None
settle
CL=$(t list-clients -F '#{client_name}')
HOME_WIN=$(t display -p -t main:0 '#{window_id}')

reset_fixture() {
  local s
  for s in $(t list-sessions -F '#{session_name}' | grep '^_ash_'); do
    t kill-session -t "=$s" 2> /dev/null
  done
  t select-window -t "$HOME_WIN"
  local w
  for w in $(t list-windows -t main -F '#{window_id}'); do
    [ "$w" = "$HOME_WIN" ] || t kill-window -t "$w" 2> /dev/null
  done
  t set -g @ash_summary "" \; \
    set -gu "@ash_back_$(t display -p -c "$CL" '#{client_pid}')" \; \
    set -pu -t "$HOME_WIN" @agent_name \; \
    set -pu -t "$HOME_WIN" @agent_state \; \
    set -pu -t "$HOME_WIN" @agent_since
  focus in
}

# --- Events ----------------------------------------------------------------
Test_Events_LifecycleAndSummary() {
  local a=$(t neww -d -P -F '#{pane_id}' -t main 'sleep 1000')
  local b=$(t neww -d -P -F '#{pane_id}' -t main 'sleep 1000')

  event "$a" claude SessionStart
  EXPECT_EQ idle "$(state "$a")" "SessionStart -> idle"
  EXPECT_EQ "" "$(summary)" "idle shows nothing"

  event "$a" claude UserPromptSubmit
  EXPECT_EQ working "$(state "$a")" "UserPromptSubmit -> working"

  event "$a" claude Stop
  event "$b" claude Notification
  EXPECT_EQ "done" "$(state "$a")" "Stop -> done"
  EXPECT_EQ waiting "$(state "$b")" "Notification -> waiting"
  EXPECT_EQ "#[fg=#d97757 bold]claude (2)#[default] " "$(summary)" "summary counts per agent"
  settle
  EXPECT_EQ "claude (2) |" "$(h capture-pane -p -t h | tail -1 | grep -o 'claude.*|')" "status bar renders"

  local c=$(t neww -d -P -F '#{pane_id}' -t main 'sleep 1000')
  t set -p -t "$c" @agent_name gemini \; set -p -t "$c" @agent_state "done"
  av refresh
  EXPECT_EQ "#[fg=#d97757 bold]claude (2)#[default] #[fg=default bold]gemini (1)#[default] " \
    "$(summary)" "unknown agent color falls back to default"
  t kill-pane -t "$c"

  local since=$(t display -p -t "$b" '#{@agent_since}')
  sleep 1
  event "$b" claude Notification
  EXPECT_EQ "$since" "$(t display -p -t "$b" '#{@agent_since}')" "repeat state keeps since"

  event "$a" claude SessionEnd
  event "$b" claude SessionEnd
  EXPECT_EQ "" "$(t display -p -t "$b" '#{@agent_name}#{@agent_state}')" "SessionEnd unregisters"
  EXPECT_EQ "" "$(summary)" "summary empties"
}

Test_Events_WatchedAndFocus() {
  local a=$(t neww -d -P -F '#{pane_id}' -t main 'sleep 1000')
  event "$a" claude Stop
  EXPECT_EQ "done" "$(state "$a")" "unwatched pane is done"

  t select-window -t "$a"
  settle
  EXPECT_EQ idle "$(state "$a")" "viewing a done pane clears it"

  event "$a" claude Stop
  EXPECT_EQ idle "$(state "$a")" "done while watched stays idle"

  focus out
  EXPECT_EQ 0 "$(t list-clients -F '#{client_flags}' | grep -c focused)" "focus out unfocuses client"
  event "$a" claude Stop
  EXPECT_EQ "done" "$(state "$a")" "done in unfocused terminal is queued"

  focus in
  EXPECT_EQ idle "$(state "$a")" "focus in clears queued done pane"
}

Test_Events_InvalidAndOutsideTmux() {
  local a=$(t neww -d -P -F '#{pane_id}' -t main 'sleep 1000')
  event "$a" claude SessionStart

  event "$a" claude NoSuchEvent
  event "$a" claude color
  event "$a" claude PATH
  event "$a" nosuchagent Stop
  event "$a" '../lib/agents.sh' Stop
  EXPECT_EQ idle "$(state "$a")" "invalid events and adapters are ignored"

  env -u TMUX "$DIR/bin/ash-event" claude Stop < /dev/null
  EXPECT_EQ 0 "$?" "outside tmux exits 0"
}

# --- Bindings --------------------------------------------------------------
Test_Bindings_KeySetup() {
  EXPECT_EQ 1 "$(t list-keys -T prefix C-j | grep -c 'ash.* open')" "C-j bound to open"
  EXPECT_EQ 1 "$(t list-keys -T prefix C-o | grep -c 'ash.* back')" "C-o bound to back"
  EXPECT_EQ 0 "$(t list-keys -T prefix j 2> /dev/null | grep -c 'ash')" "j left alone"
  EXPECT_EQ 0 "$(t list-keys -T prefix C-l 2> /dev/null | grep -c 'ash')" "C-l not bound"
  EXPECT_EQ 0 "$(t list-keys -T prefix 'C-]' 2> /dev/null | grep -c 'ash')" "no mode toggle"
}

# --- View ------------------------------------------------------------------
Test_View_OpenInteractAndClose() {
  av open "$CL" main
  EXPECT_EQ 0 "$(views)" "no agents opens nothing"

  local log=$TMP/view.log
  local d=$(t neww -d -P -F '#{pane_id}' -t main "cat > $log")
  local shell_pane=$(t split-window -d -P -F '#{pane_id}' -t "$d" 'sleep 1000')
  t select-pane -t "$shell_pane"
  event "$d" claude Notification

  av open "$CL" main &
  settle
  local view=$(view_session)
  local ui=$(ui_session)
  EXPECT_EQ 1 "$(views)" "waiting agent opens a view"
  EXPECT_EQ "$(t display -p -t "$d" '#{window_id}')" "$(t display -p -t "=$view:" '#{window_id}')" "links agent window"
  EXPECT_EQ 1 "$(t list-windows -t "=$view" | wc -l | tr -d ' ')" "holds only agent window"
  EXPECT_EQ 0 "$(t list-panes -a -F '#{pane_start_command}' | grep -c 86400)" "placeholder window gone"
  EXPECT_EQ "$d 1" "$(t display -p -t "=$view:" '#{pane_id} #{window_zoomed_flag}')" "agent pane zoomed"
  EXPECT_EQ 1 "$(t list-clients -F '#{session_name}' | grep -cE '^_ash_[0-9]+$')" "client attached to view"
  EXPECT_EQ "off off" "$(t show -t "$view" -qv status) $(t show -t "$ui" -qv status)" "horizontal status bar off"

  key "yes please" Enter
  EXPECT_EQ "yes please" "$(cat "$log")" "typing reaches agent"
  EXPECT_EQ waiting "$(state "$d")" "seeing in view does not dismiss"

  key C-b C-j
  EXPECT_EQ "1 ash" "$(views) $(t show -t "$ui" -qv key-table)" "C-j inside view does nothing"

  event "$d" claude PostToolUse
  settle
  EXPECT_EQ "1 1" "$(views) $(uis)" "addressing last agent keeps view open"

  t detach-client -s "=$ui"
  settle
  EXPECT_EQ "0 0" "$(views) $(uis)" "detach cleans up view and ui"
  EXPECT_EQ 1 "$(t list-clients | wc -l | tr -d ' ')" "popup client gone"
  EXPECT_EQ 0 "$(t display -p -t "$d" '#{pane_dead}')" "agent window survives"
  EXPECT_EQ 0 "$(t display -p -t "$d" '#{window_zoomed_flag}')" "zoom restored"
  EXPECT_EQ "$shell_pane" "$(t list-panes -t "$d" -F '#{pane_active} #{pane_id}' | awk '$1 == 1 { print $2 }')" "active pane restored"

  event "$d" claude Stop
  av open "$CL" main &
  settle
  EXPECT_EQ 1 "$(views)" "done agent opens a view"
  EXPECT_EQ "done" "$(state "$d")" "done not cleared by view"
  key C-b d
  EXPECT_EQ "0 0" "$(views) $(uis)" "<prefix> d closes view"
  EXPECT_EQ "done" "$(state "$d")" "unaddressed agent stays done"
}

Test_View_SwitchDismissAndRelease() {
  local log_d=$TMP/d.log
  local log_e=$TMP/e.log
  local d=$(t neww -d -P -F '#{pane_id}' -t main "cat > $log_d")
  local e=$(t neww -d -P -F '#{pane_id}' -t main "cat > $log_e")
  local f=$(t split-window -d -P -F '#{pane_id}' -t "$e" 'sleep 1000')
  # Ranked: e (waiting, 200), f (waiting, 300), d (done, 100).
  event "$d" claude Stop
  event "$e" claude Notification
  event "$f" claude Notification
  t set -p -t "$d" @agent_since 100 \; set -p -t "$e" @agent_since 200 \; set -p -t "$f" @agent_since 300

  av open "$CL" main &
  settle
  settle
  local view=$(view_session)
  EXPECT_EQ "$e" "$(showing)" "starts on top-ranked agent"
  local screen=$(h capture-pane -p -t h)
  EXPECT_MATCH '● claude main:[0-9.]* *waiting' "$screen" "sidebar renders active agent"
  EXPECT_MATCH 'claude main:[0-9.]* *done' "$screen" "sidebar lists other agents"

  key "hi" Enter
  EXPECT_EQ "hi" "$(cat "$log_e")" "typing goes to shown agent"
  key Escape
  EXPECT_EQ 1 "$(views)" "Esc goes to agent, not view"

  key C-n
  EXPECT_EQ "$f" "$(showing)" "C-n moves within window"
  EXPECT_EQ "$f 1" "$(t display -p -t "=$view:" '#{pane_id} #{window_zoomed_flag}')" "split pane zoomed"
  key C-n
  EXPECT_EQ "$d" "$(showing)" "C-n moves across windows"
  EXPECT_EQ 0 "$(t display -p -t "$e" '#{window_zoomed_flag}')" "leaving window restores zoom"
  key C-n
  EXPECT_EQ "$d" "$(showing)" "C-n stops at end"
  key C-p
  EXPECT_EQ "$f" "$(showing)" "C-p moves back across windows"
  key C-p
  EXPECT_EQ "$e" "$(showing)" "C-p moves back"
  key C-p
  EXPECT_EQ "$e" "$(showing)" "C-p stops at start"

  key C-n
  key C-n
  key x y z Enter
  EXPECT_EQ "xyz" "$(tail -1 "$log_d")" "typing reaches newly shown agent"
  key Up Down j k
  EXPECT_EQ "$d" "$(showing)" "arrows and letters do not switch agents"

  key C-x
  EXPECT_EQ idle "$(state "$d")" "C-x dismisses to idle"
  EXPECT_EQ "$e" "$(showing)" "after dismiss, top queued is shown"

  # Idle/working transitions stay open; done in view stays done.
  key C-n
  key C-n
  EXPECT_EQ "$d" "$(showing)" "C-n reaches idle agent"
  event "$d" claude UserPromptSubmit
  settle
  EXPECT_EQ "$d" "$(showing)" "starting work on idle keeps view open"
  event "$d" claude Stop
  settle
  EXPECT_EQ "done" "$(state "$d")" "done while shown in view stays done"
  event "$d" claude UserPromptSubmit
  settle

  key C-p
  key C-p
  event "$e" claude PostToolUse
  settle
  EXPECT_EQ "$f" "$(showing)" "addressing waiting advances to next queued"
  event "$e" claude Notification
  event "$f" claude PostToolUse
  settle
  EXPECT_EQ "$e" "$(showing)" "advances to remaining queued agent"

  key C-b d
  EXPECT_EQ "0 0" "$(views) $(uis)" "<prefix> d closes view"
}

# --- Back stack ------------------------------------------------------------
Test_Back_JumpAndStack() {
  local e=$(t neww -d -P -F '#{pane_id}' -t main 'sleep 1000')
  local f=$(t split-window -d -P -F '#{pane_id}' -t "$e" 'sleep 1000')
  event "$e" claude Notification
  event "$f" claude Notification
  t set -p -t "$e" @agent_since 100 \; set -p -t "$f" @agent_since 200

  local before=$(at)
  av open "$CL" main &
  settle
  settle
  key C-o
  EXPECT_EQ "0 0" "$(views) $(uis)" "C-o closes view"
  EXPECT_EQ "$e main:$(t display -p -t "$e" '#{window_index}')" \
    "$(t list-clients -F '#{pane_id} #{session_name}:#{window_index}')" "C-o jumps to real pane"
  EXPECT_EQ 0 "$(t display -p -t "$e" '#{window_zoomed_flag}')" "jump unzooms window"
  EXPECT_EQ "$e" "$(t list-panes -t "$e" -F '#{pane_active} #{pane_id}' | awk '$1 == 1 { print $2 }')" "jump focuses pane"
  EXPECT_EQ waiting "$(state "$e")" "jump leaves agent queued"

  key C-b C-o
  EXPECT_EQ "$before" "$(at)" "<prefix> C-o returns to previous pane"
  key C-b C-o
  EXPECT_EQ "$before" "$(at)" "back on empty stack stays put"

  # Multi-jump stack walk.
  av open "$CL" main &
  settle
  settle
  key C-n
  key C-o
  EXPECT_EQ "$f" "$(at)" "first jump lands on f"
  av open "$CL" main &
  settle
  settle
  key C-o
  EXPECT_EQ "$e" "$(at)" "second jump lands on e"
  key C-b C-o
  EXPECT_EQ "$f" "$(at)" "back walks stack to f"
  key C-b C-o
  EXPECT_EQ "$before" "$(at)" "back walks stack to start"

  # Dead panes skipped on back.
  local g=$(t neww -P -F '#{pane_id}' -t main 'sleep 1000')
  settle
  av open "$CL" main &
  settle
  settle
  key C-o
  t kill-pane -t "$g"
  key C-b C-o
  EXPECT_EQ "$e" "$(at)" "back skips dead panes"
  EXPECT_EQ "" "$(t show -gqv "@ash_back_$(t display -p -c "$CL" '#{client_pid}')")" "stack empties"
}

# --- Discovery & Adapters --------------------------------------------------
Test_Discover_ClaudeProcesses() {
  local bin=$TMP/bin_claude
  mkdir -p "$bin/js"
  ln -s /bin/sleep "$bin/claude"
  printf '#!/bin/sh\nsleep 1000\n' > "$bin/js/claude"
  chmod +x "$bin/js/claude"

  local i=$(t neww -d -P -F '#{pane_id}' -t main "$bin/claude 1000")
  local j=$(t neww -d -P -F '#{pane_id}' -t main "sh -c '$bin/claude 1000; sleep 1000'")
  local w=$(t neww -d -P -F '#{pane_id}' -t main "sh -c '$bin/claude 1000; sleep 1000'")
  local k=$(t neww -d -P -F '#{pane_id}' -t main 'sleep 1000')
  local l=$(t neww -d -P -F '#{pane_id}' -t main "$bin/js/claude")
  local e=$(t neww -d -P -F '#{pane_id}' -t main 'sleep 1000')
  event "$e" claude Notification
  sleep 0.5
  av refresh

  EXPECT_EQ "claude idle" "$(t display -p -t "$i" '#{@agent_name} #{@agent_state}')" "binary discovered"
  EXPECT_EQ "claude idle" "$(t display -p -t "$j" '#{@agent_name} #{@agent_state}')" "discovered under shell"
  EXPECT_EQ "claude idle" "$(t display -p -t "$l" '#{@agent_name} #{@agent_state}')" "discovered via interpreter"
  EXPECT_EQ "" "$(t display -p -t "$k" '#{@agent_name}')" "non-agent pane untouched"

  event "$w" claude UserPromptSubmit
  pkill -f "$bin/claude 1000"
  sleep 0.5
  av refresh
  EXPECT_EQ "" "$(t display -p -t "$j" '#{@agent_name}')" "exited idle agent dropped"
  EXPECT_EQ "" "$(t display -p -t "$w" '#{@agent_name}')" "exited working agent dropped"
  EXPECT_EQ waiting "$(state "$e")" "waiting agent never dropped"
}

Test_Adapter_Agy() {
  local bin=$TMP/bin_agy
  mkdir -p "$bin"
  ln -s /bin/sleep "$bin/agy"
  local m=$(t neww -d -P -F '#{pane_id}' -t main "$bin/agy 1000")
  sleep 0.5
  av refresh

  EXPECT_EQ "agy idle" "$(t display -p -t "$m" '#{@agent_name} #{@agent_state}')" "discovered by process"
  event "$m" agy PreInvocation
  EXPECT_EQ working "$(state "$m")" "PreInvocation -> working"
  event "$m" agy PostToolUse
  EXPECT_EQ working "$(state "$m")" "PostToolUse -> working"
  event "$m" agy Stop
  EXPECT_EQ "done" "$(state "$m")" "Stop -> done"
  EXPECT_MATCH '#\[fg=#537fc4 bold\]agy \(1\)#\[default\]' "$(summary)" "summary uses official color"
  event "$m" agy SessionStart
  EXPECT_EQ idle "$(state "$m")" "SessionStart -> idle"
}

# --- runner ----------------------------------------------------------------
echo "[==========] Running ash tests."
run_test Events.LifecycleAndSummary Test_Events_LifecycleAndSummary
run_test Events.WatchedAndFocus Test_Events_WatchedAndFocus
run_test Events.InvalidAndOutsideTmux Test_Events_InvalidAndOutsideTmux
run_test Bindings.KeySetup Test_Bindings_KeySetup
run_test View.OpenInteractAndClose Test_View_OpenInteractAndClose
run_test View.SwitchDismissAndRelease Test_View_SwitchDismissAndRelease
run_test Back.JumpAndStack Test_Back_JumpAndStack
run_test Discover.ClaudeProcesses Test_Discover_ClaudeProcesses
run_test Adapter.Agy Test_Adapter_Agy

echo "[==========] $tests_run tests ran."
echo "[  PASSED  ] $((tests_run - tests_failed)) tests."
if [ "$tests_failed" -gt 0 ]; then
  echo "[  FAILED  ] $tests_failed tests, listed below:"
  printf '%s' "$failed_names" | sed 's/^/[  FAILED  ] /'
  exit 1
fi
