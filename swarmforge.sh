#!/usr/bin/env zsh
set -euo pipefail

SESSION_PREFIX="swarmforge"
AGENT_WINDOW="swarm"
RED='\033[0;31m'
GREEN='\033[0;32m'
YELLOW='\033[1;33m'
CYAN='\033[0;36m'
BOLD='\033[1m'
RESET='\033[0m'

WORKING_DIR="${1:-$PWD}"
WORKING_DIR="$(cd "$WORKING_DIR" && pwd)"
SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SWARM_FORGE_DIR="$WORKING_DIR/swarmforge"
SWARM_TOOLS_DIR="$WORKING_DIR/swarmtools"
WORKTREES_DIR="$WORKING_DIR/.worktrees"
CONFIG_FILE="$SWARM_FORGE_DIR/swarmforge.conf"
ROLES_DIR="$SWARM_FORGE_DIR"
CONSTITUTION_FILE="$SWARM_FORGE_DIR/constitution.prompt"
STATE_DIR="$WORKING_DIR/.swarmforge"
WINDOW_IDS_FILE="$STATE_DIR/window-ids"
WINDOW_STATE_FILE="$STATE_DIR/windows.tsv"
WINDOW_WATCHDOG_LOG="$STATE_DIR/window-watchdog.log"
CMUX_STATE_FILE="$STATE_DIR/cmux.tsv"
SESSIONS_FILE="$STATE_DIR/sessions.tsv"
PROMPTS_DIR="$STATE_DIR/prompts"
TMUX_SOCKET_DIR="/private/tmp/swarmforge-${UID}"
PROJECT_SOCKET_ID="$(printf '%s' "$WORKING_DIR" | cksum)"
PROJECT_SOCKET_ID="${PROJECT_SOCKET_ID%% *}"
TMUX_SOCKET="$TMUX_SOCKET_DIR/$PROJECT_SOCKET_ID.sock"
TMUX_SOCKET_FILE="$STATE_DIR/tmux-socket"
BRANCH_STATE_FILE="$STATE_DIR/branch.tsv"
ROLE_WORKTREES_FILE="$STATE_DIR/role-worktrees.tsv"
SWARM_SESSION_BRANCH=""
SWARM_SESSION_SLUG=""

typeset -a ROLES=()
typeset -a AGENTS=()
typeset -a SESSIONS=()
typeset -a DISPLAY_NAMES=()
typeset -a WORKTREE_NAMES=()
typeset -a WORKTREE_PATHS=()
typeset -A ROLE_INDEX=()
typeset -A WORKTREE_INDEX=()
typeset -i CLEANUP_OWNER_INDEX=1
typeset -i i=0

check_dependency() {
  if ! command -v "$1" &>/dev/null; then
    echo -e "${RED}Error:${RESET} '$1' is required but not installed."
    exit 1
  fi
}

ensure_initial_gitignore() {
  local gitignore_file="$WORKING_DIR/.gitignore"

  if [[ ! -f "$gitignore_file" ]]; then
    cat > "$gitignore_file" <<'EOF'
.swarmforge/
.worktrees/
swarmtools/
logs/
agent_context/
tmp/
pending-messages/
EOF
    return
  fi

  if ! grep -qx 'logs/' "$gitignore_file"; then
    echo 'logs/' >> "$gitignore_file"
  fi

  if ! grep -qx 'agent_context/' "$gitignore_file"; then
    echo 'agent_context/' >> "$gitignore_file"
  fi

  if ! grep -qx 'tmp/' "$gitignore_file"; then
    echo 'tmp/' >> "$gitignore_file"
  fi

  if ! grep -qx 'pending-messages/' "$gitignore_file"; then
    echo 'pending-messages/' >> "$gitignore_file"
  fi

  if ! grep -qx '.swarmforge/' "$gitignore_file"; then
    echo '.swarmforge/' >> "$gitignore_file"
  fi

  if ! grep -qx '.worktrees/' "$gitignore_file"; then
    echo '.worktrees/' >> "$gitignore_file"
  fi

  if ! grep -qx 'swarmtools/' "$gitignore_file"; then
    echo 'swarmtools/' >> "$gitignore_file"
  fi
}

ensure_swarm_session_branch() {
  local mode="${SWARMFORGE_BRANCH_MODE:-session}"
  local dirty_policy="${SWARMFORGE_DIRTY_POLICY:-strict}"
  local prefix="${SWARMFORGE_BRANCH_PREFIX:-swarmforge}"
  local timestamp branch_name base_branch base_commit suffix=0

  if [[ "$mode" == "off" || "$mode" == "none" ]]; then
    SWARM_SESSION_BRANCH="$(git -C "$WORKING_DIR" branch --show-current)"
    SWARM_SESSION_SLUG="${SWARM_SESSION_BRANCH//\//-}"
    return
  fi

  if [[ "$dirty_policy" == "strict" && -n "$(git -C "$WORKING_DIR" status --porcelain)" ]]; then
    echo -e "${RED}Error:${RESET} Working tree is dirty. Commit/stash changes or set SWARMFORGE_DIRTY_POLICY=carry before launching."
    exit 1
  fi

  timestamp="$(date +%Y%m%d-%H%M%S)"
  branch_name="$prefix/$timestamp"
  while git -C "$WORKING_DIR" rev-parse --verify --quiet "refs/heads/$branch_name" >/dev/null; do
    suffix=$((suffix + 1))
    branch_name="$prefix/$timestamp-$suffix"
  done

  base_branch="$(git -C "$WORKING_DIR" branch --show-current)"
  base_commit="$(git -C "$WORKING_DIR" rev-parse HEAD)"
  git -C "$WORKING_DIR" switch -c "$branch_name" >/dev/null
  SWARM_SESSION_BRANCH="$branch_name"
  SWARM_SESSION_SLUG="${branch_name//\//-}"

  mkdir -p "$STATE_DIR"
  {
    printf 'session_branch\t%s\n' "$SWARM_SESSION_BRANCH"
    printf 'base_branch\t%s\n' "$base_branch"
    printf 'base_commit\t%s\n' "$base_commit"
    printf 'created_at\t%s\n' "$timestamp"
  } > "$BRANCH_STATE_FILE"
}

ensure_runtime_git_excludes() {
  local exclude_file
  exclude_file="$(git -C "$WORKING_DIR" rev-parse --git-path info/exclude)"
  mkdir -p "${exclude_file:h}"
  touch "$exclude_file"

  local pattern
  for pattern in ".swarmforge/" ".worktrees/" "swarmtools/" "logs/" "agent_context/" "tmp/" "pending-messages/"; do
    if ! grep -qx "$pattern" "$exclude_file"; then
      echo "$pattern" >> "$exclude_file"
    fi
  done
}

initialize_git_repo() {
  if git -C "$WORKING_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    return
  fi

  git init "$WORKING_DIR" >/dev/null
  git -C "$WORKING_DIR" branch -M master >/dev/null
  ensure_initial_gitignore
  git -C "$WORKING_DIR" add .
  git -C "$WORKING_DIR" commit -m "Initial swarmforge repository" >/dev/null
}

has_command() {
  command -v "$1" &>/dev/null
}

remove_nonessential_clone_files() {
  if [[ "${WORKING_DIR:t}" == "swarm-forge" ]]; then
    return
  fi

  if [[ -d "$STATE_DIR" ]]; then
    return
  fi

  if git -C "$WORKING_DIR" rev-parse --is-inside-work-tree >/dev/null 2>&1; then
    return
  fi

  rm -rf "$WORKING_DIR/README.md" "$WORKING_DIR/SwarmForgeInitSpec.md" "$WORKING_DIR/examples"
}

display_name_for_role() {
  local role="$1"
  local normalized="${role//[-_]/ }"
  local -a parts
  local part
  local label=""

  parts=(${=normalized})
  for part in "${parts[@]}"; do
    part="${(C)part}"
    if [[ -n "$label" ]]; then
      label+=" "
    fi
    label+="$part"
  done

  echo "$label"
}

session_name_for_role() {
  echo "${SESSION_PREFIX}-$1"
}

worktree_path_for_name() {
  echo "$WORKTREES_DIR/$1"
}

parse_config() {
  if [[ ! -f "$CONFIG_FILE" ]]; then
    echo -e "${RED}Error:${RESET} Config not found at $CONFIG_FILE"
    exit 1
  fi

  if [[ ! -f "$CONSTITUTION_FILE" ]]; then
    echo -e "${RED}Error:${RESET} Constitution prompt not found at $CONSTITUTION_FILE"
    exit 1
  fi

  local line keyword role agent worktree line_no=0
  while IFS= read -r line || [[ -n "$line" ]]; do
    line_no=$((line_no + 1))
    line="${line#"${line%%[![:space:]]*}"}"
    line="${line%"${line##*[![:space:]]}"}"
    [[ -z "$line" || "${line[1]}" == "#" ]] && continue

    local -a fields
    fields=(${=line})
    if (( ${#fields[@]} != 4 )); then
      echo -e "${RED}Error:${RESET} Invalid config line $line_no: $line"
      exit 1
    fi

    keyword="${fields[1]}"
    role="${fields[2]}"
    agent="${fields[3]:l}"
    worktree="${fields[4]}"

    if [[ "$keyword" != "window" ]]; then
      echo -e "${RED}Error:${RESET} Unknown config directive on line $line_no: $keyword"
      exit 1
    fi

    if [[ -n "${ROLE_INDEX[$role]:-}" ]]; then
      echo -e "${RED}Error:${RESET} Duplicate role '$role' in $CONFIG_FILE"
      exit 1
    fi

    if [[ "$worktree" != "none" && "$worktree" != "master" && -n "${WORKTREE_INDEX[$worktree]:-}" ]]; then
      echo -e "${RED}Error:${RESET} Duplicate worktree '$worktree' in $CONFIG_FILE"
      exit 1
    fi

    if [[ "$worktree" == *"/"* || "$worktree" == "." || "$worktree" == ".." ]]; then
      echo -e "${RED}Error:${RESET} Invalid worktree '$worktree' for role '$role'"
      exit 1
    fi

    case "$agent" in
      claude|codex|pi) ;;
      *)
        echo -e "${RED}Error:${RESET} Unsupported agent '$agent' for role '$role'"
        exit 1
        ;;
    esac

    if [[ "$agent" != "none" && ! -f "$ROLES_DIR/$role.prompt" ]]; then
      echo -e "${RED}Error:${RESET} Missing role prompt $ROLES_DIR/$role.prompt"
      exit 1
    fi

    ROLE_INDEX[$role]=${#ROLES[@]}
    if [[ "$worktree" != "none" && "$worktree" != "master" ]]; then
      WORKTREE_INDEX[$worktree]=${#ROLES[@]}
    fi
    ROLES+=("$role")
    AGENTS+=("$agent")
    SESSIONS+=("$(session_name_for_role "$role")")
    DISPLAY_NAMES+=("$(display_name_for_role "$role")")
    WORKTREE_NAMES+=("$worktree")
    if [[ "$worktree" == "none" || "$worktree" == "master" ]]; then
      WORKTREE_PATHS+=("$WORKING_DIR")
    else
      WORKTREE_PATHS+=("$(worktree_path_for_name "$worktree")")
    fi
  done < "$CONFIG_FILE"

  if (( ${#ROLES[@]} == 0 )); then
    echo -e "${RED}Error:${RESET} No windows defined in $CONFIG_FILE"
    exit 1
  fi
}

write_sessions_file() {
  : > "$SESSIONS_FILE"
  : > "$ROLE_WORKTREES_FILE"
  local i branch_name
  for (( i = 1; i <= ${#ROLES[@]}; i++ )); do
    printf '%s\t%s\t%s\t%s\t%s\n' \
      "$i" \
      "${ROLES[$i]}" \
      "${SESSIONS[$i]}" \
      "${DISPLAY_NAMES[$i]}" \
      "${AGENTS[$i]}" >> "$SESSIONS_FILE"

    branch_name="$SWARM_SESSION_BRANCH"
    if [[ "${WORKTREE_NAMES[$i]}" != "none" && "${WORKTREE_NAMES[$i]}" != "master" ]]; then
      branch_name="$SWARM_SESSION_SLUG-${WORKTREE_NAMES[$i]}"
    fi
    printf '%s\t%s\t%s\t%s\n' \
      "${ROLES[$i]}" \
      "${WORKTREE_NAMES[$i]}" \
      "${WORKTREE_PATHS[$i]}" \
      "$branch_name" >> "$ROLE_WORKTREES_FILE"
  done
}

check_helper_scripts() {
  local helper
  for helper in swarm-cleanup.sh swarm-window-watchdog.sh swarmlog.sh; do
    if [[ ! -x "$SCRIPT_DIR/$helper" ]]; then
      echo -e "${RED}Error:${RESET} Required helper script not found or not executable: $SCRIPT_DIR/$helper"
      exit 1
    fi
  done
}

write_handoff_script() {
  cat > "$SWARM_TOOLS_DIR/handoff-agent.sh" <<'EOF'
#!/usr/bin/env zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
PROJECT_DIR="${SCRIPT_DIR:h}"
ROLE_WORKTREES_FILE="$PROJECT_DIR/.swarmforge/role-worktrees.tsv"
NOTIFY="$SCRIPT_DIR/notify-agent.sh"

if [[ $# -lt 3 ]]; then
  echo "Usage: handoff-agent.sh <from-role> <to-role> <message-file>" >&2
  exit 1
fi

FROM_ROLE="${1:l}"
TO_ROLE="${2:l}"
MESSAGE_FILE="$3"

if [[ ! -f "$ROLE_WORKTREES_FILE" ]]; then
  echo "Role worktree file not found: $ROLE_WORKTREES_FILE" >&2
  exit 1
fi
if [[ ! -f "$MESSAGE_FILE" ]]; then
  echo "Message file not found: $MESSAGE_FILE" >&2
  exit 1
fi

lookup_role() {
  local wanted="${1:l}"
  local role worktree path branch
  while IFS=$'\t' read -r role worktree path branch; do
    if [[ "${role:l}" == "$wanted" ]]; then
      printf '%s\t%s\t%s\n' "$role" "$path" "$branch"
      return 0
    fi
  done < "$ROLE_WORKTREES_FILE"
  return 1
}

FROM_INFO="$(lookup_role "$FROM_ROLE")" || { echo "Unknown from-role: $FROM_ROLE" >&2; exit 1; }
TO_INFO="$(lookup_role "$TO_ROLE")" || { echo "Unknown to-role: $TO_ROLE" >&2; exit 1; }
IFS=$'\t' read -r _ FROM_PATH FROM_BRANCH <<< "$FROM_INFO"
IFS=$'\t' read -r _ TO_PATH TO_BRANCH <<< "$TO_INFO"
FROM_COMMIT="$(git -C "$FROM_PATH" rev-parse HEAD)"

if [[ -n "$(git -C "$TO_PATH" status --porcelain)" ]]; then
  echo "Target role worktree is dirty: $TO_ROLE ($TO_PATH)" >&2
  exit 1
fi

git -C "$TO_PATH" fetch "$FROM_PATH" "$FROM_BRANCH" >/dev/null 2>&1 || true
git -C "$TO_PATH" merge --ff-only "$FROM_COMMIT"
"$NOTIFY" "$TO_ROLE" --file "$MESSAGE_FILE"
EOF
  chmod +x "$SWARM_TOOLS_DIR/handoff-agent.sh"
}

write_notify_script() {
  cat > "$SWARM_TOOLS_DIR/notify-agent.sh" <<'EOF'
#!/usr/bin/env zsh
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"

find_project_dir() {
  local git_common_dir

  if git_common_dir=$(git -C "$SCRIPT_DIR" rev-parse --git-common-dir 2>/dev/null); then
    if [[ "$git_common_dir" != /* ]]; then
      git_common_dir="$(cd "$SCRIPT_DIR/$git_common_dir" && pwd)"
    fi
    local project_dir="${git_common_dir:h}"
    if [[ -f "$project_dir/.swarmforge/sessions.tsv" ]]; then
      echo "$project_dir"
      return 0
    fi
  fi

  echo "${SCRIPT_DIR:h}"
}

PROJECT_DIR="$(find_project_dir)"
SESSIONS_FILE="$PROJECT_DIR/.swarmforge/sessions.tsv"
TMUX_SOCKET_FILE="$PROJECT_DIR/.swarmforge/tmux-socket"
if [[ ! -f "$TMUX_SOCKET_FILE" ]]; then
  echo "Tmux socket file not found: $TMUX_SOCKET_FILE" >&2
  exit 1
fi
TMUX_SOCKET="$(< "$TMUX_SOCKET_FILE")"

if [[ $# -lt 2 ]]; then
  echo "Usage: notify-agent.sh <target-role-or-index> \"message\"" >&2
  echo "       notify-agent.sh <target-role-or-index> --file <message-file>" >&2
  exit 1
fi

if [[ ! -f "$SESSIONS_FILE" ]]; then
  echo "Sessions file not found: $SESSIONS_FILE" >&2
  exit 1
fi

resolve_session() {
  local target="${1:l}"
  local index role session display agent

  while IFS=$'\t' read -r index role session display agent; do
    if [[ "$target" == "${index:l}" || "$target" == "${role:l}" ]]; then
      echo "$session"
      return 0
    fi
  done < "$SESSIONS_FILE"

  return 1
}

TARGET_SESSION=$(resolve_session "$1") || {
  echo "Unknown target: $1" >&2
  exit 1
}

shift
if [[ "${1:-}" == "--file" ]]; then
  if [[ $# -ne 2 ]]; then
    echo "Usage: notify-agent.sh <target-role-or-index> --file <message-file>" >&2
    exit 1
  fi
  MESSAGE_FILE="$2"
  if [[ ! -f "$MESSAGE_FILE" ]]; then
    echo "Message file not found: $MESSAGE_FILE" >&2
    exit 1
  fi
  MESSAGE="$(< "$MESSAGE_FILE")"
else
  MESSAGE="$*"
fi

TARGET_PANE="$(tmux -S "$TMUX_SOCKET" list-panes -t "$TARGET_SESSION" -F '#{pane_id}' | head -n 1)"
if [[ -z "$TARGET_PANE" ]]; then
  echo "No pane found for target session: $TARGET_SESSION" >&2
  exit 1
fi

tmux -S "$TMUX_SOCKET" send-keys -t "$TARGET_PANE" -l -- "$MESSAGE"
sleep 0.15
tmux -S "$TMUX_SOCKET" send-keys -t "$TARGET_PANE" Enter
EOF

  chmod +x "$SWARM_TOOLS_DIR/notify-agent.sh"
}

prepare_workspace() {
  mkdir -p "$WORKING_DIR/logs" "$WORKING_DIR/agent_context" "$STATE_DIR" "$PROMPTS_DIR" "$SWARM_TOOLS_DIR" "$WORKTREES_DIR" "$TMUX_SOCKET_DIR"
  printf '%s\n' "$TMUX_SOCKET" > "$TMUX_SOCKET_FILE"
  check_helper_scripts
  write_sessions_file
  write_notify_script
  write_handoff_script
}

write_worktree_notify_wrapper() {
  local worktree_path="$1"
  local wrapper_dir="$worktree_path/swarmtools"
  local wrapper canonical

  mkdir -p "$wrapper_dir"
  for helper in notify-agent.sh handoff-agent.sh; do
    wrapper="$wrapper_dir/$helper"
    canonical="$SWARM_TOOLS_DIR/$helper"
    {
      echo '#!/usr/bin/env zsh'
      echo 'set -euo pipefail'
      printf 'CANONICAL_SWARMFORGE_HELPER=%q\n' "$canonical"
      echo 'exec "$CANONICAL_SWARMFORGE_HELPER" "$@"'
    } > "$wrapper"
    chmod +x "$wrapper"
  done
}

prepare_worktrees() {
  local i worktree_name worktree_path branch_name
  for (( i = 1; i <= ${#ROLES[@]}; i++ )); do
    worktree_name="${WORKTREE_NAMES[$i]}"
    worktree_path="${WORKTREE_PATHS[$i]}"
    branch_name="$SWARM_SESSION_SLUG-${worktree_name}"

    if [[ "$worktree_name" == "none" || "$worktree_name" == "master" ]]; then
      continue
    fi

    if [[ ! -e "$worktree_path/.git" && ! -d "$worktree_path/.git" ]]; then
      git -C "$WORKING_DIR" worktree add --force -B "$branch_name" "$worktree_path" "$SWARM_SESSION_BRANCH" >/dev/null
    else
      if [[ -n "$(git -C "$worktree_path" status --porcelain)" ]]; then
        echo -e "${RED}Error:${RESET} Existing worktree is dirty: $worktree_path"
        exit 1
      fi
      git -C "$worktree_path" switch -C "$branch_name" "$SWARM_SESSION_BRANCH" >/dev/null
    fi

    write_worktree_notify_wrapper "$worktree_path"
  done
}

check_backend_dependencies() {
  local i
  for (( i = 1; i <= ${#AGENTS[@]}; i++ )); do
    case "${AGENTS[$i]}" in
      claude) check_dependency claude ;;
      codex) check_dependency codex ;;
      pi) check_dependency pi ;;
    esac
  done
}

create_role_session() {
  local session="$1"
  local title="$2"

  tmux -S "$TMUX_SOCKET" new-session -d -s "$session" -n "$AGENT_WINDOW"
  tmux -S "$TMUX_SOCKET" rename-window -t "$session:$AGENT_WINDOW" "$title"
  tmux -S "$TMUX_SOCKET" set-window-option -t "$session:$title" allow-rename off
}

write_agent_instruction_file() {
  local role="$1"
  local prompt_file="$2"

  cat > "$prompt_file" <<EOF
Read swarmforge/constitution.prompt, then read every file it refers to recursively, and obey all of those instructions.
Read swarmforge/${role}.prompt, then read every file it refers to recursively, and follow all of those instructions.
SwarmForge has already created a timestamped session branch and assigned role branches/worktrees. Do not work on main/master.
All agents are started together, but work proceeds serially. Do not begin role work merely because you were launched. Wait for either direct human chat in your session or a handoff delivered through ./swarmtools/notify-agent.sh. If you are not the specifier, expect your first real task to arrive by handoff.
EOF
}

launch_role() {
  local index="$1"
  local role="${ROLES[$index]}"
  local agent="${AGENTS[$index]}"
  local session="${SESSIONS[$index]}"
  local display="${DISPLAY_NAMES[$index]}"
  local role_worktree="${WORKTREE_PATHS[$index]}"
  local prompt_file="$PROMPTS_DIR/${role}.md"
  local launch_cmd=""

  write_agent_instruction_file "$role" "$prompt_file"

  case "$agent" in
    claude)
      launch_cmd="export PATH='$SWARM_TOOLS_DIR:$SCRIPT_DIR':\$PATH && cd '$role_worktree' && claude --append-system-prompt-file '$prompt_file' --permission-mode acceptEdits -n 'SwarmForge ${display}' \"\$(cat '$prompt_file')\""
      ;;
    codex)
      launch_cmd="export PATH='$SWARM_TOOLS_DIR:$SCRIPT_DIR':\$PATH && cd '$role_worktree' && codex -C '$role_worktree' \"\$(cat '$prompt_file')\""
      ;;
    pi)
      launch_cmd="export PATH='$SWARM_TOOLS_DIR:$SCRIPT_DIR':\$PATH && cd '$role_worktree' && pi --append-system-prompt \"\$(cat '$prompt_file')\" \"\$(cat '$prompt_file')\""
      ;;
  esac

  if [[ "$index" -eq "${CLEANUP_OWNER_INDEX}" ]]; then
    launch_cmd="${launch_cmd}; exit_code=\$?; nohup '$SCRIPT_DIR/swarm-cleanup.sh' '$TMUX_SOCKET' '$WINDOW_IDS_FILE'"
    local session_name
    for session_name in "${SESSIONS[@]}"; do
      [[ -n "$session_name" ]] || continue
      launch_cmd+=" '$session_name'"
    done
    launch_cmd+=" >/dev/null 2>&1 &!; exit \$exit_code"
  fi

  tmux -S "$TMUX_SOCKET" send-keys -t "$session" "$launch_cmd" Enter
  echo -e "  ${CYAN}[${display}]${RESET} started in session ${session}"
}

open_terminal_window() {
  local session="$1"
  local title="$2"
  osascript <<EOF
tell application "Terminal"
  activate
  set newTab to do script ""
  do script "cd '$WORKING_DIR' && exec tmux -S '$TMUX_SOCKET' attach-session -t '${session}'" in newTab
  set custom title of newTab to "${title}"
  return id of front window
end tell
EOF
}

open_terminal_windows() {
  local i window_id

  : > "$WINDOW_IDS_FILE"
  : > "$WINDOW_STATE_FILE"
  for (( i = 1; i <= ${#ROLES[@]}; i++ )); do
    window_id="$(open_terminal_window "${SESSIONS[$i]}" "SwarmForge ${DISPLAY_NAMES[$i]}")"
    echo "$window_id" >> "$WINDOW_IDS_FILE"
    printf '%s\t%s\t%s\t%s\n' \
      "$i" \
      "$window_id" \
      "${SESSIONS[$i]}" \
      "SwarmForge ${DISPLAY_NAMES[$i]}" >> "$WINDOW_STATE_FILE"
  done
  nohup "$SCRIPT_DIR/swarm-window-watchdog.sh" \
    "$WINDOW_STATE_FILE" \
    "$WINDOW_IDS_FILE" \
    "$CLEANUP_OWNER_INDEX" \
    "$TMUX_SOCKET" \
    "$WORKING_DIR" > "$WINDOW_WATCHDOG_LOG" 2>&1 &
}

cmux_available() {
  has_command cmux && cmux ping >/dev/null 2>&1
}

cmux_attach_command() {
  local session="$1"
  echo "cd ${(q)WORKING_DIR} && exec tmux -S ${(q)TMUX_SOCKET} attach-session -t ${(q)session}"
}

extract_cmux_ref() {
  local kind="$1"
  local output="$2"
  local token

  for token in ${(z)output}; do
    if [[ "$token" == "${kind}:"* ]]; then
      echo "$token"
      return 0
    fi
  done

  return 1
}

cmux_split_direction_for_index() {
  local index="$1"
  if (( index % 2 == 0 )); then
    echo "right"
  else
    echo "down"
  fi
}

open_cmux_workspace() {
  local workspace_title="SwarmForge ${WORKING_DIR:t}"
  local workspace_ref=""
  local output=""
  local session title command surface_ref direction
  local i

  : > "$CMUX_STATE_FILE"

  session="${SESSIONS[1]}"
  title="SwarmForge ${DISPLAY_NAMES[1]}"
  command="$(cmux_attach_command "$session")"
  output="$(cmux new-workspace --name "$workspace_title" --cwd "$WORKING_DIR" --command "$command" --focus true)"
  workspace_ref="$(extract_cmux_ref workspace "$output")"

  if [[ -z "$workspace_ref" ]]; then
    echo -e "${RED}Error:${RESET} Could not determine cmux workspace from: $output" >&2
    return 1
  fi

  cmux rename-tab --workspace "$workspace_ref" "$title" >/dev/null 2>&1 || true
  printf '%s\t%s\t%s\t%s\n' "1" "$workspace_ref" "$session" "$title" >> "$CMUX_STATE_FILE"

  for (( i = 2; i <= ${#SESSIONS[@]}; i++ )); do
    session="${SESSIONS[$i]}"
    title="SwarmForge ${DISPLAY_NAMES[$i]}"
    command="$(cmux_attach_command "$session")"
    direction="$(cmux_split_direction_for_index "$i")"

    output="$(cmux new-pane --type terminal --direction "$direction" --workspace "$workspace_ref" --focus true)"
    surface_ref="$(extract_cmux_ref surface "$output")"

    if [[ -z "$surface_ref" ]]; then
      echo -e "${RED}Error:${RESET} Could not determine cmux surface from: $output" >&2
      return 1
    fi

    cmux rename-tab --workspace "$workspace_ref" --surface "$surface_ref" "$title" >/dev/null 2>&1 || true
    cmux send --workspace "$workspace_ref" --surface "$surface_ref" "$command\\n" >/dev/null
    printf '%s\t%s\t%s\t%s\t%s\n' "$i" "$workspace_ref" "$surface_ref" "$session" "$title" >> "$CMUX_STATE_FILE"
  done

  cmux select-workspace --workspace "$workspace_ref" >/dev/null 2>&1 || true
  echo "$workspace_ref"
}

choose_cleanup_owner() {
  CLEANUP_OWNER_INDEX=1
}

check_dependency tmux
check_dependency git
remove_nonessential_clone_files
initialize_git_repo
ensure_runtime_git_excludes
ensure_swarm_session_branch
parse_config
check_backend_dependencies
prepare_workspace
prepare_worktrees
choose_cleanup_owner

local_session=""
for local_session in "${SESSIONS[@]}"; do
  [[ -n "$local_session" ]] || continue
  if tmux -S "$TMUX_SOCKET" has-session -t "$local_session" 2>/dev/null; then
    echo -e "${YELLOW}Existing SwarmForge session found: ${local_session}. Killing it...${RESET}"
    tmux -S "$TMUX_SOCKET" kill-session -t "$local_session"
  fi
done

echo -e "${CYAN}${BOLD}"
echo "  ╔═══════════════════════════════════════════════╗"
echo "  ║           SwarmForge v1.0 Starting            ║"
echo "  ║   Disciplined agents build better software    ║"
echo "  ╚═══════════════════════════════════════════════╝"
echo -e "${RESET}"

echo -e "${GREEN}Launching SwarmForge tmux sessions...${RESET}"
for (( i = 1; i <= ${#ROLES[@]}; i++ )); do
  create_role_session "${SESSIONS[$i]}" "${DISPLAY_NAMES[$i]}"
done

echo -e "${GREEN}Starting agents...${RESET}"
for (( i = 1; i <= ${#ROLES[@]}; i++ )); do
  launch_role "$i"
done

echo ""
echo -e "${GREEN}${BOLD}SwarmForge is ready.${RESET}"
echo -e "Working directory: ${WORKING_DIR}"
echo -e "Sessions:"
for (( i = 1; i <= ${#ROLES[@]}; i++ )); do
  echo -e "  ${DISPLAY_NAMES[$i]}: ${SESSIONS[$i]}"
done
echo ""
echo -e "${GREEN}Tip: Use $WORKING_DIR/swarmtools/notify-agent.sh <role-or-index> --file <message-file> while the swarm is running.${RESET}"
echo -e "${GREEN}Tip: Reattach manually with 'tmux -S $TMUX_SOCKET attach-session -t <session-name>' if needed.${RESET}"
echo ""

case "${SWARMFORGE_LAUNCHER:-auto}" in
  cmux)
    if ! cmux_available; then
      echo -e "${RED}Error:${RESET} SWARMFORGE_LAUNCHER=cmux but cmux is unavailable."
      exit 1
    fi
    echo -e "Opening cmux workspace with one split per session..."
    cmux_workspace_ref="$(open_cmux_workspace)"
    echo -e "${GREEN}cmux workspace:${RESET} ${cmux_workspace_ref}"
    ;;
  terminal)
    if ! has_command osascript; then
      echo -e "${RED}Error:${RESET} SWARMFORGE_LAUNCHER=terminal but osascript is unavailable."
      exit 1
    fi
    echo -e "Opening separate Terminal windows for each session..."
    open_terminal_windows
    ;;
  auto)
    if cmux_available; then
      echo -e "Opening cmux workspace with one split per session..."
      cmux_workspace_ref="$(open_cmux_workspace)"
      echo -e "${GREEN}cmux workspace:${RESET} ${cmux_workspace_ref}"
    elif has_command osascript; then
      echo -e "cmux unavailable; opening separate Terminal windows for each session..."
      open_terminal_windows
    else
      echo -e "${YELLOW}cmux and osascript unavailable; attaching current shell to '${SESSIONS[$CLEANUP_OWNER_INDEX]}' instead.${RESET}"
      tmux -S "$TMUX_SOCKET" attach-session -t "${SESSIONS[$CLEANUP_OWNER_INDEX]}"
    fi
    ;;
  *)
    echo -e "${RED}Error:${RESET} Unsupported SWARMFORGE_LAUNCHER='${SWARMFORGE_LAUNCHER}'. Use auto, cmux, or terminal."
    exit 1
    ;;
esac
