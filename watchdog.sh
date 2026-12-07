#!/usr/bin/env bash
#
# Ends Claude runner processes that no longer belong to a live session.
#
# Cyrus 0.2.83 stops the runner of an issue that reaches a terminal state,
# deletes its worktree, and logs "stopped 1 session(s)", but the claude
# process keeps running in the deleted directory and keeps its slot under
# config.maxConcurrentSessions. With every slot held that way, new sessions
# queue forever while the pod stays Ready. Ending the process frees the slot,
# and Cyrus may then start a queued prompt for the same issue in a recreated,
# empty directory that is not a git worktree; the AgentSessionManager answers
# its messages with "No session found", so nothing it does reaches Linear.
#
# A runner is ended when, after CYRUS_WATCHDOG_GRACE_SECONDS of age:
#   - its working directory has been deleted, or
#   - its working directory sits directly in a repository's own
#     workspaceBaseDir and holds no .git entry (no worktree, no multi-repo
#     parent of one).
# The second rule is limited to per-repository bases: an issue routed to no
# repository legitimately runs in a plain folder under the shared roots.
#
# Every action is logged on stderr with the prefix "[watchdog]", so it shows in
# the pod log. Never fatal: a failed check skips that process until the next pass.

set -uo pipefail

: "${CYRUS_HOME:=/home/cyrus/.cyrus}"
interval="${CYRUS_WATCHDOG_INTERVAL_SECONDS:-60}"
grace="${CYRUS_WATCHDOG_GRACE_SECONDS:-120}"

log() { printf '[watchdog] %s\n' "$*" >&2; }

for v in interval grace; do
    if [[ ! "${!v}" =~ ^[0-9]+$ ]]; then
        log "WARN: ${v}='${!v}' is not a number; watchdog disabled"
        exit 0
    fi
done
if [[ "${interval}" -eq 0 ]]; then
    log "disabled (CYRUS_WATCHDOG_INTERVAL_SECONDS=0)"
    exit 0
fi

# The Claude Agent SDK ships the runner as
# node_modules/@anthropic-ai/claude-agent-sdk-<platform>/claude, started with
# --output-format stream-json. Matching both keeps a `claude` an agent runs from
# a shell inside its worktree out of scope.
runner_pattern='claude-agent-sdk-[^/ ]+/claude .*--output-format stream-json'

# Per-repository workspace bases from config.json, resolved like upstream's
# resolvePath. The shared roots are excluded even when configured as a base.
repo_bases() {
    local b
    jq -r '.repositories[]?.workspaceBaseDir // empty' "${CYRUS_HOME}/config.json" 2>/dev/null |
        while IFS= read -r b; do
            [[ -n "${b}" ]] || continue
            # shellcheck disable=SC2088  # deliberate: a literal "~/" from config.json
            [[ "${b}" == "~/"* ]] && b="${HOME}/${b#"~/"}"
            b="$(realpath -m "${b}")" || continue
            case "${b}" in
                "${CYRUS_HOME}/worktrees" | "${CYRUS_HOME}/workspaces") ;;
                "${CYRUS_HOME}/worktrees/"* | "${CYRUS_HOME}/workspaces/"*) printf '%s\n' "${b}" ;;
            esac
        done
}

# Prints why the runner in $1 is orphaned, or nothing.
orphan_reason() {
    local cwd="$1" base
    if [[ "${cwd}" == *" (deleted)" ]]; then
        printf 'working directory deleted'
        return
    fi
    while IFS= read -r base; do
        [[ "${cwd%/*}" == "${base}" ]] || continue
        if [[ -z "$(find "${cwd}" -maxdepth 2 -name .git -print -quit 2>/dev/null)" ]]; then
            printf 'working directory is not a git worktree'
        fi
        return
    done < <(repo_bases)
}

end_runner() {
    local pid="$1"
    kill -TERM "${pid}" 2>/dev/null || return 0
    for _ in $(seq 1 10); do
        kill -0 "${pid}" 2>/dev/null || return 0
        sleep 1
    done
    log "pid ${pid} ignored SIGTERM for 10s; sending SIGKILL"
    kill -KILL "${pid}" 2>/dev/null || true
}

log "watching Claude runners every ${interval}s (grace ${grace}s)"

while sleep "${interval}"; do
    while IFS= read -r pid; do
        age="$(ps -o etimes= -p "${pid}" 2>/dev/null | tr -d ' ')"
        [[ "${age}" =~ ^[0-9]+$ ]] && [[ "${age}" -ge "${grace}" ]] || continue
        cwd="$(readlink "/proc/${pid}/cwd" 2>/dev/null)" || continue
        reason="$(orphan_reason "${cwd}")"
        [[ -n "${reason}" ]] || continue
        issue="${cwd% (deleted)}"
        issue="${issue##*/}"
        log "ending orphaned runner pid=${pid} issue=${issue} age=${age}s cwd=${cwd}: ${reason}"
        end_runner "${pid}"
    done < <(pgrep -u "$(id -u)" -f -- "${runner_pattern}")
done
