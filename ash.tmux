#!/usr/bin/env bash
# ash: tmux plugin entry point. Load from tmux.conf with
#   run-shell ~/.config/tmux/ash/ash.tmux
# and put #{@ash_summary} in status-right.
#
# Options (set before loading):
#   @ash-key              <prefix> key that opens the view (default: C-j)
#   @ash-back-key         <prefix> key that returns to where the last jump
#                         (C-o in a view) left (default: C-o)

DIR=$(cd "$(dirname "$0")" && pwd)
ASH="'$DIR/bin/ash'"

key=$(tmux show -gqv @ash-key)
tmux bind "${key:-C-j}" run-shell -b "$ASH open '#{client_name}' '#{session_name}'"
key=$(tmux show -gqv @ash-back-key)
tmux bind "${key:-C-o}" run-shell -b "$ASH back '#{client_name}'"

# A view's key table. Only these keys are taken; everything else goes to the
# agent, so you reply in place. <prefix> d (tmux's detach) closes a view.
# TODO(key-clash): the view takes these keys from the agent. Claude Code likely
# uses C-o (transcript/verbose toggle), and maybe C-n/C-p (input history).
# Check, and pick keys agents don't use.
tmux bind -T ash C-n run-shell -b "$ASH move '#{session_name}' 1"
tmux bind -T ash C-p run-shell -b "$ASH move '#{session_name}' -1"
tmux bind -T ash C-o run-shell -b "$ASH jump '#{session_name}'"
tmux bind -T ash C-x run-shell -b "$ASH dismiss '#{session_name}'"

# Seeing a finished turn clears it: moving to its pane, or coming back to the
# terminal while on it. A fixed hook index keeps reloads idempotent
# and leaves any other pane-focus-in hooks alone.
tmux set -g focus-events on
tmux set-hook -g 'pane-focus-in[42]' "run-shell -b \"$ASH seen '#{pane_id}' '#{session_name}'\""
tmux set-hook -g 'client-focus-in[42]' "run-shell -b \"$ASH seen '#{pane_id}' '#{session_name}'\""

tmux run-shell -b "$ASH refresh"
