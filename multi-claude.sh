#!/usr/bin/env bash
set -euo pipefail

PANES="${1:-1}"
DIR="${2:-$(pwd)}"

if [[ "$PANES" -lt 1 || "$PANES" -gt 4 ]]; then
  echo "Usage: $(basename "$0") [panes 1-4] [directory]"
  exit 1
fi

if [[ ! -d "$DIR" ]]; then
  echo "Error: '$DIR' is not a directory"
  exit 1
fi

SESSION="claude-multi"

# Reattach if session already exists
if tmux has-session -t "$SESSION" 2>/dev/null; then
  echo "Session '$SESSION' already exists. Reattaching..."
  tmux attach -t "$SESSION"
  exit 0
fi

tmux new-session -d -s "$SESSION" -c "$DIR"
tmux send-keys -t "$SESSION" "claude" Enter

# Label first pane
tmux select-pane -t "$SESSION" -T "claude-1"

for ((i = 2; i <= PANES; i++)); do
  if [[ "$PANES" -eq 2 ]]; then
    tmux split-window -h -t "$SESSION" -c "$DIR"
  else
    tmux split-window -t "$SESSION" -c "$DIR"
    tmux select-layout -t "$SESSION" tiled
  fi
  tmux send-keys -t "$SESSION" "claude" Enter
  tmux select-pane -t "$SESSION" -T "claude-$i"
done

# Mouse support
tmux set-option -t "$SESSION" mouse on

# Scroll buffer
tmux set-option -t "$SESSION" history-limit 10000

# Pane border labels
tmux set-option -t "$SESSION" pane-border-status top
tmux set-option -t "$SESSION" pane-border-format " #{pane_title} "
tmux set-option -t "$SESSION" pane-border-style "fg=#444444"
tmux set-option -t "$SESSION" pane-active-border-style "fg=cyan"

# Clean status bar
tmux set-option -t "$SESSION" status-style "bg=#1a1a1a,fg=#888888"
tmux set-option -t "$SESSION" status-left " #S "
tmux set-option -t "$SESSION" status-left-style "bg=cyan,fg=black,bold"
tmux set-option -t "$SESSION" status-right " #{pane_current_path} "
tmux set-option -t "$SESSION" status-right-style "fg=#666666"

# Ctrl-b S to toggle sync panes (type in all panes at once)
tmux bind-key -T prefix t set-window-option synchronize-panes

tmux attach -t "$SESSION"
