#!/usr/bin/env bash
###################################################################################################################################
## Script Name: nbu_oracle_auto_restore.sh
## Author: hozungzan@outlook.com
## Created Date: Dec 28 2023
## Updated Date: Nov 30 2026
## Description: Automates Oracle Database recovery (12c to 23ai) from NetBackup (10.x and 11.x in linux platform).
## Notes:
##   - Supports in-place restore and redirected restore.
##   - Supports latest restore and point-in-time recovery (PITR).
##   - Redirected restore can rename redo members and clear redo groups after restore.
## Disclaimer:
##   - Testing and learning use only. Review and validate carefully before any production use.
###################################################################################################################################
# Keep the legacy "sh script.sh"
if [ -z "${BASH_VERSION:-}" ]; then
    exec /usr/bin/env bash "$0" "$@"
fi
set -u
set -o pipefail
IFS=$'\n\t'

# Internal settings for the NetBackup binaries, RMAN channels and restore throughput.
readonly SCRIPT_NAME="$(basename "$0")"
readonly SCRIPT_VERSION="2.4.3"
readonly REQUIRED_GROUP="oinstall"
readonly NBU_BPLIST="/usr/openv/netbackup/bin/bplist"
readonly NBU_LIBOBK="/usr/openv/netbackup/bin/libobk.so64"
# SBT channel counts for RESTORE DATABASE and RECOVER DATABASE, respectively.
readonly RMAN_RESTORE_CHANNEL_COUNT=4
readonly RMAN_RECOVER_CHANNEL_COUNT=2
# Measured combined NetBackup restore throughput in MB/s. Use 0 to omit the time estimate.
readonly RESTORE_ESTIMATE_MBPS=0

export LANG="en_US.UTF-8"
export LC_ALL="en_US.UTF-8"
export NLS_DATE_FORMAT="MM/DD/YYYY HH24:MI:SS"

# Optional overrides for redirected restore.
datafile_path="${datafile_path:-}"
ora_pfile="${ora_pfile:-}"

# State for the requested recovery target and the control file inventory.
SOURCE_CLIENT=""
NBU_POLICY=""
SID=""
RECOVERY_TIME=""
CNTRLFILE_BAKSET=""
# RECOVERY_TIME is the effective RMAN target. Preserve the original PITR request.
REQUESTED_RECOVERY_TIME=""
CONTROLFILE_TIME=""
ARCHIVE_BACKUP_TIME=""
CONTROLFILE_INDEX=0
CONTROLFILE_PIECES=()
CONTROLFILE_TIMES=()

LOG_DIR="${HOME}/hoyeung_nbora_log"
LOG_FILE=""
LOG_READY=0
TMP_DIR=""

# Logging writes status to the terminal and session log. Stage headings go to the log only.
timestamp() {
    date '+%Y-%m-%d %H:%M:%S'
}

log_line() {
    local level="$1"
    shift
    local line
    line="[$(timestamp)] [$level] $*"
    printf '%s\n' "$line"
    if [[ "$LOG_READY" -eq 1 ]]; then
        printf '%s\n' "$line" >>"$LOG_FILE"
    fi
}

log_stage() {
    if [[ "$LOG_READY" -eq 1 ]]; then
        printf '\n[%s] [INFO] =============== %s ===============\n' "$(timestamp)" "$1" >>"$LOG_FILE"
    fi
}

info() {
    log_line "INFO" "$@"
}

warn() {
    log_line "WARN" "$@"
}

error() {
    log_line "ERROR" "$@"
}

die() {
    error "$@"
    exit 1
}

# Remove temporary command files and reports when the script exits.
cleanup() {
    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}

trap cleanup EXIT

# Command-line arguments and operator help.
usage() {
    cat <<EOF
Usage:
  sh "${SCRIPT_NAME}" -sourceclient <sourceclient_hostname> -sid <database_sid> [-policy <policy_name>] [-recovertime "MM/DD/YYYY HH24:MI:SS"]

Required parameters:
  -sourceclient    Original backup client hostname
  -sid             Oracle SID to restore

Optional parameters:
  -policy          NetBackup policy to search for control file backups
  -recovertime     Point-in-time recovery target in "MM/DD/YYYY HH24:MI:SS"
  -h, --help       Show this help message

Optional environment variables for redirected restore:
  datafile_path    Target path for restored datafiles
  ora_pfile        PFILE path to use for STARTUP NOMOUNT

Examples:
  # In-place restore to latest available backup
  sh "${SCRIPT_NAME}" -sourceclient dbsrv01 -sid orcl

  # In-place point-in-time recovery
  sh "${SCRIPT_NAME}" -sourceclient dbsrv01 -sid orcl -recovertime "12/28/2023 13:40:50"

  # Redirected restore (datafiles restored under a new path)
  datafile_path=/u01/app/oracle/oradata/DB01 sh "${SCRIPT_NAME}" -sourceclient dbsrv01 -sid orcl

  # Redirected restore with custom PFILE for STARTUP NOMOUNT
  datafile_path=/u01/app/oracle/oradata/DB01 ora_pfile=/tmp/db01_pfile.ora sh "${SCRIPT_NAME}" -sourceclient dbsrv01 -sid orcl
EOF
}

argument_error() {
    printf '%s\n' "$1" "Run sh \"${SCRIPT_NAME}\" --help for usage." >&2
    exit 1
}

parse_args() {
    local missing=""

    while [[ $# -gt 0 ]]; do
        case "$1" in
            -sourceclient)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || argument_error "Missing value for -sourceclient."
                SOURCE_CLIENT="$2"
                shift 2
                ;;
            -policy)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || argument_error "Missing value for -policy."
                NBU_POLICY="$2"
                shift 2
                ;;
            -sid)
                [[ $# -ge 2 && -n "$2" && "$2" != -* ]] || argument_error "Missing value for -sid."
                SID="$2"
                shift 2
                ;;
            -recovertime)
                [[ $# -ge 2 && "$2" != -* ]] || argument_error "Missing value for -recovertime."
                RECOVERY_TIME="$2"
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                usage
                die "Unknown parameter: $1"
                ;;
        esac
    done

    [[ -n "$SOURCE_CLIENT" ]] || missing="-sourceclient"
    [[ -n "$SID" ]] || missing="${missing:+${missing}, }-sid"
    [[ -z "$missing" ]] || argument_error "Missing required parameters: ${missing}."
    REQUESTED_RECOVERY_TIME="$RECOVERY_TIME"
}

# Validate the Gregorian calendar date before the script changes the instance.
validate_recovery_time() {
    local expected_format month day year hour minute second
    local month_lengths=(31 28 31 30 31 30 31 31 30 31 30 31)

    [[ -n "$RECOVERY_TIME" ]] || return 0

    expected_format='^([0-9]{2})/([0-9]{2})/([0-9]{4}) ([0-9]{2}):([0-9]{2}):([0-9]{2})$'
    [[ "$RECOVERY_TIME" =~ $expected_format ]] || \
        die "Invalid -recovertime value. Expected format: MM/DD/YYYY HH24:MI:SS"

    month=$((10#${BASH_REMATCH[1]}))
    day=$((10#${BASH_REMATCH[2]}))
    year=$((10#${BASH_REMATCH[3]}))
    hour=$((10#${BASH_REMATCH[4]}))
    minute=$((10#${BASH_REMATCH[5]}))
    second=$((10#${BASH_REMATCH[6]}))

    (( year > 0 && month >= 1 && month <= 12 && day >= 1 && hour < 24 && minute < 60 && second < 60 )) ||
        die "Invalid calendar date or time for -recovertime: ${RECOVERY_TIME}"
    if (( year % 4 == 0 && (year % 100 != 0 || year % 400 == 0) )); then
        month_lengths[1]=29
    fi
    (( day <= month_lengths[month - 1] )) || die "Invalid calendar date or time for -recovertime: ${RECOVERY_TIME}"
}

# Check for the Oracle, NetBackup and shell commands used by the workflow.
require_commands() {
    local cmd

    for cmd in "$NBU_BPLIST" rman sqlplus awk sed grep head nl mktemp mkfifo basename tr sort; do
        if ! command -v "$cmd" >/dev/null 2>&1; then
            die "Required command not found: $cmd"
        fi
    done
}

# Apply the optional backup policy to control file listings and remove NUL bytes.
run_bplist_text() {
    if [[ -n "$NBU_POLICY" ]]; then
        set -- -k "$NBU_POLICY" "$@"
    fi
    "$NBU_BPLIST" "$@" 2>>"$LOG_FILE" | tr -d '\000'
}

# Prepare the session log, temporary workspace and target ORACLE_SID.
init_runtime() {
    local current_user uid gid groups

    if ! id -nG | tr ' ' '\n' | grep -qx "$REQUIRED_GROUP"; then
        die "Current user must belong to the '${REQUIRED_GROUP}' group."
    fi

    current_user="$(id -un)"
    uid="$(id -u)"
    gid="$(id -g)"
    groups="$(id -Gn)"

    mkdir -p "$LOG_DIR" || die "Failed to create log directory: $LOG_DIR"

    LOG_FILE="${LOG_DIR}/${current_user}-$(date +'%Y%m%d%H%M%S').log"
    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/nbu_restore.${SID}.XXXXXX")" || \
        die "Failed to create temporary working directory."

    LOG_READY=1
    export ORACLE_SID="$SID"

    log_stage "Session setup"
    info "Script version: ${SCRIPT_VERSION}"
    info "RMAN restore channels: ${RMAN_RESTORE_CHANNEL_COUNT}"
    info "RMAN recovery channels: ${RMAN_RECOVER_CHANNEL_COUNT}"
    info "Current user: ${current_user} (uid=${uid}, gid=${gid})"
    info "Current groups: ${groups}"
    info "ORACLE_SID set to: ${ORACLE_SID}"
    info "Log file: ${LOG_FILE}"
    info "Working directory: ${TMP_DIR}"
}

validate_runtime_inputs() {
    if [[ -n "$ora_pfile" && ! -f "$ora_pfile" ]]; then
        die "Configured ora_pfile does not exist: ${ora_pfile}"
    fi

    if [[ -n "$datafile_path" ]]; then
        # mkdir -p "$datafile_path" || die "Failed to create redirected datafile path: ${datafile_path}"
        [[ -d "$datafile_path" ]] || die "Redirected datafile path is not a directory: ${datafile_path}"
    fi
}

# Convert NetBackup listing dates to the format used by RMAN and the time comparisons.
month_to_number() {
    case "$1" in
        Jan) printf '01' ;;
        Feb) printf '02' ;;
        Mar) printf '03' ;;
        Apr) printf '04' ;;
        May) printf '05' ;;
        Jun) printf '06' ;;
        Jul) printf '07' ;;
        Aug) printf '08' ;;
        Sep) printf '09' ;;
        Oct) printf '10' ;;
        Nov) printf '11' ;;
        Dec) printf '12' ;;
        *) return 1 ;;
    esac
}

parse_bplist_time() {
    local line="$1"
    local month day year_or_time year time_part month_num

    month="$(awk '{print $5}' <<<"$line")"
    day="$(awk '{print $6}' <<<"$line")"
    year_or_time="$(awk '{print $7}' <<<"$line")"
    month_num="$(month_to_number "$month")" || return 1

    if [[ "$year_or_time" =~ ^[0-9]{4}$ ]]; then
        year="$year_or_time"
        time_part="$(awk '{print $8}' <<<"$line")"
    else
        year="$(date '+%Y')"
        time_part="$year_or_time"
    fi

    printf '%s/%02d/%s %s\n' "$month_num" "$((10#$day))" "$year" "$time_part"
}

# A lexical key compares these fixed-format timestamps without date arithmetic.
time_key() {
    local value="$1"
    printf '%s%s%s%s\n' "${value:6:4}" "${value:0:2}" "${value:3:2}" "${value:11:8}"
}

select_controlfile() {
    CNTRLFILE_BAKSET="${CONTROLFILE_PIECES[$CONTROLFILE_INDEX]}"
    CONTROLFILE_TIME="${CONTROLFILE_TIMES[$CONTROLFILE_INDEX]}"
    info "Selected control file: ${CNTRLFILE_BAKSET}"
    info "Control file NetBackup timestamp: ${CONTROLFILE_TIME}"
    sleep 2
}

# Build the control file inventory for the source client and select the first candidate.
find_control_file() {
    local listing line backup_time piece i target_key
    local inventory="${TMP_DIR}/controlfiles.tsv"
    local sorted_inventory="${TMP_DIR}/controlfiles.sorted.tsv"

    if [[ -n "$NBU_POLICY" ]]; then
        info "NetBackup policy for control file discovery: ${NBU_POLICY}"
    fi
    # Read the full list before selecting so later retries use one stable inventory.
    listing="$(run_bplist_text -t 4 -C "$SOURCE_CLIENT" -Listseconds -R -l '/c*trl*')" ||
        die "Failed to list NetBackup control file backups."
    [[ -n "$listing" ]] || die "No control file backups were found in NetBackup."
    : >"$inventory"
    while IFS= read -r line; do
        [[ -n "$line" ]] || continue
        piece="$(awk '{print $NF}' <<<"$line")"
        backup_time="$(parse_bplist_time "$line")" || die "Cannot parse control file backup timestamp: $line"
        [[ "$backup_time" =~ ^[0-9]{2}/[0-9]{2}/[0-9]{4}\ [0-9]{2}:[0-9]{2}:[0-9]{2}$ ]] ||
            die "Control file listing lacks a full timestamp: $line"
        printf '%s\t%s\t%s\n' "$(time_key "$backup_time")" "$backup_time" "$piece" >>"$inventory"
    done <<<"$listing"
    sort -u "$inventory" >"$sorted_inventory" || die "Failed to sort control file backups."
    CONTROLFILE_PIECES=()
    CONTROLFILE_TIMES=()
    while IFS=$'\t' read -r target_key backup_time piece; do
        CONTROLFILE_TIMES+=("$backup_time")
        CONTROLFILE_PIECES+=("$piece")
    done <"$sorted_inventory"
    [[ -s "$sorted_inventory" ]] || die "No usable control file entries were found."

    # Latest: newest control file. PITR: earliest control file at/after the target.
    # Reject a target newer than the inventory before changing the instance.
    CONTROLFILE_INDEX=$((${#CONTROLFILE_PIECES[@]} - 1))
    if [[ -n "$REQUESTED_RECOVERY_TIME" ]]; then
        target_key="$(time_key "$REQUESTED_RECOVERY_TIME")"
        if [[ "$target_key" < "$(time_key "${CONTROLFILE_TIMES[0]}")" ]]; then
            error "Requested recovery time ${REQUESTED_RECOVERY_TIME} is earlier than the oldest control file backup timestamp ${CONTROLFILE_TIMES[0]}. Please specify a recovery time within the available control file backup range."
            info "Oldest control file backup: ${CONTROLFILE_PIECES[0]}"
            info "Available control file backup range: ${CONTROLFILE_TIMES[0]} to ${CONTROLFILE_TIMES[$CONTROLFILE_INDEX]}"
            info "Recovery has not started; the Oracle instance has not been changed."
            exit 1
        fi
        if [[ "$target_key" > "$(time_key "${CONTROLFILE_TIMES[$CONTROLFILE_INDEX]}")" ]]; then
            error "Requested recovery time ${REQUESTED_RECOVERY_TIME} is later than the newest control file backup timestamp ${CONTROLFILE_TIMES[$CONTROLFILE_INDEX]}. Please specify an earlier recovery time."
            info "Newest control file backup: ${CONTROLFILE_PIECES[$CONTROLFILE_INDEX]}"
            info "Recovery has not started; the Oracle instance has not been changed."
            exit 1
        fi
        for ((i=0; i<${#CONTROLFILE_PIECES[@]}; i++)); do
            if [[ "$(time_key "${CONTROLFILE_TIMES[$i]}")" < "$target_key" ]]; then
                continue
            fi
            CONTROLFILE_INDEX=$i
            break
        done
    fi
    sleep 3
    select_controlfile
}

mount_database() {
    run_rman_script "mount_controlfile" <<'EOF'
ALTER DATABASE MOUNT;
EXIT;
EOF
}

# Parse only archive rows inside AVAILABLE SBT backup sets. Do not use backup
# completion times or TAG timestamps. RMAN output is kept in the main log.
parse_archive_backup_list() {
    awk -v mode="${2:-time}" '
    function key(d, t) { return substr(d,7,4) substr(d,1,2) substr(d,4,2) t }
    function flush( i, thread, k) {
        if (device == "SBT_TAPE" && pieces > 0 && !unavailable) {
            for (i=1; i<=rows; i++) {
                thread=threads[i]; k=keys[i]
                if (!(thread in latest) || k > latest[thread]) {
                    latest[thread]=k; times[thread]=dates[i]
                    evidence[thread]=set_line "\n" piece_lines "\n" archive_lines[i]
                }
            }
        }
        rows=0; pieces=0; unavailable=0; piece_lines=""
    }
    /^[[:space:]]*[0-9]+[[:space:]]+/ && ($3 == "SBT_TAPE" || $3 == "DISK") {
        flush(); device=$3; set_line=$0; next
    }
    /BP Key:/ {
        pieces++
        piece_lines=piece_lines $0 "\n"
        if ($0 !~ /Status:[[:space:]]+AVAILABLE([[:space:]]|$)/) unavailable=1
        next
    }
    /Handle:/ { piece_lines=piece_lines $0 "\n"; next }
    NF == 8 && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ &&
    $3 ~ /^[0-9]+$/ && $6 ~ /^[0-9]+$/ &&
    $7 ~ /^[0-9][0-9]\/[0-9][0-9]\/[0-9][0-9][0-9][0-9]$/ &&
    $8 ~ /^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]$/ {
        rows++; threads[rows]=$1; keys[rows]=key($7,$8); dates[rows]=$7 " " $8; archive_lines[rows]=$0
        next
    }
    END {
        flush()
        for (thread in latest) {
            if (boundary == "" || latest[thread] < boundary) {
                boundary=latest[thread]; result=times[thread]
            }
        }
        if (mode == "summary") {
            print "LIST BACKUP OF ARCHIVELOG ALL — key records"
            for (thread in latest) {
                print "Thread " thread " latest available archive backup:"
                print "BS Key / Size / Device Type / Elapsed Time / Completion Time"
                print "Thrd / Seq / Low SCN / Low Time / Next SCN / Next Time"
                print evidence[thread]
            }
            if (result == "") print "No matching AVAILABLE SBT archive backup records."
        } else {
            if (result == "") print "UNKNOWN"; else print result
        }
    }' "$1"
}

# Inspect the mounted control file for the latest archived redo recorded for each thread.
inspect_archive_backups() {
    local list_file="${TMP_DIR}/archive_backups.list" result
    local command_file="${TMP_DIR}/list_archive_backups.rcv"
    cat >"$command_file" <<'EOF'
LIST BACKUP OF ARCHIVELOG ALL;
EXIT;
EOF
    if ! rman target / nocatalog @"$command_file" >"$list_file" 2>&1; then
        cat "$list_file" >>"$LOG_FILE"
        error "Failed to list archive backups from the mounted control file."
        return 1
    fi
    # Some RMAN diagnostics can be printed even when the process returns zero.
    if grep -Eq '^[[:space:]]*(RMAN-|ORA-)[0-9]+:' "$list_file"; then
        cat "$list_file" >>"$LOG_FILE"
        error "RMAN reported an error while listing archive backups."
        return 1
    fi
    result="$(parse_archive_backup_list "$list_file")" || return 1
    if [[ "$result" != UNKNOWN && ! "$result" =~ ^[0-9]{2}/[0-9]{2}/[0-9]{4}\ [0-9]{2}:[0-9]{2}:[0-9]{2}$ ]]; then
        error "Unexpected archive backup list result."
        return 1
    fi
    parse_archive_backup_list "$list_file" summary >>"$LOG_FILE" || return 1
    ARCHIVE_BACKUP_TIME="$result"
    info "Estimated recovery limit from archived redo backup records: ${ARCHIVE_BACKUP_TIME}"
    return 0
}

# Offer the recorded archive backup limit when the operator has not requested a time.
confirm_latest_target() {
    local answer=""
    if [[ "$ARCHIVE_BACKUP_TIME" != UNKNOWN ]]; then
        printf ' Use %s as the recovery target? [y/N]: ' "$ARCHIVE_BACKUP_TIME"
        read -r answer || answer=""
        case "$answer" in
            y|Y|yes|YES|Yes)
                RECOVERY_TIME="$ARCHIVE_BACKUP_TIME"
                info "Accepted recovery time: ${RECOVERY_TIME}"
                return 0
                ;;
        esac
        info "Suggested recovery time declined."
    else
        warn "The control file does not contain enough available archive backup records to determine a time."
    fi
    RECOVERY_TIME=""
    warn "During RECOVER, you may need to manually add archived log files for recovery to succeed. Please contact Oracle Technical Support for assistance."
    info "Continuing the original latest recovery without SET UNTIL TIME."
}

# Return the instance to NOMOUNT if no candidate covers the requested time.
stop_uncovered_recovery() {
    error "The current backup records cannot support recovery to ${REQUESTED_RECOVERY_TIME}. Please adjust the recovery time."
    info "Source client: ${SOURCE_CLIENT}; target SID: ${SID}"
    info "Last restored control file: ${CNTRLFILE_BAKSET}"
    info "Control file NetBackup timestamp: ${CONTROLFILE_TIME}"
    info "Estimated recovery limit from archived redo backup records: ${ARCHIVE_BACKUP_TIME}"
    startup_database || die "Could not return to NOMOUNT. Check the actual instance state; the last successful state was MOUNT."
    info "Instance is NOMOUNT using ${ora_pfile:-the default parameter file}."
    info "The control file above was last restored and inspected in MOUNT; a NOMOUNT instance does not mount a control file. No database datafiles have been restored by this run."
    exit 1
}

# Restore and mount each candidate as needed before starting the datafile restore.
prepare_controlfile_and_target() {
    while :; do
        log_stage "Control file restore and mount"
        log_selected_backup_details
        startup_database || die "Failed to start the Oracle instance in NOMOUNT."
        restore_controlfile || die "Failed to restore the control file."
        mount_database || die "Failed to mount the restored control file."
        log_stage "Archived redo backup check"
        inspect_archive_backups || die "Failed to inspect archive backup coverage. See ${LOG_FILE}"

        if [[ -z "$REQUESTED_RECOVERY_TIME" ]]; then
            confirm_latest_target
            return 0
        fi
        # Equality is sufficient: do not change the user's PITR target.
        if [[ "$ARCHIVE_BACKUP_TIME" != UNKNOWN ]]; then
            if [[ ! "$(time_key "$ARCHIVE_BACKUP_TIME")" < "$(time_key "$REQUESTED_RECOVERY_TIME")" ]]; then
                info "Estimated recovery limit covers requested time: ${REQUESTED_RECOVERY_TIME}"
                return 0
            fi
        fi
        if (( CONTROLFILE_INDEX + 1 >= ${#CONTROLFILE_PIECES[@]} )); then
            stop_uncovered_recovery
        fi
        warn "Requested time is not covered; trying the next newer control file backup."
        CONTROLFILE_INDEX=$((CONTROLFILE_INDEX + 1))
        select_controlfile
    done
}

log_selected_backup_details() {
    {
        printf '\n[%s] [INFO] Selected control file backup details for %s\n' "$(timestamp)" "$CNTRLFILE_BAKSET"
        run_bplist_text -t 4 -C "$SOURCE_CLIENT" -Listseconds -R -l "$CNTRLFILE_BAKSET"
        printf '\n'
    } >>"$LOG_FILE" 2>&1
}

# Use the same effective recovery time for the preview, restore and recovery commands.
build_until_clause() {
    if [[ -n "$RECOVERY_TIME" ]]; then
        printf '    SET UNTIL TIME "TO_DATE('\''%s'\'', '\''MM/DD/YYYY HH24:MI:SS'\'')";\n' "$RECOVERY_TIME"
    fi
}

# Generate matching allocation and release commands for the SBT channel count.
build_channel_commands() {
    local action="$1" count="$2" channel index

    for ((index = 0; index < count; index++)); do
        printf -v channel 'ch%02d' "$index"
        if [[ "$action" == allocate ]]; then
            printf "    ALLOCATE CHANNEL %s TYPE SBT_TAPE PARMS 'SBT_LIBRARY=%s';\n" "$channel" "$NBU_LIBOBK"
        else
            printf '    RELEASE CHANNEL %s;\n' "$channel"
        fi
    done
}

# Animate the terminal status while RMAN writes its detailed output to the session log.
run_rman_with_progress() (
    local script_file="$1" phase="$2"
    local progress_pipe="${script_file}.progress" reporter_pid status=0 dots='.'

    mkfifo "$progress_pipe" || return 1
    # Hold both ends open so the reporter can time out while waiting for the stop message.
    exec 3<>"$progress_pipe" || return 1
    rm -f "$progress_pipe" || return 1
    printf '%s%s' "$phase" "$dots"
    while ! IFS= read -r -t 1 <&3; do
        if [[ "$dots" == '...' ]]; then
            dots='.'
        else
            dots+='.'
        fi
        printf '\r%s%-3s' "$phase" "$dots"
    done &
    reporter_pid=$!
    trap 'kill "$reporter_pid" 2>/dev/null || :; wait "$reporter_pid" 2>/dev/null || :; printf "\r%s...\n" "$phase"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    rman target / nocatalog @"$script_file" 3>&- >>"$LOG_FILE" 2>&1 ||
        status=$?
    printf '\n' >&3
    wait "$reporter_pid"
    trap - EXIT
    printf '\r%s...\n' "$phase"
    return "$status"
)

# Write and run an RMAN command file, and propagate any failed exit status.
run_rman_script() {
    local name="$1"
    local phase="${2:-}"
    local script_file="${TMP_DIR}/${name}.rcv"

    cat >"$script_file" || return 1

    if [[ -n "$phase" && -t 1 ]]; then
        if ! run_rman_with_progress "$script_file" "$phase"; then
            error "RMAN step or progress logging failed: ${name}. See ${LOG_FILE}"
            return 1
        fi
        return 0
    fi

    if [[ -n "$phase" ]]; then
        printf '%s...\n' "$phase"
    fi
    if ! rman target / nocatalog @"$script_file" >>"$LOG_FILE" 2>&1; then
        error "RMAN step failed: ${name}. See ${LOG_FILE}"
        return 1
    fi

    return 0
}

# Start the target instance in NOMOUNT before replacing its control file.
startup_database() {
    local startup_clause

    if [[ -n "$ora_pfile" ]]; then
        info "Starting instance in NOMOUNT using custom PFILE: ${ora_pfile}"
        startup_clause="STARTUP FORCE NOMOUNT PFILE='${ora_pfile}';"
    else
        info "Starting instance in NOMOUNT using default parameter file."
        startup_clause="STARTUP FORCE NOMOUNT;"
    fi

    run_rman_script "startup_nomount" <<EOF
${startup_clause}
EXIT;
EOF
}

restore_controlfile() {
    info "Restoring control file from backup piece: ${CNTRLFILE_BAKSET}"
    run_rman_script "restore_controlfile" <<EOF
RUN {
    ALLOCATE CHANNEL ch00 TYPE 'SBT_TAPE' PARMS 'SBT_LIBRARY=${NBU_LIBOBK}';
    SEND 'NB_ORA_CLIENT=${SOURCE_CLIENT}';
    RESTORE PRIMARY CONTROLFILE FROM '${CNTRLFILE_BAKSET}';
    RELEASE CHANNEL ch00;
}
EXIT;
EOF
}

# Report the mounted inventory before restore and the recorded file sizes afterwards.
report_datafile_count() {
    local result phase="${1:-before restore}" count
    local count_format='^[[:space:]]*DATAFILES ([0-9]+) ([0-9]+\.[0-9]{2}) ([0-9]+) ([0-9]+)[[:space:]]*$'

    if result="$(sqlplus -L -S / as sysdba 2>>"$LOG_FILE" <<'EOF'
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT FAILURE
SET PAGESIZE 0
SET FEEDBACK OFF
SET HEADING OFF
SET ECHO OFF
SET TRIMOUT ON
SELECT 'DATAFILES ' || COUNT(*) || ' ' ||
       TO_CHAR(NVL(SUM(COALESCE(NULLIF(bytes, 0), NULLIF(create_bytes, 0))), 0) / 1000000000,
               'FM999999999999990D00', 'NLS_NUMERIC_CHARACTERS = ''.,''') || ' ' ||
       COUNT(CASE WHEN NVL(bytes, 0) = 0 AND create_bytes > 0 THEN 1 END) || ' ' ||
       COUNT(CASE WHEN NVL(bytes, 0) = 0 AND NVL(create_bytes, 0) = 0 THEN 1 END)
FROM v$datafile;
EXIT;
EOF
)" && [[ "$result" =~ $count_format ]]; then
        count="${BASH_REMATCH[1]}"
        if [[ "$phase" == 'before restore' ]]; then
            info "Datafiles recorded in the mounted control file: ${count}"
            return 0
        fi
        if [[ "$count" == 0 || "${BASH_REMATCH[4]}" == "$count" ]]; then
            warn "Datafile size unavailable ${phase}."
        elif [[ "${BASH_REMATCH[4]}" != 0 ]]; then
            warn "Partial datafile size: ${BASH_REMATCH[2]} GB (${BASH_REMATCH[4]} datafiles have no size recorded)."
        elif [[ "${BASH_REMATCH[3]}" != 0 ]]; then
            info "Estimated total datafile size: ${BASH_REMATCH[2]} GB (uses creation size for ${BASH_REMATCH[3]} datafiles)."
        else
            info "Estimated total size of restored datafiles: approximately ${BASH_REMATCH[2]} GB."
        fi
    else
        printf '%s\n' "$result" >>"$LOG_FILE"
        warn "Datafile count is unavailable ${phase}. See ${LOG_FILE}"
    fi
}

# Estimate the restore volume from the datafile backup sets and proxy copies selected by RMAN.
report_backup_read_estimate() {
    local preview="${TMP_DIR}/restore_preview.log" estimate line
    local newname_clause="" proxy_sizes=/dev/null

    if [[ -n "$datafile_path" ]]; then
        newname_clause="    SET NEWNAME FOR DATABASE TO '${datafile_path}/%N%f.dbf';"
    fi

    if ! rman target / nocatalog >"$preview" 2>&1 <<EOF
RUN {
$(build_channel_commands allocate "$RMAN_RESTORE_CHANNEL_COUNT")
    SEND 'NB_ORA_CLIENT=${SOURCE_CLIENT}';
$(build_until_clause)
${newname_clause}
    RESTORE DATABASE FORCE PREVIEW;
}
EXIT;
EOF
    then
        cat "$preview" >>"$LOG_FILE"
        warn "NetBackup read estimate unavailable. RMAN preview failed. See ${LOG_FILE}"
        return 0
    fi
    cat "$preview" >>"$LOG_FILE"
    if grep -Eq '^[[:space:]]*List of Proxy Copies[[:space:]]*$' "$preview"; then
        proxy_sizes="${TMP_DIR}/restore_proxy_sizes.txt"
        if ! sqlplus -L -S / as sysdba >"$proxy_sizes" 2>>"$LOG_FILE" <<'EOF'
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT FAILURE
SET PAGESIZE 0
SET FEEDBACK OFF
SET HEADING OFF
SET TRIMOUT ON
SELECT 'PROXY ' || recid || ' ' || (blocks * block_size)
FROM v$proxy_datafile
WHERE file# > 0 AND status = 'A' AND device_type = 'SBT_TAPE';
EXIT;
EOF
        then
            cat "$proxy_sizes" >>"$LOG_FILE"
            warn "NetBackup read estimate unavailable. Could not query proxy copy sizes. See ${LOG_FILE}"
            return 0
        fi
    fi
    if ! estimate="$(LC_ALL=C awk -v speed="$RESTORE_ESTIMATE_MBPS" '
        BEGIN { scale["K"]=1024; scale["M"]=1024^2; scale["G"]=1024^3; scale["T"]=1024^4; scale["P"]=1024^5; scale["B"]=1 }
        /^[[:space:]]*(RMAN-|ORA-)[0-9]+:/ { failed=1 }
        $1 == "PROXY" && $2 ~ /^[0-9]+$/ && $3 ~ /^[0-9]+$/ { proxy_sizes[$2]=$3+0; next }
        /^[[:space:]]*List of / && $0 !~ /in backup set/ { proxy_list=($0 ~ /List of Proxy Copies/) }
        proxy_list && $1 ~ /^[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 == "AVAILABLE" {
            selected_proxy[$1]=1
            next
        }
        $1 ~ /^[0-9]+$/ && ($3 == "SBT_TAPE" || $5 == "SBT_TAPE") {
            sizes[$1]=($5 == "SBT_TAPE" ? $4 : $2)
            next
        }
        tolower($0) ~ /^[[:space:]]*list of data ?files in backup set [0-9]+[[:space:]]*$/ {
            key=$NF
            if (key in seen) next
            if (!(key in sizes)) { failed=1; next }
            if (sizes[key] !~ /^[0-9]+([.][0-9]+)?[BKMGTP]?$/) { failed=1; next }
            unit=substr(sizes[key],length(sizes[key]),1)
            seen[key]=1
            count++
            bytes += (sizes[key]+0) * ((unit in scale) ? scale[unit] : 1)
        }
        END {
            for (key in selected_proxy) {
                if (proxy_sizes[key] <= 0) exit 1
                bytes += proxy_sizes[key]
                proxies++
            }
            if (failed || !(count || proxies)) exit 1
            if (proxies)
                printf "Estimated datafile restore volume: %.2f GB (%d backup sets, %d proxy copies at recorded datafile size).\n", bytes/1e9, count, proxies
            else
                printf "Estimated NetBackup read volume for a full datafile restore: %.2f GB (%d backup sets).\n", bytes/1e9, count
            if (speed ~ /^[0-9]+([.][0-9]+)?$/ && speed+0 > 0)
                printf "Estimated read time at %s MB/s: %.1f minutes.\n", speed, bytes/(speed*60000000)
        }
    ' "$proxy_sizes" "$preview")"; then
        warn "NetBackup read estimate unavailable. RMAN preview did not provide usable datafile backup set sizes. See ${LOG_FILE}"
        return 0
    fi
    while IFS= read -r line; do info "$line"; done <<<"$estimate"
}

# Restore to the datafile locations recorded in the mounted control file.
restore_database_in_place() {
    info "Restoring database in-place."

    run_rman_script "restore_database_in_place" "Restoring" <<EOF
RUN {
$(build_channel_commands allocate "$RMAN_RESTORE_CHANNEL_COUNT")
    SEND 'NB_ORA_CLIENT=${SOURCE_CLIENT}';
$(build_until_clause)
    RESTORE DATABASE;
$(build_channel_commands release "$RMAN_RESTORE_CHANNEL_COUNT")
}
EXIT;
EOF
}

# Restore to the requested directory and switch the control file to the new datafile names.
restore_database_redirected() {
    info "Restoring database to redirected path: ${datafile_path}"

    run_rman_script "restore_database_redirected" "Restoring" <<EOF
RUN {
$(build_channel_commands allocate "$RMAN_RESTORE_CHANNEL_COUNT")
    SEND 'NB_ORA_CLIENT=${SOURCE_CLIENT}';
$(build_until_clause)
    SET NEWNAME FOR DATABASE TO '${datafile_path}/%N%f.dbf';
    RESTORE DATABASE;
    SWITCH DATAFILE ALL;
$(build_channel_commands release "$RMAN_RESTORE_CHANNEL_COUNT")
}
EXIT;
EOF
}

# Update and verify tempfile paths in the control file before the database is opened.
update_tempfile_paths() {
    local tempfile_numbers file_number target_path actual switches="" expected=""

    if ! tempfile_numbers="$(sqlplus -L -S / as sysdba 2>>"$LOG_FILE" <<'EOF'
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT FAILURE
SET PAGESIZE 0
SET FEEDBACK OFF
SET HEADING OFF
SET ECHO OFF
SELECT TO_CHAR(file#, 'FM9999999990') FROM v$tempfile ORDER BY file#;
EXIT;
EOF
)"; then
        printf '%s\n' "$tempfile_numbers" >>"$LOG_FILE"
        error "Failed to query tempfile numbers. See ${LOG_FILE}"
        return 1
    fi

    while IFS=$' \t' read -r file_number; do
        [[ -n "$file_number" ]] || continue
        if [[ ! "$file_number" =~ ^[0-9]+$ ]]; then
            printf '%s\n' "$tempfile_numbers" >>"$LOG_FILE"
            error "Unexpected tempfile query output. See ${LOG_FILE}"
            return 1
        fi
        target_path="${datafile_path%/}/temp_${file_number}.dbf"
        switches+="    SWITCH TEMPFILE ${file_number} TO '${target_path}';"$'\n'
        expected+="${file_number}|${target_path}"$'\n'
    done <<<"$tempfile_numbers"

    if [[ -z "$switches" ]]; then
        info "No tempfiles were found in the mounted control file."
        return 0
    fi

    info "Updating tempfile paths for the redirected restore."
    run_rman_script "switch_tempfiles" <<EOF || return 1
RUN {
${switches}}
EXIT;
EOF

    if ! actual="$(sqlplus -L -S / as sysdba 2>>"$LOG_FILE" <<'EOF'
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT FAILURE
SET PAGESIZE 0
SET FEEDBACK OFF
SET HEADING OFF
SET ECHO OFF
SET LINESIZE 1024
SET TRIMOUT ON
SELECT TO_CHAR(file#, 'FM9999999990') || '|' || name FROM v$tempfile ORDER BY file#;
EXIT;
EOF
)" || [[ "$actual" != "${expected%$'\n'}" ]]; then
        printf 'Expected tempfile paths:\n%sActual SQL*Plus output:\n%s\n' "$expected" "$actual" >>"$LOG_FILE"
        error "Tempfile path verification failed. See ${LOG_FILE}"
        return 1
    fi
    info "Verified tempfile paths in the mounted control file."
}

# Read the online redo log members from the mounted control file.
query_online_redo_members() {
    sqlplus -L -S / as sysdba <<'EOF'
WHENEVER OSERROR EXIT FAILURE
WHENEVER SQLERROR EXIT FAILURE
SET PAGESIZE 0
SET FEEDBACK OFF
SET HEADING OFF
SET ECHO OFF
SET LINESIZE 1024
SET TRIMOUT ON
SELECT member FROM v$logfile WHERE type = 'ONLINE';
EXIT;
EOF
}

# Check target names for collisions, relocate online redo members and verify the result.
update_redolog_path() {
    local redo_list_file="${TMP_DIR}/redo_logs_list.txt"
    local redo_clean_file="${TMP_DIR}/redo_logs_list.clean"
    local group_list_file="${TMP_DIR}/logfile_groups.sql"
    local batch_sql_file="${TMP_DIR}/rename_redo_batch.sql"
    local redo_member new_member_path expected actual
    local expected_file="${TMP_DIR}/expected_redo_paths.txt"

    info "Updating redo log paths under redirected restore path."

    if ! query_online_redo_members >"$redo_list_file" 2>>"$LOG_FILE"; then
        cat "$redo_list_file" >>"$LOG_FILE"
        error "Failed to query current redo log members."
        return 1
    fi

    awk 'NF {print $0}' "$redo_list_file" >"$redo_clean_file"
    [[ -s "$redo_clean_file" ]] || {
        warn "No redo log members were returned from v\$logfile. Skipping redo rename step."
        return 0
    }

    if ! sqlplus -S / as sysdba >"$group_list_file" 2>>"$LOG_FILE" <<'EOF'
WHENEVER SQLERROR EXIT SQL.SQLCODE
SET PAGESIZE 0
SET FEEDBACK OFF
SET HEADING OFF
SET VERIFY OFF
SET ECHO OFF
SET TRIMSPOOL ON
SELECT 'ALTER DATABASE CLEAR LOGFILE GROUP ' || GROUP# || ';' FROM v$log;
EXIT;
EOF
    then
        error "Failed to query redo log groups."
        return 1
    fi

    : >"$expected_file" || return 1
    {
        printf 'WHENEVER OSERROR EXIT FAILURE\nWHENEVER SQLERROR EXIT FAILURE\n'
        printf 'CONNECT / AS SYSDBA\n'
        while IFS= read -r redo_member; do
            new_member_path="${datafile_path}/$(basename "$redo_member")"
            printf '%s\n' "$new_member_path" >>"$expected_file"
            if [[ "$redo_member" != "$new_member_path" ]]; then
                printf "ALTER DATABASE RENAME FILE '%s' TO '%s';\n" "$redo_member" "$new_member_path"
            fi
        done <"$redo_clean_file"
        awk 'NF {print $0}' "$group_list_file"
        printf 'EXIT;\n'
    } >"$batch_sql_file" || return 1

    expected="$(sort "$expected_file")" || return 1
    if [[ "$expected" != "$(sort -u "$expected_file")" ]]; then
        error "Multiple online redo members map to the same target path."
        return 1
    fi

    if ! sqlplus -S /nolog @"$batch_sql_file" >>"$LOG_FILE" 2>&1; then
        error "Redo log path update failed. Review ${LOG_FILE}"
        return 1
    fi

    if ! actual="$(query_online_redo_members 2>>"$LOG_FILE" | awk 'NF' | sort)" || [[ "$actual" != "$expected" ]]; then
        printf 'Expected online redo paths:\n%s\nActual SQL*Plus output:\n%s\n' "$expected" "$actual" >>"$LOG_FILE"
        error "Online redo path verification failed. See ${LOG_FILE}"
        return 1
    fi
    info "Verified online redo paths in the mounted control file."
}

# Apply redo using the recovery channel count and leave the database mounted.
recover_database() {
    info "Recovering database; the instance will remain MOUNTED."

    run_rman_script "recover_database" "Recovering" <<EOF
RUN {
$(build_channel_commands allocate "$RMAN_RECOVER_CHANNEL_COUNT")
    SEND 'NB_ORA_CLIENT=${SOURCE_CLIENT}';
$(build_until_clause)
    RECOVER DATABASE;
$(build_channel_commands release "$RMAN_RECOVER_CHANNEL_COUNT")
}
EXIT;
EOF
}

# Report the outcome and display the manual OPEN RESETLOGS command.
report_recovery_success() {
    if [[ -n "$RECOVERY_TIME" ]]; then
        info "Database recovery completed successfully to target time: ${RECOVERY_TIME}"
    else
        info "Database recovery completed successfully without an explicit time target."
        info "An exact recovered timestamp is not determined by this run; see the RMAN recovery log."
    fi
    info "Database remains MOUNTED. To open it for use, connect as SYSDBA and run:"
    info "   sqlplus / as sysdba"
    info "   ALTER DATABASE OPEN RESETLOGS;"
}

# Give the operator time to check the selected control file before the instance is restarted.
pause_before_restore() {
    info "Selected control file backup: ${CNTRLFILE_BAKSET}"
    if [[ -n "$RECOVERY_TIME" ]]; then
        info "Recovery target time: ${RECOVERY_TIME}"
    else
        info "Recovery target time: latest available backup state"
    fi

    info "A 30-second safety delay starts now. Press Ctrl+C to abort."
    sleep 30
}

# Run discovery, instance preparation, datafile restore and media recovery in order.
main() {
    parse_args "$@"
    [[ "$RMAN_RESTORE_CHANNEL_COUNT" =~ ^[1-9][0-9]*$ ]] || die "RMAN_RESTORE_CHANNEL_COUNT must be a positive integer."
    [[ "$RMAN_RECOVER_CHANNEL_COUNT" =~ ^[1-9][0-9]*$ ]] || die "RMAN_RECOVER_CHANNEL_COUNT must be a positive integer."
    validate_recovery_time
    require_commands
    init_runtime
    validate_runtime_inputs

    if [[ -n "$datafile_path" ]]; then
        info "Redirected restore enabled. Datafiles will be restored under: ${datafile_path}"
    else
        info "In-place restore enabled. Original datafile paths will be reused."
    fi

    log_stage "NetBackup control file discovery"
    find_control_file
    pause_before_restore
    prepare_controlfile_and_target

    log_stage "Database restore"
    report_datafile_count
    report_backup_read_estimate
    if [[ -n "$datafile_path" ]]; then
        restore_database_redirected || die "Failed to restore the database to the redirected path."
        report_datafile_count 'after restore'
        log_stage "Tempfile path update"
        update_tempfile_paths || die "Failed to update tempfile paths."
        log_stage "Online redo log path update"
        update_redolog_path || die "Failed to update or verify online redo paths."
    else
        restore_database_in_place || die "Failed to restore the database."
        report_datafile_count 'after restore'
    fi

    log_stage "Database recovery"
    recover_database || die "Failed to recover the database."
    log_stage "Recovery result"
    report_recovery_success
}

main "$@"
