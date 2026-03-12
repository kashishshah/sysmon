# scripts

Personal utility scripts.

## multi-claude.sh

Coordinate multiple Claude Code agents in a single tmux session. Each agent gets its own git worktree for isolation, and a dedicated coordinator pane provides commands to assign tasks, monitor progress, and collect results.

### Usage

```bash
# Launch 3 agents + coordinator in a project directory
./multi-claude.sh 3 ~/myproject

# Shared directory mode (no git worktree isolation)
./multi-claude.sh 2 ~/myproject --no-worktree

# Reattach to existing session
./multi-claude.sh 3 ~/myproject

# Clean up worktrees and team files
./multi-claude.sh clean ~/myproject
```

### Coordinator commands

The coordinator pane (rightmost) auto-sources helper functions:

| Command | Description |
|---------|-------------|
| `status` | Show each agent's branch, uncommitted changes, and last 3 lines of output |
| `assign N [msg]` | Send a prompt to agent N. Without a message, reads from `.claude-team/tasks/agent-N.md` |
| `assign-all <msg>` | Broadcast a prompt to all agents |
| `peek N` | Show last 20 lines from agent N's pane |
| `logs N` | Tail agent N's output log |
| `collect` | Show commits and diffs from all agent worktrees |
| `add-agent` | Spin up a new agent pane with its own worktree |
| `kill-agent N` | Close agent N's pane (worktree preserved) |
| `clean [N]` | Remove worktree(s) with confirmation. Shows uncommitted changes before deleting |
| `coord-help` | Print the command reference |

### Keybindings

All prefixed with `Ctrl-b`:

| Key | Action |
|-----|--------|
| `t` | Toggle synchronized panes (type in all agents at once) |
| `s` | Run `status` in the coordinator pane |
| `c` | Run `collect` in the coordinator pane |

### Git worktree isolation

Each agent gets its own worktree and branch (`agent-1`, `agent-2`, ...) so they can edit the same files without conflicts. Worktrees are created under `.worktrees/` in the project directory.

**Worktrees persist across session exits.** Killing or detaching from the tmux session does not delete them. This means you can resume work later using `claude --resume` inside an existing worktree. Worktrees are only removed by the explicit `clean` command, which confirms before deleting and shows any uncommitted changes first.

Falls back to shared directory mode automatically if the target is not a git repository.

### File structure

Created in the project directory during a session:

```
.claude-team/
  tasks/              Task files per agent (agent-N.md)
  logs/               Output logs per agent + assignment log
  coord.sh            Generated coordinator helper functions
.worktrees/
  agent-1/            Git worktree for agent 1
  agent-2/            Git worktree for agent 2
  ...
```

### Task files

Write a task description to `.claude-team/tasks/agent-N.md`, then run `assign N` in the coordinator to send it:

```bash
# Write a task for agent 1
cat > .claude-team/tasks/agent-1.md << 'EOF'
Fix the authentication bug in src/auth.rs — sessions expire immediately after creation.
EOF

# Send it
assign 1
```

Or send directly:

```bash
assign 2 "Add unit tests for the parser module"
```

## monitor.sh

Real-time GPU and system monitor for NVIDIA GPUs and llama.cpp inference servers.

```bash
./monitor.sh [refresh_seconds]   # default: 2
```

Displays GPU utilization, VRAM, temperature, power draw, throttle status, system RAM/CPU, llama.cpp server metrics (tokens/sec, active slots), and top processes. Color-coded with scroll support.
