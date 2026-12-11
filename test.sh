#!/usr/bin/env bash
# test.sh — every check in one place. Exit 0 = green. `run.sh test` runs this script.
#   ./test.sh                compile server.py, --help smoke test, index.html present, shell syntax
#                            and shellcheck of the scripts, no tracked .env
#   ./test.sh -v|--verbose   stream each step's full output as it runs (the default under CI)
#   ./test.sh -q|--quiet     a passing step shows only its last line of output
#   ./test.sh --list         print each step and what it proves; run nothing
#   ./test.sh <step>         run one step by name
#   ./test.sh -h|--help      this text
#
# A run prints a preamble (project, branch @ commit, mode, tool versions, log dir, the plan), then
# for each step "[n/N] ▶ name  what it proves", the command, a heartbeat every HEARTBEAT seconds
# (default 10, 0 turns it off) and a result line with the time and the step's last lines of
# output. A failure shows its last 40 lines, the full log and the command that reruns it. Every
# step runs even after an earlier failure; a table of all of them and the counts end the run.
# Colour on a terminal or under CI; NO_COLOR=1 turns it off, FORCE_COLOR=1 on.
# Emoji are on; NO_EMOJI=1 turns them off. They sit beside ✓ ✗ ▷ ▶, never instead of them.
#
# bash 3.2 compatible.
set -uo pipefail
cd "$(dirname "$0")" || exit 1

PROJECT="claude-session-monitor"   # the name in the preamble
TOOLS="bash git python3 node shellcheck"   # the tools whose versions the preamble prints

LIST=0; ONLY=""; VERBOSE="${VERBOSE:-}"; TAIL=3; ARGS="$*"
for arg in "$@"; do
    case "$arg" in
        --list) LIST=1 ;;
        -v|--verbose) VERBOSE=1 ;;
        -q|--quiet) VERBOSE=0; TAIL=1 ;;
        -h|--help) awk 'NR > 1 && /^#/ { sub(/^# ?/, ""); print; next } NR > 1 { exit }' "$0"; exit 0 ;;
        -*) echo "Unknown option: $arg (see ./test.sh --help)" >&2; exit 2 ;;
        *) ONLY="$arg" ;;
    esac
done
# A CI log is read after the run, by someone who was not watching: stream everything there.
if [ -z "$VERBOSE" ]; then
    if [ "${CI:-}" = true ] || [ "${GITHUB_ACTIONS:-}" = true ]; then VERBOSE=1; else VERBOSE=0; fi
fi

# Colour, decided once: off for NO_COLOR, on for FORCE_COLOR or GitHub Actions, else a terminal.
if [ -n "${NO_COLOR:-}" ]; then COLOR=0
elif [ "${FORCE_COLOR:-0}" != 0 ] || [ "${GITHUB_ACTIONS:-}" = true ]; then COLOR=1
elif [ -t 1 ] && [ "${TERM:-dumb}" != dumb ]; then COLOR=1
else COLOR=0; fi
if [ "$COLOR" -eq 1 ]; then
    BOLD=$'\033[1m'; DIM=$'\033[2m'; RED=$'\033[31m'; GREEN=$'\033[32m'
    YELLOW=$'\033[33m'; BLUE=$'\033[34m'; CYAN=$'\033[36m'; RESET=$'\033[0m'
else
    BOLD=''; DIM=''; RED=''; GREEN=''; YELLOW=''; BLUE=''; CYAN=''; RESET=''
fi
# Emoji, decided once: state only (claude/CLAUDE.md § Progress), next to the symbol, never alone.
if [ -n "${NO_EMOJI:-}" ]; then
    E_SUITE=''; E_RUN=''; E_WAIT=''; E_PASS=''; E_FAIL=''; E_SKIP=''; E_GREEN=''; E_RED=''; E_YELLOW=''
else
    E_SUITE='🧪 '; E_RUN='🔵 '; E_WAIT='⏳ '; E_PASS='✅ '; E_FAIL='❌ '; E_SKIP='⚠️  '
    E_GREEN='🟢 '; E_RED='🔴 '; E_YELLOW='🟡 '
fi
HEARTBEAT="${HEARTBEAT:-10}"
case "$HEARTBEAT" in ''|*[!0-9]*) HEARTBEAT=10 ;; esac

# Parallel indexed arrays (bash 3.2 has no associative arrays).
NAMES=(); RESULTS=(); SECONDS_TAKEN=()
record() { NAMES+=("$1"); RESULTS+=("$2"); SECONDS_TAKEN+=("$3"); }

# What each step proves, in one line: shown as the step starts and by --list.
step_what() {
    case "$1" in
        python)  echo "python3 is 3.11 or newer and server.py compiles" ;;
        server)  echo "server.py --help runs (no files read, nothing served)" ;;
        static)  echo "index.html is present and every top-level .js passes node --check" ;;
        shell)   echo "every script parses under bash and macOS bash 3.2; shellcheck -S warning is clean" ;;
        secrets) echo "no .env file is tracked (examples and templates aside)" ;;
        *)       echo "(no description: add one to step_what)" ;;
    esac
}

# suite() runs twice: PHASE=plan counts the steps for [n/N] and the preamble, then PHASE=run runs
# them (or PHASE=list prints them). wanted <name> <skip reason or "">: true when the step runs now.
PHASE=plan; TOTAL=0; STEP_N=0; PLANNED=""; PLAN_SKIPS=0
wanted() {
    [ -z "$ONLY" ] || [ "$ONLY" = "$1" ] || return 1
    case "$PHASE" in
        plan) TOTAL=$((TOTAL + 1)); PLANNED="$PLANNED $1"
              [ -z "$2" ] || PLAN_SKIPS=$((PLAN_SKIPS + 1)); return 1 ;;
        list) printf '%s%-10s%s %s%s\n' "$BOLD" "$1" "$RESET" "$(step_what "$1")" \
                  "${2:+  ${YELLOW}(skipped: $2)${RESET}}"; return 1 ;;
    esac
    STEP_N=$((STEP_N + 1))
}

info() { printf '   %s%-7s%s %s\n' "$DIM" "$1" "$RESET" "$2"; }

tool_version() {
    [ "$1" = bash ] && { echo "$BASH_VERSION"; return; }
    command -v "$1" > /dev/null 2>&1 || { echo "not installed"; return; }
    "$1" --version 2>&1 | grep -oE '[0-9]+(\.[0-9]+)+' | head -n 1
}

# What is about to be tested, and where: enough to tell two runs' logs apart.
preamble() {
    local here t tools="" branch sha dirty
    here="$(pwd -P)"
    # shellcheck disable=SC2088 # a literal ~ for display, not a path to expand
    case "$here" in "$HOME"/*) here="~/${here#"$HOME"/}" ;; esac
    printf '%s%s%s%s  test suite\n' "$BOLD" "$E_SUITE" "$PROJECT" "$RESET"
    if git rev-parse --is-inside-work-tree > /dev/null 2>&1; then
        branch="$(git rev-parse --abbrev-ref HEAD 2>/dev/null)"
        sha="$(git rev-parse --short HEAD 2>/dev/null || echo 'no commits')"
        dirty="$(git status --porcelain 2>/dev/null | wc -l | tr -d ' ')"
        info repo "$here  ($branch @ $sha, $dirty uncommitted)"
    else
        info repo "$here  (not a git repo)"
    fi
    if [ "$VERBOSE" -eq 1 ]; then info mode "${ARGS:-default} · verbose: streaming every step"
    else info mode "${ARGS:-default} · pass -v to stream every step's output"; fi
    for t in $TOOLS; do tools="$tools${tools:+ · }$t $(tool_version "$t")"; done
    info tools "$tools"
    info logs "$LOG_DIR"
    if [ "$PLAN_SKIPS" -gt 0 ]; then info plan "$TOTAL step(s):$PLANNED  ($PLAN_SKIPS to be skipped)"
    else info plan "$TOTAL step(s):$PLANNED"; fi
}

# run_step <name> <command...>: announces the step, runs it with its output in a log (streamed with
# -v), keeps a heartbeat while it is quiet, and reports the result. Never aborts the script.
run_step() {
    local name="$1"; shift
    wanted "$name" "" || return 0
    local log="$LOG_DIR/$name.log" start rc took last size prev=-1 a cmd=""
    printf '\n%s%s[%s/%s] ▶ %s%s  %s\n' "$BOLD$CYAN" "$E_RUN" "$STEP_N" "$TOTAL" "$name" "$RESET" "$(step_what "$name")"
    if [ "$(type -t "$1")" = function ]; then
        printf '  %sƒ %s  (a function in test.sh)%s\n' "$DIM" "$1" "$RESET"
    else
        for a in "$@"; do case "$a" in *[[:space:]]*) cmd="$cmd '$a'" ;; *) cmd="$cmd $a" ;; esac; done
        printf '  %s$%s%s\n' "$DIM" "$cmd" "$RESET"
    fi
    start=$SECONDS
    : > "$log"
    if [ "$VERBOSE" -eq 1 ]; then
        ( ( "$@" ) 2>&1 | tee "$log" | sed "s/^/    ${DIM}│${RESET} /"; exit "${PIPESTATUS[0]}" ) &
    else
        ( "$@" ) > "$log" 2>&1 &
    fi
    local pid=$! next=$((SECONDS + HEARTBEAT))
    while kill -0 "$pid" 2>/dev/null; do
        sleep 0.2
        if [ "$HEARTBEAT" -gt 0 ] && [ "$SECONDS" -ge "$next" ] && kill -0 "$pid" 2>/dev/null; then
            size="$(wc -c < "$log" | tr -d ' ')"
            # Streamed lines are progress already; the heartbeat speaks when the step is quiet.
            if [ "$VERBOSE" -eq 0 ] || [ "$size" = "$prev" ]; then
                last="$(awk 'NF { l = $0 } END { print l }' "$log" | cut -c1-80)"
                printf '  %s%s… [%s/%s] still running %s (%ss)%s%s\n' "$BLUE" "$E_WAIT" "$STEP_N" "$TOTAL" \
                    "$name" "$((SECONDS - start))" "$RESET" "${last:+  ${DIM}· ${last}${RESET}}"
            fi
            prev="$size"; next=$((SECONDS + HEARTBEAT))
        fi
    done
    wait "$pid"; rc=$?
    took=$((SECONDS - start))
    if [ "$rc" -eq 0 ]; then
        record "$name" PASS "$took"
        printf '  %s%s✓ pass%s  %s%s in %ss%s\n' "$GREEN" "$E_PASS" "$RESET" "$DIM" "$name" "$took" "$RESET"
        # Not streamed: the step's last lines of output, which is what it concluded.
        if [ "$VERBOSE" -eq 0 ]; then
            if [ -s "$log" ]; then
                awk 'NF' "$log" | tail -n "$TAIL" | cut -c1-120 | sed "s/^/    ${DIM}│ /; s/\$/${RESET}/"
            else
                printf '    %s│ (no output)%s\n' "$DIM" "$RESET"
            fi
        fi
    else
        record "$name" FAIL "$took"
        KEEP_LOGS=1
        printf '  %s%s✗ FAIL%s  %s exited %s after %ss; last 40 lines:\n' "$BOLD$RED" "$E_FAIL" "$RESET" "$name" "$rc" "$took"
        tail -n 40 "$log" | sed "s/^/    ${RED}│${RESET} /"
        printf '    %sfull log: %s\n    rerun:    ./test.sh %s%s\n' "$DIM" "$log" "$name" "$RESET"
    fi
}

# skip_step <name> <reason>: the reason names the flag or the tool that would enable the step.
skip_step() {
    wanted "$1" "$2" || return 0
    printf '\n%s%s[%s/%s] ▷ %s%s  %s\n  %sskipped: %s%s\n' "$YELLOW" "$E_SKIP" "$STEP_N" "$TOTAL" "$1" "$RESET" \
        "$(step_what "$1")" "$DIM" "$2" "$RESET"
    record "$1" "SKIP: $2" 0
}

summary() {
    local i=0 failed=0 skipped=0 color mark total reruns=""
    printf '\n%s%-10s %-6s %s%s\n' "$BOLD" STEP TIME RESULT "$RESET"
    while [ "$i" -lt "${#NAMES[@]}" ]; do
        case "${RESULTS[$i]}" in
            PASS) color="$GREEN"; mark="$E_GREEN" ;;
            FAIL) color="$RED"; mark="$E_RED"; failed=$((failed + 1)); reruns="$reruns ./test.sh ${NAMES[$i]};" ;;
            *)    color="$YELLOW"; mark="$E_YELLOW"; skipped=$((skipped + 1)) ;;
        esac
        printf '%-10s %-6s %s%s%s%s\n' "${NAMES[$i]}" "${SECONDS_TAKEN[$i]}s" "$color" "$mark" "${RESULTS[$i]}" "$RESET"
        i=$((i + 1))
    done
    total=$((SECONDS - T0))
    if [ "$failed" -gt 0 ]; then
        printf '\n%s%s✗ %s of %s step(s) failed%s in %ss (%s passed, %s skipped). Logs kept in %s\n' \
            "$BOLD$RED" "$E_RED" "$failed" "${#NAMES[@]}" "$RESET" "$total" \
            "$((${#NAMES[@]} - failed - skipped))" "$skipped" "$LOG_DIR"
        printf '  %srerun:%s%s\n' "$DIM" "${reruns%;}" "$RESET"
        return 1
    fi
    if [ "$skipped" -gt 0 ]; then mark="$E_YELLOW"; else mark="$E_GREEN"; fi
    printf '\n%s%s✓ All checks passed%s  %s%s step(s), %s skipped, in %ss%s\n' \
        "$BOLD$GREEN" "$mark" "$RESET" "$DIM" "${#NAMES[@]}" "$skipped" "$total" "$RESET"
}


# --- step bodies ----------------------------------------------------------------------------------

check_python() {
    python3 -c 'import sys; sys.exit(0 if sys.version_info >= (3, 11) else 1)' \
      || { echo "python3 >= 3.11 required" >&2; return 1; }
    python3 -m py_compile server.py || return 1
    echo "$(python3 --version); server.py compiles"
}

check_server_help() { python3 server.py --help >/dev/null && echo "server.py --help: ok"; }

check_static() {
    local f
    [ -f index.html ] || { echo "index.html missing" >&2; return 1; }
    for f in ./*.js; do
        if [ -f "$f" ]; then node --check "$f" || return 1; echo "node --check $f: ok"; fi
    done
    echo "index.html present"
}

check_shell() {
    local f
    for f in ./*.sh; do
        echo "bash -n $f"
        bash -n "$f" || return 1
        /bin/bash -n "$f" || return 1
    done
    if command -v shellcheck >/dev/null 2>&1; then
        shellcheck -S warning ./*.sh || return 1
        echo "shellcheck -S warning: clean"
    else echo "shellcheck not installed — syntax-checked only (brew install shellcheck)"; fi
}

check_secrets() {
    local tracked
    tracked="$(git ls-files | grep -E '(^|/)\.env(\..+)?$' | grep -vE '\.env\.(example|template)$' || true)"
    [ -z "$tracked" ] || { echo "tracked env files:"; echo "$tracked"; return 1; }
    echo "no tracked env files"
}

# --- the suite ------------------------------------------------------------------------------------

suite() {
    run_step python check_python
    run_step server check_server_help
    run_step static check_static
    run_step shell check_shell
    run_step secrets check_secrets
}

suite
[ "$TOTAL" -gt 0 ] || { echo "No step named '$ONLY' (see ./test.sh --list)"; exit 2; }
if [ "$LIST" -eq 1 ]; then PHASE=list; suite; exit 0; fi

LOG_DIR="$(mktemp -d "${TMPDIR:-/tmp}/$PROJECT-test.XXXXXX")"
KEEP_LOGS=0   # a failed step sets this: its full log is worth reading
trap '[ "$KEEP_LOGS" -eq 1 ] || rm -rf "$LOG_DIR"' EXIT
T0=$SECONDS
preamble
PHASE=run; suite
summary
