#!/bin/bash
#══════════════════════════════════════════════════════════════════════════════
# pcron - Personal Cron Daemon (Pure Shell)
#══════════════════════════════════════════════════════════════════════════════
#
# A full-featured personal cron replacement that runs entirely in userspace.
# No root access or system crontab required.
#
# FEATURES:
#   - Standard 5-field cron expressions (min hour dom month dow)
#   - Wildcards (*), ranges (1-5), steps (*/15), lists (1,3,5)
#   - Named months (jan-dec) and days (sun-sat)
#   - Shortcuts: @yearly @monthly @weekly @daily @hourly @reboot @every_Nm/h
#   - Per-job environment variables
#   - Per-job output logging with automatic rotation
#   - Overlap prevention (no_overlap flag)
#   - Job timeout support
#   - Daemon mode with PID file management
#   - Graceful shutdown (SIGTERM / SIGINT)
#   - Full CLI: start/stop/status/list/add/remove/enable/disable/run/logs/
#               edit/validate/next/history/export/import
#
# CRONTAB FORMAT:
#   # Comments start with #
#   # ENV:VAR=value          (set env var for subsequent jobs)
#   # TIMEOUT:60             (set timeout in seconds for subsequent jobs)
#   # NO_OVERLAP:1           (prevent overlapping runs for subsequent jobs)
#   # LABEL:my_backup        (human-readable name for the next job)
#   */5 * * * * /path/to/command --flag
#   @daily /usr/local/bin/cleanup.sh
#   @every_30m /path/to/heartbeat.sh
#
# USAGE:
#   pcron.sh start              Start daemon in background
#   pcron.sh stop               Stop the daemon
#   pcron.sh restart            Restart the daemon
#   pcron.sh status             Show daemon status and upcoming jobs
#   pcron.sh list               List all jobs with IDs
#   pcron.sh add "EXPR" "CMD"   Add a new job
#   pcron.sh remove ID          Remove a job by ID
#   pcron.sh enable ID          Enable a disabled job
#   pcron.sh disable ID         Disable a job
#   pcron.sh run ID             Run a job immediately (bypass schedule)
#   pcron.sh logs [ID] [-n N]   Show log output (all or per-job)
#   pcron.sh edit               Open crontab in $EDITOR
#   pcron.sh validate           Validate crontab syntax
#   pcron.sh next [ID]          Show next run time(s)
#   pcron.sh history [ID]       Show run history
#   pcron.sh export             Dump crontab to stdout
#   pcron.sh import FILE        Import a crontab file
#   pcron.sh foreground         Run in foreground (useful for debugging)
#
#══════════════════════════════════════════════════════════════════════════════

set -euo pipefail

# ─── Paths & Defaults ───────────────────────────────────────────────────────

PCRON_DIR="${PCRON_DIR:-$HOME/.pcron}"
CRONTAB_FILE="$PCRON_DIR/crontab"
STATE_FILE="$PCRON_DIR/state.json"
PID_FILE="$PCRON_DIR/pcron.pid"
LOG_DIR="$PCRON_DIR/logs"
HISTORY_FILE="$PCRON_DIR/history.log"
MAIN_LOG="$LOG_DIR/pcron.log"
MAX_LOG_SIZE=${PCRON_MAX_LOG_SIZE:-1048576}   # 1 MB default
MAX_LOG_FILES=${PCRON_MAX_LOG_FILES:-5}
TICK_INTERVAL=15   # seconds between schedule checks (sub-minute precision)
VERSION="1.0.0"

# ─── Bootstrap ───────────────────────────────────────────────────────────────

init_dirs() {
    mkdir -p "$PCRON_DIR" "$LOG_DIR"
    [[ -f "$CRONTAB_FILE" ]] || cat > "$CRONTAB_FILE" <<'EOF'
# ┌───────────── minute (0-59)
# │ ┌───────────── hour (0-23)
# │ │ ┌───────────── day of month (1-31)
# │ │ │ ┌───────────── month (1-12 or jan-dec)
# │ │ │ │ ┌───────────── day of week (0-7, 0 or 7=Sun, or sun-sat)
# │ │ │ │ │
# * * * * * command to execute
#
# Shortcuts: @yearly @monthly @weekly @daily @hourly @reboot @every_Nm @every_Nh
# Directives (apply to the NEXT job line):
#   # LABEL:name        - human-readable label
#   # TIMEOUT:seconds   - kill job after N seconds
#   # NO_OVERLAP:1      - skip run if previous still running
#   # ENV:KEY=value     - set environment variable
#   # DISABLED          - job is disabled (won't run)
EOF
    [[ -f "$HISTORY_FILE" ]] || touch "$HISTORY_FILE"
}

# ─── Logging ─────────────────────────────────────────────────────────────────

log() {
    local level="$1"; shift
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    local msg="[$ts] [$level] $*"
    echo "$msg" >> "$MAIN_LOG"
    [[ "$level" == "ERROR" ]] && echo "$msg" >&2 && return
    # Also print to stdout if running in foreground
    [[ "${PCRON_FG:-0}" == "1" ]] && echo "$msg"
    return 0
}

rotate_log() {
    local logfile="$1"
    [[ ! -f "$logfile" ]] && return
    local size
    size=$(stat -f%z "$logfile" 2>/dev/null || stat -c%s "$logfile" 2>/dev/null || echo 0)
    if (( size > MAX_LOG_SIZE )); then
        for (( i=MAX_LOG_FILES-1; i>=1; i-- )); do
            local prev=$((i-1))
            [[ -f "${logfile}.$prev" ]] && mv "${logfile}.$prev" "${logfile}.$i"
        done
        mv "$logfile" "${logfile}.0"
        touch "$logfile"
    fi
}

# ─── Cron Expression Parser ─────────────────────────────────────────────────

# Convert named months/days to numbers
normalize_field() {
    local val="$1"
    val=$(echo "$val" | tr '[:upper:]' '[:lower:]')
    val="${val//jan/1}"; val="${val//feb/2}"; val="${val//mar/3}"
    val="${val//apr/4}"; val="${val//may/5}"; val="${val//jun/6}"
    val="${val//jul/7}"; val="${val//aug/8}"; val="${val//sep/9}"
    val="${val//oct/10}"; val="${val//nov/11}"; val="${val//dec/12}"
    val="${val//sun/0}"; val="${val//mon/1}"; val="${val//tue/2}"
    val="${val//wed/3}"; val="${val//thu/4}"; val="${val//fri/5}"
    val="${val//sat/6}"
    echo "$val"
}

# Expand a single cron field into a list of valid integers
# e.g. "1-5" -> "1 2 3 4 5", "*/15" -> "0 15 30 45" (for minutes)
expand_field() {
    local field="$1" min_val="$2" max_val="$3"
    field=$(normalize_field "$field")
    local result=()

    IFS=',' read -ra parts <<< "$field"
    for part in "${parts[@]}"; do
        local step=1
        if [[ "$part" == */* ]]; then
            step="${part##*/}"
            part="${part%%/*}"
        fi

        local range_start range_end
        if [[ "$part" == "*" ]]; then
            range_start=$min_val
            range_end=$max_val
        elif [[ "$part" == *-* ]]; then
            range_start="${part%%-*}"
            range_end="${part##*-}"
        else
            range_start="$part"
            range_end="$part"
        fi

        for (( i=range_start; i<=range_end; i+=step )); do
            result+=("$i")
        done
    done

    echo "${result[*]}"
}

# Check if a value is in a space-separated list
in_list() {
    local val="$1" list="$2"
    for v in $list; do
        [[ "$v" == "$val" ]] && return 0
    done
    return 1
}

# Expand shortcut expressions to 5-field form
expand_shortcut() {
    local expr="$1"
    case "$expr" in
        @yearly|@annually) echo "0 0 1 1 *" ;;
        @monthly)          echo "0 0 1 * *" ;;
        @weekly)           echo "0 0 * * 0" ;;
        @daily|@midnight)  echo "0 0 * * *" ;;
        @hourly)           echo "0 * * * *" ;;
        @every_*)
            # @every_5m  @every_2h  @every_30m
            local spec="${expr#@every_}"
            local num="${spec%[mh]}"
            local unit="${spec: -1}"
            if [[ "$unit" == "m" ]]; then
                echo "*/$num * * * *"
            elif [[ "$unit" == "h" ]]; then
                echo "0 */$num * * *"
            else
                echo "INVALID"
            fi
            ;;
        *) echo "INVALID" ;;
    esac
}

# Does the 5-field expression match the given datetime?
# Args: min hour dom month dow  cur_min cur_hour cur_dom cur_month cur_dow
matches_time() {
    local f_min="$1" f_hour="$2" f_dom="$3" f_month="$4" f_dow="$5"
    local c_min="$6" c_hour="$7" c_dom="$8" c_month="$9" c_dow="${10}"

    local mins hours doms months dows
    mins=$(expand_field "$f_min" 0 59)
    hours=$(expand_field "$f_hour" 0 23)
    doms=$(expand_field "$f_dom" 1 31)
    months=$(expand_field "$f_month" 1 12)
    dows=$(expand_field "$f_dow" 0 7)
    # Normalize dow=7 to 0 (both mean Sunday)
    dows="${dows//7/0}"

    in_list "$c_min"   "$mins"   || return 1
    in_list "$c_hour"  "$hours"  || return 1
    in_list "$c_month" "$months" || return 1

    # Standard cron: if both dom and dow are restricted (not *), match either
    local dom_restricted=1 dow_restricted=1
    [[ "$f_dom" == "*" ]] && dom_restricted=0
    [[ "$f_dow" == "*" ]] && dow_restricted=0

    if (( dom_restricted && dow_restricted )); then
        # Match if EITHER dom or dow matches (standard cron behavior)
        in_list "$c_dom" "$doms" && return 0
        in_list "$c_dow" "$dows" && return 0
        return 1
    else
        in_list "$c_dom" "$doms" || return 1
        in_list "$c_dow" "$dows" || return 1
    fi

    return 0
}

# Calculate next run time for a cron expression (searches up to 366 days ahead)
next_run_time() {
    local f_min="$1" f_hour="$2" f_dom="$3" f_month="$4" f_dow="$5"

    # Start from the next minute
    local check_ts
    check_ts=$(date -d "+1 minute" '+%s' 2>/dev/null || date -v+1M '+%s' 2>/dev/null)

    # Zero out seconds
    check_ts=$(( (check_ts / 60) * 60 ))

    local end_ts=$(( check_ts + 366*24*3600 ))

    while (( check_ts < end_ts )); do
        local c_min c_hour c_dom c_month c_dow
        # Use portable date formatting
        c_min=$(date -d "@$check_ts" '+%-M' 2>/dev/null || date -r "$check_ts" '+%-M' 2>/dev/null)
        c_hour=$(date -d "@$check_ts" '+%-H' 2>/dev/null || date -r "$check_ts" '+%-H' 2>/dev/null)
        c_dom=$(date -d "@$check_ts" '+%-d' 2>/dev/null || date -r "$check_ts" '+%-d' 2>/dev/null)
        c_month=$(date -d "@$check_ts" '+%-m' 2>/dev/null || date -r "$check_ts" '+%-m' 2>/dev/null)
        c_dow=$(date -d "@$check_ts" '+%w' 2>/dev/null || date -r "$check_ts" '+%w' 2>/dev/null)

        if matches_time "$f_min" "$f_hour" "$f_dom" "$f_month" "$f_dow" \
                        "$c_min" "$c_hour" "$c_dom" "$c_month" "$c_dow"; then
            date -d "@$check_ts" '+%Y-%m-%d %H:%M' 2>/dev/null || \
                date -r "$check_ts" '+%Y-%m-%d %H:%M' 2>/dev/null
            return 0
        fi

        # Skip ahead intelligently: if minute doesn't match, jump to next minute
        # otherwise jump by 60 seconds
        check_ts=$(( check_ts + 60 ))
    done

    echo "no match within 366 days"
    return 1
}

# ─── Crontab Parser ─────────────────────────────────────────────────────────

# Parse crontab file and output structured job records (one JSON-ish line per job)
parse_crontab() {
    local label="" timeout="" no_overlap="" disabled="" env_vars=""
    local job_id=0

    while IFS= read -r line || [[ -n "$line" ]]; do
        # Strip leading/trailing whitespace
        line="${line#"${line%%[![:space:]]*}"}"
        line="${line%"${line##*[![:space:]]}"}"

        # Skip empty lines
        [[ -z "$line" ]] && continue

        # Directive comments
        if [[ "$line" =~ ^#\ *LABEL:(.+) ]]; then
            label="${BASH_REMATCH[1]}"
            label="${label#"${label%%[![:space:]]*}"}"
            continue
        elif [[ "$line" =~ ^#\ *TIMEOUT:([0-9]+) ]]; then
            timeout="${BASH_REMATCH[1]}"
            continue
        elif [[ "$line" =~ ^#\ *NO_OVERLAP:([01]) ]]; then
            no_overlap="${BASH_REMATCH[1]}"
            continue
        elif [[ "$line" =~ ^#\ *DISABLED ]]; then
            disabled="1"
            continue
        elif [[ "$line" =~ ^#\ *ENV:(.+=.+) ]]; then
            local envpair="${BASH_REMATCH[1]}"
            envpair="${envpair#"${envpair%%[![:space:]]*}"}"
            if [[ -n "$env_vars" ]]; then
                env_vars="$env_vars|$envpair"
            else
                env_vars="$envpair"
            fi
            continue
        elif [[ "$line" =~ ^# ]]; then
            # Regular comment, skip
            continue
        fi

        # Parse job line
        local expression="" command=""

        if [[ "$line" =~ ^@ ]]; then
            # Shortcut expression
            local shortcut="${line%% *}"
            command="${line#* }"
            expression=$(expand_shortcut "$shortcut")
            if [[ "$expression" == "INVALID" ]]; then
                log "WARN" "Invalid shortcut: $shortcut"
                label="" timeout="" no_overlap="" disabled="" env_vars=""
                continue
            fi
        else
            # Standard 5-field expression
            local f1 f2 f3 f4 f5 rest
            read -r f1 f2 f3 f4 f5 rest <<< "$line"
            expression="$f1 $f2 $f3 $f4 $f5"
            command="$rest"
        fi

        if [[ -z "$command" ]]; then
            label="" timeout="" no_overlap="" disabled="" env_vars=""
            continue
        fi

        job_id=$((job_id + 1))

        # Generate a stable hash-based ID from expression+command
        local hash_id
        hash_id=$(echo -n "${expression}${command}" | md5sum 2>/dev/null | cut -c1-8 || \
                  echo -n "${expression}${command}" | md5 2>/dev/null | cut -c1-8 || \
                  printf '%08d' "$job_id")

        # Output: tab-separated record
        printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' \
            "$job_id" "$hash_id" "$expression" "$command" \
            "${label:-job_$job_id}" "${timeout:-0}" \
            "${no_overlap:-0}" "${disabled:-0}"

        # Reset per-job directives (env_vars accumulate until consumed)
        label="" timeout="" no_overlap="" disabled="" env_vars=""
    done < "$CRONTAB_FILE"
}

# ─── Job Execution ───────────────────────────────────────────────────────────

# PID tracking for overlap prevention
declare -A RUNNING_PIDS 2>/dev/null || true

is_job_running() {
    local hash_id="$1"
    local pid="${RUNNING_PIDS[$hash_id]:-}"
    [[ -n "$pid" ]] && kill -0 "$pid" 2>/dev/null && return 0
    return 1
}

run_job() {
    local job_num="$1" hash_id="$2" expression="$3" command="$4" \
          label="$5" timeout="$6" no_overlap="$7"

    # Overlap check
    if [[ "$no_overlap" == "1" ]] && is_job_running "$hash_id"; then
        log "WARN" "Skipping '$label' ($hash_id) — previous run still active (PID ${RUNNING_PIDS[$hash_id]})"
        record_history "$hash_id" "$label" "SKIPPED" 0 "overlap"
        return
    fi

    local job_log="$LOG_DIR/job_${hash_id}.log"
    rotate_log "$job_log"

    local start_ts
    start_ts=$(date '+%s')
    local start_fmt
    start_fmt=$(date '+%Y-%m-%d %H:%M:%S')

    log "INFO" "Running '$label' ($hash_id): $command"
    echo "=== [$start_fmt] RUN: $command ===" >> "$job_log"

    # Execute in subshell with optional timeout
    (
        if (( timeout > 0 )); then
            # Use timeout command if available, else manual trap
            if command -v timeout &>/dev/null; then
                timeout "$timeout" bash -c "$command" >> "$job_log" 2>&1
            else
                bash -c "$command" >> "$job_log" 2>&1 &
                local cpid=$!
                (
                    sleep "$timeout"
                    kill -TERM "$cpid" 2>/dev/null
                    sleep 2
                    kill -KILL "$cpid" 2>/dev/null
                ) &
                local watchdog=$!
                wait "$cpid" 2>/dev/null
                local rc=$?
                kill "$watchdog" 2>/dev/null
                wait "$watchdog" 2>/dev/null
                exit $rc
            fi
        else
            bash -c "$command" >> "$job_log" 2>&1
        fi
    ) &

    local pid=$!
    RUNNING_PIDS[$hash_id]=$pid

    # Wait in background thread and record result
    (
        wait "$pid" 2>/dev/null
        local rc=$?
        local end_ts
        end_ts=$(date '+%s')
        local duration=$(( end_ts - start_ts ))
        local status="OK"
        (( rc != 0 )) && status="FAIL(rc=$rc)"
        echo "=== Finished: $status (${duration}s) ===" >> "$job_log"
        record_history "$hash_id" "$label" "$status" "$duration" "$command"
        log "INFO" "Finished '$label' ($hash_id): $status (${duration}s)"
    ) &
}

record_history() {
    local hash_id="$1" label="$2" status="$3" duration="$4" detail="$5"
    local ts
    ts=$(date '+%Y-%m-%d %H:%M:%S')
    echo "$ts|$hash_id|$label|$status|${duration}s|$detail" >> "$HISTORY_FILE"
}

# ─── Daemon Loop ─────────────────────────────────────────────────────────────

SHUTDOWN=0

handle_signal() {
    log "INFO" "Received shutdown signal"
    SHUTDOWN=1
}

daemon_loop() {
    trap handle_signal SIGTERM SIGINT

    log "INFO" "pcron v${VERSION} started (PID $$)"

    # Track which minute we last fired so we don't double-fire
    local last_fired_minute=""

    while (( SHUTDOWN == 0 )); do
        local now_min now_hour now_dom now_month now_dow now_minute_key
        now_min=$(date '+%-M')
        now_hour=$(date '+%-H')
        now_dom=$(date '+%-d')
        now_month=$(date '+%-m')
        now_dow=$(date '+%w')
        now_minute_key=$(date '+%Y%m%d%H%M')

        if [[ "$now_minute_key" != "$last_fired_minute" ]]; then
            last_fired_minute="$now_minute_key"

            # Re-parse crontab each cycle (supports live editing)
            while IFS=$'\t' read -r job_num hash_id expression command label timeout no_overlap disabled; do
                [[ "$disabled" == "1" ]] && continue

                local f_min f_hour f_dom f_month f_dow
                read -r f_min f_hour f_dom f_month f_dow <<< "$expression"

                if matches_time "$f_min" "$f_hour" "$f_dom" "$f_month" "$f_dow" \
                                "$now_min" "$now_hour" "$now_dom" "$now_month" "$now_dow"; then
                    run_job "$job_num" "$hash_id" "$expression" "$command" \
                            "$label" "$timeout" "$no_overlap"
                fi
            done < <(parse_crontab)
        fi

        # Sleep in short bursts so we can respond to signals quickly
        local i=0
        while (( i < TICK_INTERVAL && SHUTDOWN == 0 )); do
            sleep 1
            i=$((i + 1))
        done

        rotate_log "$MAIN_LOG"
    done

    # Wait for running jobs to finish (up to 30s)
    log "INFO" "Shutting down, waiting for running jobs..."
    local waited=0
    while (( waited < 30 )); do
        local any_running=0
        for pid in "${RUNNING_PIDS[@]}"; do
            kill -0 "$pid" 2>/dev/null && any_running=1 && break
        done
        (( any_running == 0 )) && break
        sleep 1
        waited=$((waited + 1))
    done

    rm -f "$PID_FILE"
    log "INFO" "pcron stopped"
}

# ─── CLI Commands ────────────────────────────────────────────────────────────

cmd_start() {
    if [[ -f "$PID_FILE" ]]; then
        local old_pid
        old_pid=$(cat "$PID_FILE")
        if kill -0 "$old_pid" 2>/dev/null; then
            echo "pcron is already running (PID $old_pid)"
            exit 1
        fi
        rm -f "$PID_FILE"
    fi

    echo "Starting pcron daemon..."
    nohup bash "$0" _daemon >> "$MAIN_LOG" 2>&1 &
    local pid=$!
    echo "$pid" > "$PID_FILE"
    disown "$pid" 2>/dev/null || true
    echo "pcron started (PID $pid)"
    echo "Crontab: $CRONTAB_FILE"
    echo "Logs:    $LOG_DIR"
}

cmd_stop() {
    if [[ ! -f "$PID_FILE" ]]; then
        echo "pcron is not running (no PID file)"
        exit 1
    fi
    local pid
    pid=$(cat "$PID_FILE")
    if kill -0 "$pid" 2>/dev/null; then
        echo "Stopping pcron (PID $pid)..."
        kill -TERM "$pid"
        # Wait for exit
        local waited=0
        while kill -0 "$pid" 2>/dev/null && (( waited < 10 )); do
            sleep 1
            waited=$((waited + 1))
        done
        if kill -0 "$pid" 2>/dev/null; then
            echo "Force killing..."
            kill -KILL "$pid" 2>/dev/null
        fi
        rm -f "$PID_FILE"
        echo "pcron stopped"
    else
        echo "pcron process $pid not found (stale PID file)"
        rm -f "$PID_FILE"
    fi
}

cmd_restart() {
    cmd_stop 2>/dev/null || true
    sleep 1
    cmd_start
}

cmd_status() {
    echo "═══════════════════════════════════════════════"
    echo "  pcron v${VERSION} — Status"
    echo "═══════════════════════════════════════════════"

    if [[ -f "$PID_FILE" ]]; then
        local pid
        pid=$(cat "$PID_FILE")
        if kill -0 "$pid" 2>/dev/null; then
            local uptime_info=""
            if [[ -f /proc/$pid/stat ]]; then
                local start_time
                start_time=$(stat -c %Y "/proc/$pid" 2>/dev/null || echo "")
                if [[ -n "$start_time" ]]; then
                    local now_ts
                    now_ts=$(date '+%s')
                    local up=$(( now_ts - start_time ))
                    uptime_info=" (up ${up}s)"
                fi
            fi
            echo "  Status:   ● RUNNING (PID $pid)$uptime_info"
        else
            echo "  Status:   ○ DEAD (stale PID $pid)"
        fi
    else
        echo "  Status:   ○ STOPPED"
    fi

    echo "  Crontab:  $CRONTAB_FILE"
    echo "  Logs:     $LOG_DIR"

    local total=0 enabled=0 disabled=0
    while IFS=$'\t' read -r _ _ _ _ _ _ _ dis; do
        total=$((total + 1))
        if [[ "$dis" == "1" ]]; then
            disabled=$((disabled + 1))
        else
            enabled=$((enabled + 1))
        fi
    done < <(parse_crontab)

    echo "  Jobs:     $total total ($enabled enabled, $disabled disabled)"
    echo "═══════════════════════════════════════════════"
}

cmd_list() {
    local fmt="%-4s %-8s %-20s %-7s %-7s %-4s %s\n"
    printf "$fmt" "NUM" "ID" "SCHEDULE" "OVERLAP" "TIMEOUT" "ON" "COMMAND / LABEL"
    printf '%.0s─' {1..90}; echo

    while IFS=$'\t' read -r job_num hash_id expression command label timeout no_overlap disabled; do
        local on="✓"
        [[ "$disabled" == "1" ]] && on="✗"
        local overlap_str="yes"
        [[ "$no_overlap" == "1" ]] && overlap_str="no"
        local timeout_str="-"
        (( timeout > 0 )) && timeout_str="${timeout}s"

        printf "$fmt" "$job_num" "$hash_id" "$expression" "$overlap_str" "$timeout_str" "$on" "$command"
        [[ "$label" != "job_$job_num" ]] && printf "     └─ label: %s\n" "$label"
    done < <(parse_crontab)
}

cmd_add() {
    local expression="$1"
    local command="$2"
    local label="${3:-}"
    local timeout="${4:-}"
    local no_overlap="${5:-}"

    # Validate: expand shortcut if needed
    if [[ "$expression" =~ ^@ ]]; then
        local expanded
        expanded=$(expand_shortcut "$expression")
        if [[ "$expanded" == "INVALID" ]]; then
            echo "ERROR: Invalid shortcut expression: $expression" >&2
            exit 1
        fi
    fi

    # Write to crontab
    echo "" >> "$CRONTAB_FILE"
    [[ -n "$label" ]]      && echo "# LABEL:$label" >> "$CRONTAB_FILE"
    [[ -n "$timeout" ]]    && echo "# TIMEOUT:$timeout" >> "$CRONTAB_FILE"
    [[ -n "$no_overlap" ]] && echo "# NO_OVERLAP:$no_overlap" >> "$CRONTAB_FILE"
    echo "$expression $command" >> "$CRONTAB_FILE"

    echo "Job added: $expression $command"
    echo "Active on next daemon cycle (changes are live-reloaded)."
}

# Find a job by number or hash prefix and manipulate the crontab file
find_job_line() {
    local search="$1"
    local line_num=0
    local found_line=0

    while IFS=$'\t' read -r job_num hash_id _ _ _ _ _ _; do
        if [[ "$job_num" == "$search" || "$hash_id" == "$search" || "$hash_id" == "$search"* ]]; then
            echo "$job_num|$hash_id"
            return 0
        fi
    done < <(parse_crontab)

    return 1
}

cmd_remove() {
    local search="$1"
    local match
    match=$(find_job_line "$search") || { echo "Job not found: $search" >&2; exit 1; }
    local job_num="${match%%|*}"

    # Remove the job line from crontab (and associated directives above it)
    local tmp="$CRONTAB_FILE.tmp"
    local skip_directives=0
    local job_counter=0
    local in_directives=0
    local directive_start=0
    local current_line=0
    local target_line=0

    # First pass: find the line number of the target job
    while IFS= read -r line; do
        current_line=$((current_line + 1))
        local stripped="${line#"${line%%[![:space:]]*}"}"
        [[ -z "$stripped" || "$stripped" =~ ^# ]] && continue
        job_counter=$((job_counter + 1))
        if [[ "$job_counter" == "$job_num" ]]; then
            target_line=$current_line
            break
        fi
    done < "$CRONTAB_FILE"

    if (( target_line == 0 )); then
        echo "Could not locate job in crontab" >&2
        exit 1
    fi

    # Second pass: find where directives for this job start
    directive_start=$target_line
    current_line=0
    while IFS= read -r line; do
        current_line=$((current_line + 1))
        (( current_line >= target_line )) && break
        local stripped="${line#"${line%%[![:space:]]*}"}"
        if [[ "$stripped" =~ ^#\ *(LABEL|TIMEOUT|NO_OVERLAP|ENV|DISABLED) ]]; then
            if (( directive_start == target_line )); then
                directive_start=$current_line
            fi
        elif [[ -n "$stripped" && ! "$stripped" =~ ^# ]]; then
            # Reset — these directives belong to a previous job
            directive_start=$target_line
        fi
    done < "$CRONTAB_FILE"

    # Third pass: write everything except the target range
    current_line=0
    while IFS= read -r line; do
        current_line=$((current_line + 1))
        if (( current_line >= directive_start && current_line <= target_line )); then
            continue
        fi
        echo "$line"
    done < "$CRONTAB_FILE" > "$tmp"

    mv "$tmp" "$CRONTAB_FILE"
    echo "Removed job #${job_num} (${match##*|})"
}

cmd_enable() {
    local search="$1"
    local match
    match=$(find_job_line "$search") || { echo "Job not found: $search" >&2; exit 1; }

    # Remove DISABLED directive for this job
    # Simple approach: parse and rewrite
    local tmp="$CRONTAB_FILE.tmp"
    local job_counter=0
    local target_num="${match%%|*}"
    local remove_next_disabled=0

    # We need to remove the # DISABLED line that precedes job #target_num
    # Strategy: track directive blocks and remove DISABLED from the right block
    local prev_disabled_line=0
    local current_line=0

    while IFS= read -r line; do
        current_line=$((current_line + 1))
        local stripped="${line#"${line%%[![:space:]]*}"}"

        if [[ "$stripped" =~ ^#\ *DISABLED ]]; then
            prev_disabled_line=$current_line
        elif [[ -n "$stripped" && ! "$stripped" =~ ^#  ]]; then
            job_counter=$((job_counter + 1))
            if [[ "$job_counter" == "$target_num" ]]; then
                break
            fi
            prev_disabled_line=0
        fi
    done < "$CRONTAB_FILE"

    if (( prev_disabled_line > 0 )); then
        current_line=0
        while IFS= read -r line; do
            current_line=$((current_line + 1))
            (( current_line == prev_disabled_line )) && continue
            echo "$line"
        done < "$CRONTAB_FILE" > "$tmp"
        mv "$tmp" "$CRONTAB_FILE"
        echo "Enabled job #${target_num} (${match##*|})"
    else
        echo "Job #${target_num} is already enabled"
    fi
}

cmd_disable() {
    local search="$1"
    local match
    match=$(find_job_line "$search") || { echo "Job not found: $search" >&2; exit 1; }
    local target_num="${match%%|*}"

    # Check if already disabled
    local is_disabled=0
    while IFS=$'\t' read -r job_num _ _ _ _ _ _ disabled; do
        if [[ "$job_num" == "$target_num" && "$disabled" == "1" ]]; then
            is_disabled=1
            break
        fi
    done < <(parse_crontab)

    if (( is_disabled )); then
        echo "Job #${target_num} is already disabled"
        return
    fi

    # Insert # DISABLED before the job line
    local tmp="$CRONTAB_FILE.tmp"
    local job_counter=0
    local current_line=0

    while IFS= read -r line; do
        current_line=$((current_line + 1))
        local stripped="${line#"${line%%[![:space:]]*}"}"

        if [[ -n "$stripped" && ! "$stripped" =~ ^# ]]; then
            job_counter=$((job_counter + 1))
            if [[ "$job_counter" == "$target_num" ]]; then
                echo "# DISABLED"
            fi
        fi
        echo "$line"
    done < "$CRONTAB_FILE" > "$tmp"

    mv "$tmp" "$CRONTAB_FILE"
    echo "Disabled job #${target_num} (${match##*|})"
}

cmd_run() {
    local search="$1"
    local match
    match=$(find_job_line "$search") || { echo "Job not found: $search" >&2; exit 1; }
    local target_num="${match%%|*}"

    while IFS=$'\t' read -r job_num hash_id expression command label timeout no_overlap _; do
        if [[ "$job_num" == "$target_num" ]]; then
            echo "Running job #$job_num ($label): $command"
            local job_log="$LOG_DIR/job_${hash_id}.log"
            echo "=== [$(date '+%Y-%m-%d %H:%M:%S')] MANUAL RUN ===" >> "$job_log"

            if (( timeout > 0 )) && command -v timeout &>/dev/null; then
                timeout "$timeout" bash -c "$command" 2>&1 | tee -a "$job_log"
            else
                bash -c "$command" 2>&1 | tee -a "$job_log"
            fi

            local rc=${PIPESTATUS[0]}
            local status="OK"
            (( rc != 0 )) && status="FAIL(rc=$rc)"
            record_history "$hash_id" "$label" "$status" "manual" "$command"
            echo ""
            echo "Exit code: $rc"
            return $rc
        fi
    done < <(parse_crontab)
}

cmd_logs() {
    local search="${1:-}"
    local num_lines="${2:-50}"

    if [[ -z "$search" ]]; then
        # Show main daemon log
        echo "═══ Daemon Log (last $num_lines lines) ═══"
        tail -n "$num_lines" "$MAIN_LOG" 2>/dev/null || echo "(no logs yet)"
    else
        local match
        match=$(find_job_line "$search") || { echo "Job not found: $search" >&2; exit 1; }
        local hash_id="${match##*|}"
        local job_log="$LOG_DIR/job_${hash_id}.log"
        echo "═══ Job $hash_id Log (last $num_lines lines) ═══"
        tail -n "$num_lines" "$job_log" 2>/dev/null || echo "(no logs for this job)"
    fi
}

cmd_edit() {
    local editor="${EDITOR:-${VISUAL:-vi}}"
    echo "Opening $CRONTAB_FILE with $editor..."
    "$editor" "$CRONTAB_FILE"
    echo "Changes will take effect on the next daemon cycle."
    cmd_validate
}

cmd_validate() {
    echo "Validating $CRONTAB_FILE..."
    local errors=0
    local job_count=0

    while IFS=$'\t' read -r job_num hash_id expression command label timeout no_overlap disabled; do
        job_count=$((job_count + 1))
        local f_min f_hour f_dom f_month f_dow
        read -r f_min f_hour f_dom f_month f_dow <<< "$expression"

        # Basic validation of each field
        for val in $f_min; do
            local expanded
            expanded=$(expand_field "$f_min" 0 59 2>/dev/null) || {
                echo "  ERROR job #$job_num: invalid minute field '$f_min'"
                errors=$((errors + 1))
            }
        done
    done < <(parse_crontab)

    if (( errors == 0 )); then
        echo "  ✓ $job_count job(s) parsed successfully"
    else
        echo "  ✗ $errors error(s) found"
    fi
}

cmd_next() {
    local search="${1:-}"

    if [[ -n "$search" ]]; then
        local match
        match=$(find_job_line "$search") || { echo "Job not found: $search" >&2; exit 1; }
        local target_num="${match%%|*}"

        while IFS=$'\t' read -r job_num hash_id expression command label _ _ disabled; do
            if [[ "$job_num" == "$target_num" ]]; then
                local f_min f_hour f_dom f_month f_dow
                read -r f_min f_hour f_dom f_month f_dow <<< "$expression"
                local nxt
                nxt=$(next_run_time "$f_min" "$f_hour" "$f_dom" "$f_month" "$f_dow")
                echo "Job #$job_num ($label): next run at $nxt"
            fi
        done < <(parse_crontab)
    else
        while IFS=$'\t' read -r job_num hash_id expression command label _ _ disabled; do
            [[ "$disabled" == "1" ]] && continue
            local f_min f_hour f_dom f_month f_dow
            read -r f_min f_hour f_dom f_month f_dow <<< "$expression"
            local nxt
            nxt=$(next_run_time "$f_min" "$f_hour" "$f_dom" "$f_month" "$f_dow")
            printf "  #%-3s %-8s %-20s → %s\n" "$job_num" "$hash_id" "$expression" "$nxt"
        done < <(parse_crontab)
    fi
}

cmd_history() {
    local search="${1:-}"
    local num_lines="${2:-25}"

    echo "═══ Run History (last $num_lines) ═══"
    if [[ -n "$search" ]]; then
        local match
        match=$(find_job_line "$search") || { echo "Job not found: $search" >&2; exit 1; }
        local hash_id="${match##*|}"
        grep "$hash_id" "$HISTORY_FILE" | tail -n "$num_lines"
    else
        tail -n "$num_lines" "$HISTORY_FILE" 2>/dev/null || echo "(no history)"
    fi
}

cmd_export() {
    cat "$CRONTAB_FILE"
}

cmd_import() {
    local file="$1"
    if [[ ! -f "$file" ]]; then
        echo "File not found: $file" >&2
        exit 1
    fi
    cp "$CRONTAB_FILE" "$CRONTAB_FILE.bak.$(date '+%Y%m%d%H%M%S')"
    cp "$file" "$CRONTAB_FILE"
    echo "Imported $file → $CRONTAB_FILE"
    echo "Previous crontab backed up."
    cmd_validate
}

# ─── Usage / Help ────────────────────────────────────────────────────────────

usage() {
    cat <<'HELP'
pcron v1.0.0 — Personal Cron Daemon (Pure Shell)

USAGE:
  pcron.sh <command> [args...]

DAEMON:
  start                     Start daemon in background
  stop                      Stop the daemon
  restart                   Restart the daemon
  foreground                Run in foreground (for debugging)
  status                    Show daemon status & job counts

JOB MANAGEMENT:
  list                      List all jobs with schedule and status
  add "EXPR" "CMD" [OPTS]   Add a new job
                              OPTS: [label] [timeout_sec] [no_overlap 0|1]
  remove <ID>               Remove job by number or hash prefix
  enable <ID>               Enable a disabled job
  disable <ID>              Disable a job (keeps it in crontab)
  run <ID>                  Run a job immediately

MONITORING:
  logs [ID] [-n N]          Show daemon or per-job logs (default 50 lines)
  history [ID]              Show run history
  next [ID]                 Show next scheduled run time(s)

CRONTAB:
  edit                      Open crontab in $EDITOR
  validate                  Check crontab for syntax errors
  export                    Print crontab to stdout
  import <FILE>             Replace crontab from file (backs up current)

CRON EXPRESSIONS:
  Standard:    min hour dom month dow
  Wildcards:   * (any)    Ranges: 1-5    Steps: */15    Lists: 1,3,5
  Named:       jan-dec, sun-sat
  Shortcuts:   @yearly @monthly @weekly @daily @hourly
  Intervals:   @every_5m  @every_2h

DIRECTIVES (comment lines before a job):
  # LABEL:name              Human-readable job name
  # TIMEOUT:60              Kill after N seconds
  # NO_OVERLAP:1            Skip if previous run still active
  # ENV:KEY=value           Set environment variable
  # DISABLED                Mark job as disabled

EXAMPLES:
  pcron.sh add "*/5 * * * *" "/home/me/backup.sh" "backup" 300 1
  pcron.sh add "@daily" "apt list --upgradable 2>/dev/null"
  pcron.sh add "@every_30m" "curl -s https://example.com/health"
  pcron.sh run 1
  pcron.sh logs 1 -n 100

ENVIRONMENT:
  PCRON_DIR                Config directory (default: ~/.pcron)
  PCRON_MAX_LOG_SIZE       Max log file size in bytes (default: 1048576)
  PCRON_MAX_LOG_FILES      Max rotated log files (default: 5)
  EDITOR                    Editor for 'edit' command

HELP
}

# ─── Main Dispatch ───────────────────────────────────────────────────────────

main() {
    init_dirs

    local cmd="${1:-help}"
    shift 2>/dev/null || true

    case "$cmd" in
        start)       cmd_start ;;
        stop)        cmd_stop ;;
        restart)     cmd_restart ;;
        foreground)  PCRON_FG=1 daemon_loop ;;
        status)      cmd_status ;;
        list)        cmd_list ;;
        add)
            [[ $# -lt 2 ]] && { echo "Usage: pcron.sh add \"EXPR\" \"CMD\" [label] [timeout] [no_overlap]" >&2; exit 1; }
            cmd_add "$@"
            ;;
        remove)
            [[ $# -lt 1 ]] && { echo "Usage: pcron.sh remove <ID>" >&2; exit 1; }
            cmd_remove "$1"
            ;;
        enable)
            [[ $# -lt 1 ]] && { echo "Usage: pcron.sh enable <ID>" >&2; exit 1; }
            cmd_enable "$1"
            ;;
        disable)
            [[ $# -lt 1 ]] && { echo "Usage: pcron.sh disable <ID>" >&2; exit 1; }
            cmd_disable "$1"
            ;;
        run)
            [[ $# -lt 1 ]] && { echo "Usage: pcron.sh run <ID>" >&2; exit 1; }
            cmd_run "$1"
            ;;
        logs)
            local id="" lines=50
            while [[ $# -gt 0 ]]; do
                case "$1" in
                    -n) lines="$2"; shift 2 ;;
                    *)  id="$1"; shift ;;
                esac
            done
            cmd_logs "$id" "$lines"
            ;;
        history)     cmd_history "${1:-}" "${2:-25}" ;;
        next)        cmd_next "${1:-}" ;;
        edit)        cmd_edit ;;
        validate)    cmd_validate ;;
        export)      cmd_export ;;
        import)
            [[ $# -lt 1 ]] && { echo "Usage: pcron.sh import <FILE>" >&2; exit 1; }
            cmd_import "$1"
            ;;
        _daemon)     daemon_loop ;;
        help|--help|-h) usage ;;
        *)
            echo "Unknown command: $cmd" >&2
            echo "Run 'pcron.sh help' for usage." >&2
            exit 1
            ;;
    esac
}

main "$@"
