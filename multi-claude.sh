#!/usr/bin/env bash
set -euo pipefail

# ── Constants ────────────────────────────────────────────────────────────────
SESSION="claude-multi"
TEAM_DIR=".claude-team"
WORKTREE_DIR=".worktrees"

# ── ANSI ─────────────────────────────────────────────────────────────────────
B='\033[1m'  D='\033[2m'  NC='\033[0m'
R='\033[31m' G='\033[32m' Y='\033[33m' C='\033[36m' M='\033[35m'

# ── Usage ────────────────────────────────────────────────────────────────────
usage() {
  cat <<EOF
Usage: $(basename "$0") [agents 1-6] [directory] [--no-worktree]
       $(basename "$0") clean [directory]

Commands:
  <N> <dir>    Launch N Claude agents + coordinator pane
  clean <dir>  Remove worktrees and .claude-team/ from directory

Options:
  --no-worktree  All agents share the same directory (no git worktree isolation)
EOF
  exit 1
}

# ── Clean subcommand ─────────────────────────────────────────────────────────
do_clean() {
  local dir="${1:-.}"
  dir="$(cd "$dir" && pwd)"

  if [[ ! -d "$dir/$TEAM_DIR" && ! -d "$dir/$WORKTREE_DIR" ]]; then
    echo "Nothing to clean in $dir"
    exit 0
  fi

  # Show what would be deleted
  if [[ -d "$dir/$WORKTREE_DIR" ]]; then
    printf "${B}${Y}Worktrees:${NC}\n"
    for wt in "$dir/$WORKTREE_DIR"/agent-*; do
      [[ -d "$wt" ]] || continue
      local name; name=$(basename "$wt")
      printf "  ${C}%s${NC}" "$name"
      if git -C "$wt" diff --stat --quiet 2>/dev/null; then
        printf "  ${G}(clean)${NC}\n"
      else
        printf "  ${R}(has uncommitted changes)${NC}\n"
        git -C "$wt" diff --stat 2>/dev/null | sed 's/^/    /'
      fi
    done
  fi

  if [[ -d "$dir/$TEAM_DIR" ]]; then
    printf "${B}${Y}Team files:${NC} %s\n" "$dir/$TEAM_DIR"
  fi

  printf "\n${B}Remove all? [y/N]${NC} "
  read -r confirm
  [[ "$confirm" =~ ^[yY] ]] || { echo "Aborted."; exit 0; }

  # Remove worktrees via git
  if [[ -d "$dir/$WORKTREE_DIR" ]]; then
    for wt in "$dir/$WORKTREE_DIR"/agent-*; do
      [[ -d "$wt" ]] || continue
      local name; name=$(basename "$wt")
      local branch="$name"
      git -C "$dir" worktree remove --force "$wt" 2>/dev/null || rm -rf "$wt"
      git -C "$dir" branch -D "$branch" 2>/dev/null || true
      printf "  ${D}removed %s${NC}\n" "$name"
    done
    rmdir "$dir/$WORKTREE_DIR" 2>/dev/null || true
  fi

  # Remove team directory
  if [[ -d "$dir/$TEAM_DIR" ]]; then
    rm -rf "$dir/$TEAM_DIR"
    printf "  ${D}removed %s${NC}\n" "$TEAM_DIR"
  fi

  printf "${G}Clean complete.${NC}\n"
  exit 0
}

# ── Generate coord.sh ────────────────────────────────────────────────────────
generate_coord_sh() {
  local dir="$1"
  local agents="$2"
  local use_worktree="$3"

  cat > "$dir/$TEAM_DIR/coord.sh" <<'COORD_EOF'
#!/usr/bin/env bash
# ── Coordinator helper functions ─────────────────────────────────────────────
# Sourced automatically in the coordinator pane.

_SESSION="claude-multi"
_TEAM_DIR=".claude-team"
_WORKTREE_DIR=".worktrees"
_B='\033[1m'  _D='\033[2m'  _NC='\033[0m'
_R='\033[31m' _G='\033[32m' _Y='\033[33m' _C='\033[36m' _M='\033[35m'

_AGENTS=__AGENTS__
_USE_WORKTREE=__USE_WORKTREE__
_PROJECT_DIR="__PROJECT_DIR__"

# Count live agent panes
_live_agents() {
  tmux list-panes -s -t "$_SESSION" -F '#{pane_title}' 2>/dev/null \
    | grep -c '^agent-' || echo 0
}

# ── status ───────────────────────────────────────────────────────────────────
status() {
  printf "\n${_B}${_C}╔══════════════════════════════════════╗${_NC}\n"
  printf "${_B}${_C}║         AGENT STATUS                 ║${_NC}\n"
  printf "${_B}${_C}╚══════════════════════════════════════╝${_NC}\n\n"

  local panes
  panes=$(tmux list-panes -s -t "$_SESSION" -F '#{pane_id}|#{pane_title}' 2>/dev/null)

  while IFS='|' read -r idx title; do
    [[ "$title" == agent-* ]] || continue
    local num="${title#agent-}"

    printf "${_B}${_C}▸ %s${_NC}" "$title"

    # Worktree branch info
    if [[ "$_USE_WORKTREE" == "true" && -d "$_PROJECT_DIR/$_WORKTREE_DIR/$title" ]]; then
      local branch
      branch=$(git -C "$_PROJECT_DIR/$_WORKTREE_DIR/$title" branch --show-current 2>/dev/null || echo "?")
      local changes
      changes=$(git -C "$_PROJECT_DIR/$_WORKTREE_DIR/$title" diff --stat --shortstat 2>/dev/null | tail -1)
      printf "  ${_D}[%s]${_NC}" "$branch"
      [[ -n "$changes" ]] && printf "  ${_Y}%s${_NC}" "$changes"
    fi
    printf "\n"

    # Last few visible lines from the pane
    local snapshot
    snapshot=$(tmux capture-pane -t "$idx" -p 2>/dev/null | grep -v '^$' | tail -3)
    if [[ -n "$snapshot" ]]; then
      while IFS= read -r line; do
        printf "  ${_D}%s${_NC}\n" "$line"
      done <<< "$snapshot"
    fi
    printf "\n"
  done <<< "$panes"
}

# ── assign ───────────────────────────────────────────────────────────────────
assign() {
  local num="$1"
  shift
  local msg="$*"

  if [[ -z "$msg" ]]; then
    local taskfile="$_PROJECT_DIR/$_TEAM_DIR/tasks/agent-${num}.md"
    if [[ -f "$taskfile" ]]; then
      msg=$(cat "$taskfile")
    else
      printf "${_R}No message given and no task file at %s${_NC}\n" "$taskfile"
      return 1
    fi
  fi

  # Find the pane index for this agent
  local pane_idx
  pane_idx=$(tmux list-panes -s -t "$_SESSION" -F '#{pane_id}|#{pane_title}' \
    | grep "|agent-${num}$" | cut -d'|' -f1)

  if [[ -z "$pane_idx" ]]; then
    printf "${_R}Agent %s not found${_NC}\n" "$num"
    return 1
  fi

  tmux send-keys -t "$pane_idx" "$msg" Enter
  printf "${_G}Sent to agent-%s${_NC}\n" "$num"

  # Log the assignment
  printf "[%s] agent-%s: %s\n" "$(date '+%H:%M:%S')" "$num" "$msg" \
    >> "$_PROJECT_DIR/$_TEAM_DIR/logs/assignments.log"
}

# ── assign-all ───────────────────────────────────────────────────────────────
assign-all() {
  local msg="$*"
  [[ -z "$msg" ]] && { printf "${_R}Usage: assign-all <message>${_NC}\n"; return 1; }

  local panes
  panes=$(tmux list-panes -s -t "$_SESSION" -F '#{pane_id}|#{pane_title}' 2>/dev/null)

  while IFS='|' read -r idx title; do
    [[ "$title" == agent-* ]] || continue
    tmux send-keys -t "$idx" "$msg" Enter
    printf "${_G}Sent to %s${_NC}\n" "$title"
  done <<< "$panes"

  printf "[%s] ALL: %s\n" "$(date '+%H:%M:%S')" "$msg" \
    >> "$_PROJECT_DIR/$_TEAM_DIR/logs/assignments.log"
}

# ── peek ─────────────────────────────────────────────────────────────────────
peek() {
  local num="${1:?Usage: peek <agent-number>}"
  local pane_idx
  pane_idx=$(tmux list-panes -s -t "$_SESSION" -F '#{pane_id}|#{pane_title}' \
    | grep "|agent-${num}$" | cut -d'|' -f1)

  if [[ -z "$pane_idx" ]]; then
    printf "${_R}Agent %s not found${_NC}\n" "$num"
    return 1
  fi

  printf "${_B}${_C}── agent-%s ──${_NC}\n" "$num"
  tmux capture-pane -t "$pane_idx" -p | grep -v '^$' | tail -20
  printf "${_D}── end ──${_NC}\n"
}

# ── logs ─────────────────────────────────────────────────────────────────────
logs() {
  local num="${1:?Usage: logs <agent-number>}"
  local logfile="$_PROJECT_DIR/$_TEAM_DIR/logs/agent-${num}.log"
  if [[ ! -f "$logfile" ]]; then
    printf "${_R}No log file for agent-%s${_NC}\n" "$num"
    return 1
  fi
  tail -f "$logfile"
}

# ── collect ──────────────────────────────────────────────────────────────────
collect() {
  printf "\n${_B}${_C}╔══════════════════════════════════════╗${_NC}\n"
  printf "${_B}${_C}║         COLLECT RESULTS              ║${_NC}\n"
  printf "${_B}${_C}╚══════════════════════════════════════╝${_NC}\n\n"

  if [[ "$_USE_WORKTREE" != "true" ]]; then
    printf "${_Y}No worktrees — showing main repo diff:${_NC}\n"
    git -C "$_PROJECT_DIR" diff --stat
    return
  fi

  for wt in "$_PROJECT_DIR/$_WORKTREE_DIR"/agent-*; do
    [[ -d "$wt" ]] || continue
    local name; name=$(basename "$wt")
    local branch
    branch=$(git -C "$wt" branch --show-current 2>/dev/null || echo "?")

    printf "${_B}${_C}▸ %s${_NC}  ${_D}[%s]${_NC}\n" "$name" "$branch"

    local commits
    commits=$(git -C "$wt" log --oneline HEAD --not "$(git -C "$_PROJECT_DIR" rev-parse HEAD)" 2>/dev/null || true)
    if [[ -n "$commits" ]]; then
      printf "  ${_B}Commits:${_NC}\n"
      while IFS= read -r line; do
        printf "    ${_G}%s${_NC}\n" "$line"
      done <<< "$commits"
    fi

    local diff_stat
    diff_stat=$(git -C "$wt" diff --stat 2>/dev/null)
    if [[ -n "$diff_stat" ]]; then
      printf "  ${_B}Uncommitted:${_NC}\n"
      while IFS= read -r line; do
        printf "    ${_Y}%s${_NC}\n" "$line"
      done <<< "$diff_stat"
    fi

    if [[ -z "$commits" && -z "$diff_stat" ]]; then
      printf "  ${_D}(no changes)${_NC}\n"
    fi
    printf "\n"
  done
}

# ── add-agent ────────────────────────────────────────────────────────────────
add-agent() {
  local current; current=$(_live_agents)
  local next=$(( current + 1 ))

  if (( next > 6 )); then
    printf "${_R}Max 6 agents reached${_NC}\n"
    return 1
  fi

  local agent_dir="$_PROJECT_DIR"

  # Create worktree if enabled
  if [[ "$_USE_WORKTREE" == "true" ]]; then
    local wt_path="$_PROJECT_DIR/$_WORKTREE_DIR/agent-${next}"
    if [[ ! -d "$wt_path" ]]; then
      git -C "$_PROJECT_DIR" worktree add "$wt_path" -b "agent-${next}" 2>/dev/null || {
        printf "${_R}Failed to create worktree for agent-%s${_NC}\n" "$next"
        return 1
      }
    fi
    agent_dir="$wt_path"
  fi

  # Split from current pane horizontally
  tmux split-window -h -t "$_SESSION" -c "$agent_dir"
  tmux send-keys -t "$_SESSION" "claude" Enter
  tmux select-pane -t "$_SESSION" -T "agent-${next}"

  # Enable logging
  tmux pipe-pane -t "$_SESSION" -o "cat >> '$_PROJECT_DIR/$_TEAM_DIR/logs/agent-${next}.log'"

  # Rebalance layout
  local total=$(( next + 1 ))  # agents + coordinator
  if (( total <= 4 )); then
    tmux select-layout -t "$_SESSION" even-horizontal
  else
    tmux select-layout -t "$_SESSION" tiled
  fi

  _AGENTS=$next
  printf "${_G}Added agent-%s${_NC}\n" "$next"
}

# ── kill-agent ───────────────────────────────────────────────────────────────
kill-agent() {
  local num="${1:?Usage: kill-agent <agent-number>}"
  local pane_idx
  pane_idx=$(tmux list-panes -s -t "$_SESSION" -F '#{pane_id}|#{pane_title}' \
    | grep "|agent-${num}$" | cut -d'|' -f1)

  if [[ -z "$pane_idx" ]]; then
    printf "${_R}Agent %s not found${_NC}\n" "$num"
    return 1
  fi

  # Send /exit to Claude, then close the pane
  tmux send-keys -t "$pane_idx" "/exit" Enter
  sleep 1
  tmux kill-pane -t "$pane_idx" 2>/dev/null || true

  # Rebalance
  local remaining; remaining=$(_live_agents)
  local total=$(( remaining + 1 ))
  if (( total <= 4 )); then
    tmux select-layout -t "$_SESSION" even-horizontal
  else
    tmux select-layout -t "$_SESSION" tiled
  fi

  printf "${_Y}Killed agent-%s${_NC} (worktree preserved)\n" "$num"
}

# ── clean ────────────────────────────────────────────────────────────────────
clean() {
  local num="${1:-}"

  if [[ -n "$num" ]]; then
    # Clean single agent worktree
    local wt="$_PROJECT_DIR/$_WORKTREE_DIR/agent-${num}"
    if [[ ! -d "$wt" ]]; then
      printf "${_R}No worktree for agent-%s${_NC}\n" "$num"
      return 1
    fi

    # Show changes before confirming
    local diff_stat
    diff_stat=$(git -C "$wt" diff --stat 2>/dev/null)
    if [[ -n "$diff_stat" ]]; then
      printf "${_Y}agent-%s has uncommitted changes:${_NC}\n" "$num"
      printf "%s\n" "$diff_stat"
    fi

    printf "${_B}Remove agent-%s worktree? [y/N]${_NC} " "$num"
    read -r confirm
    [[ "$confirm" =~ ^[yY] ]] || return 0

    git -C "$_PROJECT_DIR" worktree remove --force "$wt" 2>/dev/null || rm -rf "$wt"
    git -C "$_PROJECT_DIR" branch -D "agent-${num}" 2>/dev/null || true
    printf "${_G}Removed agent-%s worktree${_NC}\n" "$num"
  else
    # Clean everything — delegate to the script
    bash "$(command -v multi-claude.sh 2>/dev/null || echo "$_PROJECT_DIR/../scripts/multi-claude.sh")" clean "$_PROJECT_DIR"
  fi
}

# ── help ─────────────────────────────────────────────────────────────────────
coord-help() {
  cat <<'HELP'

  Coordinator Commands
  ────────────────────
  status            Show all agents: branch, changes, last output
  assign N [msg]    Send prompt to agent N (or from tasks/agent-N.md)
  assign-all <msg>  Broadcast prompt to all agents
  peek N            Show last 20 lines from agent N's pane
  logs N            Tail agent N's output log
  collect           Show git diff/commits from all agent worktrees
  add-agent         Spin up a new agent pane + worktree
  kill-agent N      Close agent N's pane (worktree preserved)
  clean [N]         Remove worktree(s) — confirms if uncommitted changes
  coord-help        Show this help

  Keybindings (prefix = Ctrl-b)
  ─────────────────────────────
  prefix + t        Toggle synchronized panes
  prefix + s        Run 'status' in coordinator pane
  prefix + c        Run 'collect' in coordinator pane

HELP
}

printf "\n${_B}${_C}╔══════════════════════════════════════╗${_NC}\n"
printf "${_B}${_C}║       COORDINATOR READY              ║${_NC}\n"
printf "${_B}${_C}╚══════════════════════════════════════╝${_NC}\n\n"
printf "  ${_B}Agents:${_NC}    %s\n" "$_AGENTS"
printf "  ${_B}Worktrees:${_NC} %s\n" "$_USE_WORKTREE"
printf "  ${_B}Project:${_NC}   %s\n" "$_PROJECT_DIR"
printf "  ${_D}Type 'coord-help' for commands${_NC}\n\n"
COORD_EOF

  # Replace placeholders
  sed -i "s|__AGENTS__|${agents}|g" "$dir/$TEAM_DIR/coord.sh"
  sed -i "s|__USE_WORKTREE__|${use_worktree}|g" "$dir/$TEAM_DIR/coord.sh"
  sed -i "s|__PROJECT_DIR__|${dir}|g" "$dir/$TEAM_DIR/coord.sh"
}

# ── Parse arguments ──────────────────────────────────────────────────────────

# Handle clean subcommand
if [[ "${1:-}" == "clean" ]]; then
  do_clean "${2:-.}"
fi

AGENTS="${1:-1}"
DIR="${2:-$(pwd)}"
USE_WORKTREE=true

# Parse flags
for arg in "$@"; do
  case "$arg" in
    --no-worktree) USE_WORKTREE=false ;;
  esac
done

# Validate
if [[ "$AGENTS" -lt 1 || "$AGENTS" -gt 6 ]] 2>/dev/null; then
  usage
fi

DIR="$(cd "$DIR" && pwd)" || { echo "Error: '$DIR' is not a directory"; exit 1; }

if [[ ! -d "$DIR" ]]; then
  echo "Error: '$DIR' is not a directory"
  exit 1
fi

# Auto-disable worktrees if not a git repo
if [[ "$USE_WORKTREE" == "true" ]] && ! git -C "$DIR" rev-parse --git-dir &>/dev/null; then
  printf "${Y}Not a git repo — disabling worktrees${NC}\n"
  USE_WORKTREE=false
fi

# ── Reattach if session exists ───────────────────────────────────────────────
if tmux has-session -t "$SESSION" 2>/dev/null; then
  echo "Session '$SESSION' already exists. Reattaching..."
  tmux attach -t "$SESSION"
  exit 0
fi

# ── Setup .claude-team/ ─────────────────────────────────────────────────────
mkdir -p "$DIR/$TEAM_DIR"/{tasks,logs}
generate_coord_sh "$DIR" "$AGENTS" "$USE_WORKTREE"

# ── Create worktrees ────────────────────────────────────────────────────────
declare -a AGENT_DIRS
if [[ "$USE_WORKTREE" == "true" ]]; then
  mkdir -p "$DIR/$WORKTREE_DIR"
  for ((i = 1; i <= AGENTS; i++)); do
    wt_path="$DIR/$WORKTREE_DIR/agent-${i}"
    if [[ -d "$wt_path" ]]; then
      printf "${D}Worktree agent-%s already exists, reusing${NC}\n" "$i"
    else
      git -C "$DIR" worktree add "$wt_path" -b "agent-${i}" 2>/dev/null || {
        # Branch may already exist — try without -b
        git -C "$DIR" worktree add "$wt_path" "agent-${i}" 2>/dev/null || {
          printf "${R}Failed to create worktree for agent-%s, using shared dir${NC}\n" "$i"
          AGENT_DIRS[$i]="$DIR"
          continue
        }
      }
    fi
    AGENT_DIRS[$i]="$wt_path"
  done
else
  for ((i = 1; i <= AGENTS; i++)); do
    AGENT_DIRS[$i]="$DIR"
  done
fi

# ── Create tmux session ─────────────────────────────────────────────────────

# First agent pane
tmux new-session -d -s "$SESSION" -c "${AGENT_DIRS[1]}"
tmux send-keys -t "$SESSION" "claude" Enter
tmux select-pane -t "$SESSION" -T "agent-1"
tmux pipe-pane -t "$SESSION" -o "cat >> '$DIR/$TEAM_DIR/logs/agent-1.log'"

# Remaining agent panes
for ((i = 2; i <= AGENTS; i++)); do
  tmux split-window -h -t "$SESSION" -c "${AGENT_DIRS[$i]}"
  tmux send-keys -t "$SESSION" "claude" Enter
  tmux select-pane -t "$SESSION" -T "agent-${i}"
  tmux pipe-pane -t "$SESSION" -o "cat >> '$DIR/$TEAM_DIR/logs/agent-${i}.log'"
done

# Coordinator pane (rightmost)
tmux split-window -h -t "$SESSION" -c "$DIR"
tmux select-pane -t "$SESSION" -T "coordinator"
tmux send-keys -t "$SESSION" "source '$DIR/$TEAM_DIR/coord.sh'" Enter

# ── Layout ───────────────────────────────────────────────────────────────────
TOTAL_PANES=$(( AGENTS + 1 ))
if (( TOTAL_PANES <= 4 )); then
  tmux select-layout -t "$SESSION" even-horizontal
else
  tmux select-layout -t "$SESSION" tiled
fi

# ── Styling ──────────────────────────────────────────────────────────────────

# Mouse + scroll
tmux set-option -t "$SESSION" mouse on
tmux set-option -t "$SESSION" history-limit 10000

# Pane borders
tmux set-option -t "$SESSION" pane-border-status top
tmux set-option -t "$SESSION" pane-border-format " #{pane_title} "
tmux set-option -t "$SESSION" pane-border-style "fg=#444444"
tmux set-option -t "$SESSION" pane-active-border-style "fg=cyan"

# Status bar
tmux set-option -t "$SESSION" status-style "bg=#1a1a1a,fg=#888888"
tmux set-option -t "$SESSION" status-left " #S "
tmux set-option -t "$SESSION" status-left-style "bg=cyan,fg=black,bold"
tmux set-option -t "$SESSION" status-right " ${AGENTS} agents | #{pane_current_path} "
tmux set-option -t "$SESSION" status-right-style "fg=#666666"
tmux set-option -t "$SESSION" status-right-length 80

# ── Keybindings ──────────────────────────────────────────────────────────────

# Sync toggle (already existed)
tmux bind-key -T prefix t set-window-option synchronize-panes

# Status shortcut — find coordinator pane and run status
COORD_PANE=$(tmux list-panes -s -t "$SESSION" -F '#{pane_id}|#{pane_title}' \
  | grep '|coordinator$' | cut -d'|' -f1)
tmux bind-key -T prefix s send-keys -t "$COORD_PANE" "status" Enter
tmux bind-key -T prefix c send-keys -t "$COORD_PANE" "collect" Enter

# ── Focus coordinator pane, then attach ──────────────────────────────────────
tmux select-pane -t "$COORD_PANE"
tmux attach -t "$SESSION"
