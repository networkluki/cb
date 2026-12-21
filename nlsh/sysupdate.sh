#!/usr/bin/env bash
#
# Written by Luki Hackwell <dev.networkluki@gmail.com>
#
# sysupdate.sh - update, upgrade and clean a Linux system.
#
# Supported package managers: apt, dnf, yum, zypper, pacman, apk.
# Run with --help for usage.
#
# Exit codes:
#   0  success (a pending reboot is NOT an error)
#   1  one or more steps failed
#   2  invalid usage / arguments
#   3  not running as root
#   4  another instance is already running
#   5  unsupported system / preflight check failed
#
# shellcheck disable=SC2329  # functions are invoked indirectly via step()
set -Eeuo pipefail
IFS=$'\n\t'
umask 027

readonly SCRIPT_VERSION="1.0.0"
readonly PROG="${0##*/}"
export PATH="/usr/local/sbin:/usr/local/bin:/usr/sbin:/usr/bin:/sbin:/bin"

# ----------------------------------------------------------------------------
# Defaults (override with options)
# ----------------------------------------------------------------------------
LOG_FILE="/var/log/sysupdate.log"
STATE_DIR="/var/lib/sysupdate"
LOCK_FILE="/run/sysupdate.lock"
KEEP_SNAPSHOTS=10
JOURNAL_DAYS=14
JOURNAL_MAX_SIZE=""
MIN_FREE_MB=500
NET_TIMEOUT=900

DRY_RUN=0
ASSUME_YES=0
FULL_UPGRADE=0
SKIP_UPGRADE=0
SKIP_CLEAN=0
NO_AUTOREMOVE=0
DO_REBOOT=0
DO_FLATPAK=0
DO_SNAP=0
DO_DOCKER_PRUNE=0
DO_PACMAN_ORPHANS=0

PM=""
LOG_READY=0
UPGRADE_FAILED=0
FREE_BEFORE_MB=0
declare -a FAILED_STEPS=()
declare -a OK_STEPS=()
declare -a SKIPPED_STEPS=()

# ----------------------------------------------------------------------------
# Logging
# ----------------------------------------------------------------------------
log() {
    local IFS=' '
    local level="$1"
    shift
    local line
    line="$(date '+%Y-%m-%dT%H:%M:%S%z') [${level}] $*"
    printf '%s\n' "${line}" >&2
    if (( LOG_READY )); then
        printf '%s\n' "${line}" >> "${LOG_FILE}" || true
    fi
}

die() {
    local code="$1"
    shift
    log ERROR "$*"
    exit "${code}"
}

usage() {
    cat <<EOF
${PROG} ${SCRIPT_VERSION} - update, upgrade and clean a Linux system
Usage: ${PROG} [options]
Actions:
  -n, --dry-run            Show what would change; do not modify the system.
                           (Package index refresh still happens where the
                           tool needs it for an accurate preview.)
  -y, --yes                Do not ask for confirmation (required without a TTY).
      --full-upgrade       apt: full-upgrade, zypper: dist-upgrade.
                           Default is the conservative upgrade that never
                           removes packages (apt) / update (zypper).
      --skip-upgrade       Only run the cleanup phase.
      --skip-clean         Only run the update/upgrade phase.
      --no-autoremove      Do not remove unneeded dependencies (apt, dnf, yum).
      --reboot             Schedule a reboot in 1 minute if one is required
                           (cancel with: shutdown -c).
Optional extras (all off by default):
      --flatpak            Update Flatpak apps, remove unused runtimes.
      --snap               Refresh Snap packages.
      --docker-prune       'docker system prune -f' (stopped containers,
                           dangling images, unused networks, build cache).
                           Volumes are NOT pruned.
      --pacman-orphans     pacman: remove orphaned packages.
Tuning:
      --journal-days N     Keep N days of systemd journal (default ${JOURNAL_DAYS}).
      --journal-size SIZE  Also cap journal size, e.g. 500M, 2G.
      --min-free-mb N      Abort if / or /var has less than N MiB free
                           (default ${MIN_FREE_MB}).
      --log-file PATH      Log file (default ${LOG_FILE}).
      --keep-snapshots N   Package-list snapshots to keep (default ${KEEP_SNAPSHOTS}).
  -h, --help               Show this help.
  -V, --version            Show version.
EOF
}

# ----------------------------------------------------------------------------
# Argument parsing and validation
# ----------------------------------------------------------------------------
require_uint() {
    local name="$1" value="$2"
    [[ "${value}" =~ ^[0-9]{1,6}$ ]] || die 2 "${name} must be a non-negative integer (got: '${value}')"
}

need_value() {
    # need_value <option> <remaining-arg-count>
    (( $2 >= 2 )) || die 2 "$1 needs a value"
}

parse_args() {
    while (( $# > 0 )); do
        case "$1" in
            -n|--dry-run)       DRY_RUN=1 ;;
            -y|--yes)           ASSUME_YES=1 ;;
            --full-upgrade)     FULL_UPGRADE=1 ;;
            --skip-upgrade)     SKIP_UPGRADE=1 ;;
            --skip-clean)       SKIP_CLEAN=1 ;;
            --no-autoremove)    NO_AUTOREMOVE=1 ;;
            --reboot)           DO_REBOOT=1 ;;
            --flatpak)          DO_FLATPAK=1 ;;
            --snap)             DO_SNAP=1 ;;
            --docker-prune)     DO_DOCKER_PRUNE=1 ;;
            --pacman-orphans)   DO_PACMAN_ORPHANS=1 ;;
            --journal-days)     need_value "$1" "$#"; JOURNAL_DAYS="$2"; shift ;;
            --journal-size)     need_value "$1" "$#"; JOURNAL_MAX_SIZE="$2"; shift ;;
            --min-free-mb)      need_value "$1" "$#"; MIN_FREE_MB="$2"; shift ;;
            --keep-snapshots)   need_value "$1" "$#"; KEEP_SNAPSHOTS="$2"; shift ;;
            --log-file)         need_value "$1" "$#"; LOG_FILE="$2"; shift ;;
            -h|--help)          usage; exit 0 ;;
            -V|--version)       printf '%s %s\n' "${PROG}" "${SCRIPT_VERSION}"; exit 0 ;;
            *)                  usage >&2; die 2 "Unknown option: $1" ;;
        esac
        shift
    done

    require_uint "--journal-days" "${JOURNAL_DAYS}"
    require_uint "--min-free-mb" "${MIN_FREE_MB}"
    require_uint "--keep-snapshots" "${KEEP_SNAPSHOTS}"
    if [[ -n "${JOURNAL_MAX_SIZE}" && ! "${JOURNAL_MAX_SIZE}" =~ ^[0-9]+[KMGT]?$ ]]; then
        die 2 "--journal-size must look like 500M or 2G (got: '${JOURNAL_MAX_SIZE}')"
    fi
    [[ "${LOG_FILE}" == /* ]] || die 2 "--log-file must be an absolute path"
    if (( SKIP_UPGRADE && SKIP_CLEAN )); then
        die 2 "--skip-upgrade and --skip-clean together leave nothing to do"
    fi
    if (( DRY_RUN && DO_REBOOT )); then
        die 2 "--reboot cannot be combined with --dry-run"
    fi
}

# ----------------------------------------------------------------------------
# Setup helpers
# ----------------------------------------------------------------------------
have() { command -v "$1" >/dev/null 2>&1; }

require_root() {
    (( EUID == 0 )) || die 3 "Must run as root (try: sudo ${PROG})"
}

acquire_lock() {
    have flock || die 5 "'flock' (util-linux) is required to prevent concurrent runs"
    exec 9>"${LOCK_FILE}" || die 5 "Cannot open lock file ${LOCK_FILE}"
    flock -n 9 || die 4 "Another instance is already running (lock: ${LOCK_FILE})"
}

setup_log() {
    local dir
    dir="$(dirname -- "${LOG_FILE}")"
    [[ -d "${dir}" ]] || die 5 "Log directory does not exist: ${dir}"
    # Root appends to this file: refuse symlinks to avoid being tricked into
    # writing to an arbitrary target if the directory is not root-owned.
    [[ ! -L "${LOG_FILE}" ]] || die 5 "Refusing to write log through symlink: ${LOG_FILE}"
    if [[ ! -e "${LOG_FILE}" ]]; then
        install -m 0640 /dev/null "${LOG_FILE}" || die 5 "Cannot create ${LOG_FILE}"
    fi
    [[ -w "${LOG_FILE}" ]] || die 5 "Log file not writable: ${LOG_FILE}"
    LOG_READY=1
}

detect_pm() {
    local os_name="unknown"
    if [[ -r /etc/os-release ]]; then
        # Parsed, not sourced: sourcing would execute file content and could
        # clash with this script's own (read-only) variables.
        os_name="$(sed -n 's/^PRETTY_NAME=//p' /etc/os-release | head -n 1 | tr -d '"')"
        [[ -n "${os_name}" ]] || os_name="unknown"
    fi
    if   have apt-get; then PM="apt"
    elif have dnf;     then PM="dnf"
    elif have yum;     then PM="yum"
    elif have zypper;  then PM="zypper"
    elif have pacman;  then PM="pacman"
    elif have apk;     then PM="apk"
    else die 5 "No supported package manager found (apt, dnf, yum, zypper, pacman, apk)"
    fi
    log INFO "System: ${os_name}; kernel $(uname -r); package manager: ${PM}"
}

confirm() {
    (( DRY_RUN )) && return 0
    (( ASSUME_YES )) && return 0
    [[ -t 0 ]] || die 2 "No TTY available and --yes not given; refusing to modify the system unattended"
    local answer
    read -r -p "Proceed with system update on $(hostname)? [y/N] " answer
    [[ "${answer}" =~ ^[Yy]([Ee][Ss])?$ ]] || die 0 "Aborted by user"
}

free_kb() { df -Pk -- "$1" | awk 'NR==2 {print $4}'; }

preflight() {
    local path avail_kb need_kb=$(( MIN_FREE_MB * 1024 ))
    for path in / /var; do
        [[ -d "${path}" ]] || continue
        avail_kb="$(free_kb "${path}")"
        [[ "${avail_kb}" =~ ^[0-9]+$ ]] || die 5 "Could not determine free space on ${path}"
        if (( avail_kb < need_kb )); then
            die 5 "Only $(( avail_kb / 1024 )) MiB free on ${path}; need at least ${MIN_FREE_MB} MiB (--min-free-mb)"
        fi
    done
    log INFO "Free space (/): $(( $(free_kb /) / 1024 )) MiB"
}

# ----------------------------------------------------------------------------
# Command execution: stdin from /dev/null, output mirrored to the log file,
# the real exit status of the command is returned (not tee's).
# ----------------------------------------------------------------------------
run_cmd() {
    local rc=0
    local IFS=' '    # so that "$*" is space-separated despite the global IFS
    log INFO "exec: $*"
    set +e
    "$@" </dev/null 2>&1 | tee -a "${LOG_FILE}"
    rc="${PIPESTATUS[0]}"
    set -e
    if (( rc != 0 )); then
        log WARN "command exited with status ${rc}: $*"
    fi
    return "${rc}"
}

# Network-bound, safe-to-interrupt commands only (index refresh).
# Never wrap package installation/removal in a timeout: killing dpkg/rpm
# mid-transaction can leave the package database inconsistent.
run_net() {
    if have timeout; then
        run_cmd timeout "${NET_TIMEOUT}" "$@"
    else
        run_cmd "$@"
    fi
}

# step <label> <function> [args...]
step() {
    local label="$1"
    shift
    log INFO "=== ${label} ==="
    if "$@"; then
        OK_STEPS+=("${label}")
        return 0
    fi
    FAILED_STEPS+=("${label}")
    log ERROR "Step failed: ${label}"
    return 1
}

skip_step() {
    SKIPPED_STEPS+=("$1")
    log INFO "Skipping: $1"
}

# ----------------------------------------------------------------------------
# Package manager abstraction
# ----------------------------------------------------------------------------
# apt options:
#   DPkg::Lock::Timeout   wait for the dpkg lock (apt >= 1.9.11; ignored by older apt)
#   --force-confdef/old   never prompt about conffiles; keep the locally modified
#                         file when a package ships a new default
declare -a APT_OPTS=(
    -y
    -o DPkg::Lock::Timeout=120
    -o Dpkg::Options::=--force-confdef
    -o Dpkg::Options::=--force-confold
)

pm_refresh() {
    case "${PM}" in
        apt)    run_net apt-get -q update ;;
        dnf)    run_net dnf -y -q makecache ;;
        yum)    run_net yum -y -q makecache ;;
        zypper) run_net zypper --non-interactive refresh ;;
        pacman) log INFO "pacman: index is synced as part of -Syu (a bare -Sy risks partial upgrades)" ;;
        apk)    run_net apk update ;;
    esac
}

pm_snapshot() {
    # Record installed packages before changing anything (reference for
    # manual rollback / audit; this is NOT a system snapshot).
    if (( DRY_RUN )); then
        log INFO "Package list snapshot skipped in dry-run"
        return 0
    fi
    local ts file
    ts="$(date '+%Y%m%dT%H%M%S')"
    install -d -m 0750 "${STATE_DIR}" || return 1
    file="${STATE_DIR}/packages-${ts}.txt"
    case "${PM}" in
        apt)            dpkg-query -W -f='${Package} ${Version}\n' > "${file}" ;;
        dnf|yum|zypper) rpm -qa --qf '%{NAME} %{VERSION}-%{RELEASE}\n' | sort > "${file}" ;;
        pacman)         pacman -Q > "${file}" ;;
        apk)            apk info -v | sort > "${file}" ;;
    esac || return 1
    chmod 0640 "${file}"
    log INFO "Package list saved: ${file}"

    # Prune old snapshots (filenames are timestamp-named; glob expansion is sorted).
    local -a snaps=( "${STATE_DIR}"/packages-*.txt )
    local count=${#snaps[@]} i
    if (( count > KEEP_SNAPSHOTS )); then
        for (( i = 0; i < count - KEEP_SNAPSHOTS; i++ )); do
            rm -f -- "${snaps[i]}"
        done
    fi
}

pm_upgrade() {
    local sub rc
    case "${PM}" in
        apt)
            export DEBIAN_FRONTEND=noninteractive
            sub="upgrade"
            (( FULL_UPGRADE )) && sub="full-upgrade"
            if (( DRY_RUN )); then
                run_cmd apt-get -s "${sub}"
            else
                run_cmd apt-get "${APT_OPTS[@]}" "${sub}"
            fi
            ;;
        dnf|yum)
            if (( DRY_RUN )); then
                # check-update: 0 = nothing to do, 100 = updates available, other = error
                rc=0
                run_cmd "${PM}" -q check-update || rc=$?
                (( rc == 0 || rc == 100 ))
            else
                run_cmd "${PM}" -y upgrade
            fi
            ;;
        zypper)
            sub="update"
            (( FULL_UPGRADE )) && sub="dist-upgrade"
            if (( DRY_RUN )); then
                run_cmd zypper --non-interactive "${sub}" --dry-run
            else
                run_cmd zypper --non-interactive "${sub}"
            fi
            ;;
        pacman)
            if (( DRY_RUN )); then
                if have checkupdates; then
                    # checkupdates (pacman-contrib): 0 = updates, 2 = none, 1 = error
                    rc=0
                    run_cmd checkupdates || rc=$?
                    (( rc == 0 || rc == 2 ))
                else
                    log WARN "pacman has no safe dry-run for -Syu; install pacman-contrib for 'checkupdates'"
                    return 0
                fi
            else
                run_cmd pacman -Syu --noconfirm
            fi
            ;;
        apk)
            if (( DRY_RUN )); then
                run_cmd apk upgrade --simulate
            else
                run_cmd apk upgrade
            fi
            ;;
    esac
}

pm_autoremove() {
    if (( NO_AUTOREMOVE )); then
        log INFO "Autoremove disabled by --no-autoremove"
        return 0
    fi
    local -a orphans=()
    case "${PM}" in
        apt)
            export DEBIAN_FRONTEND=noninteractive
            if (( DRY_RUN )); then
                run_cmd apt-get -s autoremove
            else
                run_cmd apt-get -y autoremove
            fi
            ;;
        dnf|yum)
            if (( DRY_RUN )); then
                log INFO "${PM}: no verified dry-run for autoremove; skipped in dry-run"
            else
                run_cmd "${PM}" -y autoremove
            fi
            ;;
        zypper)
            log INFO "zypper has no autoremove; skipped" ;;
        pacman)
            if (( ! DO_PACMAN_ORPHANS )); then
                log INFO "pacman orphan removal is opt-in (--pacman-orphans); skipped"
                return 0
            fi
            mapfile -t orphans < <(pacman -Qdtq 2>/dev/null || true)
            if (( ${#orphans[@]} == 0 )); then
                log INFO "No orphaned packages"
            elif (( DRY_RUN )); then
                log INFO "Orphans that would be removed: $(printf '%s ' "${orphans[@]}")"
            else
                run_cmd pacman -Rns --noconfirm "${orphans[@]}"
            fi
            ;;
        apk)
            log INFO "apk has no autoremove; skipped" ;;
    esac
}

pm_clean_cache() {
    if (( DRY_RUN )); then
        log INFO "Cache cleanup skipped in dry-run"
        return 0
    fi
    case "${PM}" in
        apt)     run_cmd apt-get -y clean ;;
        dnf|yum) run_cmd "${PM}" -y clean all ;;
        zypper)  run_cmd zypper --non-interactive clean --all ;;
        pacman)
            if have paccache; then
                run_cmd paccache -r -k 2    # keep the last 2 versions of each package
            else
                log INFO "paccache not found (pacman-contrib); package cache left untouched"
            fi
            ;;
        apk)
            # Only meaningful when an apk cache is configured; failure is non-fatal.
            run_cmd apk cache clean || log WARN "apk cache clean failed or no cache configured"
            ;;
    esac
}

# Returns: 0 = reboot required, 1 = not required, 2 = unknown
pm_reboot_required() {
    local rc=0
    case "${PM}" in
        apt)
            [[ -f /var/run/reboot-required ]] && return 0
            return 1
            ;;
        dnf|yum)
            have needs-restarting || return 2
            needs-restarting -r >/dev/null 2>&1 || rc=$?
            (( rc == 0 )) && return 1
            (( rc == 1 )) && return 0
            return 2
            ;;
        zypper)
            zypper needs-rebooting >/dev/null 2>&1 || rc=$?
            (( rc == 0 )) && return 1
            (( rc == 102 )) && return 0
            return 2
            ;;
        pacman)
            # Heuristic: the modules directory of the running kernel disappeared
            # after a kernel package upgrade.
            [[ -d "/usr/lib/modules/$(uname -r)" ]] && return 1
            return 0
            ;;
        apk)
            return 2 ;;
    esac
}

# ----------------------------------------------------------------------------
# Distribution-independent steps
# ----------------------------------------------------------------------------
clean_journal() {
    if ! have journalctl || [[ ! -d /run/systemd/system ]]; then
        log INFO "systemd journal not in use; skipped"
        return 0
    fi
    if (( DRY_RUN )); then
        log INFO "Journal usage: $(journalctl --disk-usage 2>/dev/null || echo unknown)"
        log INFO "Would vacuum journal to ${JOURNAL_DAYS} days${JOURNAL_MAX_SIZE:+ and ${JOURNAL_MAX_SIZE}}"
        return 0
    fi
    run_cmd journalctl --vacuum-time="${JOURNAL_DAYS}d" || return 1
    if [[ -n "${JOURNAL_MAX_SIZE}" ]]; then
        run_cmd journalctl --vacuum-size="${JOURNAL_MAX_SIZE}" || return 1
    fi
}

update_flatpak() {
    have flatpak || { log WARN "flatpak not installed"; return 0; }
    if (( DRY_RUN )); then
        run_cmd flatpak remote-ls --updates
    else
        run_cmd flatpak update -y --noninteractive
    fi
}

clean_flatpak() {
    have flatpak || return 0
    if (( DRY_RUN )); then
        log INFO "flatpak unused-runtime removal skipped in dry-run"
    else
        run_cmd flatpak uninstall --unused -y --noninteractive
    fi
}

update_snap() {
    have snap || { log WARN "snap not installed"; return 0; }
    if (( DRY_RUN )); then
        run_cmd snap refresh --list
    else
        run_cmd snap refresh
    fi
}

docker_prune() {
    have docker || { log WARN "docker not installed"; return 0; }
    if (( DRY_RUN )); then
        log INFO "docker prune skipped in dry-run; current usage:"
        run_cmd docker system df
    else
        run_cmd docker system prune -f
    fi
}

reboot_logic() {
    local rc=0
    pm_reboot_required || rc=$?
    case "${rc}" in
        0)
            log WARN "A reboot is required to finish applying updates"
            if (( DO_REBOOT )); then
                log WARN "Scheduling reboot in 1 minute (cancel: shutdown -c)"
                if ! shutdown -r +1 "${PROG}: rebooting to apply updates"; then
                    FAILED_STEPS+=("schedule reboot")
                    return 1
                fi
            fi
            ;;
        1) log INFO "No reboot required" ;;
        *) log INFO "Reboot requirement could not be determined for ${PM}" ;;
    esac
}

summary() {
    local IFS='|'    # step labels contain spaces, so join them with '|'
    log INFO "----- Summary -----"
    log INFO "OK:      ${OK_STEPS[*]:-none}"
    log INFO "Skipped: ${SKIPPED_STEPS[*]:-none}"
    if (( ${#FAILED_STEPS[@]} > 0 )); then
        log ERROR "Failed:  ${FAILED_STEPS[*]}"
    fi
    log INFO "Free space (/): $(( $(free_kb /) / 1024 )) MiB (before: ${FREE_BEFORE_MB} MiB)"
    if (( DRY_RUN )); then
        log INFO "Dry-run: installed packages were not changed"
    fi
}

# ----------------------------------------------------------------------------
# Main
# ----------------------------------------------------------------------------
main() {
    parse_args "$@"
    require_root
    acquire_lock
    setup_log

    trap 'log WARN "Interrupted"; exit 130' INT TERM

    log INFO "${PROG} ${SCRIPT_VERSION} starting (dry-run=${DRY_RUN})"
    detect_pm
    confirm
    preflight
    FREE_BEFORE_MB=$(( $(free_kb /) / 1024 ))

    if (( ! SKIP_UPGRADE )); then
        if step "refresh package index" pm_refresh; then
            step "record package list" pm_snapshot || log WARN "Continuing without package list snapshot"
            step "upgrade packages" pm_upgrade || UPGRADE_FAILED=1
        else
            UPGRADE_FAILED=1
            skip_step "upgrade packages (index refresh failed)"
        fi
        if (( DO_FLATPAK )); then step "update flatpak" update_flatpak || true; fi
        if (( DO_SNAP ));    then step "refresh snap" update_snap || true; fi
    else
        skip_step "update/upgrade phase"
    fi

    if (( ! SKIP_CLEAN )); then
        if (( UPGRADE_FAILED )); then
            # Removing packages after a failed/partial upgrade can make recovery harder.
            skip_step "autoremove (upgrade failed)"
        else
            step "remove unneeded packages" pm_autoremove || true
        fi
        step "clean package cache" pm_clean_cache || true
        step "vacuum systemd journal" clean_journal || true
        if (( DO_FLATPAK ));      then step "clean flatpak" clean_flatpak || true; fi
        if (( DO_DOCKER_PRUNE )); then step "docker prune" docker_prune || true; fi
    else
        skip_step "cleanup phase"
    fi

    if (( ! SKIP_UPGRADE )); then
        reboot_logic || true
    fi

    summary
    (( ${#FAILED_STEPS[@]} == 0 )) || exit 1
    exit 0
}

main "$@"
