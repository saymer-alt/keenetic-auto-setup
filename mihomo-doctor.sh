#!/bin/sh

# BEGIN MIHOMO LIFECYCLE LOCK v1
# Kept identical in standalone consumers (curl | sh needs no library).
# A short mkdir guard serializes ALL metadata changes, including stale recovery.
# Never steal this guard: a crash inside its tiny critical section fails closed.
# An operator may remove an abandoned guard only with maintenance stopped.
MIHOMO_LIFECYCLE_LOCK="/tmp/mihomo-lifecycle.lock.d"
MAINT_MARKER="/tmp/mihomo.maintenance"
ML_ID=""
ML_GATE=""
ML_MARKER=""
ML_LIFECYCLE_HELD=0

ml_starttime() {
    local data tail
    case "$1" in ''|*[!0-9]*) return 1 ;; esac
    data=$(cat "/proc/$1/stat" 2>/dev/null) || return 1
    # comm (field 2) may contain spaces and ')'; strip through its LAST ') '.
    tail=${data##*) }
    [ "$tail" != "$data" ] || return 1
    printf '%s\n' "$tail" | awk 'NF >= 20 && $20 ~ /^[0-9]+$/ { print $20; ok=1 } END { if (!ok) exit 1 }'
}

ml_identity() {
    local start
    [ -n "$ML_ID" ] && return 0
    start=$(ml_starttime "$$") || return 1
    ML_ID="$$ $start"
}

# 0 = live identity, 1 = proven stale, 2 = unknown (never steal).
ml_owner_state() {
    local pid start extra current
    IFS=' ' read -r pid start extra < "$1" || return 2
    case "$pid" in ''|0*|*[!0-9]*) return 2 ;; esac
    case "$start" in ''|*[!0-9]*) return 2 ;; esac
    [ -z "$extra" ] || return 2
    if current=$(ml_starttime "$pid"); then
        [ "$current" = "$start" ] && return 0
        return 1
    fi
    [ ! -d "/proc/$pid" ] && return 1
    return 2
}

ml_gate_enter() {
    [ -z "$ML_GATE" ] || return 1
    (umask 077; mkdir "$1.guard") 2>/dev/null || return 1
    ML_GATE="$1.guard"
}

ml_gate_leave() {
    [ -n "$ML_GATE" ] || return 0
    rmdir "$ML_GATE" 2>/dev/null || return 1
    ML_GATE=""
}

ml_lock_acquire() {
    local path state
    path=$1
    ml_identity || return 1
    ml_gate_enter "$path" || return 1
    if [ -e "$path" ] || [ -L "$path" ]; then
        if [ ! -d "$path" ] || [ -L "$path" ] || [ ! -f "$path/owner" ] || [ -L "$path/owner" ]; then
            ml_gate_leave
            return 1
        fi
        if ml_owner_state "$path/owner"; then state=0; else state=$?; fi
        if [ "$state" -ne 1 ]; then
            ml_gate_leave
            return 1
        fi
        # Under the guard no new owner can appear between inspect/remove/mkdir.
        if ! rm -f "$path/owner" || ! rmdir "$path"; then
            ml_gate_leave
            return 1
        fi
    fi
    if ! (umask 077; mkdir "$path"); then
        ml_gate_leave
        return 1
    fi
    if ! printf '%s\n' "$ML_ID" > "$path/owner"; then
        rm -f "$path/owner"
        rmdir "$path" 2>/dev/null || true
        ml_gate_leave
        return 1
    fi
    ml_gate_leave
}

ml_lock_release() {
    local path
    path=$1
    [ -n "$ML_ID" ] || return 0
    # A signal during metadata work may already own this short guard.
    if [ "$ML_GATE" != "$path.guard" ]; then
        ml_gate_enter "$path" || return 1
    fi
    if [ -d "$path" ] && [ ! -L "$path" ] && [ -f "$path/owner" ] &&
       [ ! -L "$path/owner" ] && [ "$(cat "$path/owner" 2>/dev/null)" = "$ML_ID" ]; then
        if [ "$path" = "$MIHOMO_LIFECYCLE_LOCK" ] && [ -n "$ML_MARKER" ] &&
           [ ! -L "$MAINT_MARKER" ] && [ -f "$MAINT_MARKER" ] &&
           [ "$(cat "$MAINT_MARKER" 2>/dev/null)" = "$ML_MARKER" ]; then
            rm -f "$MAINT_MARKER" || { ml_gate_leave; return 1; }
        fi
        rm -f "$path/owner" || { ml_gate_leave; return 1; }
        rmdir "$path" 2>/dev/null || { ml_gate_leave; return 1; }
    fi
    ml_gate_leave
}

# Old tools do not participate in this protocol. Never remove their lock files;
# require a quiescent handover. A PID-only live marker is conservatively busy.
ml_legacy_busy() {
    local path
    for path in /tmp/mihomo-update.lock /tmp/mihomo-update.lock.d \
        /tmp/mihomo-config-import.lock.d /tmp/mihomo-migrate.lock \
        /tmp/mihomo-migrate.lock.d /tmp/mihomo-tun-migrate.lock.d; do
        if [ -e "$path" ] || [ -L "$path" ]; then return 0; fi
    done
    return 1
}

ml_marker_busy() {
    local pid stamp start extra current
    [ -e "$MAINT_MARKER" ] || [ -L "$MAINT_MARKER" ] || return 1
    [ -f "$MAINT_MARKER" ] && [ ! -L "$MAINT_MARKER" ] || return 0
    IFS=' ' read -r pid stamp start extra < "$MAINT_MARKER" || return 0
    case "$pid" in ''|*[!0-9]*) return 0 ;; esac
    if current=$(ml_starttime "$pid"); then
        case "$start" in ''|*[!0-9]*) return 0 ;; esac
        [ "$start" != "$current" ] && [ -z "$extra" ] && return 1
        return 0
    fi
    [ ! -d "/proc/$pid" ] && return 1
    return 0
}

ml_lifecycle_acquire() {
    ml_lock_acquire "$MIHOMO_LIFECYCLE_LOCK" || return 1
    ML_LIFECYCLE_HELD=1
    if ml_legacy_busy || ml_marker_busy; then
        ml_lifecycle_release
        return 1
    fi
    # First two fields remain compatible with older watchdogs.
    ML_MARKER="$$ $(date +%s) ${ML_ID#* }"
    if ! (umask 077; printf '%s\n' "$ML_MARKER" > "$MAINT_MARKER"); then
        ml_lifecycle_release
        return 1
    fi
    return 0
}

ml_lifecycle_release() {
    [ "$ML_LIFECYCLE_HELD" -eq 1 ] || return 0
    ml_lock_release "$MIHOMO_LIFECYCLE_LOCK" || return 1
    ML_LIFECYCLE_HELD=0
    ML_MARKER=""
}
# END MIHOMO LIFECYCLE LOCK v1

# BEGIN MIHOMO PROCESS STATE v1
# Identical standalone contract: 0 running, 1 stopped, 2 unknown.
# MP_PIDS contains only positive evidence; unknown is never absence.
mp_state() {
    local rc p exe name flags state data tail seen uncertain
    MP_PIDS=""
    if command -v pidof >/dev/null 2>&1; then
        if MP_PIDS=$(pidof mihomo 2>/dev/null); then
            [ -n "$MP_PIDS" ] || return 2
            seen=0
            for p in $MP_PIDS; do
                seen=1
                case "$p" in ''|0|*[!0-9]*) MP_PIDS=""; return 2 ;; esac
            done
            [ "$seen" -eq 1 ] || return 2
            return 0
        else
            rc=$?
            MP_PIDS=""
            [ "$rc" -eq 1 ] && return 1
            return 2
        fi
    fi
    # A restricted/incomplete proc view cannot establish absence.
    [ -r /proc/self/stat ] && [ -d /proc/1 ] && [ -r /proc/mounts ] || return 2
    if grep -Eq 'hidepid=([1-9]|invisible|noaccess)' /proc/mounts; then
        return 2
    else
        rc=$?
        [ "$rc" -eq 1 ] || return 2
    fi
    seen=0; uncertain=0
    for p in /proc/[0-9]*; do
        [ -d "$p" ] || continue
        seen=1
        if exe=$(readlink "$p/exe" 2>/dev/null); then
            exe=${exe% (deleted)}
            case "$exe" in
                /opt/sbin/mihomo|/opt/bin/mihomo|*/mihomo)
                    MP_PIDS="$MP_PIDS ${p##*/}"
                    continue ;;
            esac
            # A renamed executable may still be the canonical inode.
            for name in /opt/sbin/mihomo /opt/bin/mihomo; do
                if [ "$p/exe" -ef "$name" ]; then
                    MP_PIDS="$MP_PIDS ${p##*/}"
                    break
                fi
            done
            continue
        fi
        # Vanished processes, zombies and kernel threads execute no userspace ELF.
        [ -d "$p" ] || continue
        if data=$(cat "$p/stat" 2>/dev/null); then
            tail=${data##*) }
            state=${tail%% *}
            case "$state" in Z|X) continue ;; esac
            flags=$(printf '%s\n' "$tail" | awk 'NF >= 7 {print $7}')
            case "$flags" in
                ''|*[!0-9]*) ;;
                *) [ $((flags & 2097152)) -ne 0 ] && continue ;;
            esac
        fi
        [ -d "$p" ] && uncertain=1
    done
    [ "$seen" -eq 1 ] || return 2
    [ "$uncertain" -eq 0 ] || return 2
    [ -n "$MP_PIDS" ] && return 0
    return 1
}

mp_running() { mp_state; }
mp_stopped() {
    local rc
    if mp_state; then return 1; else rc=$?; fi
    [ "$rc" -eq 1 ]
}
mp_known() {
    local rc
    if mp_state; then return 0; else rc=$?; fi
    [ "$rc" -eq 1 ]
}
mp_pids() {
    mp_state || return 1
    printf '%s\n' "$MP_PIDS"
}
# END MIHOMO PROCESS STATE v1

# Only temporary coordination state is written; no service/config mutation.
trap 'ml_lifecycle_release || true' EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP


# =========================================================
# mihomo-doctor.sh v1.2.20 - READ-ONLY diagnostic for the
# keenetic-auto-setup stack (Mihomo + watchdog + Keenetic
# proxy bridge) on Keenetic + Entware.
#
# The doctor collects facts and prints a report. It NEVER:
#   installs, updates or removes anything; never touches
#   config.yaml or Keenetic configuration; never creates
#   Proxy interfaces; never starts/stops/restarts Mihomo;
#   never runs install.sh / update-mihomo.sh, and never
#   modifies anything via opkg (read-only opkg queries only).
#   THE ONE-MIHOMO INVARIANT IS UNIVERSAL: while a Mihomo daemon
#   is running, the doctor never executes a second Mihomo binary
#   (no `-v`, no `-t` - a second execution is the established
#   SIGSEGV pattern on constrained hardware); the runtime version
#   then comes from the read-only Controller API (GET /version
#   only). Executable probes run only when no daemon was observed.
# It is safe to run at any time and safe to paste the whole
# output into a support chat: no config contents, secrets,
# subscription URLs or proxy credentials are printed.
#
# Statuses: [OK] / [WARN] / [FAIL] / [INFO]
# Exit codes: 0 = no FAIL, no WARN; 1 = WARN but no FAIL;
#             2 = at least one FAIL.
#
# Test hooks (do not set in normal use): DOCTOR_OPT_ROOT
# redirects the /opt prefix and DOCTOR_MEMINFO the meminfo
# source, so the doctor can be exercised on a non-Entware
# host. Unset they behave exactly like /opt and /proc/meminfo.
# =========================================================

OPT_ROOT="${DOCTOR_OPT_ROOT:-/opt}"
MEMINFO="${DOCTOR_MEMINFO:-/proc/meminfo}"
DOCTOR_VERSION="1.2.22"

MIHOMO_PATH="$OPT_ROOT/bin/mihomo"
CONFIG_DIR="$OPT_ROOT/etc/mihomo"
CONFIG="$CONFIG_DIR/config.yaml"
BINARY_STATE="/opt/etc/keenetic-auto-setup-mihomo.state"
WATCHDOG_BIN="$OPT_ROOT/bin/mihomo_watchdog.sh"
WATCHDOG_CRON="$OPT_ROOT/etc/cron.5mins/mihomo_watchdog"
WATCHDOG_LEGACY_BAK_OLD="$OPT_ROOT/etc/cron.5mins/mihomo_watchdog.legacy.bak"
WATCHDOG_LOG="$OPT_ROOT/var/log/mihomo_watchdog.log"
CRONTAB_FILE="$OPT_ROOT/etc/crontab"

# MagiTrickle (optional component) - ground truth from the
# magitrickle 0.8.2 Entware package (entware build paths)
MT_BIN="$OPT_ROOT/bin/magitrickled"
MT_CFG="$OPT_ROOT/var/lib/magitrickle/config.yaml"
MT_INIT="$OPT_ROOT/etc/init.d/S99magitrickle"
MT_PIDFILE="$OPT_ROOT/var/run/magitrickle.pid"

ENTWARE_REPO="saymer-alt/entware-go"
PROJECT_REF="${KEENETIC_AUTO_SETUP_REF:-stable}"
PROJECT_RAW_BASE="https://raw.githubusercontent.com/saymer-alt/keenetic-auto-setup/${PROJECT_REF}"
PROJECT_API_CONTENTS="https://api.github.com/repos/saymer-alt/keenetic-auto-setup/contents"
CONTRACT_PORT=7890          # watchdog PROXY + project ProxyN upstream
MAX_PROXY_PROBE=32          # same protective scan cap as install.sh
# Same updater staging safety margin as install.sh/update-mihomo.sh.
MIHOMO_STAGE_MARGIN_KB=4096
# A single recovered watchdog intervention in 24h is informational noise, not
# evidence of instability. Two or more recent interventions are WARN; any
# recent rate-limited event remains WARN because it means another problem was
# detected while restart cooldown was active.
WATCHDOG_RECENT_WARN_THRESHOLD=2

N_OK=0; N_WARN=0; N_FAIL=0; N_INFO=0
WARN_MESSAGES=""
FAIL_MESSAGES=""

# Terminal status colors are presentation only. Semantic prefixes remain the
# source of truth; redirects/log captures stay plain and NO_COLOR/TERM=dumb
# disable ANSI output.
COLOR_RESET=""
COLOR_GREEN=""
COLOR_YELLOW=""
COLOR_RED=""
COLOR_CYAN=""
COLOR_ERR_RESET=""
COLOR_ERR_RED=""

if [ -z "${NO_COLOR:-}" ] && [ "${TERM:-}" != "dumb" ]; then
    if [ -t 1 ] 2>/dev/null; then
        COLOR_RESET=$(printf '\033[0m')
        COLOR_GREEN=$(printf '\033[1;32m')
        COLOR_YELLOW=$(printf '\033[1;33m')
        COLOR_RED=$(printf '\033[1;31m')
        COLOR_CYAN=$(printf '\033[1;36m')
    fi
    if [ -t 2 ] 2>/dev/null; then
        COLOR_ERR_RESET=$(printf '\033[0m')
        COLOR_ERR_RED=$(printf '\033[1;31m')
    fi
fi

status_out() { printf '%s%s%s\n' "$1" "$2" "$COLOR_RESET"; }
status_err() { printf '%s%s%s\n' "$COLOR_ERR_RED" "$1" "$COLOR_ERR_RESET" >&2; }


append_finding() {
    _af_kind=$1
    _af_msg=$2
    case "$_af_kind" in
        WARN)
            if [ -n "$WARN_MESSAGES" ]; then
                WARN_MESSAGES="$WARN_MESSAGES
$_af_msg"
            else
                WARN_MESSAGES=$_af_msg
            fi
            ;;
        FAIL)
            if [ -n "$FAIL_MESSAGES" ]; then
                FAIL_MESSAGES="$FAIL_MESSAGES
$_af_msg"
            else
                FAIL_MESSAGES=$_af_msg
            fi
            ;;
    esac
}

ok()   { status_out "$COLOR_GREEN" "[OK]   $1"; N_OK=$((N_OK+1)); }
warn() { status_out "$COLOR_YELLOW" "[WARN] $1"; N_WARN=$((N_WARN+1)); append_finding WARN "$1"; }
fail() { status_out "$COLOR_RED" "[FAIL] $1"; N_FAIL=$((N_FAIL+1)); append_finding FAIL "$1"; }
info() { status_out "$COLOR_CYAN" "[INFO] $1"; N_INFO=$((N_INFO+1)); }
hdr()  { printf '\n===== %s =====\n\n' "$1"; }

finding_action() {
    _fa_msg=$1
    case "$_fa_msg" in
        *"swap source(s) are marked '(deleted)'"*)
            printf '%s' "Reboot or remove the stale swap state so /proc/swaps contains only current backends, then run Doctor again."
            ;;
        *"External storage-backed SWAP exceeds 2 GiB"*)
            printf '%s' "Reduce the external SWAP partition/file to 2048 MB or less, then run Doctor again."
            ;;
        *"External SWAP is below project minimum floor"*)
            printf '%s' "If using disk SWAP as the chosen backend, increase it to at least about 1x detected RAM. The preferred project target remains 3x RAM, capped at 2048 MB; these are project thresholds, not vendor minimums."
            ;;
        *"zRAM and external storage-backed swap are active together"*)
            printf '%s' "Keep one swap backend: if using disk/file swap, disable zRAM per vendor guidance; otherwise remove/disable the disk swap and keep zRAM."
            ;;
        *"256 MB-class"*zRAM*|*"256 MB-class"*swap*|*"256 MB-class"*backend*|*"512 MB-class"*zRAM*|*"512 MB-class"*swap*|*"512 MB-class"*backend*)
            printf '%s' "Enable one backend for the project profile: KeeneticOS zRAM OR external storage-backed SWAP. When disk/file SWAP is used, disable zRAM; then run Doctor again."
            ;;
        *"Low-RAM prerequisite NOT met"*"/opt"*|*"128 MB-class"*"/opt"*)
            printf '%s' "Move Entware /opt to external persistent storage; 128 MB-class devices also require at least 384 MB external storage-backed active swap (project-specific experimental floor)."
            ;;
        *"Low-RAM prerequisite NOT met"*swap*|*"128 MB-class"*swap*)
            printf '%s' "Provide at least 384 MB active swap on external storage (project-specific experimental floor), then run Doctor again."
            ;;
        *"Unsupported external /opt filesystem:"*)
            printf '%s' "Migrate/reformat the external Entware storage to EXT4, verify that Keenetic mounts it and Entware starts from it, then run Doctor again. This project never formats or converts storage."
            ;;
        *"Internal /opt flash protection is required"*|*"Internal /opt volatile-write protection is incomplete"*)
            printf '%s' "Restore the project RAM-mode protection: keep /opt/etc/init.d/S00ubifs executable and ENABLED=yes, start it, and verify /opt/tmp, /opt/var/log and /opt/var/run are mounted as tmpfs; then run Doctor again."
            ;;
        *"Supported-profile component missing: dns-filter; runtime DNS interception is currently active"*)
            printf '%s' "No immediate runtime repair is required: DNS interception is live. This legacy installation does not match the supported component profile; install dns-filter before reprovisioning or rebuilding the component set, then re-check."
            ;;
        *"Supported-profile component missing: opkg-kmod-netfilter; runtime bypass_wa Netfilter capability is currently verified"*)
            printf '%s' "No immediate runtime repair is required: the bypass rules are live. This legacy installation does not match the supported component profile; install opkg-kmod-netfilter before reprovisioning or rebuilding the component set, then re-check."
            ;;
        *"Supported-profile component missing and runtime DNS interception is not active: dns-filter"*)
            printf '%s' "Install dns-filter, enable dns-proxy intercept, and run Doctor again; both supported-profile evidence and the required runtime DNS-interception capability are absent."
            ;;
        *"Supported-profile component missing:"*"unverified"*)
            printf '%s' "The component profile is incomplete and Doctor could not prove the corresponding runtime capability. Restore the named component or re-run when the runtime state can be validated."
            ;;
        *"Required secure-DNS KeeneticOS component missing:"*)
            printf '%s' "Install at least one KeeneticOS secure-DNS component: DNS-over-TLS proxy (dns-tls) or DNS-over-HTTPS proxy (dns-https), then run Doctor again. Keenetic recommends DoT/DoH for reliable Internet access through Proxy Client."
            ;;
        *"Required KeeneticOS component missing:"*)
            printf '%s' "Install the reported KeeneticOS component in General system settings -> KeeneticOS update and components, then run Doctor again."
            ;;
        *"Required external-storage KeeneticOS component missing:"*)
            printf '%s' "Install the reported KeeneticOS component in General system settings -> KeeneticOS update and components. External /opt requires both ext and ext-utils; ext-utils provides the supported filesystem check/repair tooling."
            ;;
        *"Very low available memory"*)
            printf '%s' "Reduce memory pressure and verify an appropriate swap/zRAM fallback before heavy install/update operations."
            ;;
        *"Entware root "*|*"opkg not found"*)
            printf '%s' "Install or repair Entware first, then run Doctor again."
            ;;
        *"Neither curl nor wget available"*|*"No curl/wget"*)
            printf '%s' "Install curl or wget in Entware; project downloads and update checks need one of them."
            ;;
        *"Mihomo binary not found"*)
            printf '%s' "Restore/install the project Mihomo binary with install.sh after preserving your user config."
            ;;
        *"Mihomo binary exists but is not executable"*)
            printf '%s' "Restore executable permission on the reported Mihomo binary (chmod +x), then re-run Doctor."
            ;;
        *"Mihomo binary"*cannot*execute*|*"Mihomo binary"*SIGSEGV*|*"Mihomo binary"*Segmentation*|*"Mihomo binary"*killed*|*"Mihomo binary exits with an error"*)
            printf '%s' "Do not keep retrying the binary blindly; inspect the reported architecture/runtime state and repair or reinstall Mihomo before normal use."
            ;;
        *"config.yaml not found"*)
            printf '%s' "Restore your Mihomo config or run install.sh for a fresh project bootstrap."
            ;;
        *"config.yaml is not readable"*)
            printf '%s' "Fix permissions/ownership so the Mihomo service can read config.yaml, then run Doctor again."
            ;;
        *"Contract port "*"not among the configured ports"*|*"contract port "*"NOT listening"*|*"configured port "*"not listening"*|*"No port defined in config"*)
            printf '%s' "Check Mihomo inbound configuration and keep the project contract port 7890 reachable by ProxyN/watchdog."
            ;;
        *"Config test FAILED"*)
            printf '%s' "Fix or regenerate config.yaml for this Mihomo version before restarting normal traffic."
            ;;
        *"Multiple mihomo processes"*)
            printf '%s' "Stop stale duplicate Mihomo processes; the project invariant is exactly one running Mihomo."
            ;;
        *"Mihomo init script"*|*"Mihomo is running"*"no init script"*|*"Mihomo is not running and no init script exists"*)
            printf '%s' "Repair the project service installation/init script so Mihomo has one managed boot path."
            ;;
        *"Mihomo service is stopped"*)
            printf '%s' "If this was intentional, no action is needed; otherwise start/repair the Mihomo service and re-check."
            ;;
        *"DNS transit interception not found"*)
            printf '%s' "Enable Keenetic DNS transit interception (dns-proxy intercept enable); install.sh configures it."
            ;;
        *"MagiTrickle"*|*"magitrickled"*|*"Port 53 remap"*|*"Functional DNS query via "*)
            printf '%s' "If MagiTrickle is intended on this router, repair/restart its package/service or DNS remap and run Doctor again."
            ;;
        *"No Proxy interfaces found at all"*)
            printf '%s' "Install/enable the KeeneticOS Proxy client component and run install.sh to create the project ProxyN bridge."
            ;;
        *"Cannot read/validate running-config"*)
            printf '%s' "Retry when Keenetic ndmc is responsive; Doctor deliberately makes no proxy-state assumption while running-config is unreadable."
            ;;
        *"bypass_wa hook missing"*|*"bypass_wa hook is not executable"*)
            printf '%s' "Restore the project 020-bypass_wa.sh hook with install.sh, then rebuild firewall or reboot and run Doctor again."
            ;;
        *"bypass_wa Netfilter chain absent"*)
            printf '%s' "If KAS was just installed, wait about 10 minutes and re-run Doctor, or rebuild the firewall once. Do not add Netfilter rules manually."
            ;;
        *"PREROUTING unreadable"*|*"bypass_wa Netfilter chain unreadable"*|*"bypass_wa Netfilter chain cannot be inspected"*)
            printf '%s' "Netfilter state could not be read reliably. Re-run Doctor after a firewall rebuild or xtables lock settles; do not assume the rules are missing or edit iptables manually."
            ;;
        *"bypass_wa Netfilter verification unavailable"*|*"bypass_wa Netfilter chain missing"*|*"bypass_wa Netfilter rules incomplete"*)
            printf '%s' "Ensure KeeneticOS opkg-kmod-netfilter is installed, then rebuild firewall or reboot. Doctor expects PREROUTING -> _CUST_BYPASS_WA_ plus UDP multiport MARK/CONNMARK/RETURN rules."
            ;;
        *"bypass_wa policy exists but has no interface permit"*)
            printf '%s' "Add the intended interface permit to bypass_wa if failover is used; otherwise the policy has no exit route."
            ;;
        *"bypass_wa policy not found"*)
            printf '%s' "Run install.sh or create the intended bypass_wa failover policy if this project routing path is required."
            ;;
        *"Executable legacy watchdog backup remains inside cron.5mins"*|*"Legacy watchdog layout"*|*"Canonical watchdog present but the cron wrapper is missing"*|*"Watchdog not scheduled"*|*"Watchdog not installed"*|*"Unknown file at "*"cron.5mins"*)
            printf '%s' "Run update-watchdog.sh, then run Doctor again."
            ;;
        *"Canonical watchdog present but not executable"*)
            printf '%s' "Repair the watchdog installation with update-watchdog.sh."
            ;;
        *"Watchdog log not found"*|*"Watchdog log exists but is not readable"*|*"Watchdog log is empty"*|*"Log last updated "*)
            printf '%s' "Verify cron/watchdog scheduling and wait for a normal 5-minute check cycle, then run Doctor again."
            ;;
        *"Restart outcome failures"*|*"No healthy check recorded after the last problem event"*|*"No '[OK] All good' entry found"*|*"Repeated failures"*|*"Watchdog interventions in the last 24h"*|*"Historical stability: WARN"*)
            printf '%s' "Review new watchdog events after the latest fixes; if fresh failures continue, inspect WAN/proxy availability and Mihomo runtime separately."
            ;;
        *"DNS resolution FAILED"*)
            printf '%s' "Fix router/WAN DNS resolution before relying on project downloads or remote proxy health."
            ;;
        *"GitHub"*unreachable*|*"raw.githubusercontent.com unreachable"*)
            printf '%s' "Restore network access to GitHub/raw.githubusercontent.com; running Mihomo may keep working, but installs/updates cannot fetch files."
            ;;
        *"GitHub API rate-limited"*)
            printf '%s' "No router repair is needed; retry the availability check later."
            ;;
        *"No mihomo package for suffix "*)
            printf '%s' "Do not force an update from the GitHub package path; wait for/build the matching entware-go package or use the documented feed fallback."
            ;;
        *"Proxy selection sanity:"*)
            printf '%s' "Check the configured Mihomo Controller/secret and current proxy group selection; the Doctor only performs read-only GET /proxies."
            ;;
        *)
            printf '%s' "Review the matching diagnostic section above; Doctor made no changes to the router."
            ;;
    esac
}

print_finding_group() {
    _pfg_kind=$1
    _pfg_data=$2
    [ -n "$_pfg_data" ] || return 0
    printf '%s\n' "$_pfg_data" | while IFS= read -r _pfg_msg; do
        [ -n "$_pfg_msg" ] || continue
        case "$_pfg_kind" in
            FAIL) _pfg_color="$COLOR_RED" ;;
            WARN) _pfg_color="$COLOR_YELLOW" ;;
            *)    _pfg_color="$COLOR_CYAN" ;;
        esac
        status_out "$_pfg_color" "[$_pfg_kind] $_pfg_msg"
        printf '       Next: %s\n' "$(finding_action "$_pfg_msg")"
    done
}

print_human_result() {
    echo
    echo "=== What needs attention ==="
    if [ "$N_FAIL" -eq 0 ] && [ "$N_WARN" -eq 0 ]; then
        status_out "$COLOR_GREEN" "[OK] No FAIL/WARN findings. No action is required by the current Doctor checks."
        return 0
    fi

    if [ "$N_FAIL" -gt 0 ]; then
        echo
        status_out "$COLOR_RED" "FAIL findings ($N_FAIL):"
        print_finding_group FAIL "$FAIL_MESSAGES"
        case "$FAIL_MESSAGES" in
            *"Required KeeneticOS component missing:"*|*"Required secure-DNS KeeneticOS component missing:"*|*"Required external-storage KeeneticOS component missing:"*)
                info "Legacy-profile note: direct component FAILs are reserved for prerequisites whose current runtime capability is not separately proven by Doctor. dns-filter/opkg-kmod-netfilter are capability-correlated later in the report."
                ;;
        esac
    fi
    if [ "$N_WARN" -gt 0 ]; then
        echo
        status_out "$COLOR_YELLOW" "Warnings ($N_WARN):"
        print_finding_group WARN "$WARN_MESSAGES"
    fi

    echo
    if [ "$N_FAIL" -gt 0 ]; then
        status_out "$COLOR_RED" "[FAIL] Result: $N_FAIL FAIL finding(s) and $N_WARN warning(s) need attention."
    else
        status_out "$COLOR_YELLOW" "[WARN] Result: no FAIL findings; $N_WARN warning(s) should be reviewed."
    fi
}

is_num() {
    case "$1" in
        ''|*[!0-9]*) return 1 ;;
    esac
    return 0
}

first_line() {
    printf '%s\n' "$1" | head -n 1
}

# BEGIN DOCTOR INTERFACE IPV6 LAYER READER v1
# Read KeeneticOS interface runtime (summary.layer), not raw IPv6 addresses.
# A link-local IPv6 address can exist even when segment IPv6 is disabled.
# Unknown/unreadable is never silently converted into disabled.
doc_read_interface_layers() {
    DOC_IPV4_LAYER=unknown
    DOC_IPV6_LAYER=unknown
    _dil_iface=$1
    _dil_output=$(ndmc -c "show interface $_dil_iface" 2>/dev/null | tr -d '\r')
    printf '%s\n' "$_dil_output" | grep -Eq "^[[:space:]]*id:[[:space:]]*$_dil_iface[[:space:]]*$" || return 1
    _dil_states=$(printf '%s\n' "$_dil_output" | awk '
        /^[[:space:]]*summary:[[:space:]]*$/ {summary=1; next}
        summary && /^[[:space:]]*layer:[[:space:]]*$/ {layer=1; next}
        layer && $1 == "ipv4:" {v4=$2}
        layer && $1 == "ipv6:" {v6=$2}
        END {print (v4 == "" ? "unknown" : v4), (v6 == "" ? "unknown" : v6)}
    ')
    set -- $_dil_states
    DOC_IPV4_LAYER=${1:-unknown}
    DOC_IPV6_LAYER=${2:-unknown}
    return 0
}
# END DOCTOR INTERFACE IPV6 LAYER READER v1

proxy_profile_class() {
    # Same compatibility contract as install.sh. Old installers used other
    # descriptions, so naming alone is never a warning/failure: the functional
    # bridge is SOCKS5 + socks5-udp + upstream 127.0.0.1:7890.
    PROXY_PROFILE=$(printf '%s\n' "$RC_DUMP" | awk -v iface="$1" -v num="$2" '
        $0 == "interface " iface {pdesc=0; pproto=0; pudp=0; pup=0; inblk=1; next}
        inblk && /^!/ {
            if (pproto && pudp && pup) {
                if (pdesc) profile="canonical"; else profile="legacy"
            } else {
                profile="foreign"
            }
            inblk=0
            next
        }
        inblk && $0 ~ "^ *description \"?mihomo t2s" num "\"? *$" {pdesc=1}
        inblk && /^ *proxy protocol socks5 *$/ {pproto=1}
        inblk && /^ *proxy socks5-udp *$/ {pudp=1}
        inblk && /^ *proxy upstream 127\.0\.0\.1 7890 *$/ {pup=1}
        END {
            if (inblk) {
                if (pproto && pudp && pup) {
                    if (pdesc) profile="canonical"; else profile="legacy"
                } else {
                    profile="foreign"
                }
            }
            if (profile == "") profile="foreign"
            print profile
        }
    ')
}

# fetch_url URL -> globals FETCH_OUT (body) and FETCH_RC.
# curl is tried first; after a bounded normal-TLS failure one X25519
# compatibility retry is allowed before wget. Nothing is written to disk.
fetch_url() {
    FETCH_OUT=""
    FETCH_RC=1
    if command -v curl >/dev/null 2>&1; then
        FETCH_OUT=$(curl -fsSL --connect-timeout 5 --max-time 15 "$1" 2>/dev/null)
        FETCH_RC=$?
        if [ "$FETCH_RC" -eq 0 ] && [ -n "$FETCH_OUT" ]; then
            return 0
        fi
        FETCH_OUT=""
        FETCH_OUT=$(curl -fsSL --connect-timeout 5 --max-time 15 -4 --curves X25519 "$1" 2>/dev/null)
        FETCH_RC=$?
        if [ "$FETCH_RC" -eq 0 ] && [ -n "$FETCH_OUT" ]; then
            return 0
        fi
        FETCH_OUT=""
    fi
    if command -v wget >/dev/null 2>&1; then
        FETCH_OUT=$(wget -qO- -T 15 "$1" 2>/dev/null)
        FETCH_RC=$?
        if [ "$FETCH_RC" -eq 0 ] && [ -n "$FETCH_OUT" ]; then
            return 0
        fi
        FETCH_OUT=""
    fi
    if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
        FETCH_RC=127
    fi
    return "$FETCH_RC"
}

# run_with_timeout SECS CMD... -> globals RUN_OUT / RUN_RC.
# Uses the timeout applet when present, otherwise runs directly.
run_with_timeout() {
    _to="$1"; shift
    if command -v timeout >/dev/null 2>&1; then
        RUN_OUT=$(timeout "$_to" "$@" 2>&1)
    else
        RUN_OUT=$( "$@" 2>&1 )
    fi
    RUN_RC=$?
}

# Reserve lifecycle only for executable diagnostics; re-observe under the lock.
# 125 is SKIPPED / UNVERIFIED, never a binary/config failure.
doctor_mihomo_probe() {
    RUN_OUT=""
    RUN_RC=125
    PROBE_SKIPPED=1
    ml_lifecycle_acquire || return 0
    observe_mihomo_procs
    if [ "$MIHOMO_PROCS" -eq 0 ]; then
        PROBE_SKIPPED=0
        run_with_timeout "$@"
    fi
    ml_lifecycle_release || true
}

# port_listening N -> PL_RC: 0 listening, 1 not listening,
# 2 cannot determine. netstat -> ss -> /proc/net/tcp(6) hex
# compare (no strtonum: the decimal port is converted to hex).
port_listening() {
    _pl="$1"
    if command -v netstat >/dev/null 2>&1; then
        if netstat -tln 2>/dev/null | awk '{print $4}' | grep -q ":$_pl\$"; then
            PL_RC=0; else PL_RC=1; fi
    elif command -v ss >/dev/null 2>&1; then
        if ss -tln 2>/dev/null | awk '{print $4}' | grep -q ":$_pl\$"; then
            PL_RC=0; else PL_RC=1; fi
    elif [ -r /proc/net/tcp ] || [ -r /proc/net/tcp6 ]; then
        _hx=$(printf '%04X' "$_pl")
        PL_RC=1
        for _f in /proc/net/tcp /proc/net/tcp6; do
            [ -r "$_f" ] || continue
            if awk -v h="$_hx" 'NR>1 {n=split($2,a,":"); if (a[n]==h) found=1} END{exit !found}' "$_f" 2>/dev/null; then
                PL_RC=0
                break
            fi
        done
    else
        PL_RC=2
    fi
}

# udp_listening N -> UL_RC: UDP counterpart of port_listening
# (netstat -uln -> ss -uln -> /proc/net/udp(6) hex compare).
udp_listening() {
    _ul="$1"
    if command -v netstat >/dev/null 2>&1; then
        if netstat -uln 2>/dev/null | awk '{print $4}' | grep -q ":$_ul\$"; then
            UL_RC=0; else UL_RC=1; fi
    elif command -v ss >/dev/null 2>&1; then
        if ss -uln 2>/dev/null | awk '{print $4}' | grep -q ":$_ul\$"; then
            UL_RC=0; else UL_RC=1; fi
    elif [ -r /proc/net/udp ] || [ -r /proc/net/udp6 ]; then
        _hx=$(printf '%04X' "$_ul")
        UL_RC=1
        for _f in /proc/net/udp /proc/net/udp6; do
            [ -r "$_f" ] || continue
            if awk -v h="$_hx" 'NR>1 {n=split($2,a,":"); if (a[n]==h) found=1} END{exit !found}' "$_f" 2>/dev/null; then
                UL_RC=0
                break
            fi
        done
    else
        UL_RC=2
    fi
}

# Interval observation: -1 means unknown, 0 proven stopped, positive running.
# The shared detector prefers pidof and falls back to executable identity in /proc.
# Executable diagnostics re-observe under lifecycle ownership.
observe_mihomo_procs() {
    if mp_state; then
        MIHOMO_STATE=running
        MIHOMO_PIDS=$MP_PIDS
        set -- $MIHOMO_PIDS
        MIHOMO_PROCS=$#
    else
        _mp_rc=$?
        MIHOMO_PIDS=""
        MIHOMO_PROCS=-1
        MIHOMO_STATE=unknown
        if [ "$_mp_rc" -eq 1 ]; then MIHOMO_PROCS=0; MIHOMO_STATE=stopped; fi
    fi
}

# probe_controller_version - read-only runtime-version evidence via the
# Mihomo Controller REST API (GET /version only - the same request class
# as mihomo-proxy-selection-watch.sh's GET /proxies). Called ONLY while a Mihomo
# daemon is running: the one-Mihomo invariant forbids executing the
# binary for -v then. Sets BIN_VER ("" stays unknown) and prints the
# evidence lines. A configured secret is sent in the Authorization
# header and is NEVER printed. Every failure mode lands on
# UNKNOWN/UNVERIFIED - never on a FAIL: the controller being off is the
# project default, not a defect.
probe_controller_version() {
    BIN_VER=""
    EC_VAL=$(cfg_scalar external-controller)
    if [ -z "$EC_VAL" ]; then
        info "Runtime version: UNKNOWN / UNVERIFIED (external-controller not configured - the project default; the binary is not executed for -v while the daemon runs)"
        return 0
    fi
    if ! command -v curl >/dev/null 2>&1; then
        info "Runtime version: UNKNOWN / UNVERIFIED (curl unavailable - the Controller probe needs header support wget cannot provide)"
        return 0
    fi
    _ec_secret=$(grep -E "^[[:space:]]*secret:" "$CONFIG" 2>/dev/null | head -n 1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d "\"'")
    if [ -n "$_ec_secret" ]; then
        _resp=$(curl -sS --connect-timeout 3 --max-time 8 -H "Authorization: Bearer $_ec_secret" -w '\n%{http_code}' "http://$EC_VAL/version" 2>/dev/null)
    else
        _resp=$(curl -sS --connect-timeout 3 --max-time 8 -w '\n%{http_code}' "http://$EC_VAL/version" 2>/dev/null)
    fi
    _rc=$?
    if [ "$_rc" -ne 0 ] || [ -z "$_resp" ]; then
        info "Runtime version: UNKNOWN / UNVERIFIED (Controller at $EC_VAL unreachable - connection failure, timeout, or a non-HTTP answer; this is NOT a config or service verdict)"
        return 0
    fi
    _code=$(printf '%s\n' "$_resp" | tail -n 1)
    _body=$(printf '%s\n' "$_resp" | sed '$d')
    case "$_code" in
        200) : ;;
        401|403)
            info "Runtime version: UNKNOWN / UNVERIFIED (Controller answered HTTP $_code - the request was rejected; check the configured secret)"
            return 0 ;;
        404)
            info "Runtime version: UNKNOWN / UNVERIFIED (Controller answered HTTP 404 - /version not found; unexpected service on the controller port?)"
            return 0 ;;
        *)
            info "Runtime version: UNKNOWN / UNVERIFIED (Controller answered HTTP ${_code:-<empty>} - port collision with an unexpected service?)"
            return 0 ;;
    esac
    _ver=""
    if command -v jq >/dev/null 2>&1; then
        _ver=$(printf '%s' "$_body" | jq -r '.version // empty' 2>/dev/null)
        [ "$_ver" = "null" ] && _ver=""
        [ "$_ver" = "empty" ] && _ver=""
    fi
    if [ -z "$_ver" ]; then
        _ver=$(printf '%s\n' "$_body" | grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' 2>/dev/null | head -n 1 | sed 's/.*:[[:space:]]*"//;s/"$//')
    fi
    if [ -z "$_ver" ]; then
        info "Runtime version: UNKNOWN / UNVERIFIED (Controller answered 200 but reported no usable version field - possible foreign service on the controller port)"
        return 0
    fi
    _ver=${_ver#v}
    case "$_ver" in
        ''|*[!0-9.]*)
            info "Runtime version: UNKNOWN / UNVERIFIED (Controller reported an unparseable version string)"
            return 0 ;;
    esac
    BIN_VER=$_ver
    ok "Runtime version $BIN_VER (read-only Controller GET /version at $EC_VAL - the binary itself is NOT executed while the daemon runs)"
    info "Controller evidence scope: proves the runtime version only - not proxy, network or config health (the dedicated sections below cover those)."
}

# probe_controller_proxy_state - lightweight read-only sanity check of
# Mihomo's current proxy selection via GET /proxies. This deliberately does
# NOT duplicate the full proxy-selection watcher: it validates the Controller
# payload and the first selected-group hop only, never changes selection,
# triggers delay tests, restarts Mihomo, or prints proxy/server names.
probe_controller_proxy_state() {
    if [ "$MIHOMO_PROCS" -eq 0 ]; then
        info "Proxy selection sanity skipped: Mihomo is not running"
        return 0
    fi
    _ps_ec=$(cfg_scalar external-controller)
    if [ -z "$_ps_ec" ]; then
        info "Proxy selection sanity: UNKNOWN / UNVERIFIED (external-controller not configured)"
        return 0
    fi
    if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        info "Proxy selection sanity: UNKNOWN / UNVERIFIED (curl + jq required for read-only GET /proxies)"
        return 0
    fi

    _ps_secret=$(grep -E "^[[:space:]]*secret:" "$CONFIG" 2>/dev/null | head -n 1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d "\"'")
    if [ -n "$_ps_secret" ]; then
        _ps_resp=$(curl -sS --connect-timeout 3 --max-time 8 -H "Authorization: Bearer $_ps_secret" -w '\n%{http_code}' "http://$_ps_ec/proxies" 2>/dev/null)
    else
        _ps_resp=$(curl -sS --connect-timeout 3 --max-time 8 -w '\n%{http_code}' "http://$_ps_ec/proxies" 2>/dev/null)
    fi
    _ps_rc=$?
    if [ "$_ps_rc" -ne 0 ] || [ -z "$_ps_resp" ]; then
        info "Proxy selection sanity: UNKNOWN / UNVERIFIED (Controller /proxies unreachable)"
        return 0
    fi

    _ps_code=$(printf '%s\n' "$_ps_resp" | tail -n 1)
    _ps_body=$(printf '%s\n' "$_ps_resp" | sed '$d')
    case "$_ps_code" in
        200) : ;;
        401|403)
            warn "Proxy selection sanity: Controller /proxies rejected authentication (HTTP $_ps_code)"
            return 0 ;;
        404)
            warn "Proxy selection sanity: Controller /proxies returned HTTP 404"
            return 0 ;;
        *)
            warn "Proxy selection sanity: Controller /proxies returned unexpected HTTP status"
            return 0 ;;
    esac

    if ! printf '%s' "$_ps_body" | jq -e '.proxies | type == "object"' >/dev/null 2>&1; then
        warn "Proxy selection sanity: Controller /proxies returned no usable proxies object"
        return 0
    fi
    _ps_count=$(printf '%s' "$_ps_body" | jq -r '.proxies | keys | length' 2>/dev/null)
    case "$_ps_count" in ''|*[!0-9]*) _ps_count=0 ;; esac

    if ! printf '%s' "$_ps_body" | jq -e '.proxies | has("GLOBAL")' >/dev/null 2>&1; then
        info "Controller /proxies is valid ($_ps_count entries); GLOBAL not present, selection-chain sanity skipped"
        return 0
    fi

    _ps_gtype=$(printf '%s' "$_ps_body" | jq -r '.proxies["GLOBAL"].type // ""' 2>/dev/null)
    _ps_gnow=$(printf '%s' "$_ps_body" | jq -r '.proxies["GLOBAL"].now // ""' 2>/dev/null)
    if [ -z "$_ps_gnow" ]; then
        case "$_ps_gtype" in
            LoadBalance)
                ok "Controller /proxies selection state is usable (GLOBAL is load-balanced; no single current choice)"
                ;;
            *)
                warn "Proxy selection sanity: GLOBAL has no current choice in Controller /proxies"
                ;;
        esac
        return 0
    fi

    if ! printf '%s' "$_ps_body" | jq -e --arg n "$_ps_gnow" '.proxies | has($n)' >/dev/null 2>&1; then
        ok "Controller /proxies selection state is usable (GLOBAL reports a non-empty provider-backed/current choice)"
        return 0
    fi

    _ps_stype=$(printf '%s' "$_ps_body" | jq -r --arg n "$_ps_gnow" '.proxies[$n].type // ""' 2>/dev/null)
    _ps_snow=$(printf '%s' "$_ps_body" | jq -r --arg n "$_ps_gnow" '.proxies[$n].now // ""' 2>/dev/null)
    case "$_ps_stype" in
        Selector|URLTest|Fallback|Relay)
            if [ -n "$_ps_snow" ]; then
                ok "Controller /proxies selection state is usable (GLOBAL and selected group report current choices)"
            else
                warn "Proxy selection sanity: selected proxy group has no current choice in Controller /proxies"
            fi
            ;;
        LoadBalance)
            ok "Controller /proxies selection state is usable (GLOBAL selects a load-balanced group)"
            ;;
        *)
            ok "Controller /proxies selection state is usable (GLOBAL has a current proxy choice)"
            ;;
    esac
}

# cfg_scalar KEY -> prints the first column-0 YAML scalar value
# for KEY, quotes stripped. Nested keys are not matched.
cfg_scalar() {
    _v=$(grep -E "^$1:" "$CONFIG" 2>/dev/null | head -n 1 | sed "s/^$1:[[:space:]]*//")
    printf '%s' "$_v" | tr -d "\"'"
}

# Numeric dotted-version comparator (same semantics as
# update-mihomo.sh): prints lt | eq | gt, or "unknown" when a
# component is non-numeric (prerelease/build suffixes).
ver_compare() {
    _va=$1; _vb=$2
    while :; do
        _a=${_va%%.*}; _ra=""
        case "$_va" in *.*) _ra=${_va#*.} ;; esac
        _b=${_vb%%.*}; _rb=""
        case "$_vb" in *.*) _rb=${_vb#*.} ;; esac
        [ -z "$_a" ] && _a=0
        [ -z "$_b" ] && _b=0
        case "$_a$_b" in *[!0-9]*) echo unknown; return 0 ;; esac
        if [ "$_a" -lt "$_b" ]; then echo lt; return 0; fi
        if [ "$_a" -gt "$_b" ]; then echo gt; return 0; fi
        if [ -z "$_ra" ] && [ -z "$_rb" ]; then echo eq; return 0; fi
        _va=$_ra; _vb=$_rb
    done
}

# BEGIN MIHOMO PACKAGE SELECTION
# Standalone scripts carry identical helpers; regression tests prevent divergence.
detect_mihomo_package_arch() {
    awk '
    $1 == "arch" && $2 !~ /^(all|noarch)$/ {
        arch=$2; sub(/_kn$/, "", arch)
        if (arch !~ /^(aarch64-3[.]10|armv7-3[.]2|mipsel-3[.]4|mips-3[.]4)$/) {bad=1; next}
        if (!seen[arch]++) {selected=arch; count++}
    }
    END {if (!bad && count == 1) print selected; else exit 1}'
}

select_mihomo_asset() {
    awk -v suffix="_$IPK_SUFFIX.ipk" '
    function numeric(a,b) {
        if (length(a) != length(b)) return length(a)>length(b) ? 1 : -1
        if (("x" a) == ("x" b)) return 0
        return ("x" a)>("x" b) ? 1 : -1
    }
    function valid(v, base,parts,n,i,x) {
        x=v; sub(/[+].*$/, "", x)
        if (v ~ /[+]/) {
            base=v; sub(/^[^+]*[+]/, "", base)
            if (base !~ /^[0-9A-Za-z-]+([.][0-9A-Za-z-]+)*$/) return 0
        }
        base=x; sub(/-.*/, "", base)
        if (base !~ /^[0-9]+[.][0-9]+[.][0-9]+$/) return 0
        n=split(base,parts,".")
        for(i=1;i<=n;i++) if (parts[i] ~ /^0[0-9]/) return 0
        if (x ~ /-/) {
            sub(/^[^-]*-/, "", x)
            if (x !~ /^[0-9A-Za-z-]+([.][0-9A-Za-z-]+)*$/) return 0
            n=split(x,parts,".")
            for(i=1;i<=n;i++) if (parts[i] ~ /^0[0-9]+$/) return 0
        }
        return 1
    }
    function compare(a,b,ap,bp,aa,bb,an,bn,i,c) {
        sub(/[+].*$/, "", a); sub(/[+].*$/, "", b)
        ap=a; bp=b; sub(/^[^-]*-/, "", ap); sub(/^[^-]*-/, "", bp)
        if (a !~ /-/) ap=""
        if (b !~ /-/) bp=""
        sub(/-.*/, "", a); sub(/-.*/, "", b)
        split(a,aa,"."); split(b,bb,".")
        for(i=1;i<=3;i++) {c=numeric(aa[i],bb[i]); if(c) return c}
        if (("x" ap) == ("x" bp)) return 0
        if (ap == "") return 1
        if (bp == "") return -1
        an=split(ap,aa,"."); bn=split(bp,bb,".")
        for(i=1;i<=an && i<=bn;i++) {
            if (aa[i] ~ /^[0-9]+$/ && bb[i] ~ /^[0-9]+$/) {
                c=numeric(aa[i],bb[i]); if(c) return c; continue
            }
            if (aa[i] ~ /^[0-9]+$/) return -1
            if (bb[i] ~ /^[0-9]+$/) return 1
            if (("x" aa[i]) == ("x" bb[i])) continue
            return ("x" aa[i])>("x" bb[i]) ? 1 : -1
        }
        if (an == bn) return 0
        return an>bn ? 1 : -1
    }
    {
        url=$0; name=url; sub(/^.*\//, "", name)
        if (substr(name,1,7) != "mihomo_" || name ~ /^mihomo_nohf_/) next
        if (substr(name,length(name)-length(suffix)+1) != suffix) next
        if (url !~ /^(https:\/\/github[.]com)?\/saymer-alt\/entware-go\/releases\/download\/latest\/[A-Za-z0-9_.+-]+[.]ipk$/) {bad=1; next}
        version=substr(name,8,length(name)-7-length(suffix))
        release=version; sub(/^.*-/, "", release); sub(/-[^-]*$/, "", version)
        if (release !~ /^[1-9][0-9]*$/ || !valid(version)) {bad=1; next}
        c=count ? compare(version,selected_version) : 1
        if (c == 0) c=numeric(release,selected_release)
        if (c > 0) {selected=url; selected_version=version; selected_release=release; count=1}
        else if (c == 0) count++
    }
    END {if(bad) exit 3; if(count>1) exit 2; if(count==1) print selected; else exit 1}'
}

release_mihomo_asset() {
    # Validate before selection: a jq error must never fall through to API grep.
    _mra_urls=$(jq -er '
        if type != "object" or .tag_name != "latest" or (.assets | type) != "array" or (.assets | length) == 0 then error("release metadata") else . end
        # A known failed stable upload is ineligible, not a reason to reject a healthy ABI.
        | def starter:
            .state == "starter" and .size == 0 and .digest == null
            and (.id | type) == "number" and .id > 0 and (.id | floor) == .id
            and (.name | test("^mihomo_(nohf_)?(0|[1-9][0-9]*)[.](0|[1-9][0-9]*)[.](0|[1-9][0-9]*)-[1-9][0-9]*_(aarch64-3[.]10|armv7-3[.]2|mipsel-3[.]4|mips-3[.]4|x64-3[.]2)[.]ipk$"))
            and ((.name | startswith("mihomo_nohf_")) == false or (.name | endswith("_armv7-3.2.ipk")))
            and (.browser_download_url | test("^(https://github[.]com)?/saymer-alt/entware-go/releases/download/latest/[A-Za-z0-9_.+-]+[.]ipk$"));
        if all(.assets[]; (.name | type) == "string" and (.browser_download_url | type) == "string"
            and .name == (.browser_download_url | split("/") | last)
            and (if (.name | startswith("mihomo_")) then
                (.state == "uploaded" and (.size | type) == "number" and .size > 0 and (.size | floor) == .size)
                or starter
                else true end))
            and (.assets as $assets | all($assets[];
                if (.name | startswith("mihomo_")) and .state == "starter" then
                    . as $pending
                    | ([$assets[] | select(.name == $pending.name)] | length == 1)
                      and ([$assets[] | select(.id == $pending.id)] | length == 1)
                else true end))
          then [.assets[] | select((.name | startswith("mihomo_")) and .state == "starter" | not)
                | .browser_download_url] | join("\n")
          else error("asset metadata") end
    ' 2>/dev/null) || return 3
    printf '%s\n' "$_mra_urls" | select_mihomo_asset
}
# END MIHOMO PACKAGE SELECTION

if [ $# -gt 0 ]; then
    echo "Usage: sh mihomo-doctor.sh"
    echo "  No options. The doctor is strictly read-only."
    exit 0
fi

echo "=== Mihomo Doctor (read-only diagnostic) ==="
info "Doctor version: $DOCTOR_VERSION"
info "Nothing is installed, updated, removed, started or stopped; config.yaml and Keenetic settings are not touched."
info "Observation model: the doctor reads the system over an interval - processes may appear or disappear between individual checks; no atomic snapshot is claimed."

BIN_STATE=""      # "" | missing | noexec | ok | segv | execfail | running
BIN=""            # resolved binary path
BIN_VER=""        # parsed version ("" when unrecognized)
RELEASE_JSON=""
NET_GITHUB=1

# One-Mihomo invariant: observe the daemon state ONCE, before any
# decision about executing the binary. While any mihomo process lives,
# the doctor never runs a second Mihomo (-v/-t); the runtime version is
# taken from the read-only Controller API instead.
observe_mihomo_procs
DAEMON_RUNNING=0
[ "$MIHOMO_PROCS" -gt 0 ] && DAEMON_RUNNING=1
if [ "$MIHOMO_PROCS" -gt 1 ]; then
    warn "Multiple mihomo processes observed ($MIHOMO_PROCS PIDs:$MIHOMO_PIDS) - the invariant is exactly one; no Mihomo executable is run while any of them lives"
fi

# Component IDs are install-profile evidence. For two legacy-sensitive
# capabilities (DNS interception and bypass_wa Netfilter rules), Doctor defers
# missing-component severity until the live runtime capability is checked.
DOC_DNS_FILTER_COMPONENT=unknown
DOC_NETFILTER_COMPONENT=unknown
DNS_INTERCEPT_RUNTIME=unknown
BYPASS_NETFILTER_RUNTIME=unknown

# =========================================================
hdr "1. System"
# =========================================================

if command -v ndmc >/dev/null 2>&1; then
    SV_OUT=$(ndmc -c "show version" 2>/dev/null | tr -d '\r')
    _sv_field() { printf '%s\n' "$SV_OUT" | sed -n "s/^[[:space:]]*$1:[[:space:]]*//p" | head -n 1 | sed 's/[[:space:]]*$//'; }
    _model_value=$(_sv_field model)
    if [ -n "$_model_value" ]; then
        MODEL="model: $_model_value"
    else
        MODEL=$(printf '%s\n' "$SV_OUT" | grep -Ei 'model|hw id' | head -n 1 | sed 's/^[[:space:]]*//')
    fi
    if [ -z "$MODEL" ] && command -v ndmq >/dev/null 2>&1; then
        MODEL=$(ndmq -p 'show version' -f json 2>/dev/null | grep -o '"title":"[^"]*"' | cut -d'"' -f4)
    fi
    if [ -n "$MODEL" ]; then
        info "Router: $MODEL"
    else
        info "Router model: not reported by ndmc/ndmq"
    fi
    # KeeneticOS identity from the same read-only `show version` observation.
    # title/release/sandbox/hw_id are each authoritative for their field and
    # are never inferred from each other; informational only - no firmware
    # comparison, no version-based behavior. A field that cannot be read is
    # reported as such, never fabricated.
    _OS_TITLE=$(_sv_field title)
    _OS_RELEASE=$(_sv_field release)
    _OS_CHANNEL=$(_sv_field sandbox)
    _OS_HWID=$(_sv_field hw_id)
    if [ -n "$_OS_TITLE" ]; then info "KeeneticOS: $_OS_TITLE"; else info "KeeneticOS: not reported by ndmc"; fi
    if [ -n "$_OS_RELEASE" ]; then info "Release: $_OS_RELEASE"; else info "Release: not reported by ndmc"; fi
    if [ -n "$_OS_CHANNEL" ]; then info "Channel: $_OS_CHANNEL"; else info "Channel: not reported by ndmc"; fi
    if [ -n "$_OS_HWID" ]; then info "Hardware ID: $_OS_HWID"; else info "Hardware ID: not reported by ndmc"; fi

    # Mirror the installer's named KeeneticOS component contract read-only.
    # Keenetic wraps long component IDs in show version output (for example
    # "dns-" + "filter" and "opkg-kmod-" + "netfilter" on the next line).
    # Normalize only the components field before matching; otherwise a
    # line-oriented grep creates false missing-component findings.
    _doctor_component_list_from_show_version() {
        printf '%s\n' "$SV_OUT" | awk '
            /^[[:space:]]*components:[[:space:]]*/ {
                in_components=1
                line=$0
                sub(/^[[:space:]]*components:[[:space:]]*/, "", line)
                gsub(/[[:space:]]/, "", line)
                printf "%s", line
                next
            }
            in_components {
                line=$0
                sub(/^[[:space:]]*/, "", line)
                if (line ~ /^[[:alnum:]_-]+(,[[:alnum:]_-]+)*,?$/) {
                    gsub(/[[:space:]]/, "", line)
                    printf "%s", line
                    next
                }
                exit
            }
            END {
                if (in_components) printf "\n"
            }
        '
    }

    # Missing evidence is UNKNOWN, not proof that every component is absent.
    if [ -n "$SV_OUT" ]; then
        DOC_COMPONENT_LIST=$(_doctor_component_list_from_show_version)
        _doctor_component_has() {
            _dch_id="$1"
            [ -n "$DOC_COMPONENT_LIST" ] || return 1
            printf '%s\n' "$DOC_COMPONENT_LIST" | grep -Eq "(^|,)${_dch_id}(,|$)"
        }

        if [ -z "$DOC_COMPONENT_LIST" ]; then
            info "Required KeeneticOS component state: UNKNOWN / UNVERIFIED because the components field could not be parsed from show version"
        else
        # Proxy remains a direct hard prerequisite. dns-filter and
        # opkg-kmod-netfilter can be absent from show version on an already
        # running legacy installation while the corresponding capability is
        # still live, so their final severity is decided in section 7.
        if _doctor_component_has proxy; then
            ok "Required KeeneticOS component present: proxy"
        else
            fail "Required KeeneticOS component missing: proxy"
        fi

        if _doctor_component_has dns-filter; then
            DOC_DNS_FILTER_COMPONENT=present
            ok "Required KeeneticOS component present: dns-filter"
        else
            DOC_DNS_FILTER_COMPONENT=missing
            info "Supported-profile component not reported by show version: dns-filter; current severity will be decided from live DNS-interception capability"
        fi

        if _doctor_component_has opkg-kmod-netfilter; then
            DOC_NETFILTER_COMPONENT=present
            ok "Required KeeneticOS component present: opkg-kmod-netfilter"
        else
            DOC_NETFILTER_COMPONENT=missing
            info "Supported-profile component not reported by show version: opkg-kmod-netfilter; current severity will be decided from live bypass_wa Netfilter capability"
        fi
        if _doctor_component_has dns-tls || _doctor_component_has dns-https; then
            _secure_dns_components=""
            _doctor_component_has dns-tls && _secure_dns_components="dns-tls"
            if _doctor_component_has dns-https; then
                if [ -n "$_secure_dns_components" ]; then
                    _secure_dns_components="$_secure_dns_components + dns-https"
                else
                    _secure_dns_components="dns-https"
                fi
            fi
            ok "Secure-DNS KeeneticOS component prerequisite satisfied: $_secure_dns_components"
        else
            fail "Required secure-DNS KeeneticOS component missing: install at least one of dns-tls (DNS-over-TLS proxy) or dns-https (DNS-over-HTTPS proxy)"
        fi
        fi
    else
        info "Required KeeneticOS component state: UNKNOWN / UNVERIFIED because show version is unavailable"
    fi
else
    info "ndmc not available - Keenetic model/component info skipped"
fi
info "Kernel: $(uname -sr 2>/dev/null)  Machine: $(uname -m 2>/dev/null)"

if command -v opkg >/dev/null 2>&1; then
    ARCH_LINES=$(opkg print-architecture 2>/dev/null)
    if [ -n "$ARCH_LINES" ]; then
        info "opkg architectures: $(printf '%s\n' "$ARCH_LINES" | tr '\n' ' ' | sed 's/[[:space:]]*$//')"
    fi
    ARCH=$(printf '%s\n' "$ARCH_LINES" | awk '/^arch/ && $2~/^(mips|mipsel|aarch64|arm)/{
        sub(/[-_].*/,"",$2); print $2; exit
    }')
    case "$ARCH" in
        aarch64*)    IPK_SUFFIX="aarch64-3.10" ;;
        armv7*|arm*) IPK_SUFFIX="armv7-3.2" ;;
        mipsel*)     IPK_SUFFIX="mipsel-3.4" ;;
        mips*)       IPK_SUFFIX="mips-3.4" ;;
        *)           IPK_SUFFIX="" ;;
    esac
    info "Detected Entware arch: ${ARCH:-unknown}; expected ipk suffix: ${IPK_SUFFIX:-unknown}"
else
    IPK_SUFFIX=""
    info "opkg not available - Entware architecture unknown"
fi

MEM_TOTAL=$(awk '/^MemTotal:/ {print $2}' "$MEMINFO" 2>/dev/null)
MEM_AVAIL=$(awk '/^MemAvailable:/ {print $2}' "$MEMINFO" 2>/dev/null)
SWAP_TOTAL=$(awk '/^SwapTotal:/ {print $2}' "$MEMINFO" 2>/dev/null)
SWAP_FREE=$(awk '/^SwapFree:/ {print $2}' "$MEMINFO" 2>/dev/null)
SWAPS_SRC="${DOCTOR_SWAPS:-/proc/swaps}"
MOUNTS_SRC="${DOCTOR_MOUNTS:-/proc/mounts}"
RESOURCE_PROFILE_CONTRACT_VERSION=20261012_1
DOC_RAM256_MAX_KB=450000
DOC_RAM512_MAX_KB=786432
DOC_SWAP_MAX_KB=2097152
DOC_SYS_CLASS_BLOCK="${DOCTOR_SYS_CLASS_BLOCK:-/sys/class/block}"

# Storage/swap classification - read-only mirror of the installer preflight.
# Keenetic conventions: internal storage is UBIFS (ubi*/mtd*, no block-device
# nodes, cannot host swap); USB/NVMe disks appear as /dev/sd*|/dev/nvme*
# with partitions mounted under /tmp/mnt/*. Sources are overridable
# (DOCTOR_MEMINFO, DOCTOR_SWAPS, DOCTOR_MOUNTS) for read-only testing.
# BEGIN ZRAM IDENTITY v1
# Active partition + real block device + matching zramN sysfs device number.
# BusyBox stat on Keenetic lacks GNU -c; use portable ls -ln metadata instead.
# Missing/contradictory evidence is unverified, never native zRAM.
swap_is_zram() {
    local path name number listing perms major minor expected sys_class
    [ "$2" = partition ] || return 1
    sys_class="$3"
    path=$(readlink -f "$1" 2>/dev/null) || return 1
    name=${path##*/}
    case "$name" in zram*) number=${name#zram} ;; *) return 1 ;; esac
    case "$number" in ''|*[!0-9]*) return 1 ;; esac
    listing=$(LC_ALL=C ls -ln "$path" 2>/dev/null) || return 1
    set -- $listing
    [ "$#" -ge 6 ] || return 1
    perms="$1"
    case "$perms" in b?????????) ;; *) return 1 ;; esac
    major=${5%,}
    minor="$6"
    case "$major:$minor" in ''|*[!0-9:]*) return 1 ;; esac
    expected=$(cat "$sys_class/$name/dev" 2>/dev/null) || return 1
    case "$expected" in ''|*[!0-9:]*) return 1 ;; esac
    [ "$major:$minor" = "$expected" ]
}
# END ZRAM IDENTITY v1

_doc_classify_mount() {
    case "$2" in
        ubifs|squashfs) echo internal; return 0 ;;
        tmpfs|ramfs)    echo ram; return 0 ;;
    esac
    case "$1" in
        ubi*|mtd*) echo internal; return 0 ;;
    esac
    case "$2" in
        ext2|ext3|ext4|btrfs|f2fs|xfs|vfat|fat|exfat|ntfs|ntfs3|fuseblk) ;;
        *) echo unknown; return 0 ;;
    esac
    case "$1" in
        /dev/sd*|/dev/nvme*|/tmp/mnt/*) echo external ;;
        *) echo unknown ;;
    esac
}
_doc_opt_class() {
    # classify the deepest mount carrying $1 (defaults to $OPT_ROOT for the
    # /opt report; swap-file classification passes the file's directory)
    _doc_oc_path="${1:-$OPT_ROOT}" _doc_oc_bl=0 _doc_oc_cls=unknown
    [ -r "$MOUNTS_SRC" ] || { echo unknown; return 0; }
    while read -r _doc_oc_src _doc_oc_mp _doc_oc_fst _doc_oc_rest; do
        case "$_doc_oc_path" in
            "$_doc_oc_mp") ;;
            *) case "$_doc_oc_path" in
                   "$_doc_oc_mp"/*) ;;
                   *) continue ;;
               esac ;;
        esac
        _doc_oc_len=${#_doc_oc_mp}
        [ "$_doc_oc_len" -ge "$_doc_oc_bl" ] || continue
        _doc_oc_bl=$_doc_oc_len
        _doc_oc_cls=$(_doc_classify_mount "$_doc_oc_src" "$_doc_oc_fst")
    done < "$MOUNTS_SRC"
    echo "$_doc_oc_cls"
}

_doc_opt_fstype() {
    _doc_of_path="${1:-$OPT_ROOT}" _doc_of_bl=0 _doc_of_fst=unknown
    [ -r "$MOUNTS_SRC" ] || { echo unknown; return 0; }
    while read -r _doc_of_src _doc_of_mp _doc_of_type _doc_of_rest; do
        case "$_doc_of_path" in
            "$_doc_of_mp") ;;
            *) case "$_doc_of_path" in
                   "$_doc_of_mp"/*) ;;
                   *) continue ;;
               esac ;;
        esac
        _doc_of_len=${#_doc_of_mp}
        [ "$_doc_of_len" -ge "$_doc_of_bl" ] || continue
        _doc_of_bl=$_doc_of_len
        _doc_of_fst=$_doc_of_type
    done < "$MOUNTS_SRC"
    echo "$_doc_of_fst"
}

# BEGIN DOCTOR STORAGE PROTECTION v1
# Resolve the deepest mount carrying a path and expose the actual Entware
# location instead of reporting only an internal/external class.
_doc_resolve_mount() {
    _doc_rm_path="${1:-$OPT_ROOT}"
    _doc_rm_bl=0
    DOC_MOUNT_SOURCE=unknown
    DOC_MOUNTPOINT=unknown
    DOC_MOUNT_FSTYPE=unknown
    DOC_MOUNT_CLASS=unknown
    [ -r "$MOUNTS_SRC" ] || return 1
    while read -r _doc_rm_src _doc_rm_mp _doc_rm_fst _doc_rm_rest; do
        case "$_doc_rm_path" in
            "$_doc_rm_mp") ;;
            *) case "$_doc_rm_path" in
                   "$_doc_rm_mp"/*) ;;
                   *) continue ;;
               esac ;;
        esac
        _doc_rm_len=${#_doc_rm_mp}
        [ "$_doc_rm_len" -ge "$_doc_rm_bl" ] || continue
        _doc_rm_bl=$_doc_rm_len
        DOC_MOUNT_SOURCE=$_doc_rm_src
        DOC_MOUNTPOINT=$_doc_rm_mp
        DOC_MOUNT_FSTYPE=$_doc_rm_fst
        DOC_MOUNT_CLASS=$(_doc_classify_mount "$_doc_rm_src" "$_doc_rm_fst")
    done < "$MOUNTS_SRC"
    [ "$DOC_MOUNTPOINT" != unknown ]
}

_doc_exact_tmpfs_mount() {
    [ -r "$MOUNTS_SRC" ] || return 1
    awk -v path="$1" '$2 == path && $3 == "tmpfs" {found=1} END {exit !found}' "$MOUNTS_SRC"
}

_doc_check_internal_flash_protection() {
    _doc_fp_script="$OPT_ROOT/etc/init.d/S00ubifs"
    _doc_fp_missing=""

    if [ ! -f "$_doc_fp_script" ]; then
        fail "Internal /opt flash protection is required but S00ubifs is missing"
    elif [ ! -x "$_doc_fp_script" ]; then
        fail "Internal /opt flash protection is required but S00ubifs is not executable"
    elif ! grep -Eq '^[[:space:]]*ENABLED[[:space:]]*=[[:space:]]*yes([[:space:]]*(#.*)?)?$' "$_doc_fp_script" 2>/dev/null; then
        fail "Internal /opt flash protection is required but S00ubifs is disabled"
    else
        ok "Internal /opt flash protection service is present, executable and enabled (S00ubifs)"
    fi

    for _doc_fp_dir in "$OPT_ROOT/tmp" "$OPT_ROOT/var/log" "$OPT_ROOT/var/run"; do
        if ! _doc_exact_tmpfs_mount "$_doc_fp_dir"; then
            if [ -n "$_doc_fp_missing" ]; then
                _doc_fp_missing="$_doc_fp_missing, $_doc_fp_dir"
            else
                _doc_fp_missing=$_doc_fp_dir
            fi
        fi
    done

    if [ -z "$_doc_fp_missing" ]; then
        ok "Internal /opt volatile-write protection is active: $OPT_ROOT/tmp, $OPT_ROOT/var/log and $OPT_ROOT/var/run are tmpfs"
    else
        fail "Internal /opt volatile-write protection is incomplete; required tmpfs mount(s) missing: $_doc_fp_missing"
    fi
}
# END DOCTOR STORAGE PROTECTION v1

# BEGIN DOCTOR UBI HEALTH v1
# Read-only UBI/NAND evidence. /storage may be internal UBIFS even when the
# Entware /opt mount is external EXT4. Only ubiN devices have these fields;
# ubiN_M volume entries are NOT independent devices. No flash writes/tools.
DOC_UBI_ROOT="${DOCTOR_UBI_ROOT:-/sys/class/ubi}"

_doc_ubi_read_number() {
    [ -r "$1" ] || return 1
    _doc_ubi_number=$(cat "$1" 2>/dev/null) || return 1
    case "$_doc_ubi_number" in ''|*[!0-9]*) return 1 ;; esac
    printf '%s\n' "$_doc_ubi_number"
}

_doc_report_ubi_health() {
    info "NAND / UBI health (read-only; counters are not a flash lifetime estimate)"
    _doc_ubi_expected=0
    if [ -r "$MOUNTS_SRC" ]; then
        _doc_ubi_storage=$(awk '$2=="/storage" {print $1 " " $3; exit}' "$MOUNTS_SRC" 2>/dev/null)
        if [ -n "$_doc_ubi_storage" ]; then
            _doc_ubi_source=${_doc_ubi_storage% *}
            _doc_ubi_fstype=${_doc_ubi_storage##* }
            info "/storage mount: source=$_doc_ubi_source; filesystem=$_doc_ubi_fstype"
            [ "$_doc_ubi_fstype" = ubifs ] && _doc_ubi_expected=1
        else
            info "/storage mount: not reported by mount table"
        fi
    else
        info "/storage mount: unavailable (mount table not readable)"
    fi

    if [ ! -d "$DOC_UBI_ROOT" ]; then
        if [ "$_doc_ubi_expected" -eq 1 ]; then
            warn "UBI sysfs unavailable while /storage is UBIFS; NAND health cannot be verified"
        else
            info "UBI sysfs unavailable (N/A; NAND health not inferred)"
        fi
        return 0
    fi

    _doc_ubi_seen=0
    for _doc_ubi_path in "$DOC_UBI_ROOT"/ubi[0-9]*; do
        [ -d "$_doc_ubi_path" ] || continue
        _doc_ubi_name=${_doc_ubi_path##*/}
        _doc_ubi_id=${_doc_ubi_name#ubi}
        # Only numeric device IDs: exclude volumes such as ubi0_0.
        case "$_doc_ubi_id" in ''|*[!0-9]*) continue ;; esac
        _doc_ubi_seen=$((_doc_ubi_seen + 1))

        _doc_ubi_ec=$(_doc_ubi_read_number "$_doc_ubi_path/max_ec") ||
            _doc_ubi_ec=unavailable
        _doc_ubi_bad=$(_doc_ubi_read_number "$_doc_ubi_path/bad_peb_count") ||
            _doc_ubi_bad=unavailable
        _doc_ubi_ro=$(_doc_ubi_read_number "$_doc_ubi_path/ro_mode") ||
            _doc_ubi_ro=unavailable

        info "UBI $_doc_ubi_name: max_ec=$_doc_ubi_ec; bad_peb_count=$_doc_ubi_bad; ro_mode=$_doc_ubi_ro"
        case "$_doc_ubi_ro" in
            0) ok "UBI $_doc_ubi_name: read-write mode (ro_mode=0)" ;;
            1) fail "UBI $_doc_ubi_name: read-only mode reported (ro_mode=1); inspect NAND/UBI state before further writes" ;;
            *) warn "UBI $_doc_ubi_name: ro_mode unavailable or invalid; NAND read-only state unverified" ;;
        esac
    done

    if [ "$_doc_ubi_seen" -eq 0 ]; then
        if [ "$_doc_ubi_expected" -eq 1 ]; then
            warn "No UBI devices found in sysfs despite /storage being UBIFS; NAND health unverified"
        else
            info "No UBI devices detected (N/A; NAND health not inferred)"
        fi
    fi
}
# END DOCTOR UBI HEALTH v1

_doc_swap_source_capacity_kb() {
    _dsc_src="$1"; _dsc_type="$2"; _dsc_active="$3"; _dsc_cap=""
    case "$_dsc_type" in
        partition)
            _dsc_base=${_dsc_src##*/}
            _dsc_sectors=$(cat "$DOC_SYS_CLASS_BLOCK/$_dsc_base/size" 2>/dev/null || true)
            case "$_dsc_sectors" in ''|*[!0-9]*) : ;; *) _dsc_cap=$((_dsc_sectors / 2)) ;; esac
            ;;
        file)
            if [ -f "$_dsc_src" ]; then
                _dsc_bytes=$(wc -c < "$_dsc_src" 2>/dev/null || true)
                case "$_dsc_bytes" in ''|*[!0-9]*) : ;; *) _dsc_cap=$((_dsc_bytes / 1024)) ;; esac
            fi
            ;;
    esac
    [ -n "$_dsc_cap" ] || _dsc_cap="$_dsc_active"
    printf '%s' "$_dsc_cap"
}

_doc_scan_swap() {
    _doc_zram_kb=0; _doc_ext_kb=0; _doc_unver_kb=0
    _doc_deleted_kb=0; _doc_deleted_count=0
    _doc_ext_max_backend_kb=0; _doc_ext_oversize=0
    [ -r "$SWAPS_SRC" ] || { _doc_unver_kb=-1; return 0; }
    while read -r _doc_sw_file _doc_sw_type _doc_sw_size _doc_sw_rest; do
        case "$_doc_sw_file" in ''|Filename) continue ;; esac
        case "$_doc_sw_size" in ''|*[!0-9]*) continue ;; esac
        case "$_doc_sw_file" in
            *'\040(deleted)'*|*' (deleted)'*)
                _doc_deleted_kb=$((_doc_deleted_kb + _doc_sw_size))
                _doc_deleted_count=$((_doc_deleted_count + 1))
                continue
                ;;
        esac
        if swap_is_zram "$_doc_sw_file" "$_doc_sw_type" "$DOC_SYS_CLASS_BLOCK"; then
            _doc_zram_kb=$((_doc_zram_kb + _doc_sw_size)); continue
        fi
        case "$_doc_sw_type" in
            partition)
                case "$_doc_sw_file" in
                    /dev/sd*|/dev/nvme*)
                        _doc_ext_kb=$((_doc_ext_kb + _doc_sw_size))
                        _doc_cap=$(_doc_swap_source_capacity_kb "$_doc_sw_file" "$_doc_sw_type" "$_doc_sw_size")
                        [ "$_doc_cap" -gt "$_doc_ext_max_backend_kb" ] 2>/dev/null && _doc_ext_max_backend_kb=$_doc_cap
                        [ "$_doc_cap" -gt "$DOC_SWAP_MAX_KB" ] 2>/dev/null && _doc_ext_oversize=1
                        ;;
                    *) _doc_unver_kb=$((_doc_unver_kb + _doc_sw_size)) ;;
                esac ;;
            file)
                case "$(_doc_opt_class "$(dirname "$_doc_sw_file")")" in
                    external)
                        _doc_ext_kb=$((_doc_ext_kb + _doc_sw_size))
                        _doc_cap=$(_doc_swap_source_capacity_kb "$_doc_sw_file" "$_doc_sw_type" "$_doc_sw_size")
                        [ "$_doc_cap" -gt "$_doc_ext_max_backend_kb" ] 2>/dev/null && _doc_ext_max_backend_kb=$_doc_cap
                        [ "$_doc_cap" -gt "$DOC_SWAP_MAX_KB" ] 2>/dev/null && _doc_ext_oversize=1
                        ;;
                    *) _doc_unver_kb=$((_doc_unver_kb + _doc_sw_size)) ;;
                esac ;;
            *) _doc_unver_kb=$((_doc_unver_kb + _doc_sw_size)) ;;
        esac
    done < "$SWAPS_SRC"
    [ "$_doc_ext_kb" -gt "$DOC_SWAP_MAX_KB" ] 2>/dev/null && _doc_ext_oversize=1
}

_doc_resolve_mount "$OPT_ROOT" || true
_doc_opt=$(_doc_opt_class)
_doc_opt_fstype_value=$(_doc_opt_fstype)
info "Entware /opt mount: source=${DOC_MOUNT_SOURCE:-unknown}; mountpoint=${DOC_MOUNTPOINT:-unknown}; filesystem=${DOC_MOUNT_FSTYPE:-${_doc_opt_fstype_value:-unknown}}; class=${DOC_MOUNT_CLASS:-$_doc_opt}"
case "$_doc_opt" in
    internal)
        info "/opt storage: internal Keenetic storage (filesystem: ${_doc_opt_fstype_value:-unknown})"
        _doc_check_internal_flash_protection
        ;;
    external)
        info "/opt storage: external persistent storage (filesystem: ${_doc_opt_fstype_value:-unknown})"
        info "Internal-flash tmpfs protection check: not required because Entware /opt is on external persistent storage"
        ;;
    ram)
        info "/opt storage: RAM-backed (tmpfs/ramfs) - not persistent"
        ;;
    *)
        info "/opt storage: cannot determine (filesystem: ${_doc_opt_fstype_value:-unknown})"
        ;;
esac

# NAND /storage is independent of the selected Entware /opt backend.
_doc_report_ubi_health

if [ "$_doc_opt" = external ]; then
    if [ "$_doc_opt_fstype_value" = ext4 ]; then
        ok "External /opt filesystem is EXT4 (supported project storage contract)"
    else
        fail "Unsupported external /opt filesystem: ${_doc_opt_fstype_value:-unknown} - project contract supports external Entware only on EXT4"
    fi

    if [ -n "${SV_OUT:-}" ]; then
        if _doctor_component_has ext; then
            ok "External-storage KeeneticOS component present: ext"
        else
            fail "Required external-storage KeeneticOS component missing: ext (Ext filesystem / Файловая система Ext)"
        fi
        if _doctor_component_has ext-utils; then
            ok "External-storage KeeneticOS component present: ext-utils"
        else
            fail "Required external-storage KeeneticOS component missing: ext-utils (EXT4 filesystem utilities / Утилиты EXT4)"
        fi
    else
        info "External-storage component state (ext/ext-utils): UNKNOWN / UNVERIFIED because show version is unavailable"
    fi
fi

_doc_scan_swap
_doc_swap_target_kb=0
if is_num "$MEM_TOTAL"; then
    _doc_swap_target_kb=$((MEM_TOTAL * 3))
    [ "$_doc_swap_target_kb" -gt "$DOC_SWAP_MAX_KB" ] && _doc_swap_target_kb=$DOC_SWAP_MAX_KB
fi
if [ "$_doc_deleted_count" -gt 0 ]; then
    warn "$_doc_deleted_count swap source(s) are marked '(deleted)' in $SWAPS_SRC ($((_doc_deleted_kb/1024)) MB active according to the kernel) - stale/ambiguous entries are ignored for verified external-SWAP capacity, sizing target and 2 GiB checks"
fi
if [ "$_doc_ext_oversize" -eq 1 ]; then
    fail "External storage-backed SWAP exceeds 2 GiB (active total: $((_doc_ext_kb/1024)) MB; largest detected backend: $((_doc_ext_max_backend_kb/1024)) MB) - project/vendor cap is 2048 MB"
fi
if [ "$_doc_zram_kb" -gt 0 ] 2>/dev/null && [ "$_doc_ext_kb" -gt 0 ] 2>/dev/null; then
    fail "zRAM and external storage-backed swap are active together - unsupported new-install resource profile; disable one backend (when using disk/file swap, disable zRAM)"
fi
if is_num "$MEM_TOTAL"; then
    info "RAM total: $((MEM_TOTAL/1024)) MB, available: $(is_num "$MEM_AVAIL" && echo $((MEM_AVAIL/1024)) || echo '?') MB"
    if [ "$MEM_TOTAL" -lt 200000 ]; then
        if [ "$_doc_opt" != external ]; then
            fail "Low-RAM prerequisite NOT met (/opt is not on verified external persistent storage): the 128 MB-class best-effort/experimental profile requires external /opt plus >= 384 MB active swap on external storage, project-specific experimental floor; zRAM does not count (docs/06)"
        elif [ "$_doc_ext_kb" -ge 393216 ]; then
            warn "Low-RAM / best-effort profile ($((MEM_TOTAL/1024)) MB + $((_doc_ext_kb/1024)) MB external storage-backed swap on external /opt): prerequisite met - still EXPERIMENTAL, stability is NOT guaranteed (docs/06)"
        else
            fail "Low-RAM prerequisite NOT met ($((MEM_TOTAL/1024)) MB, only $((_doc_ext_kb/1024)) MB external storage-backed active swap on external /opt; zRAM $((_doc_zram_kb/1024)) MB does not count): >= 384 MB active swap on external storage is required, 512 MB preferred; best-effort/experimental regardless (docs/06)"
        fi
    elif [ "$MEM_TOTAL" -lt "$DOC_RAM256_MAX_KB" ]; then
        if [ "$_doc_zram_kb" -gt 0 ]; then
            ok "256 MB-class has active zRAM ($((_doc_zram_kb/1024)) MB)"
        elif [ "$_doc_ext_kb" -gt 0 ]; then
            ok "256 MB-class has external storage-backed swap ($((_doc_ext_kb/1024)) MB) with zRAM off"
            if [ "$_doc_ext_kb" -lt "$MEM_TOTAL" ]; then
                warn "External SWAP is below project minimum floor: $((_doc_ext_kb/1024)) MB active vs about $((MEM_TOTAL/1024)) MB minimum (1x detected RAM; project policy, not vendor minimum)"
            elif [ "$_doc_swap_target_kb" -gt 0 ] && [ "$_doc_ext_kb" -lt "$_doc_swap_target_kb" ]; then
                info "External SWAP is below preferred project sizing target but meets the minimum floor: $((_doc_ext_kb/1024)) MB active, minimum about $((MEM_TOTAL/1024)) MB (1x RAM), preferred target about $((_doc_swap_target_kb/1024)) MB (3x RAM, capped at 2048 MB)"
            fi
        else
            warn "256 MB-class has neither active zRAM nor verified external storage-backed SWAP - project policy expects one backend on the 256 MB-class"
        fi
    elif [ "$MEM_TOTAL" -lt "$DOC_RAM512_MAX_KB" ]; then
        if [ "$_doc_zram_kb" -gt 0 ]; then
            ok "512 MB-class has active zRAM ($((_doc_zram_kb/1024)) MB)"
        elif [ "$_doc_ext_kb" -gt 0 ]; then
            ok "512 MB-class has external storage-backed swap ($((_doc_ext_kb/1024)) MB) with zRAM off"
            if [ "$_doc_ext_kb" -lt "$MEM_TOTAL" ]; then
                warn "External SWAP is below project minimum floor: $((_doc_ext_kb/1024)) MB active vs about $((MEM_TOTAL/1024)) MB minimum (1x detected RAM; project policy, not vendor minimum)"
            elif [ "$_doc_swap_target_kb" -gt 0 ] && [ "$_doc_ext_kb" -lt "$_doc_swap_target_kb" ]; then
                info "External SWAP is below preferred project sizing target but meets the minimum floor: $((_doc_ext_kb/1024)) MB active, minimum about $((MEM_TOTAL/1024)) MB (1x RAM), preferred target about $((_doc_swap_target_kb/1024)) MB (3x RAM, capped at 2048 MB)"
            fi
        else
            fail "512 MB-class has neither active zRAM nor verified external storage-backed SWAP - bare 512 MB RAM is not a supported project baseline; one active backend is mandatory to preserve OOM headroom"
        fi
    else
        info "Above-512 MB memory class: swap/zRAM is optional"
    fi
    if is_num "$MEM_AVAIL" && [ "$MEM_AVAIL" -lt 25000 ]; then
        warn "Very low available memory ($((MEM_AVAIL/1024)) MB) - Mihomo (UPX-packed, unpacks in RAM) and updates need headroom"
    fi
else
    info "RAM usage cannot be read ($MEMINFO)"
fi
if is_num "$SWAP_TOTAL"; then
    if [ "$SWAP_TOTAL" -eq 0 ]; then
        info "Swap: none configured"
    else
        info "Swap: $((SWAP_TOTAL/1024)) MB (free $((SWAP_FREE/1024)) MB)"
    fi
fi
# Swap backend breakdown (read-only): /proc/swaps, when readable, shows
# which backends are actually ACTIVE - KeeneticOS zRAM (compressed swap
# in RAM, written without a NAND swap file) vs external storage-backed
# (block device / swap file on external storage). Unrecognized entries are
# reported separately, never guessed into a class.
if is_num "$SWAP_TOTAL" && [ "$SWAP_TOTAL" -gt 0 ] && [ -r "$SWAPS_SRC" ]; then
    _doc_scan_swap
    if [ "$_doc_unver_kb" -gt 0 ]; then
        info "Swap entries that could not be classified: $((_doc_unver_kb/1024)) MB"
    fi
    if [ "$_doc_zram_kb" -gt 0 ] && [ "$_doc_ext_kb" -gt 0 ]; then
        info "Swap backends: zRAM $((_doc_zram_kb/1024)) MB (compressed in RAM) + storage-backed $((_doc_ext_kb/1024)) MB"
    elif [ "$_doc_zram_kb" -gt 0 ]; then
        info "Swap backends: zRAM only, $((_doc_zram_kb/1024)) MB (compressed swap in RAM - not a NAND swap file)"
    elif [ "$_doc_ext_kb" -gt 0 ]; then
        info "Swap backends: storage-backed $((_doc_ext_kb/1024)) MB (external block device/swap file)"
    fi
fi

for _mount in "$OPT_ROOT" /tmp; do
    _df_line=$(df -k "$_mount" 2>/dev/null | awk 'NR==2 {print $2 " " $4}')
    _fs_total_kb=${_df_line%% *}
    _fs_avail_kb=${_df_line#* }
    _fs_valid=1
    case "$_fs_total_kb" in ''|*[!0-9]*) _fs_valid=0 ;; esac
    case "$_fs_avail_kb" in ''|*[!0-9]*) _fs_valid=0 ;; esac
    if [ "$_fs_valid" -ne 1 ]; then
        info "Free space on $_mount: cannot determine"
    elif [ "$_fs_total_kb" -gt 0 ]; then
        _fs_free_pct=$((_fs_avail_kb * 100 / _fs_total_kb))
        info "Free space on $_mount: $((_fs_avail_kb/1024)) MB of $((_fs_total_kb/1024)) MB (${_fs_free_pct}% free)"
    else
        info "Free space on $_mount: $((_fs_avail_kb/1024)) MB"
    fi
done

# =========================================================
hdr "2. Entware"
# =========================================================

if [ -d "$OPT_ROOT" ]; then
    ok "Entware root present ($OPT_ROOT)"
else
    fail "Entware root $OPT_ROOT not found - is Entware installed?"
fi
if command -v opkg >/dev/null 2>&1; then
    ok "opkg present"
else
    fail "opkg not found - Entware package manager unavailable"
fi
for _d in bin etc etc/init.d etc/mihomo var/log; do
    if [ -d "$OPT_ROOT/$_d" ]; then
        info "Directory present: $OPT_ROOT/$_d"
    else
        info "Directory absent:  $OPT_ROOT/$_d"
    fi
done

PRESENT_TOOLS=""; MISSING_TOOLS=""
for _t in opkg curl wget jq tar gzip pidof ss netstat nslookup ndmc ndmq timeout; do
    if command -v "$_t" >/dev/null 2>&1; then
        PRESENT_TOOLS="$PRESENT_TOOLS $_t"
    else
        MISSING_TOOLS="$MISSING_TOOLS $_t"
    fi
done
info "Tools present:${PRESENT_TOOLS:- none}"
info "Tools missing:${MISSING_TOOLS:- none}"
if ! command -v curl >/dev/null 2>&1 && ! command -v wget >/dev/null 2>&1; then
    warn "Neither curl nor wget available - network checks, install.sh and update-mihomo.sh cannot download anything"
fi

# =========================================================
hdr "3. Mihomo binary"
# =========================================================

# Runtime resolution (mirrors update-mihomo.sh / migrate-mihomo-mips.sh):
# the running daemon's /proc/PID/exe is authoritative when it names a
# canonical path; otherwise /opt/sbin/mihomo (the Entware init PATH
# order), then /opt/bin/mihomo. Nested copies such as meta-backup/mihomo
# are never selected as the diagnostic subject; they are only reported
# as extras. Read-only-specific: everything below respects DOCTOR_OPT_ROOT.
RUNTIME_EXE=""
_RUNTIME_SEEN=""
_READLINK_FAILED=0
if mp_known; then
    for _p in $(mp_pids); do
        _exe=$(readlink "/proc/$_p/exe" 2>/dev/null)
        if [ -z "$_exe" ]; then
            _READLINK_FAILED=1
            continue
        fi
        _RUNTIME_SEEN="$_exe"
        if [ "$_exe" = "$OPT_ROOT/sbin/mihomo" ] || [ "$_exe" = "$OPT_ROOT/bin/mihomo" ]; then
            RUNTIME_EXE="$_exe"
            break
        fi
    done
fi
if [ -n "$RUNTIME_EXE" ]; then
    BIN="$RUNTIME_EXE"
    info "Runtime binary resolved from the running daemon (/proc/PID/exe): $BIN"
else
    if [ -n "$_RUNTIME_SEEN" ]; then
        info "Running daemon executes: $_RUNTIME_SEEN (non-canonical path - reported, never selected as the runtime)"
    elif [ "$_READLINK_FAILED" = "1" ]; then
        info "Could not inspect /proc/PID/exe - falling back to the deterministic path order"
    fi
    if [ -f "$OPT_ROOT/sbin/mihomo" ]; then
        BIN="$OPT_ROOT/sbin/mihomo"
        info "Diagnostic subject resolved by the init PATH order: $BIN (/opt/sbin precedes /opt/bin)"
    elif [ -f "$MIHOMO_PATH" ]; then
        BIN="$MIHOMO_PATH"
    elif COMMAND_PATH=$(command -v mihomo 2>/dev/null) && [ -n "$COMMAND_PATH" ]; then
        BIN="$COMMAND_PATH"
        info "Binary not at $OPT_ROOT/sbin/mihomo or $MIHOMO_PATH, found via PATH: $BIN"
    else
        fail "Mihomo binary not found ($OPT_ROOT/sbin/mihomo, $MIHOMO_PATH)"
        info "Install with install.sh - the doctor does not install anything."
        BIN_STATE="missing"
    fi
fi

if [ -n "$BIN" ]; then
    if [ -x "$BIN" ]; then
        BIN_STATE=""   # decided by the run below
    else
        fail "Mihomo binary exists but is not executable ($BIN) - 'chmod +x $BIN' is needed; the doctor does not modify files"
        BIN_STATE="noexec"
    fi

    BIN_SIZE=$(wc -c < "$BIN" 2>/dev/null)
    if is_num "$BIN_SIZE"; then
        BIN_SIZE_KB=$(( (BIN_SIZE + 1023) / 1024 ))
        info "Binary: $BIN (${BIN_SIZE_KB} KB)"

        _stage_avail_kb=$(df -k "$OPT_ROOT" 2>/dev/null | awk 'NR==2 {print $4}')
        case "$_stage_avail_kb" in
            ''|*[!0-9]*)
                info "Mihomo update staging headroom on $OPT_ROOT: cannot determine free space"
                ;;
            *)
                _stage_need_kb=$((BIN_SIZE_KB + MIHOMO_STAGE_MARGIN_KB))
                if [ "$_stage_avail_kb" -lt "$_stage_need_kb" ]; then
                    info "Mihomo update staging estimate on $OPT_ROOT: $((_stage_avail_kb/1024)) MB available; current binary + ${MIHOMO_STAGE_MARGIN_KB} KB margin would suggest ~$((_stage_need_kb/1024)) MB, but this is NOT an update gate because the extracted candidate can differ substantially in size. update-mihomo.sh measures the actual candidate before stopping or replacing Mihomo."
                else
                    info "Mihomo update staging estimate on $OPT_ROOT: $((_stage_avail_kb/1024)) MB available; current binary + ${MIHOMO_STAGE_MARGIN_KB} KB margin suggests ~$((_stage_need_kb/1024)) MB. This is only an estimate; update-mihomo.sh measures the actual extracted candidate and is the authoritative free-space gate."
                fi
                ;;
        esac
    fi

    EXTRA_BINS=$(find "$OPT_ROOT" -name mihomo -type f 2>/dev/null | grep -v "^$BIN\$" | head -n 4)
    if [ -n "$EXTRA_BINS" ]; then
        info "Additional mihomo files present (never selected as the runtime by update-mihomo.sh / migrate-mihomo-mips.sh):"
        printf '%s\n' "$EXTRA_BINS" | while IFS= read -r _x; do info "  $_x"; done
    fi

    if [ "$BIN_STATE" != "noexec" ]; then
    if [ "$DAEMON_RUNNING" -eq 1 ]; then
        # One-Mihomo invariant: the binary is NEVER executed here.
        BIN_STATE="running"
        info "Mihomo daemon is running - the binary is NOT executed (-v would start a second Mihomo: the established SIGSEGV pattern on constrained hardware)"
        if [ "$MIHOMO_PROCS" -gt 1 ]; then
            info "PID-level runtime resolution is ambiguous with multiple processes - each PID was inspected; none is reported as 'the healthy runtime'"
        fi
        probe_controller_version
    else
        doctor_mihomo_probe 15 "$BIN" -v
        MV_RC=$RUN_RC
        MV_OUT=$RUN_OUT
        case "$MV_RC" in
            125)
                if [ "$PROBE_SKIPPED" -eq 1 ]; then
                    BIN_STATE="unverified"
                    info "Mihomo executable probe SKIPPED / UNVERIFIED: lifecycle busy, runtime unknown, or daemon appeared since the initial observation."
                else
                    BIN_STATE="execfail"
                    fail "Mihomo binary execution failed (exit 125)"
                fi
                ;;
            0)
                BIN_STATE="ok"
                BIN_VER=$(first_line "$MV_OUT" | awk '{print $3}')
                BIN_VER=${BIN_VER#v}
                case "$BIN_VER" in
                    ''|*[!0-9.]*) BIN_VER="" ;;
                esac
                if [ -n "$BIN_VER" ]; then
                    ok "Mihomo binary runs - version $BIN_VER ($(first_line "$MV_OUT"))"
                else
                    ok "Mihomo binary executes (exit 0)"
                    info "Version string not recognized from: $(first_line "$MV_OUT")"
                    info "A successful exit with an unparseable version is NOT proof of corruption; update-mihomo.sh reports 'Current Mihomo: unknown' for such builds and treats it as a repair case."
                fi
                ;;
            124)
                fail "Mihomo binary did not exit within 15s (timeout) - hung execution"
                BIN_STATE="execfail"
                ;;
            139)
                fail "Mihomo binary exists but cannot execute (exit 139 / possible SIGSEGV)"
                BIN_STATE="segv"
                ;;
            126)
                fail "Mihomo binary cannot be executed (exit 126 - wrong architecture or corrupted file)"
                BIN_STATE="execfail"
                ;;
            127)
                fail "Mihomo binary execution failed (exit 127 - missing dynamic loader or broken file)"
                BIN_STATE="execfail"
                ;;
            *)
                if [ "$MV_RC" -gt 128 ] && [ "$MV_RC" -lt 192 ]; then
                    fail "Mihomo binary killed by signal $((MV_RC-128)) (exit $MV_RC)"
                else
                    fail "Mihomo binary exits with an error (exit $MV_RC)"
                fi
                BIN_STATE="execfail"
                ;;
        esac
        if [ "$MV_RC" -ne 0 ] && printf '%s\n' "$MV_OUT" | grep -q "Segmentation fault"; then
            if [ "$BIN_STATE" != "segv" ]; then
                fail "Mihomo binary exists but cannot execute (Segmentation fault reported, exit $MV_RC)"
                BIN_STATE="segv"
            fi
        fi
        if [ "$BIN_STATE" = "segv" ]; then
            info "Output: $(first_line "$MV_OUT")"
            info "Confirmed live on a 256 MB MIPSLE device (no swap): a second Mihomo execution while the daemon is running SIGSEGVs regardless of UPX packing - the packed installed binary and an UPX-unpacked build both crashed, and the same binary passed once the daemon was stopped. UPX is not the established cause."
            info "Likely mechanism: memory pressure from two concurrent Mihomo instances. This probe ran only because NO Mihomo daemon was observed running (the doctor never executes a second Mihomo while one lives), so the failure belongs to the binary or its environment, not to probe interference."
        fi
    fi
    fi
    if command -v opkg >/dev/null 2>&1; then
        # BusyBox opkg prints "mihomo - 1.19.30-1": the version is $3
        # when $2 is the literal dash. Package metadata is NOT runtime
        # truth - a stale opkg entry beside a newer runtime is a
        # legitimate observable state, never a FAIL.
        _opkg_mihomo=$(opkg list-installed 2>/dev/null | awk '$1 == "mihomo" { if ($2 == "-" && $3 != "") print $3; else print $2; exit }')
        if [ -n "$_opkg_mihomo" ]; then
            _opkg_base=$_opkg_mihomo
            case "${_opkg_mihomo#*-}" in
                ''|*[!0-9]*) : ;;   # no numeric -<release> suffix
                *) _opkg_base=${_opkg_mihomo%-"${_opkg_mihomo#*-}"} ;;
            esac
            if [ -n "$BIN_VER" ] && [ "$_opkg_base" != "$BIN_VER" ]; then
                info "opkg database: mihomo $_opkg_mihomo (stale metadata - expected after binary-only updates, including update-mihomo.sh or Mihomo/Web-UI self-upgrade; runtime version above is the truth). Caution: a later 'opkg upgrade' or 'opkg install mihomo' applies this older feed record and replaces the newer project-managed binary with the feed ELF (field downgrade case, issues #58/#320); if that has already happened, re-run update-mihomo.sh. This check is diagnostics-only - an opkg hold is a manual owner decision."
            else
                info "opkg database: mihomo $_opkg_mihomo"
            fi
        else
            info "opkg database has no mihomo entry (expected: binary-only updates do not require an opkg record)"
        fi
    fi

    # Project-owned metadata for binaries installed by update-mihomo.sh.
    # This is deliberately separate from opkg package state. If MetaCubeXD or
    # Mihomo self-upgrade later replaces the core, runtime may legitimately
    # move ahead of this file; that mismatch is useful evidence, not a FAIL.
    if [ -f "$BINARY_STATE" ]; then
        _state_fmt=$(awk -F= '$1 == "state_format" {print $2; exit}' "$BINARY_STATE" 2>/dev/null)
        _state_ver=$(awk -F= '$1 == "runtime_version" {print $2; exit}' "$BINARY_STATE" 2>/dev/null)
        _state_src=$(awk -F= '$1 == "source" {print $2; exit}' "$BINARY_STATE" 2>/dev/null)
        _state_asset=$(awk -F= '$1 == "asset" {print $2; exit}' "$BINARY_STATE" 2>/dev/null)
        _state_size=$(awk -F= '$1 == "binary_size_bytes" {print $2; exit}' "$BINARY_STATE" 2>/dev/null)
        if [ "$_state_fmt" != "1" ] || [ -z "$_state_ver" ]; then
            info "Project binary state present but unrecognized/incomplete: $BINARY_STATE"
        elif [ -n "$BIN_VER" ] && [ "$_state_ver" = "$BIN_VER" ]; then
            ok "Project binary state matches runtime $_state_ver (source: ${_state_src:-unknown})"
        elif [ -n "$BIN_VER" ]; then
            info "Project binary state records $_state_ver, runtime is $BIN_VER — core changed outside update-mihomo.sh or metadata is stale (expected after Web-UI/Mihomo self-upgrade)"
        else
            info "Project binary state records $_state_ver (runtime version unavailable for comparison)"
        fi
        [ -n "$_state_asset" ] && info "Project binary asset: $_state_asset"
        [ -n "$_state_size" ] && info "Project binary state size: $_state_size bytes"
    else
        info "Project binary state not present (normal for legacy/package-managed/Web-UI-only installs until update-mihomo.sh writes it)"
    fi
fi

# =========================================================
hdr "4. Config"
# =========================================================

if [ ! -f "$CONFIG" ]; then
    warn "config.yaml not found ($CONFIG) - Mihomo has nothing to load; install.sh writes a bootstrap (mixed-port 7890) on fresh installs"
elif [ ! -r "$CONFIG" ]; then
    warn "config.yaml is not readable ($CONFIG)"
else
    CONFIG_SIZE=$(wc -c < "$CONFIG" 2>/dev/null)
    if is_num "$CONFIG_SIZE"; then
        info "config.yaml present ($((CONFIG_SIZE/1024)) KB) - contents are never printed by the doctor"
    fi

    CFG_PORTS=""
    CFG_HAS_CONTRACT=0
    for _key in mixed-port port socks-port redir-port tproxy-port; do
        _val=$(cfg_scalar "$_key")
        is_num "$_val" || continue
        info "Configured port ($_key): $_val"
        case " $CFG_PORTS " in *" $_val "*) ;; *) CFG_PORTS="$CFG_PORTS $_val" ;; esac
        [ "$_val" = "$CONTRACT_PORT" ] && CFG_HAS_CONTRACT=1
    done
    if [ -z "$CFG_PORTS" ]; then
        info "No inbound proxy port parsed from config (contract port $CONTRACT_PORT normally comes from mixed-port; the bootstrap sets it)"
    elif [ "$CFG_HAS_CONTRACT" -eq 0 ]; then
        warn "Contract port $CONTRACT_PORT is not among the configured ports - watchdog port check and the project ProxyN upstream (127.0.0.1:$CONTRACT_PORT) will fail with this config"
    fi

    EC_VAL=$(cfg_scalar external-controller)
    if [ -z "$EC_VAL" ]; then
        info "external-controller not set - REST API disabled (the project default; port 9090 is a convention, not a default)"
    else
        EC_HOST=${EC_VAL%:*}
        EC_PORT=${EC_VAL##*:}
        case "$EC_HOST" in
            127.0.0.1|localhost|::1)
                info "external-controller bound to loopback (port $EC_PORT)"
                ;;
            *)
                EC_SECRET=$(grep -E "^[[:space:]]*secret:" "$CONFIG" 2>/dev/null | head -n 1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d "\"'")
                if [ -z "$EC_SECRET" ]; then
                    info "external-controller bound beyond loopback without a secret - accepted by the project trust-boundary contract; keep the Controller inside a trusted LAN/VPN and out of WAN/untrusted segments"
                else
                    info "external-controller bound beyond loopback with a secret set (port $EC_PORT)"
                fi
                ;;
        esac
    fi

    # Top-level TUN contract and migration guidance. INFO-only: missing TUN is
    # a legacy/feature state, not a broken Mihomo config. Doctor never mutates
    # config or stops the daemon; mutators perform the authoritative validation.
    MIPS_MIGRATION_MIN_VERSION="1.19.31"
    _doctor_tun_present=0
    _doctor_tun_enabled=0
    _doctor_tun_stack=""
    _doctor_tun_device=""

    if grep -Eq "^tun:[[:space:]]*" "$CONFIG" 2>/dev/null; then
        _doctor_tun_present=1
        info "Top-level TUN section is present in config"
        if awk '/^tun:/{f=1;next} f&&/^[^[:space:]#]/{f=0} f&&/^[[:space:]]*enable:[[:space:]]*true([[:space:]#].*)?$/{found=1} END{exit !found}' "$CONFIG" 2>/dev/null; then
            _doctor_tun_enabled=1
            info "TUN is enabled in config"
        else
            info "TUN section is present, but enable: true was not confirmed"
        fi
        _doctor_tun_stack=$(awk '/^tun:/{f=1;next} f&&/^[^[:space:]#]/{f=0} f&&/^[[:space:]]*stack:/{print $2; exit}' "$CONFIG" 2>/dev/null)
        _doctor_tun_device=$(awk '/^tun:/{f=1;next} f&&/^[^[:space:]#]/{f=0} f&&/^[[:space:]]*device:/{print $2; exit}' "$CONFIG" 2>/dev/null)
        [ -n "$_doctor_tun_stack" ] && info "Top-level TUN stack: $_doctor_tun_stack"
        if [ -n "$_doctor_tun_device" ]; then
            info "Top-level TUN device: $_doctor_tun_device"
        else
            info "Top-level TUN device is not explicit; project-standard router configs use mitun0"
        fi

        if [ "$_doctor_tun_stack" = "gvisor" ]; then
            if [ -n "$BIN_VER" ]; then
                _doctor_mips_rel=$(ver_compare "$BIN_VER" "$MIPS_MIGRATION_MIN_VERSION")
                case "$_doctor_mips_rel" in
                    eq|gt)
                        info "Legacy TUN stack detected: stack: gvisor; Mihomo $BIN_VER meets the documented >= $MIPS_MIGRATION_MIN_VERSION prerequisite. Optional stack-only migration to mips is available via migrate-mihomo-mips.sh; the migrator still performs the definitive mihomo -t feature gate, backup, validation and rollback."
                        info "MIPS migration preview (read-only): curl -fSsL $PROJECT_RAW_BASE/migrate-mihomo-mips.sh | sh -s -- --check"
                        ;;
                    lt)
                        info "Legacy TUN stack detected: stack: gvisor, but Mihomo $BIN_VER is older than $MIPS_MIGRATION_MIN_VERSION. Keep gvisor or update Mihomo before considering the optional MIPS-stack migration."
                        ;;
                    *)
                        info "Legacy TUN stack detected: stack: gvisor, but version comparison is inconclusive. Doctor does not claim MIPS readiness; migrate-mihomo-mips.sh performs the definitive support gate."
                        ;;
                esac
            else
                info "Legacy TUN stack detected: stack: gvisor, but Mihomo version is UNKNOWN / UNVERIFIED. Doctor does not claim MIPS readiness; migrate-mihomo-mips.sh performs the definitive support gate."
            fi
        elif [ "$_doctor_tun_stack" = "mips" ]; then
            info "Top-level TUN already uses stack: mips; no stack migration is needed"
        fi
    else
        info "Top-level TUN section is absent in config; this is a legacy/no-TUN config and mitun0 is not expected from the current YAML"
        if [ -n "$BIN_VER" ]; then
            _doctor_tun_rel=$(ver_compare "$BIN_VER" "$MIPS_MIGRATION_MIN_VERSION")
            case "$_doctor_tun_rel" in
                eq|gt)
                    info "TUN bootstrap migration is available: Mihomo $BIN_VER meets >= $MIPS_MIGRATION_MIN_VERSION, so migrate-mihomo-tun.sh will add the project TUN block with device mitun0 and prefer stack: mips, then validate/restart/verify with rollback protection."
                    ;;
                lt)
                    info "TUN bootstrap migration is available: Mihomo $BIN_VER is older than $MIPS_MIGRATION_MIN_VERSION, so migrate-mihomo-tun.sh will add device mitun0 with compatibility stack: gvisor. stack: mips requires Mihomo >= $MIPS_MIGRATION_MIN_VERSION."
                    ;;
                *)
                    info "TUN bootstrap migration is available, but version comparison is inconclusive. migrate-mihomo-tun.sh determines the runtime version after a controlled stop and safely falls back to gvisor unless MIPS eligibility is confirmed."
                    ;;
            esac
        else
            info "TUN bootstrap migration is available, but Mihomo version is UNKNOWN / UNVERIFIED. migrate-mihomo-tun.sh determines the version after a controlled stop and selects mips for >= $MIPS_MIGRATION_MIN_VERSION or compatibility gvisor otherwise."
        fi
        info "TUN migration preview (read-only): curl -fSsL $PROJECT_RAW_BASE/migrate-mihomo-tun.sh | sh -s -- --check"
    fi

    DL_VAL=$(grep -E "^[[:space:]]+listen:" "$CONFIG" 2>/dev/null | head -n 1 | sed 's/^[^:]*:[[:space:]]*//' | tr -d "\"'")
    DL_PORT=${DL_VAL##*:}
    DNS_PORT=""
    if is_num "$DL_PORT"; then
        DNS_PORT="$DL_PORT"
        info "DNS listen (best-effort parse): port $DNS_PORT"
    fi

    if [ "$DAEMON_RUNNING" -eq 1 ]; then
        info "Config validation SKIPPED / UNVERIFIED: Mihomo is running and 'mihomo -t' would execute a second Mihomo (the established SIGSEGV pattern on constrained hardware) - the one-Mihomo invariant wins. The running config is NOT judged by this test; stop the service to enable the executable validation."
    elif [ "$BIN_STATE" = "ok" ]; then
        doctor_mihomo_probe 30 "$BIN" -d "$CONFIG_DIR" -t
        if [ "$PROBE_SKIPPED" -eq 1 ]; then
            info "Config test SKIPPED / UNVERIFIED: lifecycle busy, runtime unknown, or daemon appeared since the initial observation."
        elif [ "$RUN_RC" -eq 0 ]; then
            ok "Config test passed ($BIN -d $CONFIG_DIR -t)"
        else
            fail "Config test FAILED (exit $RUN_RC) - the running config is rejected by this Mihomo version"
            info "Run 'mihomo -t -d $CONFIG_DIR' interactively for the exact error (the doctor does not print config-derived error text to avoid leaking details)."
        fi
    else
        info "Config test not performed: the binary cannot be executed right now (state: ${BIN_STATE:-unknown}) - the config itself is NOT judged"
    fi
fi

# =========================================================
hdr "5. Service"
# =========================================================

# BEGIN MIHOMO INIT RESOLUTION v1 (issue #355)
# Entware/entware-go ee4b689 installs S28mihomo with INSTALL_BIN.
# saymer-alt/entware-go e573954 installs S99mihomo the same way.
# Both use blob e285472a1f4c3a84b3da14e3f69574dbd55bb5c5 (#!/bin/sh).
# Neither recipe installs an alias. Unknown bytes and executable symlinks
# require operator review. Never execute a candidate to identify it.
MIHOMO_INIT_RESOLVED=""
MIHOMO_INIT_STATE=""
resolve_mihomo_init() {
    local _mir_found="" _mir_state=absent _mir_path _mir_digest
    MIHOMO_INIT_RESOLVED=""
    MIHOMO_INIT_STATE=""
    for _mir_path in "$OPT_ROOT/etc/init.d/S28mihomo" "$OPT_ROOT/etc/init.d/S99mihomo"; do
        if [ -d "$_mir_path" ]; then
            _mir_state="notfile:$_mir_path"
        elif [ -f "$_mir_path" ] && [ -x "$_mir_path" ]; then
            if [ -n "$_mir_found" ]; then
                MIHOMO_INIT_STATE="ambiguous"
                return 2
            fi
            _mir_found="$_mir_path"
        elif [ -e "$_mir_path" ] || [ -L "$_mir_path" ]; then
            _mir_state="notexec:$_mir_path"
        fi
    done
    if [ -n "$_mir_found" ]; then
        if [ -L "$_mir_found" ] ||
           ! _mir_digest=$(sha256sum < "$_mir_found") ||
           [ "${_mir_digest%% *}" != "06ba8f6abe78a3b109d2037c902d826085d5a4814cf4b4aca0d135b22a7b86d9" ]; then
            MIHOMO_INIT_STATE="unverified:$_mir_found"
            return 2
        fi
        if [ ! -f /bin/sh ] || [ ! -x /bin/sh ] ||
           [ ! -f "$OPT_ROOT/etc/init.d/rc.func" ] || [ ! -r "$OPT_ROOT/etc/init.d/rc.func" ]; then
            MIHOMO_INIT_STATE="runtime:$_mir_found"
            return 2
        fi
        MIHOMO_INIT_RESOLVED="$_mir_found"
        return 0
    fi
    MIHOMO_INIT_STATE="$_mir_state"
    if [ "$_mir_state" = "absent" ]; then
        return 1
    fi
    return 2
}
# END MIHOMO INIT RESOLUTION v1

if resolve_mihomo_init; then
    ok "Verified Mihomo init ($MIHOMO_INIT_RESOLVED)"
elif [ "$MIHOMO_INIT_STATE" = absent ]; then
    info "Mihomo init absent in $OPT_ROOT/etc/init.d (expected S28mihomo or S99mihomo)"
else
    warn "Mihomo init UNVERIFIED ($MIHOMO_INIT_STATE). Verify the Entware package and runtime."
fi

# Process state was observed once at the top of section 3 and is
# reused here (interval observation, not an atomic snapshot).
if [ "$MIHOMO_PROCS" -lt 0 ]; then
    warn "Mihomo runtime UNKNOWN: process visibility is incomplete; no executable probe is allowed."
elif [ "$MIHOMO_PROCS" -gt 0 ]; then
    if [ -n "$MIHOMO_INIT_RESOLVED" ]; then
        ok "Mihomo is running ($MIHOMO_PROCS process(es)); verified init available"
    else
        warn "Mihomo is running ($MIHOMO_PROCS process(es)); init UNVERIFIED ($MIHOMO_INIT_STATE)"
    fi
    if [ "$MIHOMO_PROCS" -gt 1 ]; then
        warn "Multiple mihomo processes ($MIHOMO_PROCS) - expected 1, possible stale leftovers"
    fi
else
    if [ -n "$MIHOMO_INIT_RESOLVED" ]; then
        warn "Mihomo service is stopped (verified init present). If you stopped it yourself, this is expected - the doctor never starts services"
    else
        fail "Mihomo is stopped and init is UNVERIFIED ($MIHOMO_INIT_STATE)"
    fi
fi
if ! command -v pidof >/dev/null 2>&1; then
    info "pidof unavailable - process state evaluated via /proc; incomplete visibility remains UNKNOWN"
fi

# =========================================================
hdr "6. Ports"
# =========================================================

if [ "$MIHOMO_PROCS" -lt 0 ]; then
    info "Runtime UNKNOWN; listener availability cannot prove Mihomo identity."
elif [ "$MIHOMO_PROCS" -eq 0 ]; then
    info "Mihomo is not running - listener checks are informational only"
    port_listening "$CONTRACT_PORT"
    if [ "$PL_RC" -eq 0 ]; then
        warn "Port $CONTRACT_PORT is listening but Mihomo is not running - a foreign process or a stale instance holds the contract port"
    else
        info "Contract port $CONTRACT_PORT not listening (consistent with the stopped service)"
    fi
else
    if [ -n "$CFG_PORTS" ]; then
        for _pl in $CFG_PORTS; do
            port_listening "$_pl"
            if [ "$PL_RC" -eq 0 ]; then
                ok "Listening on configured port $_pl"
            elif [ "$PL_RC" -eq 2 ]; then
                info "Cannot verify listeners (no netstat/ss and no /proc/net/tcp)"
            elif [ "$_pl" = "$CONTRACT_PORT" ]; then
                fail "Mihomo is running but contract port $CONTRACT_PORT is NOT listening - the proxy is unreachable (check config and startup logs)"
            else
                warn "Mihomo is running but configured port $_pl is not listening"
            fi
        done
    else
        port_listening "$CONTRACT_PORT"
        if [ "$PL_RC" -eq 0 ]; then
            ok "Listening on contract port $CONTRACT_PORT"
        elif [ "$PL_RC" -eq 2 ]; then
            info "Cannot verify listeners (no netstat/ss and no /proc/net/tcp)"
        else
            warn "No port defined in config and contract port $CONTRACT_PORT not listening - the watchdog will treat the proxy as down (TUN-only config?)"
        fi
    fi

    if [ -n "$EC_PORT" ] && is_num "$EC_PORT"; then
        port_listening "$EC_PORT"
        if [ "$PL_RC" -eq 0 ]; then
            info "external-controller port $EC_PORT is listening"
        else
            info "external-controller port $EC_PORT is configured but not listening (optional listener)"
        fi
    fi
    if [ -n "$DNS_PORT" ]; then
        port_listening "$DNS_PORT"
        if [ "$PL_RC" -eq 0 ]; then
            info "DNS listen port $DNS_PORT is listening"
        else
            info "DNS listen port $DNS_PORT is configured but not listening (optional listener)"
        fi
    fi
fi

# =========================================================
hdr "6a. Mihomo proxy selection (read-only)"
# =========================================================

probe_controller_proxy_state

# =========================================================
hdr "6b. MagiTrickle (optional component, read-only)"
# =========================================================

# Ground truth: magitrickle 0.8.2 Entware package. The daemon
# is magitrickled (NEVER executed by the doctor - running the
# binary without arguments would start a second daemon); the
# config is /opt/var/lib/magitrickle/config.yaml (nested YAML);
# DNS proxy listens on :3553 and forwards to 127.0.0.1:53; the
# web UI sits on :8080; port 53 is remapped via nat-table DNAT
# rules into MT_* chains; ipset tables use the mt_ prefix.
# MagiTrickle logs go to stdout and are lost at daemonization,
# so there is no log file to analyze.

MT_INSTALLED=0
MT_VER=""
if command -v opkg >/dev/null 2>&1; then
    MT_VER=$(opkg list-installed 2>/dev/null | awk '$1 == "magitrickle" { if ($2 == "-" && $3 != "") print $3; else print $2; exit }')
    [ -n "$MT_VER" ] && MT_INSTALLED=1
fi
if [ -f "$MT_BIN" ]; then
    MT_INSTALLED=1
fi

if [ "$MT_INSTALLED" -eq 0 ]; then
    info "MagiTrickle is not installed - nothing to check (optional component; install.sh installs it when present)"
else
    if [ -n "$MT_VER" ]; then
        ok "MagiTrickle package installed (opkg version $MT_VER)"
    else
        warn "magitrickled binary present but the opkg database has no magitrickle package - partial install?"
    fi
    if [ -x "$MT_BIN" ]; then
        ok "MagiTrickle daemon binary is executable ($MT_BIN)"
    elif [ -f "$MT_BIN" ]; then
        warn "MagiTrickle daemon binary is not executable ($MT_BIN)"
    else
        warn "MagiTrickle daemon binary missing ($MT_BIN)"
    fi
    if [ -x "$MT_INIT" ]; then
        ok "MagiTrickle init script present ($MT_INIT)"
    else
        warn "MagiTrickle init script missing or not executable ($MT_INIT)"
    fi

    # Layer 1: process
    MT_PROCS=0
    MT_PID=""
    if command -v pidof >/dev/null 2>&1; then
        set -- $(pidof magitrickled 2>/dev/null)
        MT_PROCS=$#
        [ "$MT_PROCS" -gt 0 ] && MT_PID=$1
    else
        for _p in /proc/[0-9]*/cmdline; do
            _pid=${_p%/cmdline}; _pid=${_pid#/proc/}
            [ "$_pid" = "$$" ] && continue
            _a0=$(tr '\000' '\n' < "$_p" 2>/dev/null | head -n 1)
            [ "$(basename "$_a0" 2>/dev/null)" = "magitrickled" ] || continue
            MT_PROCS=$((MT_PROCS+1))
            [ -z "$MT_PID" ] && MT_PID=$_pid
        done
    fi
    if [ "$MT_PROCS" -gt 0 ]; then
        ok "magitrickled process is running ($MT_PROCS process(es))"
    else
        warn "magitrickled process is not running - MagiTrickle DNS classification is down (if you stopped it yourself, this is expected)"
    fi

    # PID file cross-check
    if [ -f "$MT_PIDFILE" ]; then
        MT_PIDFILE_PID=$(cat "$MT_PIDFILE" 2>/dev/null)
        case "$MT_PIDFILE_PID" in
            ''|*[!0-9]*)
                warn "MagiTrickle PID file is malformed ($MT_PIDFILE)"
                ;;
            *)
                if [ "$MT_PROCS" -gt 0 ] && [ -d "/proc/$MT_PIDFILE_PID" ]; then
                    ok "PID file is consistent (pid $MT_PIDFILE_PID)"
                elif [ "$MT_PROCS" -eq 0 ]; then
                    warn "PID file exists (pid $MT_PIDFILE_PID) but magitrickled is not running - stale"
                else
                    ok "PID file exists (pid $MT_PIDFILE_PID)"
                fi
                ;;
        esac
    else
        info "No MagiTrickle PID file ($MT_PIDFILE)"
    fi

    # Resource fact
    if [ -n "$MT_PID" ] && [ -r "/proc/$MT_PID/status" ]; then
        MT_RSS=$(awk '/^VmRSS:/ {print $2}' "/proc/$MT_PID/status" 2>/dev/null)
        if is_num "$MT_RSS"; then
            info "magitrickled RSS: $((MT_RSS/1024)) MB (resource fact only)"
        fi
    fi

    # Config (nested scalars; package defaults as fallback)
    # BEGIN DOCTOR MT DNS CONFIG v1
    MT_DNS_MODE=""
    MT_DNS_PORT=3553
    MT_NFQ_NUM=3553
    MT_WEB_PORT=8080
    MT_UPSTREAM_ADDR=127.0.0.1
    MT_UPSTREAM_PORT=53
    MT_CHAIN="MT_"
    MT_IPSET_PREFIX="mt_"
    MT_REMAP="false"
    MT_WEB_ENABLED="true"
    MT_LINK=""
    MT_CFG_SRC="package defaults"
    if [ -r "$MT_CFG" ]; then
        MT_CFG_SRC="$MT_CFG"
        _v=$(awk '/^  dnsProxy:/{f=1;next} /^  [^[:space:]#]/{f=0} f&&/^    mode:/{print $2; exit}' "$MT_CFG")
        [ -n "$_v" ] && MT_DNS_MODE=$(printf '%s' "$_v" | tr -d '"\r')
        _v=$(awk '/^  dnsProxy:/{d=1;next} /^  [^[:space:]#]/{d=0} d&&/^    host:/{f=1;next} f&&/^    [^[:space:]#]/{f=0} f&&/^      port:/{print $2; exit}' "$MT_CFG")
        is_num "$_v" && MT_DNS_PORT=$_v
        if [ "$MT_DNS_PORT" = "3553" ]; then
            _v=$(awk '/^  dnsProxy:/{f=1;next} /^  [^[:space:]#]/{f=0} f&&/^    port:/{print $2; exit}' "$MT_CFG")
            is_num "$_v" && MT_DNS_PORT=$_v
        fi
        _v=$(awk '/^    nfqueue:/{f=1;next} /^    [^[:space:]#]/{f=0} f&&/^      queueNum:/{print $2; exit}' "$MT_CFG")
        is_num "$_v" && MT_NFQ_NUM=$_v
        _v=$(awk '/^  httpWeb:/{f=1;next} /^  [^[:space:]#]/{f=0} f&&/^    port:/{print $2; exit}' "$MT_CFG")
        is_num "$_v" && MT_WEB_PORT=$_v
        _v=$(awk '/^  httpWeb:/{f=1;next} /^  [^[:space:]#]/{f=0} f&&/^    enabled:/{print $2; exit}' "$MT_CFG")
        [ -n "$_v" ] && MT_WEB_ENABLED=$_v
        _v=$(awk '/^    upstream:/{f=1;next} /^    [^[:space:]#]/{f=0} f&&/^      address:/{print $2; exit}' "$MT_CFG")
        [ -n "$_v" ] && MT_UPSTREAM_ADDR=$(printf '%s' "$_v" | tr -d '"')
        _v=$(awk '/^    upstream:/{f=1;next} /^    [^[:space:]#]/{f=0} f&&/^      port:/{print $2; exit}' "$MT_CFG")
        is_num "$_v" && MT_UPSTREAM_PORT=$_v
        _v=$(awk '/^      chainPrefix:/{print $2; exit}' "$MT_CFG")
        [ -n "$_v" ] && MT_CHAIN=$(printf '%s' "$_v" | tr -d '"\r')
        _v=$(awk '/^        tablePrefix:/{print $2; exit}' "$MT_CFG")
        [ -n "$_v" ] && MT_IPSET_PREFIX=$(printf '%s' "$_v" | tr -d '"\r')
        _v=$(awk '/^    disableRemap53:/{print $2; exit} /^      disableRemap53:/{print $2; exit}' "$MT_CFG")
        [ -n "$_v" ] && MT_REMAP=$(printf '%s' "$_v" | tr -d '\r')
        # BEGIN DOCTOR MT LINK PARSE v1
        # YAML "- br0" is a sequence item, not a sibling key. Two shapes
        # are handled: block sequences (items may sit at the key indent or
        # deeper) and flow-style inline lists (`link: [br0, br1]`).
        MT_LINK=$(awk '
            function emit(v) {
                sub(/\r$/, "", v)
                gsub(/^[[:space:]]+|[[:space:]]+$/, "", v)
                gsub(/"/, "", v)
                if (v != "") print v
            }
            /^  link:/ {
                l=1
                # flow-style inline list on the key line itself
                _v=$0
                sub(/^  link:[[:space:]]*/, "", _v)
                sub(/#.*$/, "", _v)
                # Comments and CRLF leave whitespace after ]; trim it first.
                sub(/[[:space:]]+$/, "", _v)
                if (_v ~ /^\[/) {
                    sub(/^\[/, "", _v); sub(/\]$/, "", _v)
                    _n=split(_v, _a, ",")
                    for (_i=1; _i<=_n; _i++) emit(_a[_i])
                    l=0
                }
                next
            }
            l && /^[[:space:]]+-[[:space:]]+/ {
                _v=$0
                sub(/^[[:space:]]+-[[:space:]]+/, "", _v)
                sub(/[[:space:]]*#.*$/, "", _v)
                emit(_v)
                next
            }
            # the next 2-space sibling key ends the sequence; deeper lines
            # stay inside it
            l && /^  [^[:space:]#-]/ { l=0 }
        ' "$MT_CFG" | tr '\n' ' ')
        # END DOCTOR MT LINK PARSE v1
    fi
    if [ -z "$MT_DNS_MODE" ]; then
        # 0.9.0 unmarshals a legacy config into DefaultAppConfig: missing mode
        # is auto, missing nfqueue keeps queueNum 3553. 0.8.x has no mode and
        # only the DNS proxy.
        case "$MT_VER" in
            0.9.*|0.1[0-9].*|[1-9].*) MT_DNS_MODE=auto ;;
            *) MT_DNS_MODE=proxy ;;
        esac
    fi
    # END DOCTOR MT DNS CONFIG v1
    info "MT config source: $MT_CFG_SRC"
    info "DNS interception configured: mode $MT_DNS_MODE; proxy port $MT_DNS_PORT -> upstream $MT_UPSTREAM_ADDR:$MT_UPSTREAM_PORT; NFQUEUE $MT_NFQ_NUM"
    info "Web UI: port $MT_WEB_PORT (enabled: $MT_WEB_ENABLED)"
    info "Link interfaces: ${MT_LINK:-<none>}; iptables chain prefix: $MT_CHAIN; ipset prefix: $MT_IPSET_PREFIX; remap53 disabled: $MT_REMAP"
    # BEGIN DOCTOR MT ROUTING SCOPE v1
    # app.link selects DNS-substitution interfaces; it is not a global
    # forwarding switch. Do not reveal user-defined rules or endpoints.
    if [ -r "$MT_CFG" ]; then
        MT_LINK_BR0=no
        MT_LINK_BR1=no
        MT_CLEAN_LINK=$(printf '%s' "$MT_LINK" | tr -d '\r')
        case " $MT_CLEAN_LINK " in *" br0 "*) MT_LINK_BR0=yes ;; esac
        case " $MT_CLEAN_LINK " in *" br1 "*) MT_LINK_BR1=yes ;; esac
        info "MT app.link DNS substitution interfaces: br0=$MT_LINK_BR0, br1=$MT_LINK_BR1 (not a global traffic-routing policy)"

        MT_IPV4_OFF=$(awk '/^    disableIPv4:/ { print $2; exit }' "$MT_CFG" | tr -d '\r')
        MT_IPV6_OFF=$(awk '/^    disableIPv6:/ { print $2; exit }' "$MT_CFG" | tr -d '\r')
        MT_CONFIG_VERSION=$(awk '/^configVersion:/ { print $2; exit }' "$MT_CFG" | tr -d '\r')
        [ -n "$MT_IPV4_OFF" ] || MT_IPV4_OFF=unknown
        [ -n "$MT_IPV6_OFF" ] || MT_IPV6_OFF=unknown
        [ -n "$MT_CONFIG_VERSION" ] || MT_CONFIG_VERSION=unknown
        info "MT routing controls: configVersion=$MT_CONFIG_VERSION, disableIPv4=$MT_IPV4_OFF, disableIPv6=$MT_IPV6_OFF"

        MT_RULE_SUMMARY=$(awk '
            function val(s) {
                sub(/^[^:]*:[[:space:]]*/, "", s)
                sub(/[[:space:]]*#.*/, "", s)
                sub(/^[[:space:]]*/, "", s)
                sub(/[[:space:]]*$/, "", s)
                gsub(/"/, "", s)
                return s
            }
            function close_rule() {
                if (!have_rule) return
                if (enabled == "true" && rule_enabled == "true") {
                    active_rules++
                    if (iface == "mitun0" && (rule_type == "namespace" || rule_type == "domain")) {
                        if (rule == "2ip.io") ip_test = 1
                        if (rule == "speedtest.net") speed_test = 1
                    }
                }
                have_rule = 0
            }
            /^groups:[[:space:]]*$/ { in_groups = 1; next }
            in_groups && /^[[:alpha:]]/ { close_rule(); in_groups = 0 }
            in_groups && /^- id:/ { close_rule(); groups++; enabled = "false"; iface = ""; next }
            in_groups && /^  interface:/ { iface = val($0); next }
            in_groups && /^  enable:/ { enabled = val($0); if (enabled == "true") enabled_groups++; next }
            in_groups && /^  - id:/ { close_rule(); have_rule = 1; rule = ""; rule_type = ""; rule_enabled = "false"; next }
            in_groups && /^    type:/ { rule_type = val($0); next }
            in_groups && /^    rule:/ { rule = val($0); next }
            in_groups && /^    enable:/ { rule_enabled = val($0); next }
            END { close_rule(); printf "%d %d %d %d %d\n", groups, enabled_groups, active_rules, ip_test, speed_test }
        ' "$MT_CFG" 2>/dev/null)
        set -- $MT_RULE_SUMMARY
        if [ "$#" -eq 5 ] && is_num "$1" && is_num "$2" && is_num "$3" && is_num "$4" && is_num "$5"; then
            info "MT route groups: $2 enabled / $1 total; enabled rules in enabled groups: $3 (configured targets, not observed traffic)"
            if [ "$4" -eq 1 ] || [ "$5" -eq 1 ]; then
                info "MT proxy-routed network tests: 2ip.io=$( [ "$4" -eq 1 ] && printf mitun0 || printf 'not detected' ), speedtest.net=$( [ "$5" -eq 1 ] && printf mitun0 || printf 'not detected' ); geo-IP/speedtest results may represent Mihomo rather than the segment default route"
            fi
        else
            info "MT route group inventory unavailable (unsupported config structure or parser error)"
        fi
    else
        info "MT route scope and group inventory unavailable: config is not readable"
    fi
    # END DOCTOR MT ROUTING SCOPE v1

    # BEGIN DOCTOR MT GROUP ANALYSIS v1
    # Group-level semantics beyond aggregate counts (issue #327 SE/279 case):
    # a group can be "enabled" while routing nothing, and a broad catch-all
    # regex can silently proxy unrelated traffic. Rule values, group names
    # and subnets are classified but never printed.
    if [ -r "$MT_CFG" ]; then
        MT_GROUP_ANALYSIS=$(awk '
            function val(s) {
                sub(/^[^:]*:[[:space:]]*/, "", s)
                sub(/[[:space:]]*#.*/, "", s)
                sub(/^[[:space:]]*/, "", s)
                sub(/[[:space:]]*$/, "", s)
                gsub(/"/, "", s)
                return s
            }
            # One alternative counts as a broad TLD catch-all when it
            # reduces to a bare top-level domain after stripping common
            # anchors and wildcard prefixes (e.g. .*\\.com). The literal
            # pattern itself is never reported.
            function broad_alt(t) {
                gsub(/^\^/, "", t)
                gsub(/\$/, "", t)
                gsub(/^\.\*/, "", t)
                gsub(/^\.\+/, "", t)
                gsub(/^\\\./, "", t)
                gsub(/^\*/, "", t)
                gsub(/\$/, "", t)
                return (t ~ /^[a-z][a-z0-9]{1,9}$/)
            }
            function broad_regex(p,   a, n, i, t, prefix, suffix) {
                n = split(p, a, "|")
                for (i = 1; i <= n; i++) {
                    t = a[i]
                    if (broad_alt(t)) return 1
                    # Retained field form: ^[a-zA-Z0-9-]+(\.[a-zA-Z0-9-]+)*\.com$
                    # Match exact arbitrary-label expression plus a bare TLD;
                    # do not flag concrete domain-specific regexes.
                    sub(/^\^/, "", t)
                    sub(/\$/, "", t)
                    prefix = "[a-zA-Z0-9-]+(\\.[a-zA-Z0-9-]+)*\\."
                    if (index(t, prefix) == 1) {
                        suffix = substr(t, length(prefix) + 1)
                        if (suffix ~ /^[a-z][a-z0-9]{1,9}$/) return 1
                    }
                }
                return 0
            }
            function close_rule() {
                if (!have_rule) return
                eff = (enabled == "true" && rule_enabled == "true")
                if (eff) {
                    active_rules++
                    if (rule_type == "subnet") active_subnet++
                    g_eff_rules++
                    if (rule_type == "subnet") g_eff_subnet++
                    if (iface == "mitun0") {
                        if (rule_type == "regex" && broad_regex(rule)) broad_catchall = 1
                    }
                }
                if (tolower(rule) ~ /telegram/) {
                    g_tg_rule_seen = 1
                    if (eff) {
                        g_tg_matched_rules++
                        if (rule_type == "subnet") g_tg_matched_subnet++
                    }
                }
                have_rule = 0
            }
            # A Telegram-labeled group owns its enabled subnet routes even
            # when their CIDR values cannot contain the word "telegram".
            # For unlabeled groups count only explicit Telegram rule matches;
            # do not attribute unrelated subnets to that service.
            function close_group() {
                close_rule()
                if (!have_group) return
                if (g_tg_named || g_tg_rule_seen) {
                    tg_present = 1
                    if (enabled == "true") tg_group_enabled = 1
                    tg_eff_rules += g_tg_named ? g_eff_rules : g_tg_matched_rules
                    tg_eff_subnet += g_tg_named ? g_eff_subnet : g_tg_matched_subnet
                }
                have_group = 0
            }
            /^groups:[[:space:]]*$/ { in_groups = 1; next }
            in_groups && /^[[:alpha:]]/ { close_group(); in_groups = 0 }
            in_groups && /^- id:/ {
                close_group()
                groups++; have_group = 1
                enabled = "false"; iface = ""
                g_tg_named = 0; g_tg_rule_seen = 0
                g_eff_rules = 0; g_eff_subnet = 0
                g_tg_matched_rules = 0; g_tg_matched_subnet = 0
                next
            }
            in_groups && /^  name:/ { if (tolower(val($0)) ~ /telegram/) g_tg_named = 1; next }
            in_groups && /^  interface:/ { iface = val($0); next }
            in_groups && /^  enable:/ { enabled = val($0); if (enabled == "true") enabled_groups++; next }
            in_groups && /^  - id:/ { close_rule(); have_rule = 1; rule = ""; rule_type = ""; rule_enabled = "false"; next }
            in_groups && /^    type:/ { rule_type = val($0); next }
            in_groups && /^    rule:/ { rule = val($0); next }
            in_groups && /^    enable:/ { rule_enabled = val($0); next }
            END { close_group(); printf "%d %d %d %d %d %d %d %d %d\n", groups, enabled_groups, active_rules, active_subnet, broad_catchall, tg_present, tg_group_enabled, tg_eff_rules, tg_eff_subnet }
        ' "$MT_CFG" 2>/dev/null)
        set -- $MT_GROUP_ANALYSIS
        if [ "$#" -eq 9 ] && is_num "$1" && is_num "$2" && is_num "$3" && is_num "$4" && is_num "$5" && is_num "$6" && is_num "$7" && is_num "$8" && is_num "$9"; then
            info "MT group semantics: enabled rules $3 (subnet $4) in enabled groups $2/$1; effective subnet routes populate ipsets, enabled counts alone do not prove routing"
            if [ "$5" -eq 1 ]; then
                warn "MT broad catch-all regex rule present (enabled group routes a bare-TLD pattern to mitun0; pattern withheld): games, APIs and unrelated sites may be proxied unintentionally; treat as intentional-policy INFO if configured on purpose"
            fi
            if [ "$6" -eq 1 ]; then
                info "MT telegram-related rules detected: telegram group enabled=$([ "$7" -eq 1 ] && printf yes || printf no), effective telegram rules=$8 (subnet $9); a disabled group with zero effective subnet routes must not be diagnosed as a universal Telegram failure"
            else
                info "MT telegram-related rules: none detected (observation, not a failure verdict)"
            fi
        else
            info "MT group semantics unavailable (unsupported config structure or parser error)"
        fi
    fi
    # END DOCTOR MT GROUP ANALYSIS v1

    # BEGIN DOCTOR MT NETFILTER EFFECTIVE v1
    # CONFIGURED (config.yaml) vs LOADED (magitrickled running) vs EFFECTIVE
    # (actual iptables/ipset/ip state), issue #327. Strictly read-only:
    # iptables -S listings, ipset name list, ip rule/route listing. A busy
    # xtables lock or an absent tool is reported as UNKNOWN, never silently
    # as zero, and never auto-fixed.
    # BEGIN DOCTOR MT NETFILTER EFFECTIVE v1
    # CONFIGURED (config.yaml) vs OBSERVED (actual iptables/ipset/ip state),
    # issue #327 and KAS1811-02A. Strictly read-only: iptables -S listings,
    # ipset name list, ip rule/route listing. A busy xtables lock or an absent
    # tool is UNKNOWN, never silently zero, and never auto-fixed.
    #
    # configured is only an expectation. NFQUEUE is observed only with the
    # chain definition, an NFQUEUE target in that chain with the configured
    # queue number, and a jump into the chain. A bare/residual MT_DNSQ chain
    # is not effective interception. Rule/listener presence is still not
    # functional DNS routing proof.
    MT_DNS_MODE=${MT_DNS_MODE:-proxy}
    MT_NFQ_NUM=${MT_NFQ_NUM:-3553}
    MT_DNS_OBSERVED=unknown
    MT_DNS_STATE=UNKNOWN
    MT_DNS_LISTENER_RC=2
    MT_EFF_CHAINS=unknown
    MT_EFF_SET_RULES=unknown
    MT_EFF_DNAT53=unknown
    MT_EFF_DNSQ=unknown
    MT_EFF_DNSQ_DEF=unknown
    MT_EFF_DNSQ_TARGET=unknown
    MT_EFF_DNSQ_JUMP=unknown
    MT_EFF_DNS_MODE=unknown
    MT_EFF_IPSETS=unknown
    MT_EFF_FWMARK=unknown
    MT_EFF_MITUN0_ROUTES=unknown
    MT_EFF_READY=0
    _eff_note=""
    if command -v iptables >/dev/null 2>&1; then
        # "VAR=$(cmd) && rc=0 || rc=$?" keeps the capture set -e-safe while
        # preserving the producer's exit status for the honest UNKNOWN path.
        MT_MANGLE_DUMP=$(iptables -t mangle -S 2>/dev/null) && _eff_mangle_rc=0 || _eff_mangle_rc=$?
        MT_NAT_DUMP=$(iptables -t nat -S 2>/dev/null) && _eff_nat_rc=0 || _eff_nat_rc=$?
        if [ "$_eff_mangle_rc" -eq 0 ] && [ "$_eff_nat_rc" -eq 0 ]; then
            MT_EFF_READY=1
            MT_EFF_CHAINS=$(printf '%s\n' "$MT_MANGLE_DUMP" | grep -c "^-N $MT_CHAIN") || MT_EFF_CHAINS=0
            MT_EFF_SET_RULES=$(printf '%s\n' "$MT_MANGLE_DUMP" | grep -c -- "--match-set $MT_IPSET_PREFIX") || MT_EFF_SET_RULES=0
            MT_EFF_DNAT53=$(printf '%s\n' "$MT_NAT_DUMP" | grep "dport 53" | grep -c "DNAT.*:$MT_DNS_PORT\b") || MT_EFF_DNAT53=0
            MT_EFF_DNSQ=$(printf '%s\n' "$MT_MANGLE_DUMP" | grep -Fc -- "${MT_CHAIN}DNSQ") || MT_EFF_DNSQ=0
            MT_EFF_DNSQ_DEF=$(printf '%s\n' "$MT_MANGLE_DUMP" | awk -v chain="${MT_CHAIN}DNSQ" '$1 == "-N" && $2 == chain { n++ } END { print n + 0 }')
            MT_EFF_DNSQ_TARGET=$(printf '%s\n' "$MT_MANGLE_DUMP" | awk -v chain="${MT_CHAIN}DNSQ" -v q="$MT_NFQ_NUM" '
                function boundary(s, p, n,   r) {
                    r = substr(s, p + n, 1)
                    return r == "" || r == " "
                }
                $1 == "-A" && $2 == chain && index($0, "-j NFQUEUE") {
                    p = index($0, "--queue-num " q)
                    if (p && boundary($0, p, length("--queue-num " q))) n++
                    p = index($0, "--queue-num=" q)
                    if (p && boundary($0, p, length("--queue-num=" q))) n++
                }
                END { print n + 0 }')
            MT_EFF_DNSQ_JUMP=$(printf '%s\n' "$MT_MANGLE_DUMP" | awk -v chain="${MT_CHAIN}DNSQ" '
                function boundary(s, p, n,   r) {
                    r = substr(s, p + n, 1)
                    return r == "" || r == " "
                }
                $1 == "-A" && $2 != chain {
                    p = index($0, "-j " chain)
                    if (p && boundary($0, p, 3 + length(chain))) n++
                }
                END { print n + 0 }')
        else
            _eff_note="iptables busy or unreadable (firewall rebuild in progress); re-run Doctor in a few minutes"
        fi
    else
        _eff_note="iptables not available"
    fi
    if command -v ipset >/dev/null 2>&1; then
        MT_IPSET_DUMP=$(ipset -n list 2>/dev/null) && _eff_ipset_rc=0 || _eff_ipset_rc=$?
        if [ "$_eff_ipset_rc" -eq 0 ]; then
            MT_EFF_IPSETS=$(printf '%s\n' "$MT_IPSET_DUMP" | grep -c "^$MT_IPSET_PREFIX") || MT_EFF_IPSETS=0
        fi
    fi
    if command -v ip >/dev/null 2>&1; then
        MT_IPRULE_DUMP=$(ip rule show 2>/dev/null) && _eff_rule_rc=0 || _eff_rule_rc=$?
        if [ "$_eff_rule_rc" -eq 0 ]; then
            MT_EFF_FWMARK=$(printf '%s\n' "$MT_IPRULE_DUMP" | grep -ci "fwmark") || MT_EFF_FWMARK=0
        fi
        MT_IPROUTE_DUMP=$(ip route show table all 2>/dev/null) && _eff_route_rc=0 || _eff_route_rc=$?
        if [ "$_eff_route_rc" -eq 0 ]; then
            MT_EFF_MITUN0_ROUTES=$(printf '%s\n' "$MT_IPROUTE_DUMP" | grep -c "mitun0") || MT_EFF_MITUN0_ROUTES=0
        fi
    fi
    # Listener observation is separate from rules. It is used for proxy mode,
    # especially when disableRemap53=true makes DNAT intentionally absent.
    if command -v port_listening >/dev/null 2>&1; then
        port_listening "$MT_DNS_PORT"; _lt=$PL_RC
        udp_listening "$MT_DNS_PORT"; _lu=$UL_RC
        if [ "$_lt" = "0" ] || [ "$_lu" = "0" ]; then
            MT_DNS_LISTENER_RC=0
        elif [ "$_lt" = "2" ] || [ "$_lu" = "2" ]; then
            MT_DNS_LISTENER_RC=2
        else
            MT_DNS_LISTENER_RC=1
        fi
    fi
    if [ "$MT_EFF_READY" -eq 1 ]; then
        _mt_nfq=0
        [ "$MT_EFF_DNSQ_DEF" != "0" ] && [ "$MT_EFF_DNSQ_TARGET" != "0" ] &&
            [ "$MT_EFF_DNSQ_JUMP" != "0" ] && _mt_nfq=1
        _mt_proxy=0
        [ "$MT_EFF_DNAT53" != "0" ] && _mt_proxy=1
        [ "$MT_DNS_LISTENER_RC" -eq 0 ] && _mt_proxy=1
        if [ "$_mt_nfq" -eq 1 ] && [ "$_mt_proxy" -eq 1 ]; then
            MT_DNS_OBSERVED=ambiguous
        elif [ "$_mt_nfq" -eq 1 ]; then
            MT_DNS_OBSERVED=nfqueue
        elif [ "$_mt_proxy" -eq 1 ]; then
            MT_DNS_OBSERVED=proxy
        elif [ "$MT_DNS_MODE" = "nfqueue" ]; then
            # nfqueue has no proxy listener; missing NFQUEUE evidence is
            # CONFIGURED_ONLY, not an unknown proxy listener.
            MT_DNS_OBSERVED=none
        elif [ "$MT_DNS_LISTENER_RC" -eq 2 ]; then
            MT_DNS_OBSERVED=unknown
        else
            MT_DNS_OBSERVED=none
        fi
    fi
    case "$MT_DNS_OBSERVED" in
        ambiguous) MT_DNS_STATE=AMBIGUOUS ;;
        unknown) MT_DNS_STATE=UNKNOWN ;;
        *)
            case "$MT_DNS_MODE" in
                nfqueue|proxy)
                    if [ "$MT_DNS_OBSERVED" = "$MT_DNS_MODE" ]; then
                        MT_DNS_STATE=CONFIRMED
                    elif [ "$MT_DNS_OBSERVED" = "none" ]; then
                        MT_DNS_STATE=CONFIGURED_ONLY
                    else
                        MT_DNS_STATE=MISMATCH
                    fi ;;
                auto)
                    case "$MT_DNS_OBSERVED" in
                        nfqueue|proxy) MT_DNS_STATE="OBSERVED_$MT_DNS_OBSERVED" ;;
                        none) MT_DNS_STATE=NONE ;;
                        *) MT_DNS_STATE=UNKNOWN ;;
                    esac ;;
                *) MT_DNS_STATE=UNKNOWN ;;
            esac ;;
    esac
    MT_EFF_DNS_MODE=$MT_DNS_OBSERVED
    info "MT DNS interception (observed): configured=$MT_DNS_MODE observed=$MT_DNS_OBSERVED state=$MT_DNS_STATE; proxy listener rc=$MT_DNS_LISTENER_RC"
    info "MT effective netfilter (observed): mangle ${MT_CHAIN}chains=$MT_EFF_CHAINS, ipset-match rules=$MT_EFF_SET_RULES, nat dport53-DNAT:$MT_DNS_PORT=$MT_EFF_DNAT53, ${MT_CHAIN}DNSQ-def=$MT_EFF_DNSQ_DEF, ${MT_CHAIN}DNSQ-nfqueue=$MT_EFF_DNSQ_TARGET, ${MT_CHAIN}DNSQ-jump=$MT_EFF_DNSQ_JUMP, ipsets=$MT_EFF_IPSETS, fwmark rules=$MT_EFF_FWMARK, mitun0 routes=$MT_EFF_MITUN0_ROUTES"
    [ -n "$_eff_note" ] && info "MT effective netfilter limited: $_eff_note"
    if [ "$MT_EFF_READY" -eq 1 ]; then
        if [ "$MT_PROCS" -gt 0 ] && [ "$MT_EFF_CHAINS" = "0" ]; then
            warn "magitrickled is running but no effective MT_* mangle chains exist: rules were not applied, failed, or were overwritten; DNS endpoint scope alone does not prove routing (issue #327)"
        fi
        if [ "$MT_PROCS" -eq 0 ] && [ "$MT_EFF_CHAINS" != "0" ] && [ "$MT_EFF_CHAINS" != "unknown" ]; then
            warn "residual MT_* mangle chains while magitrickled is not running: stale netfilter state may still reroute traffic after OPKG-off or daemon stop; review manually, Doctor does not modify rules"
        fi
        if [ "$MT_REMAP" = "true" ] && [ "$MT_EFF_DNAT53" != "0" ] && [ "$MT_EFF_DNAT53" != "unknown" ]; then
            warn "configured disableRemap53=true but effective DNAT to port $MT_DNS_PORT exists: CONFIGURED/EFFECTIVE mismatch for DNS interception"
        fi
        case "$MT_DNS_STATE" in
            CONFIRMED)
                if [ "$MT_DNS_MODE" = "proxy" ] && [ "$MT_REMAP" = "true" ]; then
                    info "configured DNS mode proxy with disableRemap53=true: DNAT is intentionally off; the observed proxy listener is the expected mechanism (not functional proof)"
                fi ;;
            AMBIGUOUS)
                warn "DNS interception is ambiguous: both complete ${MT_CHAIN}DNSQ NFQUEUE evidence and proxy listener/DNAT evidence are present; a stale or mixed rule set may be active" ;;
            MISMATCH)
                warn "DNS mode mismatch: configured $MT_DNS_MODE but observed $MT_DNS_OBSERVED; neither state proves functional DNS routing" ;;
            CONFIGURED_ONLY)
                case "$MT_DNS_MODE" in
                    nfqueue)
                        warn "configured DNS mode nfqueue but no complete observed ${MT_CHAIN}DNSQ chain with NFQUEUE queue $MT_NFQ_NUM and a jump; a bare or residual chain is not effective interception" ;;
                    proxy)
                        if [ "$MT_REMAP" = "true" ]; then
                            info "configured DNS mode proxy with disableRemap53=true: DNAT is intentionally off; the proxy listener is checked separately"
                        else
                            warn "DNS interception configured but no effective DNAT to port $MT_DNS_PORT: clients may be bypassing MagiTrickle DNS despite a running daemon"
                        fi ;;
                esac ;;
            OBSERVED_nfqueue)
                info "configured DNS mode auto; observed complete ${MT_CHAIN}DNSQ NFQUEUE rule set (queue $MT_NFQ_NUM); rule presence is not functional proof" ;;
            OBSERVED_proxy)
                info "configured DNS mode auto; observed proxy listener/DNAT evidence; presence is not functional proof" ;;
            NONE)
                if [ "$MT_REMAP" = "true" ]; then
                    info "configured DNS mode auto with disableRemap53=true: DNAT is intentionally off; proxy listener is checked separately"
                else
                    warn "configured DNS mode auto but neither a complete ${MT_CHAIN}DNSQ NFQUEUE rule set nor a DNS listener/DNAT was observed"
                fi ;;
            UNKNOWN)
                info "DNS interception mode is UNKNOWN: effective state cannot be confirmed from the available read-only evidence"
                if [ "$MT_DNS_MODE" = "proxy" ] && [ "$MT_REMAP" != "true" ] &&
                   [ "$MT_EFF_DNAT53" = "0" ]; then
                    warn "DNS interception configured but no effective DNAT to port $MT_DNS_PORT: clients may be bypassing MagiTrickle DNS despite a running daemon"
                fi ;;
        esac
    fi
    # END DOCTOR MT NETFILTER EFFECTIVE v1

        # Layer 2: listeners (proxy mode only; nfqueue has no listener)
        _dns_listening=0
        if [ "$MT_PROCS" -eq 0 ]; then
            info "magitrickled is not running - listener, function and netfilter checks are informational only"
        elif [ "$MT_DNS_OBSERVED" = "nfqueue" ]; then
            info "DNS interception uses observed NFQUEUE evidence (${MT_CHAIN}DNSQ, queue $MT_NFQ_NUM); the DNS proxy listener on :$MT_DNS_PORT is not expected in this mode; rule presence is not functional DNS routing proof"
        elif [ "$MT_DNS_OBSERVED" = "proxy" ] || [ "$MT_DNS_MODE" = "proxy" ]; then
            if [ "$MT_DNS_LISTENER_RC" -eq 0 ]; then
                ok "DNS proxy port $MT_DNS_PORT is listening"
                _dns_listening=1
            elif [ "$MT_DNS_LISTENER_RC" -eq 2 ]; then
                info "Cannot verify the DNS listener (no netstat/ss and no /proc/net)"
            else
                if [ "$MT_REMAP" = "true" ]; then
                    warn "magitrickled is running but DNS proxy port $MT_DNS_PORT is not listening; disableRemap53=true makes this listener the expected DNS interception path (DNAT is intentionally off)"
                else
                    warn "magitrickled is running but DNS proxy port $MT_DNS_PORT is not listening"
                fi
            fi

            # Layer 3: function (a real DNS query through the proxy);
            # skipped when the listener is down - a failing query on a
            # closed port would blame the wrong component
            if [ "$_dns_listening" -ne 1 ]; then
                info "Functional DNS check skipped: DNS port $MT_DNS_PORT is not listening"
            elif command -v dig >/dev/null 2>&1; then
                run_with_timeout 6 dig +time=2 +tries=1 +short @127.0.0.1 -p "$MT_DNS_PORT" example.com
                if [ "$RUN_RC" -eq 0 ] && [ -n "$RUN_OUT" ]; then
                    ok "Functional DNS query via 127.0.0.1:$MT_DNS_PORT works"
                else
                    fail "Functional DNS query via 127.0.0.1:$MT_DNS_PORT failed (process and listener are up, but no answer)"
                    port_listening 53
                    udp_listening 53
                    if [ "$PL_RC" -ne 0 ] && [ "$UL_RC" -ne 0 ]; then
                        info "MT upstream $MT_UPSTREAM_ADDR:53 is not listening - MagiTrickle has nowhere to forward queries; the failure is upstream-side, not the MagiTrickle process itself"
                    fi
                fi
            else
                info "Functional DNS check skipped: no dig available (busybox nslookup cannot target custom ports)"
            fi
        elif [ "$MT_DNS_OBSERVED" = "ambiguous" ]; then
            info "DNS interception is ambiguous; listener and functional checks are informational only"
        else
            info "Effective DNS interception mode is unknown or not observed; listener and functional DNS checks skipped"
        fi

        # netfilter facts (read-only; presence checks only, not functional proof)
        if [ "$MT_DNS_OBSERVED" = "nfqueue" ]; then
            info "NFQUEUE mode observed: port-53 DNAT is not expected; ${MT_CHAIN}DNSQ rules are the configured mechanism (presence is not functional proof)"
        elif [ "$MT_REMAP" = "true" ]; then
            info "disableRemap53=true - port 53 DNAT is intentionally off; the proxy listener is the expected mechanism"
        elif [ "$MT_EFF_DNAT53" != "0" ] && [ "$MT_EFF_DNAT53" != "unknown" ]; then
            info "Port 53 remap rules found in nat (DNAT -> :$MT_DNS_PORT): $MT_EFF_DNAT53 (presence is not functional proof)"
        elif [ "$MT_DNS_MODE" = "proxy" ] || [ "$MT_DNS_OBSERVED" = "proxy" ]; then
            warn "No port-53 remap rules found in nat - DNS interception is inactive (clients bypass MagiTrickle)"
        else
            info "No port-53 DNAT observed; DNS interception mechanism is not confirmed"
        fi
        if command -v ipset >/dev/null 2>&1; then
            MT_IPSET_N=$(ipset list -name 2>/dev/null | grep -c "^$MT_IPSET_PREFIX") || MT_IPSET_N=0
            info "ipset tables with prefix $MT_IPSET_PREFIX: $MT_IPSET_N"
        else
            info "ipset not available - ipset tables not checked"
        fi

    # Web UI / API liveness (HTTP code only, body is discarded)
    if [ "$MT_WEB_ENABLED" != "false" ] && [ "$MT_PROCS" -gt 0 ]; then
        port_listening "$MT_WEB_PORT"
        if [ "$PL_RC" -eq 0 ]; then
            MT_HTTP=""
            if command -v curl >/dev/null 2>&1; then
                MT_HTTP=$(curl -s -o /dev/null -w '%{http_code}' --connect-timeout 3 --max-time 5 "http://127.0.0.1:$MT_WEB_PORT/auth" 2>/dev/null) || MT_HTTP=""
            elif command -v wget >/dev/null 2>&1; then
                wget -q -T 5 -O /dev/null "http://127.0.0.1:$MT_WEB_PORT/auth" 2>/dev/null && MT_HTTP="200"
            fi
            case "$MT_HTTP" in
                ''|*[!0-9]*) info "Web API HTTP probe unavailable (no client or empty reply)" ;;
                200|401)     ok "Web API answers (HTTP $MT_HTTP; 401 is expected with auth enabled)" ;;
                *)           info "Web API answered HTTP $MT_HTTP" ;;
            esac
        else
            info "Web UI port $MT_WEB_PORT is not listening (web UI disabled or bound elsewhere)"
        fi
    fi

    # Relation to Mihomo - facts only; no causal claims are made
    info "Relation to Mihomo (facts only): mihomo processes: $MIHOMO_PROCS; mihomo version: ${BIN_VER:-unknown}; MT upstream: $MT_UPSTREAM_ADDR:$MT_UPSTREAM_PORT (Keenetic DNS)"
    MT_TUN_STACK=$(awk '/^tun:/{t=1;next} /^[^[:space:]#]/{t=0} t&&/^[[:space:]]*stack:/{print $2; exit}' "$CONFIG" 2>/dev/null)
    if [ -n "$MT_TUN_STACK" ]; then
        info "Mihomo tun.stack: $MT_TUN_STACK"
    fi
    if [ -d "/sys/class/net/mitun0" ]; then
        info "mitun0 interface is present"
    else
        info "mitun0 interface is not present"
    fi
    info "No causal link between Mihomo state (incl. TUN stack) and MagiTrickle state is claimed by this report."

    # Logs: MagiTrickle writes zerolog output to stdout, which is
    # lost at daemonization - there is no log file by default.
    MT_LOG_FOUND=0
    for _lf in "$OPT_ROOT/var/log/magitrickled.log" "$OPT_ROOT/var/log/magitrickle.log"; do
        if [ -f "$_lf" ]; then
            MT_LOG_FOUND=1
            MT_LOG_LINES=$(wc -l < "$_lf" 2>/dev/null)
            MT_LOG_ERRS=$(grep -ciE 'error|fatal' "$_lf" 2>/dev/null) || true
            is_num "$MT_LOG_LINES" || MT_LOG_LINES=0
            is_num "$MT_LOG_ERRS" || MT_LOG_ERRS=0
            info "MT log file: $_lf ($MT_LOG_LINES lines, $MT_LOG_ERRS error/fatal-class lines) - contents are never printed"
        fi
    done
    if [ "$MT_LOG_FOUND" -eq 0 ]; then
        info "MagiTrickle logs are not persisted to a file (zerolog writes to stdout, lost at daemonization) - nothing to analyze"
    fi
fi

# BEGIN DOCTOR NATIVE OPKG TUN v1
# KeeneticOS 5.0+ can represent opkg-created TUN interfaces as OpkgTunN.
# Independent of optional MagiTrickle; only read Mihomo config and sysfs.
# Preserve honest UNVERIFIED status for NDM attach and traffic counters.
_sys_net="${KAS_SYS_NET:-/sys/class/net}"
_nt_devs=""
if [ -d "$_sys_net" ]; then
    _nt_devs=$(ls "$_sys_net" 2>/dev/null | grep -E "^opkgtun[0-9]+$" | head -n 4 | tr "\n" " ")
fi
_nt_cfg_devs=""
if [ -r "$CONFIG" ]; then
    _nt_cfg_devs=$(awk '
        /^[[:space:]]*device:[[:space:]]*/ {
            v=$0
            sub(/^[[:space:]]*device:[[:space:]]*/, "", v)
            sub(/[[:space:]]*#.*$/, "", v)
            gsub(/"/, "", v)
            gsub(sprintf("%c",39), "", v)
            sub(/^[[:space:]]+/, "", v)
            sub(/[[:space:]]+$/, "", v)
            if (v ~ /^opkgtun[0-9]+$/) print v
        }
    ' "$CONFIG" 2>/dev/null | sort -u | head -n 4)
fi
_nt_present=""
_nt_missing=""
if [ -n "$_nt_cfg_devs" ]; then
    for _nt_config in $_nt_cfg_devs; do
        if [ -d "$_sys_net/$_nt_config" ]; then
            _nt_present="$_nt_present $_nt_config"
        else
            _nt_missing="$_nt_missing $_nt_config"
        fi
    done
    if [ -n "$_nt_missing" ]; then
        if [ -n "$_nt_devs" ]; then
            info "Mihomo config references opkg-native TUN device(s) but configured device(s) absent (${_nt_missing# }); other observed opkgtunN (${_nt_devs% }) may be unrelated; native topology is NOT confirmed (NDM attach/boot order UNVERIFIED)"
        else
            info "Mihomo config references an opkg-native TUN device but no opkgtunN Linux device is present at check time (boot order or service state; NDM reportedly does not attach to an existing device - field observation, UNVERIFIED)"
        fi
    else
        info "Mihomo config references an opkg-native TUN device and it is present (${_nt_present# }): native topology observed; NDM counters for app-created devices are field-reported inconsistent (UNVERIFIED) and this topology is not KAS-supported yet"
    fi
elif [ -n "$_nt_devs" ]; then
    info "opkg-native TUN device(s) present (${_nt_devs% }) while the Mihomo config does not reference them: foreign or unrelated opkg tun; the KAS standard device remains mitun0"
fi
# END DOCTOR NATIVE OPKG TUN v1

# =========================================================
hdr "7. Keenetic proxy bridge (ProxyN)"
# =========================================================

if ! command -v ndmc >/dev/null 2>&1; then
    info "ndmc not available - Proxy bridge checks skipped (not a Keenetic shell?)"
else
    # One validated running-config snapshot for every decision below
    # (same semantics as install.sh: UNKNOWN is never treated as
    # NOT_FOUND, and nothing is ever modified here).
    _rc_att=0
    RC_DUMP=""
    while [ "$_rc_att" -lt 2 ]; do
        RC_DUMP=$(ndmc -c "show running-config" 2>/dev/null | tr -d '\r')
        if printf '%s\n' "$RC_DUMP" | grep -q '^interface '; then
            break
        fi
        _rc_att=$((_rc_att+1))
        [ "$_rc_att" -lt 2 ] && sleep 2
    done

    if ! printf '%s\n' "$RC_DUMP" | grep -q '^interface '; then
        warn "Cannot read/validate running-config - proxy state UNKNOWN, nothing is assumed (transient ndmc problem?)"
    else
        PROJECT_PROXY=""
        LEGACY_PROXIES=""
        FOREIGN_PROXIES=""
        _n=0
        while [ "$_n" -lt "$MAX_PROXY_PROBE" ]; do
            if printf '%s\n' "$RC_DUMP" | grep -qx "interface Proxy$_n"; then
                proxy_profile_class "Proxy$_n" "$_n"
                case "$PROXY_PROFILE" in
                    canonical)
                        if [ -z "$PROJECT_PROXY" ]; then
                            PROJECT_PROXY="Proxy$_n"
                            ok "Project proxy Proxy$_n: canonical \"mihomo t2s$_n\", SOCKS5 UDP -> 127.0.0.1:$CONTRACT_PORT"
                        else
                            info "Second canonical project proxy Proxy$_n present (install.sh prefers the lowest-numbered canonical interface)"
                        fi
                        ;;
                    legacy)
                        LEGACY_PROXIES="$LEGACY_PROXIES Proxy$_n"
                        ;;
                    *)
                        FOREIGN_PROXIES="$FOREIGN_PROXIES Proxy$_n"
                        ;;
                esac
            fi
            _n=$((_n+1))
        done

        if [ -z "$PROJECT_PROXY" ] && [ -n "$LEGACY_PROXIES" ]; then
            PROJECT_PROXY=$(printf '%s\n' "$LEGACY_PROXIES" | awk '{print $1}')
            ok "Project proxy ${PROJECT_PROXY}: legacy-compatible SOCKS5 UDP -> 127.0.0.1:$CONTRACT_PORT"
            info "Legacy Proxy naming detected; existing description is preserved and rename to mihomo t2s${PROJECT_PROXY#Proxy} is not required"
        elif [ -n "$PROJECT_PROXY" ] && [ -n "$LEGACY_PROXIES" ]; then
            info "Legacy-compatible Proxy interface(s) also present:$LEGACY_PROXIES - naming difference is informational; install.sh prefers the canonical project proxy"
        fi

        if [ -z "$PROJECT_PROXY" ]; then
            if [ -n "$FOREIGN_PROXIES" ]; then
                info "No compatible Mihomo ProxyN found; existing Proxy interface(s):$FOREIGN_PROXIES are left untouched"
            else
                fail "No Proxy interfaces found at all - Keenetic has no bridge into Mihomo (install.sh creates Proxy0 / first free ProxyN)"
            fi
        elif [ -n "$FOREIGN_PROXIES" ]; then
            info "Foreign Proxy interface(s) present:$FOREIGN_PROXIES - not used as the Mihomo bridge, reported only"
        fi

        # BEGIN DOCTOR INTERFACE IPV6 AUDIT v1
        # KeeneticOS 5.0+ has a per-LAN-segment "Enable IPv6" control.
        # BridgeN IPv6 and the upstream ProxyN IPv6 are distinct; neither
        # a disabled LAN IPv6 nor a pending ProxyN IPv6 proves tunnel failure.
        # Read-only state only; never toggle IPv6, routes or policies.
        if [ -n "$PROJECT_PROXY" ]; then
            if doc_read_interface_layers "$PROJECT_PROXY"; then
                case "$DOC_IPV4_LAYER" in
                    running)
                        info "Project proxy $PROJECT_PROXY: IPv4 runtime=running"
                        ;;
                    disabled)
                        warn "Project proxy $PROJECT_PROXY: IPv4 runtime=disabled despite internet-capable ProxyN; inspect Keenetic interface/logs and routing (SOCKS port alone does not prove ProxyN routing)"
                        ;;
                    *)
                        info "Project proxy $PROJECT_PROXY: IPv4 runtime=$DOC_IPV4_LAYER (not a proven down state)"
                        ;;
                esac
                info "Project proxy $PROJECT_PROXY: IPv6 runtime=$DOC_IPV6_LAYER (independent of LAN segment IPv6)"
            else
                info "Project proxy $PROJECT_PROXY: IPv4/IPv6 runtime=unknown (show interface unavailable)"
            fi
        fi

        # Configured LAN bridges only, bounded to 8. Description, IPs,
        # endpoints and full ndmc output are never included in reports.
        _doc_bridges=$(printf '%s\n' "$RC_DUMP" | awk '$1 == "interface" && $2 ~ /^Bridge[0-9]+$/ {print $2}' | head -n 8)
        for _doc_bridge in $_doc_bridges; do
            if doc_read_interface_layers "$_doc_bridge"; then
                case "$DOC_IPV6_LAYER" in
                    running|disabled|pending)
                        info "LAN segment $_doc_bridge: IPv6 runtime=$DOC_IPV6_LAYER (per-segment setting; disabled is allowed)"
                        ;;
                    *)
                        info "LAN segment $_doc_bridge: IPv6 runtime=unknown"
                        ;;
                esac
            else
                info "LAN segment $_doc_bridge: IPv6 runtime=unknown (show interface unavailable)"
            fi
        done
        # END DOCTOR INTERFACE IPV6 AUDIT v1

        # bypass_wa is a user-owned failover policy. Its health contract is
        # intentionally weaker than the installer-owned ProxyN contract:
        # the policy must exist and contain at least one permitted interface.
        # Permit order and the selected interface(s) are user routing choices,
        # so the doctor must not require the project ProxyN to be first,
        # present, or exclusive.
        _pol_state=$(printf '%s\n' "$RC_DUMP" | awk '
            /^ip policy / {pdesc=0; ppermit=0; inblk=1; next}
            inblk && /^ *description bypass_wa *$/ {pdesc=1}
            inblk && /^ *permit global [A-Za-z0-9_-]+ *$/ {ppermit=1}
            /^!/ {if (inblk && pdesc) {if (ppermit) st="nonempty"; else st="empty"} inblk=0}
            END {if (inblk && pdesc) {if (ppermit) st="nonempty"; else st="empty"}; print st""}
        ')
        case "$_pol_state" in
            nonempty) ok "bypass_wa policy exists and has permitted interface(s); permit order is user-defined" ;;
            empty)    warn "bypass_wa policy exists but has no interface permit - failover policy has no exit route" ;;
            *)        warn "bypass_wa policy not found - expected failover policy is absent" ;;
        esac

        if printf '%s\n' "$RC_DUMP" | grep -q "intercept enable"; then
            DNS_INTERCEPT_RUNTIME=ok
            ok "DNS transit interception enabled (dns-proxy intercept enable)"
        else
            DNS_INTERCEPT_RUNTIME=missing
            if [ "$DOC_DNS_FILTER_COMPONENT" != "missing" ]; then
                warn "DNS transit interception not found - the supported project DNS-transit contract is not satisfied; classic port-53 handling differs from the installer-managed path (install.sh enables dns-proxy intercept)"
            fi
        fi
    fi
fi

case "$DOC_DNS_FILTER_COMPONENT:$DNS_INTERCEPT_RUNTIME" in
    missing:ok)
        warn "Supported-profile component missing: dns-filter; runtime DNS interception is currently active on this legacy installation"
        ;;
    missing:missing)
        fail "Supported-profile component missing and runtime DNS interception is not active: dns-filter"
        ;;
    missing:unknown)
        warn "Supported-profile component missing: dns-filter; runtime DNS-interception capability is unverified because running-config could not be validated"
        ;;
esac

# Runtime proof for the project VoIP bypass path. A policy/chain name alone is
# not sufficient: field A/B/C testing on KN-1010 / KeeneticOS 5.1.6 showed
# that removing opkg-kmod-netfilter after reboot leaves PREROUTING attached to
# an empty _CUST_BYPASS_WA_ chain because xt_multiport is unavailable.
_BYPASS_HOOK="$OPT_ROOT/etc/ndm/netfilter.d/020-bypass_wa.sh"
_bypass_component_hint=""
[ "$DOC_NETFILTER_COMPONENT" = "missing" ] && _bypass_component_hint="; show version does not report opkg-kmod-netfilter"
if [ ! -f "$_BYPASS_HOOK" ]; then
    fail "bypass_wa hook missing ($_BYPASS_HOOK)"
elif [ ! -x "$_BYPASS_HOOK" ]; then
    fail "bypass_wa hook is not executable ($_BYPASS_HOOK)"
else
    ok "bypass_wa hook present and executable"
fi

# BEGIN DOCTOR BYPASS NETFILTER PROBE v1
if ! command -v iptables >/dev/null 2>&1; then
    BYPASS_NETFILTER_RUNTIME=failed
    fail "bypass_wa Netfilter verification unavailable: iptables not found$_bypass_component_hint"
else
    _bypass_ports="1400,3478,3482"
    # Read-only pair probe (PR #312 review): PREROUTING and the chain are
    # read together as one bounded attempt, so a transient failure of one
    # read cannot fail the whole section after the other read recovered.
    # For the chain, "No chain/target/match" is a definitive answer and is
    # not retried; a busy xtables lock or an unknown read error may clear
    # within seconds, hence a small bounded read-only retry for both reads.
    # The chain is never created or modified here.
    _bypass_attempt=1
    _bypass_max_attempts=3
    while :; do
        _bypass_chain=$(iptables -t mangle -S _CUST_BYPASS_WA_ 2>&1)
        _bypass_chain_rc=$?
        _bypass_pre=$(iptables -t mangle -S PREROUTING 2>&1)
        _bypass_pre_rc=$?
        if [ "$_bypass_chain_rc" -eq 0 ] && [ "$_bypass_pre_rc" -eq 0 ]; then
            break
        fi
        case "$_bypass_chain" in
            *"No chain/target/match"*|*"no chain/target/match"*|*"Chain does not exist"*|*"chain does not exist"*)
                break
                ;;
        esac
        [ "$_bypass_attempt" -lt "$_bypass_max_attempts" ] || break
        sleep 2
        _bypass_attempt=$((_bypass_attempt + 1))
    done

    if [ "$_bypass_chain_rc" -ne 0 ]; then
        BYPASS_NETFILTER_RUNTIME=failed
        case "$_bypass_chain" in
            *"No chain/target/match"*|*"no chain/target/match"*|*"Chain does not exist"*|*"chain does not exist"*)
                fail "bypass_wa Netfilter chain absent: _CUST_BYPASS_WA_ (hook has not applied yet; if KAS was just installed, wait about 10 minutes and re-run Doctor, or rebuild the firewall once; a single reboot also rebuilds it)$_bypass_component_hint"
                ;;
            *"Resource temporarily unavailable"*|*"Resource busy"*|*"xtables.lock"*)
                fail "bypass_wa Netfilter chain unreadable: iptables busy (firewall rebuild in progress); re-run Doctor in a few minutes$_bypass_component_hint"
                ;;
            *)
                fail "bypass_wa Netfilter chain cannot be inspected: $_bypass_chain$_bypass_component_hint"
                ;;
        esac
    else
        _bypass_missing=""
        if [ "$_bypass_pre_rc" -ne 0 ]; then
            # The pair probe ended with PREROUTING still unreadable: report
            # the read failure itself, not a missing link.
            case "$_bypass_pre" in
                *"Resource temporarily unavailable"*|*"Resource busy"*|*"xtables.lock"*)
                    _bypass_missing="$_bypass_missing PREROUTING unreadable (iptables busy; firewall rebuild in progress)"
                    ;;
                *)
                    _bypass_missing="$_bypass_missing PREROUTING unreadable (read error)"
                    ;;
            esac
        elif ! printf '%s\n' "$_bypass_pre" | grep -Fq -- "-j _CUST_BYPASS_WA_"; then
            _bypass_missing="$_bypass_missing PREROUTING-link"
        fi
        if ! printf '%s\n' "$_bypass_chain" | grep -F -- "-p udp -m multiport --dports $_bypass_ports -j MARK " >/dev/null 2>&1; then
            _bypass_missing="$_bypass_missing multiport-MARK"
        fi
        if ! printf '%s\n' "$_bypass_chain" | grep -F -- "-p udp -m multiport --dports $_bypass_ports -j CONNMARK " >/dev/null 2>&1; then
            _bypass_missing="$_bypass_missing multiport-CONNMARK"
        fi
        if ! printf '%s\n' "$_bypass_chain" | grep -Fq -- "-p udp -m multiport --dports $_bypass_ports -j RETURN"; then
            _bypass_missing="$_bypass_missing multiport-RETURN"
        fi

        if [ -z "$_bypass_missing" ]; then
            BYPASS_NETFILTER_RUNTIME=ok
            ok "bypass_wa Netfilter rules present (PREROUTING + UDP multiport MARK/CONNMARK/RETURN)"
        else
            BYPASS_NETFILTER_RUNTIME=failed
            fail "bypass_wa Netfilter rules incomplete: missing$_bypass_missing$_bypass_component_hint"
        fi
    fi
fi
# END DOCTOR BYPASS NETFILTER PROBE v1

case "$DOC_NETFILTER_COMPONENT:$BYPASS_NETFILTER_RUNTIME" in
    missing:ok)
        warn "Supported-profile component missing: opkg-kmod-netfilter; runtime bypass_wa Netfilter capability is currently verified on this legacy installation"
        ;;
    missing:unknown)
        warn "Supported-profile component missing: opkg-kmod-netfilter; runtime bypass_wa Netfilter capability is unverified"
        ;;
esac

# =========================================================
hdr "8. Watchdog"
# =========================================================

WD_CANON=0
if [ -f "$WATCHDOG_BIN" ] && grep -q "MIHOMO WATCHDOG SCRIPT" "$WATCHDOG_BIN" 2>/dev/null; then
    WD_CANON=1
    if [ -x "$WATCHDOG_BIN" ]; then
        ok "Canonical watchdog present ($WATCHDOG_BIN)"
    else
        warn "Canonical watchdog present but not executable ($WATCHDOG_BIN)"
    fi
fi

if [ -f "$WATCHDOG_CRON" ]; then
    if grep -q "^exec $WATCHDOG_BIN" "$WATCHDOG_CRON" 2>/dev/null; then
        ok "Cron wrapper points at the canonical watchdog ($WATCHDOG_CRON)"
    elif grep -q "MIHOMO WATCHDOG SCRIPT" "$WATCHDOG_CRON" 2>/dev/null; then
        info "Legacy watchdog layout (full script in cron.5mins) is functional; update-watchdog.sh can migrate it to the canonical layout, but layout alone is not a health warning"
    else
        warn "Unknown file at $WATCHDOG_CRON - not a project wrapper"
    fi
else
    if [ "$WD_CANON" -eq 1 ]; then
        warn "Canonical watchdog present but the cron wrapper is missing ($WATCHDOG_CRON) - nothing schedules it"
    else
        warn "Watchdog not installed (neither $WATCHDOG_BIN nor a legacy cron layout found) - self-healing absent; install.sh installs it"
    fi
fi

if grep -q "cron.5mins" "$CRONTAB_FILE" 2>/dev/null || grep -q "mihomo_watchdog" "$CRONTAB_FILE" 2>/dev/null; then
    ok "Watchdog scheduled in $CRONTAB_FILE"
else
    warn "Watchdog not scheduled in $CRONTAB_FILE (no cron.5mins/mihomo_watchdog entry)"
fi

# Historical updater generations stored the legacy full-script backup inside
# cron.5mins. If it retained its executable bit, BusyBox/run-parts can execute
# it as a second watchdog beside the canonical wrapper.
if [ -e "$WATCHDOG_LEGACY_BAK_OLD" ]; then
    if [ -x "$WATCHDOG_LEGACY_BAK_OLD" ]; then
        warn "Executable legacy watchdog backup remains inside cron.5mins ($WATCHDOG_LEGACY_BAK_OLD) - it may run as a second watchdog; run update-watchdog.sh to move/de-exec it"
    else
        info "Legacy watchdog backup remains inside cron.5mins but is non-executable ($WATCHDOG_LEGACY_BAK_OLD)"
    fi
fi

# Watchdog log content is analyzed in section 8b only: raw log
# lines are never printed anywhere in this doctor.
if [ -f /tmp/mihomo_watchdog.restart ]; then
    info "Restart state file present - the watchdog has restarted Mihomo at least once (last epoch: $(cat /tmp/mihomo_watchdog.restart 2>/dev/null))"
fi

# =========================================================
hdr "8b. Watchdog history (read-only log analysis)"
# =========================================================
# Ground truth from mihomo-watchdog.sh: every log line is
#   "%Y-%m-%d %H:%M:%S <message>" appended to the log. Healthy checks run
# every 5 minutes but the routine success heartbeat is intentionally
# throttled to at most once every 20 minutes:
#   "[OK] All good | WAN=primary (<target>)"
#   "[OK] All good | WAN=whitelist (<target>)"
# Problems/restarts are always logged immediately. A problem resets the
# heartbeat throttle so the next healthy run is recorded at once, preserving
# the recovery marker. Older logs may also contain "[WAN] Connectivity OK"
# and "[WAN] Primary targets unavailable..." lines; they remain parseable.
# [RESTART] is written BEFORE the restart; recovery is confirmed by a later
# "[OK] All good..." entry. Since 2026-09 the watchdog also writes
# "[RESTART-OK]"/"[RESTART-FAIL]" and a fresh-log "[INIT]" marker.
# Analysis prints categories, counts and timestamps only - never
# raw log lines.

WD_STAB="OK"
WD_STAB_WHY=""
if [ ! -e "$WATCHDOG_LOG" ]; then
    if [ "$WD_CANON" -eq 1 ] || [ -f "$WATCHDOG_CRON" ]; then
        warn "Watchdog log not found ($WATCHDOG_LOG) - the watchdog has not run/logged yet, or the tmpfs log was lost on reboot"
    else
        info "Watchdog log not found ($WATCHDOG_LOG) - nothing to analyze (watchdog is not installed)"
    fi
elif [ ! -r "$WATCHDOG_LOG" ]; then
    warn "Watchdog log exists but is not readable ($WATCHDOG_LOG)"
else
    WD_STATS=$(tr -d '\r' < "$WATCHDOG_LOG" | awk '
        {
            total++
            if (length($0) > 20 && $1 ~ /^[0-9][0-9][0-9][0-9]-[0-9][0-9]-[0-9][0-9]$/ && $2 ~ /^[0-9][0-9]:[0-9][0-9]:[0-9][0-9]$/) {
                ts = $1 " " $2
                msg = substr($0, 21)
            } else { bad++; next }
            if (first == "") first = ts
            last = ts
            if (msg ~ /^\[OK\]/) {
                ok++; lastok = ts
                if (msg ~ /WAN=whitelist/) wanwl++
            }
            else if (msg ~ /^\[RESTART\]/) {
                restart++
                lastprob = ts; lastprobk = "restart"
                if (msg ~ /Mihomo port unreachable/) r_port++
                else if (msg ~ /Proxy tunnel check failed/) r_tunnel++
                else r_other++
                pb[substr(ts, 1, 13)]++
                pe[pen++] = "restart " ts
            }
            else if (msg ~ /^\[RATE-LIMIT\]/) {
                ratelimit++
                lastprob = ts; lastprobk = "rate-limited"
                if (msg ~ /Mihomo port unreachable/) l_port++
                else if (msg ~ /Proxy tunnel check failed/) l_tunnel++
                else l_other++
                pb[substr(ts, 1, 13)]++
                pe[pen++] = "rate-limited " ts
            }
            else if (msg ~ /^\[WARN\] WAN unreachable/) wanout++
            else if (msg ~ /^\[WAN\] Primary targets unavailable/) wanwl++
            else if (msg ~ /^\[RESTART-OK\]/) { rok++; lastrOK = ts }
            else if (msg ~ /^\[RESTART-FAIL\]/) { rfail++; lastrFAIL = ts }
            else if (msg ~ /^\[INIT\]/) init++
        }
        END {
            print "total=" total + 0
            print "bad=" bad + 0
            print "first=" first
            print "last=" last
            print "ok=" ok + 0
            print "lastok=" lastok
            print "restart=" restart + 0
            print "r_port=" r_port + 0
            print "r_tunnel=" r_tunnel + 0
            print "r_other=" r_other + 0
            print "ratelimit=" ratelimit + 0
            print "l_port=" l_port + 0
            print "l_tunnel=" l_tunnel + 0
            print "l_other=" l_other + 0
            print "wanout=" wanout + 0
            print "wanwl=" wanwl + 0
            print "rok=" rok + 0
            print "rfail=" rfail + 0
            print "init=" init + 0
            print "lastrOK=" lastrOK
            print "lastrFAIL=" lastrFAIL
            print "lastprob=" lastprob
            print "lastprobk=" lastprobk
            print "pen=" pen + 0
            max = 0; mk = ""
            for (k in pb) if (pb[k] > max) { max = pb[k]; mk = k }
            print "seriesmax=" max + 0
            print "serieskey=" mk
            for (i = 0; i < pen && i < 100; i++) print "pevent=" pe[i]
        }
    ')

    WD_TOTAL=0; WD_BAD=0; WD_OK=0; WD_RESTART=0; WD_RL=0
    WD_R_PORT=0; WD_R_TUNNEL=0; WD_R_OTHER=0
    WD_L_PORT=0; WD_L_TUNNEL=0; WD_L_OTHER=0
    WD_WANOUT=0; WD_WANWL=0; WD_PEN=0; WD_SERIESMAX=0
    WD_FIRST=""; WD_LAST=""; WD_LASTOK=""
    WD_LASTPROB=""; WD_LASTPROBK=""; WD_SERIESKEY=""; WD_PEVENTS=""
    WD_ROK=0; WD_RFAIL=0; WD_INIT=0; WD_LASTROK=""; WD_LASTRFAIL=""
    WD_RECOVERY_CONFIRMED=0

    while IFS= read -r _line; do
        _k=${_line%%=*}
        _v=${_line#*=}
        case "$_k" in
            total)      WD_TOTAL=$_v ;;
            bad)        WD_BAD=$_v ;;
            first)      WD_FIRST=$_v ;;
            last)       WD_LAST=$_v ;;
            ok)         WD_OK=$_v ;;
            lastok)     WD_LASTOK=$_v ;;
            restart)    WD_RESTART=$_v ;;
            r_port)     WD_R_PORT=$_v ;;
            r_tunnel)   WD_R_TUNNEL=$_v ;;
            r_other)    WD_R_OTHER=$_v ;;
            ratelimit)  WD_RL=$_v ;;
            l_port)     WD_L_PORT=$_v ;;
            l_tunnel)   WD_L_TUNNEL=$_v ;;
            l_other)    WD_L_OTHER=$_v ;;
            wanout)     WD_WANOUT=$_v ;;
            wanwl)      WD_WANWL=$_v ;;
            lastprob)   WD_LASTPROB=$_v ;;
            lastprobk)  WD_LASTPROBK=$_v ;;
            pen)        WD_PEN=$_v ;;
            seriesmax)  WD_SERIESMAX=$_v ;;
            serieskey)  WD_SERIESKEY=$_v ;;
            pevent)     WD_PEVENTS="$WD_PEVENTS $_v" ;;
            rok)        WD_ROK=$_v ;;
            rfail)      WD_RFAIL=$_v ;;
            init)       WD_INIT=$_v ;;
            lastrOK)    WD_LASTROK=$_v ;;
            lastrFAIL)  WD_LASTRFAIL=$_v ;;
        esac
    done <<_WDEOF
$WD_STATS
_WDEOF

    # Normalize counters (awk output is numeric by construction; the
    # guard only protects against a future format drift).
    for _n in WD_TOTAL WD_BAD WD_OK WD_RESTART WD_R_PORT WD_R_TUNNEL \
              WD_R_OTHER WD_RL WD_L_PORT WD_L_TUNNEL WD_L_OTHER \
              WD_WANOUT WD_WANWL WD_PEN WD_SERIESMAX; do
        eval "_v=\$$_n"
        case "$_v" in
            ''|*[!0-9]*) eval "$_n=0" ;;
        esac
    done

    if [ "$WD_TOTAL" -eq 0 ]; then
        warn "Watchdog log is empty - the watchdog has not logged anything yet (tmpfs log is lost on reboot)"
    else
        if [ "$WD_BAD" -gt 0 ]; then
            info "$WD_BAD of $WD_TOTAL line(s) did not match the expected '<timestamp> <message>' format and were skipped"
        fi
        if [ -n "$WD_FIRST" ] && [ -n "$WD_LAST" ]; then
            info "Available history: $WD_FIRST -> $WD_LAST (rotation keeps ~300-500 lines; tmpfs: lost on reboot)"
        fi
        if [ "$WD_INIT" -gt 0 ]; then
            info "Log generation marker ([INIT]) on record: $WD_INIT - the visible history starts at a fresh generation (boot or first run), not at an arbitrary rotation point"
        fi

        if [ -n "$WD_LAST" ]; then
            _now=$(date +%s)
            _last_e=$(date -d "$WD_LAST" +%s 2>/dev/null)
            case "$_last_e" in ''|*[!0-9]*) _last_e="" ;; esac
            if [ -z "$_last_e" ]; then
                info "Last entry: $WD_LAST (age cannot be determined)"
            else
                _age=$((_now - _last_e))
                if [ "$_age" -lt 0 ]; then
                    info "Last entry: $WD_LAST (timestamp is in the future - clock skew between log and this run?)"
                elif [ "$_age" -gt 1800 ]; then
                    warn "Log last updated $((_age / 60)) min ago (checks run every 5 min; healthy heartbeats are rate-limited to 20 min) - the watchdog may not be running or logging is broken"
                    info "Recommendation: if the log keeps aging, check cron scheduling and the watchdog installation (sections 8, cron)"
                else
                    info "Last entry: $WD_LAST ($((_age / 60)) min ago)"
                fi
            fi
        fi
        info "Healthy heartbeats ([OK] All good) on record: $WD_OK"

        if [ "$WD_RESTART" -eq 0 ] && [ "$WD_RL" -eq 0 ]; then
            ok "No restarts or problem detections in the available history"
        else
            info "Problem events on record: $WD_RESTART restart(s), $WD_RL rate-limited run(s) (problem detected, restart suppressed by cooldown)"
            if [ $((WD_R_PORT + WD_L_PORT)) -gt 0 ]; then
                info "Category 'Mihomo port unreachable': $((WD_R_PORT + WD_L_PORT)) event(s)"
            fi
            if [ $((WD_R_TUNNEL + WD_L_TUNNEL)) -gt 0 ]; then
                info "Category 'Proxy tunnel check failed': $((WD_R_TUNNEL + WD_L_TUNNEL)) event(s)"
            fi
            if [ $((WD_R_OTHER + WD_L_OTHER)) -gt 0 ]; then
                info "Events with an unrecognized reason string: $((WD_R_OTHER + WD_L_OTHER))"
            fi
            if [ -n "$WD_LASTPROB" ]; then
                info "Last problem event: $WD_LASTPROB ($WD_LASTPROBK)"
            fi
            if [ "$WD_ROK" -gt 0 ]; then
                _msg="Same-run restart verification ([RESTART-OK]) on record: $WD_ROK"
                [ -n "$WD_LASTROK" ] && _msg="$_msg, last at $WD_LASTROK"
                info "$_msg"
            fi
            if [ "$WD_RFAIL" -gt 0 ]; then
                warn "Restart outcome failures ([RESTART-FAIL]) on record: $WD_RFAIL - a restart did not bring the process up$([ -n "$WD_LASTRFAIL" ] && printf ', last at %s' "$WD_LASTRFAIL")"
                WD_STAB="WARN"; WD_STAB_WHY="restart outcome failure on record"
            fi

            if [ -n "$WD_LASTOK" ]; then
                _e_ok=$(date -d "$WD_LASTOK" +%s 2>/dev/null)
                _e_prob=$(date -d "$WD_LASTPROB" +%s 2>/dev/null)
                case "$_e_ok" in ''|*[!0-9]*) _e_ok="" ;; esac
                case "$_e_prob" in ''|*[!0-9]*) _e_prob="" ;; esac
                if [ -n "$_e_ok" ] && [ -n "$_e_prob" ]; then
                    if [ "$_e_ok" -gt "$_e_prob" ]; then
                        info "Last healthy check after the last problem: $WD_LASTOK - recovered as of that check"
                        WD_RECOVERY_CONFIRMED=1
                    else
                        warn "No healthy check recorded after the last problem event ($WD_LASTPROB)"
                        WD_STAB="WARN"; WD_STAB_WHY="no confirmed recovery after the last problem"
                    fi
                else
                    info "Cannot compare the last healthy check and the last problem (unparseable timestamps)"
                fi
            else
                warn "No '[OK] All good' entry found at all - no confirmed healthy run in the available history"
                WD_STAB="WARN"; WD_STAB_WHY="no confirmed healthy run on record"
            fi

            if [ "$WD_SERIESMAX" -ge 3 ]; then
                warn "Repeated failures: $WD_SERIESMAX problem events within the same clock hour ($WD_SERIESKEY:00)"
                WD_STAB="WARN"; WD_STAB_WHY="repeated problem events within one hour"
            fi
        fi

        # Recent interventions: last 24h from this run's clock. Severity is
        # intentionally calm: one ordinary restart with confirmed recovery is
        # INFO. Repeated interventions (2+) or any rate-limited problem are WARN.
        WD_RECENT=0; WD_RECENT_RESTART=0; WD_RECENT_RL=0; WD_RECENT_UNKNOWN=0
        _now=$(date +%s)
        set -- $WD_PEVENTS
        while [ $# -ge 3 ]; do
            _etype=$1
            _ts="$2 $3"; shift 3
            _e=$(date -d "$_ts" +%s 2>/dev/null)
            case "$_e" in ''|*[!0-9]*)
                WD_RECENT_UNKNOWN=$((WD_RECENT_UNKNOWN + 1))
                continue
                ;;
            esac
            if [ $((_now - _e)) -ge 0 ] && [ $((_now - _e)) -lt 86400 ]; then
                WD_RECENT=$((WD_RECENT + 1))
                case "$_etype" in
                    restart)      WD_RECENT_RESTART=$((WD_RECENT_RESTART + 1)) ;;
                    rate-limited) WD_RECENT_RL=$((WD_RECENT_RL + 1)) ;;
                esac
            fi
        done
        if [ "$WD_RECENT_RL" -gt 0 ]; then
            warn "Watchdog interventions in the last 24h: $WD_RECENT problem event(s), including $WD_RECENT_RL rate-limited detection(s) during restart cooldown"
            WD_STAB="WARN"; WD_STAB_WHY="rate-limited watchdog problem detection in the last 24h"
        elif [ "$WD_RECENT" -ge "$WATCHDOG_RECENT_WARN_THRESHOLD" ]; then
            warn "Watchdog interventions in the last 24h: $WD_RECENT problem event(s) - repeated recent interventions exceed the project INFO threshold of one"
            WD_STAB="WARN"; WD_STAB_WHY="repeated watchdog interventions in the last 24h"
        elif [ "$WD_RECENT" -eq 1 ]; then
            if [ "$WD_RECOVERY_CONFIRMED" -eq 1 ]; then
                info "Watchdog interventions in the last 24h: 1 isolated restart, followed by a healthy check - informational only"
            else
                info "Watchdog interventions in the last 24h: 1 isolated restart - count alone is informational; recovery state is evaluated separately above"
            fi
        elif [ "$WD_PEN" -gt 0 ] && [ "$WD_RECENT_UNKNOWN" -eq "$WD_PEN" ]; then
            info "Problem events exist in history but their age cannot be determined (unparseable timestamps)"
        elif [ "$WD_PEN" -gt 0 ]; then
            ok "No watchdog interventions in the last 24h (older events on record: $WD_PEN)"
        fi

        # WAN problems are deliberately separated from Mihomo problems
        if [ "$WD_WANOUT" -gt 0 ]; then
            info "WAN full-outage runs on record: $WD_WANOUT (the watchdog deliberately does NOT restart Mihomo when WAN is down)"
        fi
        if [ "$WD_WANWL" -gt 0 ]; then
            info "Whitelist-fallback heartbeats/events on record: $WD_WANWL - a sign of a restricted network, not of a Mihomo fault"
        fi

        # Verdict: current process state is not enough on its own
        if [ "$WD_STAB" = "WARN" ]; then
            if [ "$MIHOMO_PROCS" -gt 0 ]; then
                warn "Historical stability: WARN - Mihomo is running now, but there was $WD_STAB_WHY; the current running state does not by itself prove stability"
            else
                warn "Historical stability: WARN - $WD_STAB_WHY (service state: ${MIHOMO_STATE:-unknown})"
            fi
        else
            if [ "$WD_RECENT" -eq 1 ] && [ "$WD_RECOVERY_CONFIRMED" -eq 1 ]; then
                ok "Historical stability: OK - one isolated watchdog restart in the last 24h was followed by a healthy check; no repeated/rate-limited pattern is present"
            elif [ "$WD_PEN" -gt 0 ]; then
                ok "Historical stability: OK - no warning-level recent intervention pattern (older or isolated events may be on record; service currently $( [ "$MIHOMO_PROCS" -gt 0 ] && echo running || echo "${MIHOMO_STATE:-unknown}"))"
            else
                ok "Historical stability: OK - no watchdog interventions on record (service currently $( [ "$MIHOMO_PROCS" -gt 0 ] && echo running || echo "${MIHOMO_STATE:-unknown}"))"
            fi
        fi

        # Recommendations: facts above, interpretation here, never a root cause
        if [ $((WD_R_TUNNEL + WD_L_TUNNEL)) -gt 0 ] && [ $((WD_R_TUNNEL + WD_L_TUNNEL)) -ge $((WD_R_PORT + WD_L_PORT)) ]; then
            info "Recommendation: repeated 'Proxy tunnel check failed' events can have several causes (upstream server availability, DPI filtering, WAN quality) - the log does not identify which one; check the config/runtime separately"
        fi
        if [ $((WD_R_PORT + WD_L_PORT)) -gt 0 ] && [ $((WD_R_PORT + WD_L_PORT)) -gt $((WD_R_TUNNEL + WD_L_TUNNEL)) ]; then
            info "Recommendation: 'Mihomo port unreachable' means the watchdog found port $CONTRACT_PORT closed - the log does not show why (process exit, missing port in config, startup failure); compare with sections 3-6 above"
        fi
    fi
fi

# =========================================================
hdr "9. Network"
# =========================================================

if command -v nslookup >/dev/null 2>&1; then
    if nslookup github.com >/dev/null 2>&1; then
        ok "DNS resolution works (github.com)"
    else
        warn "DNS resolution FAILED (github.com) - network-level problem, separate from any local Mihomo state"
    fi
else
    info "nslookup unavailable - DNS check skipped"
fi

fetch_url "https://api.github.com/repos/$ENTWARE_REPO/releases/tags/latest"
if [ "$FETCH_RC" -ne 0 ] || [ -z "$FETCH_OUT" ]; then
    fetch_url "https://api.github.com/repos/$ENTWARE_REPO/releases/latest"
fi
if [ "$FETCH_RC" -eq 127 ]; then
    warn "No curl/wget - GitHub checks skipped (installs and updates would fail)"
    NET_GITHUB=0
elif [ -n "$FETCH_OUT" ]; then
    if printf '%s\n' "$FETCH_OUT" | grep -q '"API rate limit'; then
        warn "GitHub API rate-limited (unauthenticated limit) - package availability check skipped, try again later"
        NET_GITHUB=0
    else
        ok "GitHub API reachable - $ENTWARE_REPO release fetched"
        RELEASE_JSON=$FETCH_OUT
    fi
else
    warn "GitHub unreachable - install.sh and update-mihomo.sh cannot fetch packages (a running Mihomo keeps working)"
    NET_GITHUB=0
fi

PROJECT_RAW_OK=0
PROJECT_API_OK=0
fetch_url "$PROJECT_RAW_BASE/README.md"
if [ "$FETCH_RC" -eq 127 ]; then
    info "Project script-delivery checks skipped (no curl/wget)"
else
    [ -n "$FETCH_OUT" ] && PROJECT_RAW_OK=1

    fetch_url "$PROJECT_API_CONTENTS/README.md?ref=$PROJECT_REF"
    if [ -n "$FETCH_OUT" ] && ! printf "%s\n" "$FETCH_OUT" | grep -q '"API rate limit'; then
        PROJECT_API_OK=1
    fi

    if [ "$PROJECT_RAW_OK" -eq 1 ] && [ "$PROJECT_API_OK" -eq 1 ]; then
        ok "Project delivery reachable through raw.githubusercontent.com and GitHub Contents API fallback"
    elif [ "$PROJECT_RAW_OK" -eq 1 ]; then
        info "raw.githubusercontent.com reachable; GitHub Contents API fallback is unavailable/rate-limited right now"
    elif [ "$PROJECT_API_OK" -eq 1 ]; then
        info "raw.githubusercontent.com unavailable, but GitHub Contents API fallback is reachable - hardened project downloads can continue"
    else
        warn "Both raw.githubusercontent.com and the GitHub Contents API project-delivery fallback are unreachable - remote project script downloads may fail"
    fi
fi

# =========================================================
hdr "10. entware-go package availability"
# =========================================================

if [ "$NET_GITHUB" -eq 0 ]; then
    info "Package availability check skipped (GitHub fetch failed above)"
elif [ -z "$IPK_SUFFIX" ]; then
    info "Package availability check skipped (architecture unknown)"
else
    FOUND_NAME=""
    FOUND_URL=""
    PACKAGE_SELECTION_RC=0
    if command -v jq >/dev/null 2>&1; then
        FOUND_URL=$(printf '%s\n' "$RELEASE_JSON" | release_mihomo_asset) || PACKAGE_SELECTION_RC=$?
    else
        # Preserve the no-jq fallback, but rank every matching URL using the
        # same exact ABI/version/release rules as the installer and updater.
        FOUND_URL=$(printf '%s\n' "$RELEASE_JSON" \
            | grep -o '"browser_download_url": *"[^"]*mihomo_[^"]*_'${IPK_SUFFIX}'\.ipk"' \
            | sed 's/.*": *"//;s/"$//' \
            | select_mihomo_asset) || PACKAGE_SELECTION_RC=$?
    fi
    [ -n "$FOUND_URL" ] && FOUND_NAME=${FOUND_URL##*/}

    if [ "$PACKAGE_SELECTION_RC" -gt 1 ]; then
        warn "Package availability unverified: release metadata is malformed or ambiguous"
    elif [ -n "$FOUND_NAME" ]; then
        ok "Package for $IPK_SUFFIX available in $ENTWARE_REPO:latest - $FOUND_NAME"
        AVAIL_VER=${FOUND_NAME#mihomo_}
        AVAIL_VER=${AVAIL_VER%_${IPK_SUFFIX}.ipk}
        case "$AVAIL_VER" in
            *-*)
                _rel=${AVAIL_VER##*-}
                case "$_rel" in
                    ''|*[!0-9]*) AVAIL_VER="" ;;
                    *) AVAIL_VER=${AVAIL_VER%-"$_rel"} ;;
                esac
                ;;
            *) AVAIL_VER="" ;;
        esac
        if [ -n "$BIN_VER" ] && [ -n "$AVAIL_VER" ]; then
            _cmp=$(ver_compare "$AVAIL_VER" "$BIN_VER")
            case "$_cmp" in
                gt) info "Update available on entware-go:latest: $BIN_VER -> $AVAIL_VER" ;;
                eq) info "Installed version matches entware-go:latest ($BIN_VER)" ;;
                lt) info "Available version ($AVAIL_VER) is older than installed ($BIN_VER) - update-mihomo.sh will skip (no automatic downgrade)" ;;
                *)  info "Versions cannot be reliably ordered ($AVAIL_VER vs $BIN_VER) - update-mihomo.sh will skip (downgrade protection)" ;;
            esac
        else
            info "Installed version unknown - availability comparison skipped"
        fi
    else
        NOHF_ONLY=$(printf '%s\n' "$RELEASE_JSON" | grep -o '"name": *"mihomo_nohf_[^"]*_'${IPK_SUFFIX}'\.ipk"' | head -n 1)
        warn "No mihomo package for suffix $IPK_SUFFIX in $ENTWARE_REPO:latest - the GitHub install/update path fails for this arch (install.sh Entware-feed fallback may still install an older version)"
        if [ -n "$NOHF_ONLY" ]; then
            info "Only a nohf variant exists for this suffix - it is deliberately never selected (softfloat build)"
        fi
    fi
fi

# =========================================================
# Summary
# =========================================================
echo
info "Doctor is read-only: no files, services or settings were changed."
print_human_result
echo
echo "=== Mihomo Doctor Summary ==="
status_out "$COLOR_GREEN" "OK:   $N_OK"
if [ "$N_WARN" -gt 0 ]; then
    status_out "$COLOR_YELLOW" "WARN: $N_WARN"
else
    printf 'WARN: %d\n' "$N_WARN"
fi
if [ "$N_FAIL" -gt 0 ]; then
    status_out "$COLOR_RED" "FAIL: $N_FAIL"
else
    printf 'FAIL: %d\n' "$N_FAIL"
fi
status_out "$COLOR_CYAN" "INFO: $N_INFO"
echo
if [ "$N_FAIL" -gt 0 ]; then
    status_out "$COLOR_RED" "[FAIL] Overall status: FAIL"
    exit 2
elif [ "$N_WARN" -gt 0 ]; then
    status_out "$COLOR_YELLOW" "[WARN] Overall status: WARN"
    exit 1
else
    status_out "$COLOR_GREEN" "[OK] Overall status: OK"
    exit 0
fi

# Full-content EOF contract marker for staged validation (issue #232).
# KAS_EOF_V1
