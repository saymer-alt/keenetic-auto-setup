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
    for _mir_path in /opt/etc/init.d/S28mihomo /opt/etc/init.d/S99mihomo; do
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
           [ ! -f /opt/etc/init.d/rc.func ] || [ ! -r /opt/etc/init.d/rc.func ]; then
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


set -e

echo "=== Keenetic Auto Setup ==="

MODE="${1:-ram}"
ALLOW_INTERNAL_DISK=0

if [ "$MODE" != "ram" ] && [ "$MODE" != "disk" ]; then
    echo "Usage: sh install.sh [ram|disk] [--allow-internal-disk]" >&2
    exit 1
fi

case "${2:-}" in
    "") ;;
    --allow-internal-disk) ALLOW_INTERNAL_DISK=1 ;;
    *)
        echo "Usage: sh install.sh [ram|disk] [--allow-internal-disk]" >&2
        exit 1
        ;;
esac

if [ -n "${3:-}" ]; then
    echo "Usage: sh install.sh [ram|disk] [--allow-internal-disk]" >&2
    exit 1
fi

if [ "$ALLOW_INTERNAL_DISK" -eq 1 ] && [ "$MODE" != "disk" ]; then
    status_err "[ERROR] --allow-internal-disk is valid only with disk mode."
    exit 1
fi

echo "[*] Mode: $MODE"

TMP_DIR="/tmp"

# Production delivery channel. Release installs read project-managed helper files
# from stable; development/testing may override the ref explicitly.
PROJECT_REF="${KEENETIC_AUTO_SETUP_REF:-stable}"
PROJECT_RAW_BASE="https://raw.githubusercontent.com/saymer-alt/keenetic-auto-setup/${PROJECT_REF}"
MIHOMO_STAGE_MARGIN_KB=4096
ASSET_DOWNLOAD_MAX_TIME=1800
ASSET_DOWNLOAD_LOW_SPEED_LIMIT=1024
ASSET_DOWNLOAD_LOW_SPEED_TIME=120
# The big-IPK 30min cap tolerates an active slow transfer; abort sustained <1KiB/s.
# Short metadata/script download budgets are unchanged.
# Small metadata/script transfers (small-transfer tracking): bounded budget separate
# from the large .ipk window.
SMALL_TRANSFER_MAX_TIME=20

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

log() { status_out "$COLOR_GREEN" "[setup] $1"; }
warn() { status_out "$COLOR_YELLOW" "[WARN] $1"; }
err() { status_out "$COLOR_RED" "[ERROR] $1"; exit 1; }

retry() {
    for i in 1 2 3; do
        "$@" && return 0
        warn "Retry $i/3 failed for: $*"
        sleep 2
    done
    return 1
}

# Managed download retries are intentionally quiet per attempt. A transport
# failure is summarized once by the caller before moving to the next fallback.
retry_silent() {
    for i in 1 2 3; do
        "$@" 2>/dev/null && return 0
        sleep 2
    done
    return 1
}

# Cleanup temp files on any exit
WATCHDOG_STAGE="/opt/bin/.mihomo_watchdog.sh.new.$$"
# Cleanup temp files on any exit (the watchdog stage lives on /opt,
# next to its final destination - a /tmp -> /opt move is not atomic
# and must never be claimed as such)
MAGITRICKLE_REPO_STAGE="$TMP_DIR/magitrickle-add-repo.$$"
installer_cleanup() {
    # Shared temporary names may only be cleaned while this installer owns lifecycle.
    [ "$ML_LIFECYCLE_HELD" -eq 1 ] || return 0
    [ "$(cat "$MIHOMO_LIFECYCLE_LOCK/owner" 2>/dev/null)" = "$ML_ID" ] || return 0
    rm -f "$TMP_DIR/mihomo.ipk" "$TMP_DIR/mihomo-watchdog.new" "$WATCHDOG_STAGE" "$MAGITRICKLE_REPO_STAGE" "${WRAPPER_STAGE:-}" "${CRONTAB_STAGE:-}" "${CRON_CANDIDATE:-}"
    # The interface may have been temporarily disabled to fire the native
    # netfilter.d callback. Restore it on every handled exit/signal.
    if [ -n "${PROXY_RESTORE_PENDING:-}" ]; then
        ndmc -c "interface ${PROXY_RESTORE_PENDING} up" >/dev/null 2>&1 || true
        PROXY_RESTORE_PENDING=""
    fi
    ml_lifecycle_release || true
}
trap installer_cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM
trap 'exit 129' HUP

# ---------------------------
# CHECK BASE
# ---------------------------
command -v opkg >/dev/null 2>&1 || err "opkg not found"

# ---------------------------
# RAM / STORAGE / SWAP PREFLIGHT
# ---------------------------
# Memory capacity, /opt location and swap backends are detected from live
# system state - never guessed. Resource-profile contract 20261012_1:
#   - 128 MB-class: best-effort/experimental. Installation is REFUSED unless
#     /opt is on verified EXTERNAL persistent storage AND EXTERNAL
#     storage-backed active swap is >= 384 MB. This is a project-specific
#     experimental floor, not a vendor-stated minimum. zRAM never satisfies it.
#   - 256 MB-class: project expects at least ONE active memory-pressure backend:
#     native KeeneticOS zRAM OR verified EXTERNAL storage-backed swap. Absence
#     is a WARN (installation continues), not a hard gate.
#   - 512 MB-class: supported new installs REQUIRE one active backend: native
#     KeeneticOS zRAM OR verified EXTERNAL storage-backed swap. No backend =>
#     hard ERROR before downloads/mutations; there is no model/AP-role exception.
#   - Above the 512 MB class: swap/zRAM is optional.
#   - If external swap is chosen on 256/512 MB-class, 1x detected RAM is the
#     project minimum floor for warning severity. Below 1x => WARN; from 1x up
#     to the preferred 3x target => INFO only. The preferred target is 3x RAM,
#     capped at 2 GiB. Current vendor docs say ~500 MB is enough for most tasks
#     and that usually more than 3x RAM is unnecessary; neither 1x nor 3x is a
#     vendor-stated minimum.
#   - External storage-backed swap above 2 GiB is a hard install ERROR.
#   - Vendor guidance says not to use zRAM together with a disk/file swap.
#     If both are active, reject installation without changing either backend.
# See docs/06-s00ubifs.md for the vendor references behind this contract.
# Detection: /proc/meminfo (RAM/totals), /proc/swaps (active swap entries),
# /proc/mounts (deepest mount carrying a path). Keenetic conventions used for
# classification: internal storage is UBIFS (ubi*/mtd*, no block-device
# nodes, cannot host swap), USB/NVMe disks appear as /dev/sd*|/dev/nvme*
# with partitions mounted under /tmp/mnt/*. Unrecognized state fails
# conservatively where the contract requires proof.
# This script never creates, enables, formats or resizes swap or storage.
RESOURCE_PROFILE_CONTRACT_VERSION=20261012_1
RAM128_MAX_KB=200000      # below this total RAM = 128 MB-class
RAM256_MAX_KB=450000      # below this total RAM = 256 MB-class
RAM512_MAX_KB=786432      # below this total RAM = 512 MB-class (real ~486 MB MemTotal fits here)
SWAP128_MIN_KB=393216     # project-specific 384 MB hard floor for experimental 128 MB profile
SWAP_MAX_KB=2097152       # 2 GiB project/vendor cap for external storage-backed swap
SYS_CLASS_BLOCK="${INSTALL_SYS_CLASS_BLOCK:-/sys/class/block}"
PROC_MOUNTS="${INSTALL_MOUNTS:-/proc/mounts}"
PROC_SWAPS="${INSTALL_SWAPS:-/proc/swaps}"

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

# classify_mount SOURCE FSTYPE -> internal | external | ram | unknown
classify_mount() {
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

# opt_storage_class PATH -> class of the deepest mount carrying PATH
opt_storage_class() {
    _osc_path="$1" _osc_bl=0 _osc_cls=unknown
    [ -r "$PROC_MOUNTS" ] || { echo unknown; return 0; }
    while read -r _osc_src _osc_mp _osc_fst _osc_rest; do
        case "$_osc_path" in
            "$_osc_mp") ;;
            *) case "$_osc_path" in
                   "$_osc_mp"/*) ;;
                   *) continue ;;
               esac ;;
        esac
        _osc_len=${#_osc_mp}
        [ "$_osc_len" -ge "$_osc_bl" ] || continue
        _osc_bl=$_osc_len
        _osc_cls=$(classify_mount "$_osc_src" "$_osc_fst")
    done < "$PROC_MOUNTS"
    echo "$_osc_cls"
}

# opt_mount_fstype PATH -> filesystem type of the deepest mount carrying PATH.
# This is deliberately independent from the storage-class classifier: external
# storage can be NTFS/exFAT/etc., but the project supports external Entware only
# when the actual /opt filesystem is ext4.
opt_mount_fstype() {
    _omf_path="$1" _omf_bl=0 _omf_fst=unknown
    [ -r "$PROC_MOUNTS" ] || { echo unknown; return 0; }
    while read -r _omf_src _omf_mp _omf_type _omf_rest; do
        case "$_omf_path" in
            "$_omf_mp") ;;
            *) case "$_omf_path" in
                   "$_omf_mp"/*) ;;
                   *) continue ;;
               esac ;;
        esac
        _omf_len=${#_omf_mp}
        [ "$_omf_len" -ge "$_omf_bl" ] || continue
        _omf_bl=$_omf_len
        _omf_fst=$_omf_type
    done < "$PROC_MOUNTS"
    echo "$_omf_fst"
}

# scan_swap_backends -> sets SW_ZRAM_KB / SW_EXT_KB / SW_UNVER_KB (-1 = /proc/swaps unreadable)
swap_source_capacity_kb() {
    _ssc_src="$1"
    _ssc_type="$2"
    _ssc_active_kb="$3"
    _ssc_cap=""
    case "$_ssc_type" in
        partition)
            _ssc_base=${_ssc_src##*/}
            _ssc_sectors=$(cat "$SYS_CLASS_BLOCK/$_ssc_base/size" 2>/dev/null || true)
            case "$_ssc_sectors" in
                ''|*[!0-9]*) : ;;
                *) _ssc_cap=$((_ssc_sectors / 2)) ;; # sysfs block size is reported in 512-byte sectors
            esac
            ;;
        file)
            if [ -f "$_ssc_src" ]; then
                _ssc_bytes=$(wc -c < "$_ssc_src" 2>/dev/null || true)
                case "$_ssc_bytes" in ''|*[!0-9]*) : ;; *) _ssc_cap=$((_ssc_bytes / 1024)) ;; esac
            fi
            ;;
    esac
    [ -n "$_ssc_cap" ] || _ssc_cap="$_ssc_active_kb"
    printf '%s' "$_ssc_cap"
}

scan_swap_backends() {
    SW_ZRAM_KB=0; SW_EXT_KB=0; SW_UNVER_KB=0
    SW_DELETED_KB=0; SW_DELETED_COUNT=0
    SW_EXT_MAX_BACKEND_KB=0; SW_EXT_OVERSIZE=0
    [ -r "$PROC_SWAPS" ] || { SW_UNVER_KB=-1; return 0; }
    while read -r _sw_file _sw_type _sw_size _sw_rest; do
        case "$_sw_file" in ''|Filename) continue ;; esac
        case "$_sw_size" in ''|*[!0-9]*) continue ;; esac
        case "$_sw_file" in
            *'\040(deleted)'*|*' (deleted)'*)
                SW_DELETED_KB=$((SW_DELETED_KB + _sw_size))
                SW_DELETED_COUNT=$((SW_DELETED_COUNT + 1))
                continue
                ;;
        esac
        if swap_is_zram "$_sw_file" "$_sw_type" "$SYS_CLASS_BLOCK"; then
            SW_ZRAM_KB=$((SW_ZRAM_KB + _sw_size)); continue
        fi
        case "$_sw_type" in
            partition)
                # Keenetic internal storage (UBIFS) has no block-device nodes
                # and cannot host swap - sd*/nvme* partitions are USB/NVMe disks.
                case "$_sw_file" in
                    /dev/sd*|/dev/nvme*)
                        SW_EXT_KB=$((SW_EXT_KB + _sw_size))
                        _sw_cap=$(swap_source_capacity_kb "$_sw_file" "$_sw_type" "$_sw_size")
                        [ "$_sw_cap" -gt "$SW_EXT_MAX_BACKEND_KB" ] 2>/dev/null && SW_EXT_MAX_BACKEND_KB=$_sw_cap
                        [ "$_sw_cap" -gt "$SWAP_MAX_KB" ] 2>/dev/null && SW_EXT_OVERSIZE=1
                        ;;
                    *) SW_UNVER_KB=$((SW_UNVER_KB + _sw_size)) ;;
                esac ;;
            file)
                case "$(opt_storage_class "$(dirname "$_sw_file")")" in
                    external)
                        SW_EXT_KB=$((SW_EXT_KB + _sw_size))
                        _sw_cap=$(swap_source_capacity_kb "$_sw_file" "$_sw_type" "$_sw_size")
                        [ "$_sw_cap" -gt "$SW_EXT_MAX_BACKEND_KB" ] 2>/dev/null && SW_EXT_MAX_BACKEND_KB=$_sw_cap
                        [ "$_sw_cap" -gt "$SWAP_MAX_KB" ] 2>/dev/null && SW_EXT_OVERSIZE=1
                        ;;
                    *) SW_UNVER_KB=$((SW_UNVER_KB + _sw_size)) ;;
                esac ;;
            *) SW_UNVER_KB=$((SW_UNVER_KB + _sw_size)) ;;
        esac
    done < "$PROC_SWAPS"
    [ "$SW_EXT_KB" -gt "$SWAP_MAX_KB" ] 2>/dev/null && SW_EXT_OVERSIZE=1
    return 0
}

MEMINFO="${INSTALL_MEMINFO:-/proc/meminfo}"
MEM_TOTAL_KB=$(awk '/^MemTotal:/ {print $2; exit}' "$MEMINFO" 2>/dev/null || true)
SWAP_TOTAL_KB=$(awk '/^SwapTotal:/ {print $2; exit}' "$MEMINFO" 2>/dev/null || true)
SWAP_TARGET_KB=0
case "$MEM_TOTAL_KB" in
    ''|*[!0-9]*) : ;;
    *)
        SWAP_TARGET_KB=$((MEM_TOTAL_KB * 3))
        [ "$SWAP_TARGET_KB" -gt "$SWAP_MAX_KB" ] && SWAP_TARGET_KB=$SWAP_MAX_KB
        ;;
esac
OPT_CLASS=$(opt_storage_class /opt)
OPT_FSTYPE=$(opt_mount_fstype /opt)
scan_swap_backends
case "$OPT_CLASS" in
    internal) log "/opt: internal Keenetic storage (filesystem: ${OPT_FSTYPE:-unknown})" ;;
    external) log "/opt: external persistent storage (filesystem: ${OPT_FSTYPE:-unknown})" ;;
    ram)      log "/opt: RAM-backed (tmpfs/ramfs) - not persistent" ;;
    *)        log "/opt: storage class cannot be determined (filesystem: ${OPT_FSTYPE:-unknown})" ;;
esac

# External-storage filesystem contract:
# Keenetic's current OPKG guidance requires an EXT filesystem and recommends
# ext4. This project intentionally narrows the supported external Entware
# profile to ext4 only. We do not format, convert or repair storage here.
if [ "$OPT_CLASS" = "external" ] && [ "$OPT_FSTYPE" != "ext4" ]; then
    err "Unsupported external /opt filesystem: detected '${OPT_FSTYPE:-unknown}'. The project supports external Entware /opt only on EXT4. Reformat/migrate the OPKG storage to EXT4 yourself, verify Entware starts from it, then re-run. The installer never formats or converts storage."
fi
if [ "$MODE" = "disk" ] && [ "$OPT_CLASS" = "ram" ]; then
    err "Storage-mode mismatch: disk mode was selected while /opt is RAM-backed. disk mode requires persistent storage (external EXT4, or the explicit internal-storage override)."
fi
if [ "$MODE" = "disk" ] && [ "$OPT_CLASS" = "unknown" ]; then
    err "Cannot verify the /opt storage/filesystem for disk mode from $PROC_MOUNTS. Refusing to continue because the disk-mode storage contract requires a proven persistent layout; external Entware must be on EXT4."
fi

# Storage-mode guardrail:
#   internal /opt + disk mode skips S00ubifs and leaves runtime/log writes on
#   internal flash. Treat that as an accidental mismatch unless the operator
#   explicitly opts in with the narrowly scoped override.
#   external /opt + ram mode is supported (tmpfs runtime on external Entware),
#   but warn because omitting "disk" is an easy mistake.
if [ "$MODE" = "disk" ] && [ "$OPT_CLASS" = "internal" ]; then
    if [ "$ALLOW_INTERNAL_DISK" -eq 1 ]; then
        warn "Storage-mode override accepted: disk mode on internal /opt. S00ubifs will be skipped, so /opt/tmp, /opt/var/log and /opt/var/run remain on internal storage. This is an explicit operator choice."
    else
        err "Storage-mode mismatch: disk mode was selected while /opt is on internal Keenetic storage. disk mode skips S00ubifs and keeps runtime/log writes on internal flash. Re-run without 'disk' (default ram mode). If this is intentional, use: sh install.sh disk --allow-internal-disk"
    fi
elif [ "$MODE" = "ram" ] && [ "$OPT_CLASS" = "external" ]; then
    warn "Storage-mode mismatch: ram mode was selected while /opt is on external persistent storage. This is supported, but /opt/tmp, /opt/var/log and /opt/var/run will use tmpfs and logs will be volatile. Use disk mode if you intended runtime/logs to stay on the external storage."
fi
[ "$SW_ZRAM_KB" -gt 0 ] 2>/dev/null && log "zRAM swap active: $((SW_ZRAM_KB / 1024)) MB"
[ "$SW_EXT_KB" -gt 0 ] 2>/dev/null && log "External storage-backed swap: $((SW_EXT_KB / 1024)) MB"
case "$SW_UNVER_KB" in
    -1) log "Active swap entries: cannot read $PROC_SWAPS" ;;
    0)  : ;;
    *)  log "Swap entries that could not be classified: $((SW_UNVER_KB / 1024)) MB" ;;
esac
if [ "$SW_DELETED_COUNT" -gt 0 ]; then
    warn "$SW_DELETED_COUNT swap source(s) are marked '(deleted)' in $PROC_SWAPS ($((SW_DELETED_KB / 1024)) MB active according to the kernel). They are treated as stale/ambiguous and are NOT counted toward verified external-SWAP capacity, sizing target, or the 2 GiB check. Reboot or clean up the stale swap state before relying on it."
fi
if [ "$SW_EXT_OVERSIZE" -eq 1 ]; then
    err "External storage-backed SWAP exceeds the 2 GiB project/vendor cap (active total: $((SW_EXT_KB / 1024)) MB; largest detected backend: $((SW_EXT_MAX_BACKEND_KB / 1024)) MB). Reduce the SWAP partition/file to <= 2048 MB and re-run. Stopping before package installation or project changes."
fi
if [ "$SW_ZRAM_KB" -gt 0 ] 2>/dev/null && [ "$SW_EXT_KB" -gt 0 ] 2>/dev/null; then
    err "zRAM and external storage-backed swap are active together. New installation is REFUSED: disable either native zRAM or external disk/file swap and re-run. Neither backend will be changed automatically."
fi
case "$MEM_TOTAL_KB" in
    ''|*[!0-9]*)
        warn "Cannot determine total RAM from /proc/meminfo; continuing without the low-RAM preflight"
        ;;
    *)
        MEM_TOTAL_MB=$((MEM_TOTAL_KB / 1024))
        log "RAM: ${MEM_TOTAL_MB} MB total"
        if [ "$MEM_TOTAL_KB" -lt "$RAM128_MAX_KB" ]; then
            # 128 MB-class: hard prerequisites - external /opt AND external
            # storage-backed swap >= 384 MB. zRAM never counts. Anything that
            # cannot be verified fails conservatively, stating what exactly.
            case "$OPT_CLASS" in
                external) ;;
                internal|ram)
                    err "128 MB-class device (${MEM_TOTAL_MB} MB): /opt is on INTERNAL storage - the low-RAM prerequisite is not met. Stopping before any download or change. The best-effort/experimental 128 MB profile requires /opt on EXTERNAL persistent storage plus EXTERNAL storage-backed active swap of at least 384 MB (project-specific floor). Move Entware to external storage yourself - this project never mounts or formats anything - then re-run."
                    ;;
                *)
                    err "128 MB-class device (${MEM_TOTAL_MB} MB): cannot verify that /opt is on external persistent storage (unrecognized mount state in $PROC_MOUNTS). Stopping conservatively before any download or change. The best-effort/experimental 128 MB profile requires external /opt plus EXTERNAL storage-backed active swap of at least 384 MB (project-specific floor). Verify the mount state yourself and re-run."
                    ;;
            esac
            if [ "$SW_EXT_KB" -lt "$SWAP128_MIN_KB" ]; then
                err "128 MB-class device (${MEM_TOTAL_MB} MB): only $((SW_EXT_KB / 1024)) MB of EXTERNAL storage-backed active swap detected - the low-RAM prerequisite is not met (required at least 384 MB on external storage, 512 MB preferred). Active zRAM: $((SW_ZRAM_KB / 1024)) MB - zRAM does NOT count toward the required external-swap minimum; vendor guidance says zRAM should be disabled when disk/file swap is used. This project never creates or resizes swap; enable/attach the external swap yourself and re-run."
            fi
            warn "============================================================"
            warn "LOW-RAM / BEST-EFFORT INSTALL: ${MEM_TOTAL_MB} MB RAM + $((SW_EXT_KB / 1024)) MB external storage-backed swap"
            warn "EXPERIMENTAL / NO STABILITY GUARANTEE: prerequisites met (external /opt,"
            warn ">= 384 MB external storage-backed swap) - this profile"
            warn "is still NOT guaranteed to be stable."
            warn "Never run a second Mihomo process beside the daemon."
            warn "============================================================"
        elif [ "$MEM_TOTAL_KB" -lt "$RAM256_MAX_KB" ]; then
            if [ "$SW_UNVER_KB" = "-1" ]; then
                warn "256 MB-class device (${MEM_TOTAL_MB} MB): cannot read $PROC_SWAPS, so zRAM/external-SWAP presence cannot be verified. Project policy expects one active backend on the 256 MB-class, but installation continues."
            elif [ "$SW_ZRAM_KB" -gt 0 ]; then
                log "256 MB-class with active zRAM - supported project profile"
            elif [ "$SW_EXT_KB" -gt 0 ]; then
                log "256 MB-class with external storage-backed swap ($((SW_EXT_KB / 1024)) MB) and zRAM off"
                if [ "$SW_EXT_KB" -lt "$MEM_TOTAL_KB" ]; then
                    warn "External SWAP is below the project minimum floor: $((SW_EXT_KB / 1024)) MB active vs about $((MEM_TOTAL_KB / 1024)) MB minimum (1x detected RAM). Installation continues; this is project policy, not a vendor minimum."
                elif [ "$SWAP_TARGET_KB" -gt 0 ] && [ "$SW_EXT_KB" -lt "$SWAP_TARGET_KB" ]; then
                    log "External SWAP is below the preferred project sizing target but meets the minimum floor: $((SW_EXT_KB / 1024)) MB active, minimum about $((MEM_TOTAL_KB / 1024)) MB (1x RAM), preferred target about $((SWAP_TARGET_KB / 1024)) MB (3x RAM, capped at 2048 MB)."
                fi
            else
                warn "256 MB-class device (${MEM_TOTAL_MB} MB) has neither active zRAM nor verified external storage-backed SWAP. Project policy expects one backend on the 256 MB-class; installation continues, but memory-pressure stability is not guaranteed."
            fi
        elif [ "$MEM_TOTAL_KB" -lt "$RAM512_MAX_KB" ]; then
            if [ "$SW_ZRAM_KB" -gt 0 ]; then
                log "512 MB-class with active zRAM - supported project profile"
            elif [ "$SW_EXT_KB" -gt 0 ]; then
                log "512 MB-class with external storage-backed swap ($((SW_EXT_KB / 1024)) MB) and zRAM off"
                if [ "$SW_EXT_KB" -lt "$MEM_TOTAL_KB" ]; then
                    warn "External SWAP is below the project minimum floor: $((SW_EXT_KB / 1024)) MB active vs about $((MEM_TOTAL_KB / 1024)) MB minimum (1x detected RAM). Installation continues; this is project policy, not a vendor minimum."
                elif [ "$SWAP_TARGET_KB" -gt 0 ] && [ "$SW_EXT_KB" -lt "$SWAP_TARGET_KB" ]; then
                    log "External SWAP is below the preferred project sizing target but meets the minimum floor: $((SW_EXT_KB / 1024)) MB active, minimum about $((MEM_TOTAL_KB / 1024)) MB (1x RAM), preferred target about $((SWAP_TARGET_KB / 1024)) MB (3x RAM, capped at 2048 MB)."
                fi
            else
                err "512 MB-class device (${MEM_TOTAL_MB} MB) has neither active zRAM nor verified external storage-backed SWAP. Bare 512 MB RAM is NOT a supported project baseline: this memory class REQUIRES active KeeneticOS zRAM OR verified external storage-backed SWAP. Stopping before package installation or project changes to preserve memory-pressure/OOM headroom. There is no low-memory/AP-role override; enable one backend and re-run."
            fi
        else
            log "Above-512 MB memory class (${MEM_TOTAL_MB} MB): swap/zRAM is optional"
        fi
        ;;
esac

# ---------------------------
# REQUIRED KEENETICOS COMPONENT PREFLIGHT
# ---------------------------
# Current default project install depends on three fixed named KeeneticOS
# components plus at least ONE secure-DNS proxy component. Keenetic's Proxy
# Client documentation warns that Internet access through a proxy may work
# incorrectly without DoT/DoH and recommends enabling DNS-over-TLS or
# DNS-over-HTTPS for reliable proxy access. External Entware /opt additionally
# requires the two EXT4 storage components:
#   proxy                -> Proxy client / Клиент прокси
#   dns-filter           -> Cloud-based content filtering and ad blocking
#   opkg-kmod-netfilter  -> Kernel modules for Netfilter
#   dns-tls OR dns-https -> at least one secure-DNS proxy component
#   ext                  -> Ext filesystem / Файловая система Ext (external /opt)
#   ext-utils            -> EXT4 filesystem utilities / Утилиты EXT4 (external /opt)
# Open Package support itself is verified earlier by command -v opkg.
# Read the component set from "show version" and fail BEFORE installer-managed
# opkg update, package installation, or persistent router configuration changes.
PROXY_COMPONENT_ID=proxy
DNS_FILTER_COMPONENT_ID=dns-filter
NETFILTER_COMPONENT_ID=opkg-kmod-netfilter
DNS_TLS_COMPONENT_ID=dns-tls
DNS_HTTPS_COMPONENT_ID=dns-https
EXT_COMPONENT_ID=ext
EXT_UTILS_COMPONENT_ID=ext-utils

component_list_from_show_version() {
    # ndmc wraps long component IDs at the terminal width. The wrap may split
    # an ID after '-' (for example dns- / filter or opkg-kmod- / netfilter),
    # so parse only the components field and concatenate its continuation
    # lines before matching exact comma-delimited IDs.
    printf '%s\n' "$KEENETIC_VERSION_DUMP" | awk '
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

component_list_has() {
    _clh_id="$1"
    [ -n "$KEENETIC_COMPONENT_LIST" ] || return 1
    printf '%s\n' "$KEENETIC_COMPONENT_LIST" | grep -Eq "(^|,)${_clh_id}(,|$)"
}

required_components_preflight_error() {
    _rc_reason="$1"
    status_err "[ERROR] $_rc_reason"
    status_err "[ERROR] Full required component contract for the current default project profile:"
    status_err "[ERROR]   - Proxy client / Клиент прокси (component id: ${PROXY_COMPONENT_ID}) — provides ProxyN -> Mihomo."
    status_err "[ERROR]   - Cloud-based content filtering and ad blocking / Фильтрация контента и блокировка рекламы при помощи облачных сервисов (component id: ${DNS_FILTER_COMPONENT_ID}) — provides the DNS-filter/interception component family required by the supported dns-proxy intercept profile."
    status_err "[ERROR]   - Kernel modules for Netfilter / Модули ядра подсистемы Netfilter (component id: ${NETFILTER_COMPONENT_ID}) — required by the project 020-bypass_wa.sh VoIP bypass path."
    status_err "[ERROR]   - At least ONE secure DNS proxy component: DNS-over-TLS proxy (${DNS_TLS_COMPONENT_ID}) OR DNS-over-HTTPS proxy (${DNS_HTTPS_COMPONENT_ID}) — Keenetic recommends DoT/DoH for reliable Internet access through Proxy Client."
    if [ "$OPT_CLASS" = "external" ]; then
        status_err "[ERROR]   - Ext filesystem / Файловая система Ext (component id: ${EXT_COMPONENT_ID}) — required for the supported external EXT4 /opt profile."
        status_err "[ERROR]   - EXT4 filesystem utilities / Утилиты EXT4 (component id: ${EXT_UTILS_COMPONENT_ID}) — required so KeeneticOS can check/repair the external EXT4 filesystem (KeeneticOS 5.1+ storage tools)."
    fi
    status_err "[ERROR] Enable the missing component(s) manually in KeeneticOS -> General system settings / Общие настройки системы -> KeeneticOS update and components / Обновление и компоненты KeeneticOS -> Change component set / Изменить набор компонентов."
    status_err "[ERROR] The installer does not install KeeneticOS components. No project components or router settings have been changed; stopping before installer-managed opkg update and project package installation."
    exit 1
}

require_project_keeneticos_components() {
    log "Checking required KeeneticOS components"
    command -v ndmc >/dev/null 2>&1 ||
        required_components_preflight_error "Cannot verify KeeneticOS components because ndmc is not available."

    KEENETIC_VERSION_DUMP=$(ndmc -c "show version" 2>/dev/null || true)
    [ -n "$KEENETIC_VERSION_DUMP" ] ||
        required_components_preflight_error "Cannot read 'show version'; required component state is UNKNOWN."

    KEENETIC_COMPONENT_LIST=$(component_list_from_show_version)
    [ -n "$KEENETIC_COMPONENT_LIST" ] ||
        required_components_preflight_error "Cannot parse the components field from 'show version'; required component state is UNKNOWN."

    _rc_missing_count=0
    _rc_missing_lines=""

    if ! component_list_has "$PROXY_COMPONENT_ID"; then
        _rc_missing_count=$((_rc_missing_count + 1))
        _rc_missing_lines="${_rc_missing_lines}
[ERROR]   - Proxy client / Клиент прокси (${PROXY_COMPONENT_ID})"
    fi
    if ! component_list_has "$DNS_FILTER_COMPONENT_ID"; then
        _rc_missing_count=$((_rc_missing_count + 1))
        _rc_missing_lines="${_rc_missing_lines}
[ERROR]   - Cloud-based content filtering and ad blocking / Фильтрация контента и блокировка рекламы при помощи облачных сервисов (${DNS_FILTER_COMPONENT_ID})"
    fi
    if ! component_list_has "$NETFILTER_COMPONENT_ID"; then
        _rc_missing_count=$((_rc_missing_count + 1))
        _rc_missing_lines="${_rc_missing_lines}
[ERROR]   - Kernel modules for Netfilter / Модули ядра подсистемы Netfilter (${NETFILTER_COMPONENT_ID})"
    fi
    _rc_secure_dns_present=""
    if component_list_has "$DNS_TLS_COMPONENT_ID"; then
        _rc_secure_dns_present="$DNS_TLS_COMPONENT_ID"
    fi
    if component_list_has "$DNS_HTTPS_COMPONENT_ID"; then
        if [ -n "$_rc_secure_dns_present" ]; then
            _rc_secure_dns_present="$_rc_secure_dns_present + $DNS_HTTPS_COMPONENT_ID"
        else
            _rc_secure_dns_present="$DNS_HTTPS_COMPONENT_ID"
        fi
    fi
    if [ -z "$_rc_secure_dns_present" ]; then
        _rc_missing_count=$((_rc_missing_count + 1))
        _rc_missing_lines="${_rc_missing_lines}
[ERROR]   - At least one secure DNS proxy component is required: DNS-over-TLS proxy (${DNS_TLS_COMPONENT_ID}) OR DNS-over-HTTPS proxy (${DNS_HTTPS_COMPONENT_ID})"
    fi
    if [ "$OPT_CLASS" = "external" ] && ! component_list_has "$EXT_COMPONENT_ID"; then
        _rc_missing_count=$((_rc_missing_count + 1))
        _rc_missing_lines="${_rc_missing_lines}
[ERROR]   - Ext filesystem / Файловая система Ext (${EXT_COMPONENT_ID})"
    fi
    if [ "$OPT_CLASS" = "external" ] && ! component_list_has "$EXT_UTILS_COMPONENT_ID"; then
        _rc_missing_count=$((_rc_missing_count + 1))
        _rc_missing_lines="${_rc_missing_lines}
[ERROR]   - EXT4 filesystem utilities / Утилиты EXT4 (${EXT_UTILS_COMPONENT_ID})"
    fi

    if [ "$_rc_missing_count" -gt 0 ]; then
        status_err "[ERROR] Missing required KeeneticOS component(s):"
        printf '%s%s%s\n' "$COLOR_ERR_RED" "${_rc_missing_lines#?}" "$COLOR_ERR_RESET" >&2
        required_components_preflight_error "Install the component(s) listed above before continuing."
    fi

    if [ "$OPT_CLASS" = "external" ]; then
        log "Required KeeneticOS components present: ${PROXY_COMPONENT_ID}, ${DNS_FILTER_COMPONENT_ID}, ${NETFILTER_COMPONENT_ID}, secure DNS: ${_rc_secure_dns_present}, ${EXT_COMPONENT_ID}, ${EXT_UTILS_COMPONENT_ID}"
    else
        log "Required KeeneticOS components present: ${PROXY_COMPONENT_ID}, ${DNS_FILTER_COMPONENT_ID}, ${NETFILTER_COMPONENT_ID}, secure DNS: ${_rc_secure_dns_present}"
    fi
}

require_project_keeneticos_components
ml_lifecycle_acquire || err "Mihomo lifecycle is busy or unverifiable; installation not started. Check /tmp/mihomo-lifecycle.lock.d and its .guard."
mp_known || err "Mihomo runtime UNKNOWN; installation not started."

# Determine clean Entware BEFORE this installer populates it.
# KeeneticOS interfaces/policies survive an Entware reinstall, so existing
# canonical Proxy0 is not proof of an actively used project service.
# Fail closed if either package inventory or listener state is unavailable.
# BEGIN KAS OWNERSHIP LEDGER V1
# Creation-only evidence. A legacy resource is NEVER retroactively claimed.
# The lifecycle lock above serializes all writes; entries are atomically replaced
# in /opt (same filesystem), private 0600 and never shell-sourced/evaluated.
KAS_OWNER_DIR=/opt/etc/keenetic-auto-setup
KAS_OWNER_FILE="$KAS_OWNER_DIR/ownership.v1"
kas_ledger_valid() {
    [ -f "$KAS_OWNER_FILE" ] && [ ! -L "$KAS_OWNER_FILE" ] || return 1
    [ "$(head -n 1 "$KAS_OWNER_FILE" 2>/dev/null)" = KAS_OWNERSHIP_V1 ] || return 1
    awk '
        NR == 1 { next }
        /^owned[|]proxy[|]Proxy[0-9]+$/ { next }
        /^owned[|]policy[|]bypass_wa$/ { next }
        /^enabled[|]dns[|]intercept$/ { next }
        /^owned[|]package[|](mihomo|magitrickle)$/ { next }
        /^owned[|]repository[|]magitrickle.conf$/ { next }
        /^owned[|]hook[|]020-bypass_wa.sh$/ { next }
        /^owned[|]watchdog[|](binary|wrapper)$/ { next }
        /^owned[|]service[|]S00ubifs$/ { next }
        { exit 1 }
    ' "$KAS_OWNER_FILE"
}
kas_ledger_init() {
    if [ -L "$KAS_OWNER_DIR" ] || { [ -e "$KAS_OWNER_DIR" ] && [ ! -d "$KAS_OWNER_DIR" ]; }; then
        return 1
    fi
    if [ ! -d "$KAS_OWNER_DIR" ]; then
        (umask 077; mkdir "$KAS_OWNER_DIR") || return 1
    fi
    if [ ! -e "$KAS_OWNER_FILE" ] && [ ! -L "$KAS_OWNER_FILE" ]; then
        (umask 077; printf 'KAS_OWNERSHIP_V1\n' > "$KAS_OWNER_FILE") || return 1
    fi
    kas_ledger_valid || return 1
    chmod 600 "$KAS_OWNER_FILE" || return 1
    log "Ownership ledger ready: $KAS_OWNER_FILE (new creations only)"
}
kas_ledger_record() {
    [ "$#" -eq 3 ] || return 1
    _ko_group=$1
    _ko_kind=$2
    _ko_value=$3
    case "$_ko_group|$_ko_kind|$_ko_value" in
        owned\|proxy\|Proxy*)
            _ko_num=${_ko_value#Proxy}
            case "$_ko_num" in ''|*[!0-9]*) return 1 ;; esac
            ;;
        owned\|policy\|bypass_wa|enabled\|dns\|intercept|\
        owned\|package\|mihomo|owned\|package\|magitrickle|\
        owned\|repository\|magitrickle.conf|owned\|repository\|kas-mt-arch.conf|\
        owned\|hook\|020-bypass_wa.sh|\
        owned\|watchdog\|binary|owned\|watchdog\|wrapper|owned\|service\|S00ubifs) ;;
        *) return 1 ;;
    esac
    kas_ledger_valid || return 1
    _ko_line="$_ko_group|$_ko_kind|$_ko_value"
    # Exact-line dedup; no ownership escalation on repeat installs.
    grep -Fqx "$_ko_line" "$KAS_OWNER_FILE" && return 0
    _ko_stage=$(umask 077; mktemp "$KAS_OWNER_DIR/.ownership.XXXXXXXX") || return 1
    if ! cat "$KAS_OWNER_FILE" > "$_ko_stage" ||
       ! printf '%s\n' "$_ko_line" >> "$_ko_stage" ||
       ! chmod 600 "$_ko_stage" ||
       ! mv -f "$_ko_stage" "$KAS_OWNER_FILE"; then
        rm -f "$_ko_stage" 2>/dev/null || true
        return 1
    fi
    log "Ownership recorded: $_ko_line"
}
# END KAS OWNERSHIP LEDGER V1
kas_ledger_init || err "Cannot initialize verified ownership ledger; installation aborted before packages/router mutations."
# Save original package membership. Installed/reused packages are NEVER claimed.
KAS_PKG_BEFORE=$(opkg list-installed 2>/dev/null) ||
    err "Cannot capture pre-install OPKG inventory for ownership ledger."
kas_package_was_absent() {
    ! printf '%s\n' "$KAS_PKG_BEFORE" | grep -Eq "^$1[[:space:]]"
}

PROXY_FRESH_ENTWARE=0
PROXY_CREATED_THIS_RUN=0
PROXY_RESTORE_PENDING=""
detect_fresh_entware_stack() {
    _fs_packages=$(opkg list-installed 2>/dev/null) || return 1
    if printf '%s\n' "$_fs_packages" | grep -Eq '^(mihomo|magitrickle) '; then
        return 1
    fi
    for _fs_path in /opt/bin/mihomo /opt/sbin/mihomo \
        /opt/bin/magitrickled /opt/etc/init.d/S28mihomo \
        /opt/etc/init.d/S99mihomo \
        /opt/etc/init.d/S99magitrickle \
        /opt/bin/mihomo_watchdog.sh \
        /opt/etc/cron.5mins/mihomo_watchdog \
        /opt/etc/ndm/netfilter.d/020-bypass_wa.sh; do
        [ ! -e "$_fs_path" ] && [ ! -L "$_fs_path" ] || return 1
    done
    # Missing or empty YAML only. Never infer freshness from a short but
    # nonempty config: it may be a deliberately small user profile.
    [ ! -s /opt/etc/mihomo/config.yaml ] || return 1
    [ ! -L /opt/etc/mihomo/config.yaml ] || return 1
    mp_stopped || return 1
    command -v netstat >/dev/null 2>&1 || return 1
    _fs_listeners=$(netstat -tln 2>/dev/null) || return 1
    # Don't toggle a proxy if another daemon is already serving port 7890.
    if printf '%s\n' "$_fs_listeners" | awk '$4 ~ /[.:]7890$/ { found=1 } END { exit !found }'; then
        return 1
    fi
    return 0
}
if detect_fresh_entware_stack; then
    PROXY_FRESH_ENTWARE=1
    log "Fresh Entware project stack detected before package installation; existing canonical Proxy0 may be safely reactivated after hook delivery"
else
    log "Existing or unverified Entware project stack; automatic reactivation of reused ProxyN is disabled"
fi
# ---------------------------
# OPKG UPDATE
# ---------------------------
# BEGIN MAGITRICKLE FEED PROBE v1
# A MagiTrickle feed outage alone must not abort the whole install before the
# MagiTrickle section below can try its pinned fallback. Probe only the
# MagiTrickle feed URLs; return 0 when every MagiTrickle feed URL is
# unreachable (so the failure is attributable to that feed, not verified for
# other feeds — a real Entware outage still surfaces at the strict base
# package installs immediately after this step).
mt_feed_unreachable() {
    [ -e /opt/etc/opkg/magitrickle.conf ] || return 1
    _mtfu_urls=$(awk '$1 == "src/gz" { print $3 }' /opt/etc/opkg/magitrickle.conf 2>/dev/null)
    [ -n "$_mtfu_urls" ] || return 1
    for _mtfu_url in $_mtfu_urls; do
        if command -v curl >/dev/null 2>&1; then
            if curl -fsS --connect-timeout 4 --max-time 10 -o /dev/null "$_mtfu_url/Packages.gz" ||
               curl -fsS --connect-timeout 4 --max-time 10 -o /dev/null "$_mtfu_url/Packages"; then
                return 1
            fi
        elif command -v wget >/dev/null 2>&1; then
            if wget -q -T 10 -O /dev/null "$_mtfu_url/Packages.gz" ||
               wget -q -T 10 -O /dev/null "$_mtfu_url/Packages"; then
                return 1
            fi
        else
            return 1
        fi
    done
    return 0
}

log "Updating opkg..."
if retry opkg update; then
    :
else
    if ! opkg list-installed 2>/dev/null | grep -q "^magitrickle " &&
       mt_feed_unreachable; then
        warn "opkg update failed while every MagiTrickle feed URL is unreachable and MagiTrickle is not installed; continuing so the MagiTrickle section can use its pinned fallback"
    else
        err "opkg update failed"
    fi
fi
# END MAGITRICKLE FEED PROBE v1

# ---------------------------
# BASE PACKAGES (strict install)
# ---------------------------
log "Installing base packages..."

pkg_is_installed() {
    case "$1" in
        curl|jq|nano)
            command -v "$1" >/dev/null 2>&1
            ;;
        *)
            opkg list-installed 2>/dev/null | grep -q "^$1 "
            ;;
    esac
}

pkg_ensure() {
    _pkg="$1"
    if pkg_is_installed "$_pkg"; then
        log "$_pkg already installed"
        return 0
    fi
    log "Installing $_pkg..."
    opkg install "$_pkg" || err "Failed to install $_pkg"
}

pkg_ensure ca-bundle
pkg_ensure curl
pkg_ensure jq
pkg_ensure iptables
pkg_ensure nano
pkg_ensure cron

command -v jq >/dev/null 2>&1 || err "jq not available after install"

# ---------------------------
# PROJECT FILE DELIVERY
# ---------------------------
# A live field install saw raw.githubusercontent.com reset the connection after
# earlier GitHub downloads had already succeeded. Project-managed helper scripts
# therefore use a bounded multi-transport delivery chain:
#   1) raw.githubusercontent.com via curl (3 attempts)
#   2) the same raw URL via wget (3 attempts, when wget exists)
#   3) GitHub Contents API raw media via api.github.com (3 attempts)
#
# Every candidate is downloaded to /tmp first, must be a non-empty /bin/sh
# script and pass sh -n, then is copied beside the destination and committed
# with a same-filesystem rename. A failed transfer never truncates an already
# installed project file.
PROJECT_API_CONTENTS="https://api.github.com/repos/saymer-alt/keenetic-auto-setup/contents"
# Pin the contents of each project script downloaded by this installer.
KAS_BYPASS_HOOK_SHA256="b36ae2308edd3f4a62a3c91cd698342a4bec9d8d9262aaba935b6b5232226a8c"
KAS_S00UBIFS_SHA256="e597d96154c1775b7b0a9cb916ba62401dc51b29ac20da78aaf1e321ccddf9fe"
KAS_WATCHDOG_SHA256="af7a1b10423cd24aaa41d1f14b367b36989521301f40ccbdacfd11c6aec53822"

# BEGIN KAS TRUSTED DIRECTORY
# Ported KeeneticOS ships /bin/sh but no firmware BusyBox. On those
# builds the normal root-managed Entware executable is the trust base.
kas_busybox() {
    if [ -x /bin/busybox ]; then
        /bin/busybox "$@"
    else
        /opt/bin/busybox "$@"
    fi
}
# The firmware may mount /opt or provide a symlink to Entware. Use the
# validated physical path and reject writable ancestors and links below it.
kas_trusted_directory() {
    kas_path=$1
    kas_opt=$2
    case "$kas_path" in "$kas_opt"/*) ;; *) return 1 ;; esac
    kas_real=$(kas_busybox readlink -f "$kas_opt") || return 1
    case "$kas_real" in /*) ;; *) return 1 ;; esac
    [ "$kas_real" != / ] || return 1
    kas_parent=
    kas_tail="${kas_real#"$kas_parent"/}${kas_path#"$kas_opt"}"
    while :; do
        [ ! -L "${kas_parent:-/}" ] && [ -d "${kas_parent:-/}" ] || return 1
        kas_immutable=0
        if [ -z "$kas_parent" ] && kas_busybox awk '
            $2=="/" { roots++; if ($3=="squashfs" && $4 ~ /(^|,)ro(,|$)/) readonly=1 }
            END { exit !(roots==1 && readonly) }
        ' /proc/self/mounts; then
            kas_immutable=1
        fi
        LC_ALL=C kas_busybox ls -ldn "${kas_parent:-/}" 2>/dev/null |
            kas_busybox awk -v owner=0 -v immutable="$kas_immutable" '
                NR==1 && $1 ~ /^d/ && $3==owner &&
                    (immutable || (substr($1,6,1)!="w" && substr($1,9,1)!="w")) { safe=1 }
                END { exit !(NR==1 && safe) }
            ' || return 1
        [ -n "$kas_tail" ] || break
        kas_component=${kas_tail%%/*}
        case "$kas_component" in ''|.|..) return 1 ;; esac
        kas_parent="$kas_parent/$kas_component"
        case "$kas_tail" in */*) kas_tail=${kas_tail#*/} ;; *) kas_tail= ;; esac
    done
    kas_trusted_path=$kas_parent
}
# END KAS TRUSTED DIRECTORY


project_script_candidate_ok() {
    _psc_file="$1"
    [ -s "$_psc_file" ] || return 1
    [ "$(head -n 1 "$_psc_file" 2>/dev/null)" = "#!/bin/sh" ] || return 1
    sh -n "$_psc_file" >/dev/null 2>&1 || return 1
    [ -n "${2:-}" ] || return 0
    _psc_digest=$(sha256sum < "$_psc_file") || return 1
    [ "${_psc_digest%% *}" = "$2" ]
}

# Reuse a project script already present at its destination without a second
# download only when it is a regular, executable file that passes the same
# validator as a freshly downloaded candidate, including the mandatory digest
# pin. Any miss (missing file, link, wrong revision, no sha256sum) falls back
# to the download path, which stays fail-closed.
project_script_reuse_pinned() {
    _psr_file="$1"
    _psr_digest="${2:-}"
    [ -n "$_psr_digest" ] || return 1
    [ -f "$_psr_file" ] || return 1
    [ ! -L "$_psr_file" ] || return 1
    [ -x "$_psr_file" ] || return 1
    project_script_candidate_ok "$_psr_file" "$_psr_digest"
}

# Invalidate each attempt, including retries within one transport. A successful
# attempt that writes nothing must not inherit a failed attempt's valid prefix.
project_script_transfer() {
    _pst_dest="$1"
    shift
    rm -f "$_pst_dest" || return 1
    if "$@"; then
        return 0
    fi
    rm -f "$_pst_dest"
    return 1
}

project_script_curl_retry() {
    _pc_url="$1"
    _pc_dest="$2"
    _pc_api="${3:-0}"

    if [ "$_pc_api" -eq 1 ]; then
        if retry_silent project_script_transfer "$_pc_dest" curl -fsSL \
            --connect-timeout 5 --max-time 20 \
            -H "Accept: application/vnd.github.raw+json" \
            -H "X-GitHub-Api-Version: 2022-11-28" \
            "$_pc_url" -o "$_pc_dest"; then
            return 0
        fi
        project_script_transfer "$_pc_dest" curl -fsSL \
            --connect-timeout 5 --max-time 20 -4 --curves X25519 \
            -H "Accept: application/vnd.github.raw+json" \
            -H "X-GitHub-Api-Version: 2022-11-28" \
            "$_pc_url" -o "$_pc_dest"
    else
        if retry_silent project_script_transfer "$_pc_dest" curl -fsSL \
            --connect-timeout 5 --max-time 20 \
            "$_pc_url" -o "$_pc_dest"; then
            return 0
        fi
        project_script_transfer "$_pc_dest" curl -fsSL \
            --connect-timeout 5 --max-time 20 -4 --curves X25519 \
            "$_pc_url" -o "$_pc_dest"
    fi
}

project_script_download() {
    _psd_rel="$1"
    _psd_dest="$2"
    _psd_digest="${3:-}"
    _psd_tmp="$TMP_DIR/.keenetic-auto-setup-download.$$"
    _psd_stage="${_psd_dest}.new.$$"
    _psd_raw="$PROJECT_RAW_BASE/$_psd_rel"
    _psd_api="$PROJECT_API_CONTENTS/$_psd_rel?ref=$PROJECT_REF"

    rm -f "$_psd_tmp" "$_psd_stage" 2>/dev/null || return 1

    if project_script_curl_retry "$_psd_raw" "$_psd_tmp"; then
        if project_script_candidate_ok "$_psd_tmp" "$_psd_digest"; then
            :
        else
            rm -f "$_psd_tmp" || return 1
            if command -v wget >/dev/null 2>&1; then
                warn "raw/curl returned an invalid script candidate for $_psd_rel; trying wget fallback"
            else
                warn "raw/curl returned an invalid script candidate for $_psd_rel; wget unavailable, trying GitHub Contents API fallback"
            fi
        fi
    else
        # curl may leave a partial non-empty file after a reset; never let that
        # suppress the next transport.
        rm -f "$_psd_tmp" || return 1
        if command -v wget >/dev/null 2>&1; then
            warn "raw/curl failed after bounded retries for $_psd_rel; trying wget fallback"
        else
            warn "raw/curl failed after bounded retries for $_psd_rel; wget unavailable, trying GitHub Contents API fallback"
        fi
    fi

    if [ ! -s "$_psd_tmp" ] && command -v wget >/dev/null 2>&1; then
        rm -f "$_psd_tmp" || return 1
        if retry_silent project_script_transfer "$_psd_tmp" wget -qO "$_psd_tmp" -T 20 "$_psd_raw"; then
            if project_script_candidate_ok "$_psd_tmp" "$_psd_digest"; then
                :
            else
                warn "raw/wget returned an invalid script candidate for $_psd_rel; trying GitHub Contents API fallback"
                rm -f "$_psd_tmp" || return 1
            fi
        else
            rm -f "$_psd_tmp" || return 1
            warn "raw/wget failed after 3 attempts for $_psd_rel; trying GitHub Contents API fallback"
        fi
    fi

    if [ ! -s "$_psd_tmp" ]; then
        rm -f "$_psd_tmp" || return 1
        if project_script_curl_retry "$_psd_api" "$_psd_tmp" 1; then
            if ! project_script_candidate_ok "$_psd_tmp" "$_psd_digest"; then
                warn "GitHub Contents API returned an invalid script candidate for $_psd_rel"
                rm -f "$_psd_tmp" || return 1
            fi
        else
            # Syntax-valid partial content is still invalid after transport failure.
            rm -f "$_psd_tmp" "$_psd_stage" 2>/dev/null || true
            return 1
        fi
    fi

    if ! project_script_candidate_ok "$_psd_tmp" "$_psd_digest"; then
        rm -f "$_psd_tmp" "$_psd_stage" 2>/dev/null || true
        return 1
    fi

    _psd_dir=${_psd_dest%/*}
    [ "$_psd_dir" = "$_psd_dest" ] && _psd_dir="."
    mkdir -p "$_psd_dir" || {
        rm -f "$_psd_tmp" "$_psd_stage" 2>/dev/null || true
        return 1
    }

    if ! cp -f "$_psd_tmp" "$_psd_stage" || ! project_script_candidate_ok "$_psd_stage" "$_psd_digest"; then
        rm -f "$_psd_tmp" "$_psd_stage" 2>/dev/null || true
        return 1
    fi
    if ! mv -f "$_psd_stage" "$_psd_dest"; then
        rm -f "$_psd_tmp" "$_psd_stage" 2>/dev/null || true
        return 1
    fi

    rm -f "$_psd_tmp" 2>/dev/null || true
    return 0
}

fetch_url_text() {
    _fut_url="$1"
    _fut_out=""

    if command -v curl >/dev/null 2>&1; then
        _fut_out=$(retry_silent curl -fsSL --connect-timeout 5 --max-time 20 "$_fut_url") || _fut_out=""
        if [ -z "$_fut_out" ]; then
            _fut_out=$(curl -fsSL --connect-timeout 5 --max-time 20 -4 --curves X25519 "$_fut_url" 2>/dev/null) || _fut_out=""
        fi
        if [ -n "$_fut_out" ]; then
            printf '%s' "$_fut_out"
            return 0
        fi
    fi

    if command -v wget >/dev/null 2>&1; then
        _fut_out=$(retry_silent wget -qO- -T 20 "$_fut_url") || _fut_out=""
        if [ -n "$_fut_out" ]; then
            printf '%s' "$_fut_out"
            return 0
        fi
    fi

    return 1
}

# Only interactive terminals receive per-attempt feedback. Unattended logs
# retain one status line per exhausted transport rather than each curl error.
installer_asset_feedback() {
    [ -t 2 ] || return 0
    printf '[setup] %s\n' "$*" >&2
}

installer_asset_retry_curl() {
    _iar_url="$1"
    _iar_dest="$2"
    _iar_attempt=1
    while [ "$_iar_attempt" -le 3 ]; do
        installer_asset_feedback "Download ${_iar_dest##*/}: curl attempt $_iar_attempt/3 (cap $ASSET_DOWNLOAD_MAX_TIME seconds; low speed < ${ASSET_DOWNLOAD_LOW_SPEED_LIMIT} B/s for ${ASSET_DOWNLOAD_LOW_SPEED_TIME}s aborts); percent shown while receiving bytes"
        _iar_ok=1
        if [ -t 2 ]; then
            if curl -fL --progress-bar --connect-timeout 5 --max-time "$ASSET_DOWNLOAD_MAX_TIME" --speed-limit "$ASSET_DOWNLOAD_LOW_SPEED_LIMIT" --speed-time "$ASSET_DOWNLOAD_LOW_SPEED_TIME" "$_iar_url" -o "$_iar_dest"; then
                _iar_ok=0
            fi
        else
            if curl -fL --connect-timeout 5 --max-time "$ASSET_DOWNLOAD_MAX_TIME" --speed-limit "$ASSET_DOWNLOAD_LOW_SPEED_LIMIT" --speed-time "$ASSET_DOWNLOAD_LOW_SPEED_TIME" "$_iar_url" -o "$_iar_dest" 2>/dev/null; then
                _iar_ok=0
            fi
        fi
        if [ "$_iar_ok" -eq 0 ] && [ -s "$_iar_dest" ]; then
            installer_asset_feedback "Download ${_iar_dest##*/}: curl completed"
            return 0
        fi
        installer_asset_feedback "Download ${_iar_dest##*/}: curl attempt $_iar_attempt/3 failed"
        # Each attempt starts with a clean destination, even for a non-TTY.
        rm -f "$_iar_dest" || return 1
        [ "$_iar_attempt" -ge 3 ] || sleep 2
        _iar_attempt=$((_iar_attempt + 1))
    done
    return 1
}

installer_asset_retry_wget() {
    _irw_url="$1"
    _irw_dest="$2"
    _irw_attempt=1
    # wget -T bounds connect/read gaps only: a trickling server keeps one
    # attempt alive indefinitely because every read arrives before -T fires.
    # When the BusyBox/GNU timeout applet exists, each attempt additionally
    # runs under a hard wall-clock budget; without it the per-read timeout
    # stays the only bound and the feedback says so honestly (issue #89).
    _irw_wrap=""
    if command -v timeout >/dev/null 2>&1; then
        _irw_wrap="timeout $ASSET_DOWNLOAD_MAX_TIME"
    fi
    while [ "$_irw_attempt" -le 3 ]; do
        if [ -n "$_irw_wrap" ]; then
            installer_asset_feedback "Download ${_irw_dest##*/}: wget attempt $_irw_attempt/3 (wall-clock budget $ASSET_DOWNLOAD_MAX_TIME seconds)"
        else
            installer_asset_feedback "Download ${_irw_dest##*/}: wget attempt $_irw_attempt/3 (per-read timeout $ASSET_DOWNLOAD_LOW_SPEED_TIME seconds; no wall-clock cap available)"
        fi
        _irw_ok=1
        # BusyBox wget lacks portable --progress=bar. Its native TTY
        # progress is shown when available; redirected output stays quiet.
        if [ -t 2 ]; then
            if $_irw_wrap wget -O "$_irw_dest" -T "$ASSET_DOWNLOAD_LOW_SPEED_TIME" "$_irw_url"; then
                _irw_ok=0
            fi
        else
            if $_irw_wrap wget -qO "$_irw_dest" -T "$ASSET_DOWNLOAD_LOW_SPEED_TIME" "$_irw_url" 2>/dev/null; then
                _irw_ok=0
            fi
        fi
        if [ "$_irw_ok" -eq 0 ] && [ -s "$_irw_dest" ]; then
            installer_asset_feedback "Download ${_irw_dest##*/}: wget completed"
            return 0
        fi
        installer_asset_feedback "Download ${_irw_dest##*/}: wget attempt $_irw_attempt/3 failed"
        rm -f "$_irw_dest" || return 1
        [ "$_irw_attempt" -ge 3 ] || sleep 2
        _irw_attempt=$((_irw_attempt + 1))
    done
    return 1
}

download_url_file() {
    _duf_url="$1"
    _duf_dst="$2"

    rm -f "$_duf_dst" 2>/dev/null || true

    if command -v curl >/dev/null 2>&1; then
        if installer_asset_retry_curl "$_duf_url" "$_duf_dst"; then
            [ -s "$_duf_dst" ] && return 0
        fi
        rm -f "$_duf_dst" 2>/dev/null || true
        installer_asset_feedback "Download ${_duf_dst##*/}: IPv4/X25519 attempt 1/1"
        if [ -t 2 ]; then
            if curl -fL --progress-bar --connect-timeout 5 --max-time "$ASSET_DOWNLOAD_MAX_TIME" --speed-limit "$ASSET_DOWNLOAD_LOW_SPEED_LIMIT" --speed-time "$ASSET_DOWNLOAD_LOW_SPEED_TIME" -4 --curves X25519 "$_duf_url" -o "$_duf_dst"; then
                [ -s "$_duf_dst" ] && return 0
            fi
        else
            if curl -fL --connect-timeout 5 --max-time "$ASSET_DOWNLOAD_MAX_TIME" --speed-limit "$ASSET_DOWNLOAD_LOW_SPEED_LIMIT" --speed-time "$ASSET_DOWNLOAD_LOW_SPEED_TIME" -4 --curves X25519 "$_duf_url" -o "$_duf_dst" 2>/dev/null; then
                [ -s "$_duf_dst" ] && return 0
            fi
        fi
        rm -f "$_duf_dst" 2>/dev/null || true
    fi

    if command -v wget >/dev/null 2>&1; then
        warn "curl download failed after 3 attempts; trying wget fallback"
        if installer_asset_retry_wget "$_duf_url" "$_duf_dst"; then
            [ -s "$_duf_dst" ] && return 0
        fi
        rm -f "$_duf_dst" 2>/dev/null || true
    fi

    return 1
}

# GitHub Release browser downloads may fail on a router/CDN path even when the
# Release API metadata was reachable. Try the SAME selected IPK by its API asset
# ID before accepting the larger/different Entware feed package.
# Never use a caller-provided URL or an unverified ID; only the exact release
# metadata asset selected by the shared ABI/version/URL selector is eligible.
installer_asset_api_curl() {
    _iac_dest="$1"
    shift
    if [ -t 2 ]; then
        curl -fL --progress-bar --connect-timeout 5 --max-time "$ASSET_DOWNLOAD_MAX_TIME" --speed-limit "$ASSET_DOWNLOAD_LOW_SPEED_LIMIT" --speed-time "$ASSET_DOWNLOAD_LOW_SPEED_TIME" \
            "$@" -o "$_iac_dest"
    else
        curl -fLsS --connect-timeout 5 --max-time "$ASSET_DOWNLOAD_MAX_TIME" --speed-limit "$ASSET_DOWNLOAD_LOW_SPEED_LIMIT" --speed-time "$ASSET_DOWNLOAD_LOW_SPEED_TIME" \
            "$@" -o "$_iac_dest" 2>/dev/null
    fi
}

download_mihomo_release_asset_api() {
    _dma_selected="$1"
    _dma_dst="$2"
    [ -n "$ASSETS_JSON" ] || return 1
    _dma_name=$(basename "$_dma_selected")

    _dma_meta=$(printf '%s\n' "$ASSETS_JSON" | jq -er \
        --arg selected "$_dma_selected" --arg filename "$_dma_name" '
        if type != "object" or (.tag_name != "latest") or (.assets | type) != "array"
        then error("release metadata") else . end
        | [.assets[] | select(
            .browser_download_url == $selected and .name == $filename
            and .state == "uploaded"
            and (.id | type) == "number" and (.id > 0) and (.id == (.id | floor))
            and (.size | type) == "number" and (.size > 0) and (.size == (.size | floor))
            and ((.digest == null) or
                 ((.digest | type) == "string" and (.digest | test("^sha256:[0-9a-f]{64}$"))))
        )] as $matches
        | if ($matches | length) == 1 then $matches[0] else error("asset identity") end
        | "\(.id) \(.size) \(.digest // "-")"
    ' 2>/dev/null) || return 1

    # jq validated these fields as decimal integers or a strict SHA256 digest.
    # Word splitting is intentional; no field can contain whitespace/globs.
    set -- $_dma_meta
    [ "$#" -eq 3 ] || return 1
    _dma_id="$1"
    _dma_size="$2"
    _dma_digest="$3"
    case "$_dma_id:$_dma_size" in *[!0-9:]*|:*|*:) return 1 ;; esac

    _dma_api="https://api.github.com/repos/$REPO_OWNER/$REPO_NAME/releases/assets/$_dma_id"
    rm -f "$_dma_dst" || return 1

    installer_asset_feedback "$_dma_name: GitHub Asset API attempt 1/2"
    if ! installer_asset_api_curl "$_dma_dst" \
        -H "Accept: application/octet-stream" \
        -H "X-GitHub-Api-Version: 2022-11-28" \
        "$_dma_api"; then
        installer_asset_feedback "$_dma_name: Asset API attempt 1/2 failed; trying IPv4/X25519"
        # Discard partial data before retrying with the router TLS workaround.
        rm -f "$_dma_dst" || return 1
        installer_asset_feedback "$_dma_name: GitHub Asset API attempt 2/2 (IPv4/X25519)"
        if ! installer_asset_api_curl "$_dma_dst" -4 --curves X25519 \
            -H "Accept: application/octet-stream" \
            -H "X-GitHub-Api-Version: 2022-11-28" \
            "$_dma_api"; then
            installer_asset_feedback "$_dma_name: GitHub Asset API attempt 2/2 failed"
            rm -f "$_dma_dst"
            return 1
        fi
    fi

    _dma_actual=$(wc -c < "$_dma_dst" 2>/dev/null | tr -d '[:space:]') || _dma_actual=""
    if [ "$_dma_actual" != "$_dma_size" ]; then
        installer_asset_feedback "$_dma_name: downloaded size does not match asset metadata"
        rm -f "$_dma_dst"
        return 1
    fi

    if [ "$_dma_digest" != "-" ]; then
        if ! command -v sha256sum >/dev/null 2>&1; then
            rm -f "$_dma_dst"
            return 1
        fi
        _dma_actual_sha=$(sha256sum "$_dma_dst" 2>/dev/null | awk '{print $1}') || _dma_actual_sha=""
        _dma_expected_sha=$(printf '%s' "$_dma_digest" | cut -c 8-)
        if [ "$_dma_actual_sha" != "$_dma_expected_sha" ]; then
            installer_asset_feedback "$_dma_name: downloaded SHA256 does not match asset metadata"
            rm -f "$_dma_dst"
            return 1
        fi
    fi

    installer_asset_feedback "$_dma_name: project IPK verified"
    return 0
}

# BEGIN SMALL TRANSFER RESILIENCE v1 (small-transfer tracking)
# FIELD KN-1010: an intermittent resolver failed every silent attempt of the
# MagiTrickle repository helper download and the installer aborted without
# naming the cause. This helper is for small script/metadata payloads only:
# bounded 20s attempts, per-attempt feedback on interactive terminals only
# (persistent logs stay quiet per attempt per docs/18-output-colors.md), at
# most ONE documented IPv4/X25519 compatibility attempt, and an explicit
# final transport classification (DNS/TLS/HTTP/timeout/truncated/empty).
# Never downgrades TLS, never uses HTTP, never touches resolver configuration
# or adds unverified mirrors; the caller checks shell syntax before execution.
small_transfer_reason() {
    _str_rc="$1"
    case "$_str_rc" in
        1)  echo "unsupported or disallowed protocol (curl 1)" ;;
        6)  echo "DNS resolution failed (curl 6; intermittent resolver, wrong resolver or no route to the resolver)" ;;
        7)  echo "connection refused (curl 7)" ;;
        22) echo "HTTP error >= 400 (curl 22)" ;;
        28) echo "timed out (curl 28)" ;;
        18) echo "transfer truncated (curl 18; partial payload only)" ;;
        35|51|58|60|64|66|77|80|82|83|90|91) echo "TLS/certificate error (curl $_str_rc); do NOT retry with -k, check ca-bundle and time" ;;
        52) echo "empty reply from server (curl 52)" ;;
        *)  echo "transport error (curl exit $_str_rc)" ;;
    esac
}

small_transfer_attempt_feedback() {
    # Interactive terminals see per-attempt progress; redirects and persistent
    # logs keep the quiet-per-attempt download contract.
    [ -t 2 ] || return 0
    printf '[setup] %s\n' "$*" >&2
}

download_small_file_bounded() {
    _dsf_url="$1"
    _dsf_dst="$2"
    _dsf_last_reason=""
    _dsf_curl_reason=""

    rm -f "$_dsf_dst" 2>/dev/null || true

    case "$_dsf_url" in
        https://*) ;;
        *) warn "Download of ${_dsf_dst##*/} refused: HTTPS required"; return 1 ;;
    esac

    if command -v curl >/dev/null 2>&1; then
        _dsf_try=1
        while [ "$_dsf_try" -le 3 ]; do
            small_transfer_attempt_feedback "Download ${_dsf_dst##*/}: curl attempt $_dsf_try/3 (budget ${SMALL_TRANSFER_MAX_TIME}s)"
            rm -f "$_dsf_dst" 2>/dev/null || true
            _dsf_rc=0
            curl -q -fLsS --proto =https --proto-redir =https --connect-timeout 5 --max-time "$SMALL_TRANSFER_MAX_TIME" \
                "$_dsf_url" -o "$_dsf_dst" 2>/dev/null || _dsf_rc=$?
            if [ "$_dsf_rc" -eq 0 ] && [ -s "$_dsf_dst" ]; then
                return 0
            fi
            if [ "$_dsf_rc" -eq 0 ]; then
                _dsf_last_reason="transport returned an empty payload"
                _dsf_curl_reason="$_dsf_last_reason"
            else
                _dsf_last_reason=$(small_transfer_reason "$_dsf_rc")
                _dsf_curl_reason="$_dsf_last_reason"
                small_transfer_attempt_feedback "Download ${_dsf_dst##*/}: attempt $_dsf_try/3 failed - $_dsf_last_reason"
            fi
            [ "$_dsf_try" -ge 3 ] || sleep 2
            _dsf_try=$((_dsf_try + 1))
        done
        # One documented compatibility retry for OpenSSL 3.5+ hybrid-PQ
        # ClientHello paths (same convention as project_script_curl_retry).
        small_transfer_attempt_feedback "Download ${_dsf_dst##*/}: IPv4/X25519 attempt 1/1"
        rm -f "$_dsf_dst" 2>/dev/null || true
        _dsf_rc=0
        curl -q -fLsS --proto =https --proto-redir =https --connect-timeout 5 --max-time "$SMALL_TRANSFER_MAX_TIME" -4 --curves X25519 \
            "$_dsf_url" -o "$_dsf_dst" 2>/dev/null || _dsf_rc=$?
        if [ "$_dsf_rc" -eq 0 ] && [ -s "$_dsf_dst" ]; then
            return 0
        fi
        if [ "$_dsf_rc" -eq 0 ]; then
            _dsf_last_reason="transport returned an empty payload"
            _dsf_curl_reason="$_dsf_last_reason"
        else
            _dsf_last_reason=$(small_transfer_reason "$_dsf_rc")
            _dsf_curl_reason="$_dsf_last_reason"
        fi
        rm -f "$_dsf_dst" 2>/dev/null || true
    fi

    # BusyBox wget follows redirects and cannot enforce this policy. Use
    # the fallback only when wget can disable redirects and local config.
    if wget --no-config --max-redirect=0 --tries=1 --version >/dev/null 2>&1; then
        small_transfer_attempt_feedback "Download ${_dsf_dst##*/}: wget fallback (3 attempts)"
        _dsf_wtry=1
        while [ "$_dsf_wtry" -le 3 ]; do
            rm -f "$_dsf_dst" 2>/dev/null || true
            if wget --no-config --max-redirect=0 --tries=1 -qO "$_dsf_dst" -T "$SMALL_TRANSFER_MAX_TIME" "$_dsf_url" 2>/dev/null &&
               [ -s "$_dsf_dst" ]; then
                return 0
            fi
            [ "$_dsf_wtry" -ge 3 ] || sleep 2
            _dsf_wtry=$((_dsf_wtry + 1))
        done
        # Keep the explicit curl classification as the primary cause; the wget
        # result is appended, never a replacement.
        if [ -n "$_dsf_curl_reason" ]; then
            _dsf_last_reason="$_dsf_curl_reason; wget fallback also failed"
        else
            _dsf_last_reason="wget fallback failed (wget exit codes are not portable across BusyBox/Entware)"
        fi
        rm -f "$_dsf_dst" 2>/dev/null || true
    fi

    rm -f "$_dsf_dst" 2>/dev/null || true
    warn "Download of ${_dsf_dst##*/} failed: ${_dsf_last_reason:-transport error}"
    return 1
}
# END SMALL TRANSFER RESILIENCE v1

# ---------------------------
# SYSTEM INFO
# ---------------------------
log "Router: $(ndmc -c "show version" 2>/dev/null | grep -Ei 'model|hw id' | head -1 || echo "unknown")"
log "Free space on /opt: $(df -h /opt 2>/dev/null | awk 'NR==2 {print $4}' || echo "unknown")"

# ---------------------------
# bypass_wa policy
# ---------------------------
log "Configuring bypass_wa..."

_kas_policy_before=$(ndmc -c "show ip policy" 2>/dev/null) ||
    err "Cannot read policy list; refusing to guess ownership before mutation."
if ! printf '%s\n' "$_kas_policy_before" | grep -wq 'bypass_wa'; then
    if ndmc -c "ip policy bypass_wa" >/dev/null 2>&1; then
        ndmc -c "ip policy bypass_wa description bypass_wa" >/dev/null 2>&1 ||
            err "Cannot describe newly created bypass_wa policy."
        _kas_policy_after=$(ndmc -c "show ip policy" 2>/dev/null) ||
            err "Cannot verify new bypass_wa policy."
        printf '%s\n' "$_kas_policy_after" | grep -wq 'bypass_wa' ||
            err "New bypass_wa policy not verified."
        kas_ledger_record owned policy bypass_wa ||
            err "Created bypass_wa policy but cannot record ownership; stop for audit."
    else
        warn "Failed to create bypass_wa policy"
    fi
fi

# ---------------------------
# DNS TRANSIT INTERCEPTION
# ---------------------------
# Clients' classic (port 53) DNS must go through Keenetic's DNS proxy so
# MagiTrickle sees every query and can classify routes. Enabling transit
# interception redirects queries addressed straight to external resolvers
# into the system DNS profile instead of letting them bypass the router.
# This is not a DoH/DoT protection: encrypted DNS is not affected.
log "Configuring DNS transit interception..."

if ndmc -c "show running-config" 2>/dev/null | grep -q "intercept enable"; then
    log "DNS transit interception already enabled, skipping"
else
    if ! ndmc -c "dns-proxy intercept enable" >/dev/null 2>&1; then
        err "Failed to enable required DNS transit interception"
    fi
    ndmc -c "system configuration save" >/dev/null 2>&1 || warn "Failed to save DNS transit interception immediately"
    # Critical persistent mutation: do not continue a long install after a
    # command that appeared to succeed but did not take effect.
    if ! ndmc -c "show running-config" 2>/dev/null | grep -q "intercept enable"; then
        err "DNS transit interception did not appear in running-config after enable; installation cannot satisfy the MagiTrickle DNS contract"
    fi
    kas_ledger_record enabled dns intercept || err "Enabled DNS interception, but cannot record its prior state."
fi

# ---------------------------
# TMPFS
# ---------------------------
# BEGIN INSTALLER TMPFS PROTECTION v1
# Match Doctor: executable/enabled service and three active tmpfs mounts.
# A successful start or presence of S00ubifs alone is insufficient.
installer_tmpfs_service_enabled() {
    grep -Eq '^[[:space:]]*ENABLED[[:space:]]*=[[:space:]]*yes([[:space:]]*(#.*)?)?$' "$1" 2>/dev/null
}

installer_tmpfs_protection_ready() {
    _itp_script="$1"
    _itp_root="$2"
    _itp_mounts="$3"

    [ -f "$_itp_script" ] && [ -x "$_itp_script" ] || return 1
    installer_tmpfs_service_enabled "$_itp_script" || return 1
    [ -r "$_itp_mounts" ] || return 1

    for _itp_dir in "$_itp_root/tmp" "$_itp_root/var/log" "$_itp_root/var/run"; do
        awk -v path="$_itp_dir" '$2 == path && $3 == "tmpfs" { found=1 } END { exit !found }' "$_itp_mounts" || return 1
    done
    return 0
}

installer_tmpfs_activate() {
    _ita_script="$1"
    _ita_root="$2"
    _ita_mounts="$3"

    if project_script_download "S00ubifs" "$_ita_script" "$KAS_S00UBIFS_SHA256"; then
        chmod +x "$_ita_script" || err "Cannot make S00ubifs executable; RAM mode initialization incomplete"
    else
        warn "S00ubifs download failed after raw/curl, raw/wget and GitHub API fallbacks"
        # Transactional downloading leaves the previously installed copy intact.
        # Do not reuse it unless it is executable and passes the script validator.
        if [ ! -x "$_ita_script" ] || ! project_script_candidate_ok "$_ita_script"; then
            err "S00ubifs download failed and no valid executable existing copy is available; refusing RAM mode"
        fi
        log "Reusing existing S00ubifs after download failure"
    fi

    installer_tmpfs_service_enabled "$_ita_script" ||
        err "S00ubifs is disabled or has no ENABLED=yes directive; refusing RAM mode"
    "$_ita_script" start || err "S00ubifs start failed; RAM mode initialization incomplete"
    installer_tmpfs_protection_ready "$_ita_script" "$_ita_root" "$_ita_mounts" ||
        err "S00ubifs RAM protection incomplete: tmpfs required on $_ita_root/tmp, $_ita_root/var/log and $_ita_root/var/run"
}
# END INSTALLER TMPFS PROTECTION v1

S00_SCRIPT="/opt/etc/init.d/S00ubifs"
S00_ROOT="/opt"
if [ "$MODE" = "ram" ]; then
    log "Installing S00ubifs..."
    _kas_s00_existed=0
    if [ -e "$S00_SCRIPT" ] || [ -L "$S00_SCRIPT" ]; then _kas_s00_existed=1; fi
    installer_tmpfs_activate "$S00_SCRIPT" "$S00_ROOT" "$PROC_MOUNTS"
    if [ "$_kas_s00_existed" -eq 0 ]; then
        kas_ledger_record owned service S00ubifs || err "Cannot journal newly installed S00ubifs."
    fi
else
    log "Skip S00ubifs (disk mode)"
fi

# ---------------------------
# DETECT ARCH
# ---------------------------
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

IPK_SUFFIX=$(opkg print-architecture | detect_mihomo_package_arch) || err "Cannot establish a unique supported Entware architecture/ABI"
ARCH=${IPK_SUFFIX%-*}

log "Arch: $ARCH"

# ---------------------------
# MIHOMO INSTALL
# ---------------------------
# install.sh owns initial installation, not upgrades of an existing Mihomo.
# Existing canonical binaries are left untouched; update-mihomo.sh is the
# supported transactional path for replacing an installed binary.
resolve_installed_mihomo() {
    for _mb in /opt/sbin/mihomo /opt/bin/mihomo; do
        if [ -x "$_mb" ]; then
            printf '%s\n' "$_mb"
            return 0
        fi
    done
    return 1
}

# Conservative one-Mihomo guard used by both the early informational version
# probe and final self-check. Only a positive stopped observation permits ELF probes.
mihomo_running() {
    mp_running
}

REPO_OWNER="saymer-alt"
REPO_NAME="entware-go"


MIHOMO_RESTART_NEEDED=0
MIHOMO_BIN=$(resolve_installed_mihomo 2>/dev/null || true)

if [ -n "$MIHOMO_BIN" ]; then
    log "Existing Mihomo binary found at $MIHOMO_BIN - package install/upgrade skipped"
    log "Use update-mihomo.sh to update an installed Mihomo transactionally"
else
    mp_stopped || err "Cannot prove Mihomo stopped before package installation."
    log "Installing Mihomo..."
    log "Looking for mihomo ipk ($IPK_SUFFIX) in $REPO_OWNER/$REPO_NAME..."

    API_URL="https://api.github.com/repos/$REPO_OWNER/$REPO_NAME/releases/tags/latest"
    ASSETS_JSON=$(fetch_url_text "$API_URL") || ASSETS_JSON=""
    DOWNLOAD_URL=""

    if [ -n "$ASSETS_JSON" ]; then
        DOWNLOAD_URL=$(printf '%s\n' "$ASSETS_JSON" | release_mihomo_asset) ||
            err "Invalid, ambiguous or unavailable Mihomo asset for $IPK_SUFFIX; refusing feed fallback"
    else
        log "API unavailable, trying release HTML..."
        HTML_URL="https://github.com/$REPO_OWNER/$REPO_NAME/releases/expanded_assets/latest"
        HTML_BODY=$(fetch_url_text "$HTML_URL") || HTML_BODY=""
        if [ -n "$HTML_BODY" ]; then
            REL_PATH=$(printf '%s\n' "$HTML_BODY" |
                grep -oE 'href="/[^"]*releases/download/[^"]*"' | cut -d'"' -f2 |
                select_mihomo_asset) || err "Cannot safely select Mihomo from release HTML"
            DOWNLOAD_URL="https://github.com$REL_PATH"
        fi
    fi

    # GitHub Releases are the primary package source; the Entware feed below
    # is a last-resort initial-install fallback, not an upgrade path.
    MIHOMO_INSTALLED=0

    if [ -z "$DOWNLOAD_URL" ] || [ "$DOWNLOAD_URL" = "null" ]; then
        warn "No mihomo ipk found for arch suffix: $IPK_SUFFIX. Check https://github.com/$REPO_OWNER/$REPO_NAME/releases"
    else
        log "Found: $(basename "$DOWNLOAD_URL")"
        log "Downloading..."
        MIHOMO_PROJECT_IPK_READY=0
        if download_url_file "$DOWNLOAD_URL" "$TMP_DIR/mihomo.ipk"; then
            MIHOMO_PROJECT_IPK_READY=1
        else
            warn "Release download failed; trying the same project Mihomo IPK via GitHub Asset API..."
            if download_mihomo_release_asset_api "$DOWNLOAD_URL" "$TMP_DIR/mihomo.ipk"; then
                MIHOMO_PROJECT_IPK_READY=1
                log "Project Mihomo IPK downloaded via GitHub Asset API"
            else
                warn "Failed to download project Mihomo IPK via Release URL and Asset API"
            fi
        fi
        if [ "$MIHOMO_PROJECT_IPK_READY" -eq 1 ]; then
            log "Installing package..."
            if opkg install "$TMP_DIR/mihomo.ipk"; then
                MIHOMO_INSTALLED=1
                MIHOMO_RESTART_NEEDED=1
            else
                warn "Mihomo install from the downloaded GitHub package failed"
            fi
        fi
    fi

    rm -f "$TMP_DIR/mihomo.ipk"

    if [ "$MIHOMO_INSTALLED" -eq 0 ]; then
        warn "GitHub Mihomo package unavailable, trying Entware feed fallback (last resort)..."
        warn "Entware feed Mihomo may install a much larger ELF than project UPX build (especially relevant for internal UBIFS /opt)"
        opkg install mihomo || err "Mihomo install failed: GitHub package unavailable and Entware feed fallback failed"
        MIHOMO_RESTART_NEEDED=1
        log "Mihomo installed from Entware feed fallback (version may be older than the GitHub release build)"
    fi

    MIHOMO_BIN=$(resolve_installed_mihomo 2>/dev/null || true)
    [ -z "$MIHOMO_BIN" ] && err "Mihomo package installation completed but no executable canonical binary was found at /opt/sbin/mihomo or /opt/bin/mihomo"
    if kas_package_was_absent mihomo && pkg_is_installed mihomo; then
        kas_ledger_record owned package mihomo || err "Cannot journal new Mihomo package installation."
    fi
fi

if ! mp_stopped; then
    log "Mihomo version probe skipped - daemon is running or state is unknown (one-Mihomo invariant)"
elif MIHOMO_VERSION_OUTPUT=$("$MIHOMO_BIN" -v 2>/dev/null); then
    log "Mihomo version: $(printf '%s\n' "$MIHOMO_VERSION_OUTPUT" | head -1)"
else
    warn "Mihomo version probe failed while no daemon was detected"
fi

# ---------------------------
# MIHOMO BOOTSTRAP CONFIG
# ---------------------------
# The mihomo ipk ships a placeholder config.yaml (a conffile). Package builds
# before the entware-go mixed-port fix declared only transparent-proxy ports
# (tproxy/redir) and no mixed-port: 7890 — the project contract port (Proxy0
# upstream, watchdog, self-check). Provide a project bootstrap instead:
#   - config.yaml missing -> create it;
#   - config.yaml still identical to the conffile md5 recorded by opkg at
#     package install time (untouched package placeholder) -> replace it;
#   - anything else is a user config -> never modified.
# Once replaced, the file differs from the recorded conffile md5, so future
# package upgrades preserve it exactly like a user config.
ensure_bootstrap_config() {
    _config="$1"

    mkdir -p "${_config%/*}" || err "Cannot create ${_config%/*} for required Mihomo bootstrap config"

    _replace=0
    if [ ! -f "$_config" ]; then
        _replace=1
    elif command -v md5sum >/dev/null 2>&1; then
        _pkg_md5=$(opkg status mihomo 2>/dev/null | awk -v cf="$_config" '$1 == cf {print $2}' | head -n 1)
        _file_md5=$(md5sum "$_config" 2>/dev/null | awk '{print $1}')
        if [ -n "$_pkg_md5" ] && [ "$_pkg_md5" = "$_file_md5" ]; then
            log "Untouched package placeholder detected, replacing with bootstrap"
            _replace=1
        fi
    fi

    if [ "$_replace" -eq 1 ]; then
        mp_known || err "Runtime UNKNOWN; bootstrap config not changed."
        log "Writing bootstrap config (mixed-port 7890)..."
        cat > "$_config" <<'EOF' || err "Failed to write required Mihomo bootstrap config"
# Bootstrap config installed by keenetic-auto-setup.
# mixed-port 7890 is the project contract port (Proxy0, watchdog, self-check);
# until it listens, Proxy0 and the watchdog tunnel check stay down.
# Replace this file with your real Mihomo config (docs/HOWTO, or build one at
# https://github.com/saymer-alt/link-generators), then restart the installed
# init script (S28mihomo on current packages, S99mihomo on older ones):
#   /opt/etc/init.d/S28mihomo restart
mixed-port: 7890
EOF
        MIHOMO_RESTART_NEEDED=1
    else
        log "Existing Mihomo config left untouched"
    fi
}

ensure_bootstrap_config "/opt/etc/mihomo/config.yaml"

# ---------------------------
# PROJECT PROXY INTERFACE
# ---------------------------
# The project proxy is a Keenetic Proxy-class interface pointing at Mihomo's
# local SOCKS5 upstream (127.0.0.1:7890 — fixed project contract).
#
# Canonical new installs use all of:
#   description "mihomo t2sN"      (N = interface number; project convention)
#   proxy protocol socks5
#   proxy socks5-udp
#   proxy upstream 127.0.0.1 7890
#
# Legacy installers used other descriptions (for example "mihomo" or the
# platform/default ProxyN naming). Backward compatibility is therefore based
# on the functional bridge signature: SOCKS5 + socks5-udp + 127.0.0.1:7890.
# A compatible legacy ProxyN is reused exactly as found and is NEVER renamed.
# Preference order: canonical project ProxyN -> compatible legacy ProxyN ->
# create Proxy0 when absent -> otherwise create the first free ProxyN.
# Every Proxy decision reads ONE validated running-config snapshot
# (load_rc_dump; positive control: a real running-config always contains at
# least one `interface ` block). A failed or unconvincing ndmc read is
# UNKNOWN: nothing is created or modified, and UNKNOWN is never treated as
# NOT_FOUND — a transient ndmc error must not turn an occupied slot into a
# "free" one.
MAX_PROXY_PROBE=32   # Protective scan cap ONLY: KeeneticOS documents no limit
                     # for Proxy instances; the cap bounds ndmc probing cost
                     # in a pathological setup and is not an OS maximum.

load_rc_dump() {
    # One validated running-config snapshot (RC_DUMP) for every Proxy
    # decision. Two bounded attempts (an inline loop rather than retry():
    # retry() prints its WARN to stdout, which would pollute the captured
    # dump). The positive control separates a trustworthy NOT_FOUND from
    # an ndmc failure (UNKNOWN). Returns 1 only for UNKNOWN.
    _attempt=0
    while [ "$_attempt" -lt 2 ]; do
        RC_DUMP=$(ndmc -c "show running-config" 2>/dev/null | tr -d '\r')
        if printf '%s\n' "$RC_DUMP" | grep -q '^interface '; then
            return 0
        fi
        _attempt=$((_attempt + 1))
        if [ "$_attempt" -lt 2 ]; then
            sleep 2
        fi
    done
    RC_DUMP=""
    return 1
}

proxy_state() {
    # Classifies one interface against RC_DUMP: sets PROXY_STATE to FOUND
    # or NOT_FOUND. Must only be called after a successful load_rc_dump;
    # always returns 0 (callers branch on $PROXY_STATE, keeping bare calls
    # set -e-safe).
    if printf '%s\n' "$RC_DUMP" | grep -qx "interface $1"; then
        PROXY_STATE="FOUND"
    else
        PROXY_STATE="NOT_FOUND"
    fi
    return 0
}

proxy_profile_class() {
    # Classify one ProxyN block from the validated RC_DUMP snapshot.
    # Functional compatibility is the safety boundary for old installations:
    # SOCKS5 protocol + UDP support + the fixed local Mihomo endpoint. The
    # canonical description is metadata only and is never retrofitted.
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

proxy_is_compatible() {
    proxy_profile_class "$1" "$2"
    [ "$PROXY_PROFILE" = "canonical" ] || [ "$PROXY_PROFILE" = "legacy" ]
}

proxy_is_canonical() {
    proxy_profile_class "$1" "$2"
    [ "$PROXY_PROFILE" = "canonical" ]
}

create_project_proxy() {
    _iface="$1"
    _num="${_iface#Proxy}"
    # Every step is best-effort (the pre-function block relied on its
    # if-context for the same); the self-check reports any missed delivery.
    ndmc -c "interface ${_iface}" >/dev/null 2>&1 || true
    ndmc -c "interface ${_iface} proxy protocol socks5" >/dev/null 2>&1 || true
    ndmc -c "interface ${_iface} proxy socks5-udp" >/dev/null 2>&1 || true
    ndmc -c "interface ${_iface} proxy upstream 127.0.0.1 7890" >/dev/null 2>&1 || true
    ndmc -c "interface ${_iface} description \"mihomo t2s${_num}\"" >/dev/null 2>&1 || warn "Failed to set ${_iface} description"
    ndmc -c "interface ${_iface} ip global auto" >/dev/null 2>&1 || true
    ndmc -c "interface ${_iface} up" >/dev/null 2>&1 || true
    ndmc -c "system configuration save" >/dev/null 2>&1 || true
}

proxy_client_missing() {
    # Safety net after the early read-only component preflight: the component
    # was reported installed by show version, but the requested Proxy interface
    # still did not materialize. Fail before dependent mutations and avoid
    # misdiagnosing this as a simple missing-component case.
    _pi="$1"
    status_err "[ERROR] Не удалось создать проектный Proxy-интерфейс (${_pi}): он не появился в running-config после попытки создания."
    status_err "[ERROR] Ранний component preflight видел полный обязательный набор KeeneticOS, поэтому возможность Proxy* не применилась или состояние KeeneticOS изменилось после preflight."
    status_err "[ERROR] Проверьте, что компонент Proxy client по-прежнему установлен, и повторите запуск. Установщик сам компоненты KeeneticOS не устанавливает."
    exit 1
}

select_project_proxy() {
    PROXY_IFACE=""

    # The whole selection runs against one validated snapshot. If the
    # snapshot cannot be validated the Proxy state is UNKNOWN and nothing
    # is created or modified: empty PROXY_IFACE is the "no proxy" signal
    # for the callers, and the self-check reports the undetermined state.
    if ! load_rc_dump; then
        warn "Cannot validate running-config, Proxy state UNKNOWN — no Proxy created or modified"
        return 0
    fi

    # 1) Prefer an existing canonical project proxy. Remember the first
    # compatible legacy bridge while scanning, but do not let an old label
    # outrank a canonical interface that may exist at a higher ProxyN.
    _legacy_proxy=""
    _n=0
    while [ "$_n" -lt "$MAX_PROXY_PROBE" ]; do
        proxy_state "Proxy$_n"
        if [ "$PROXY_STATE" = "FOUND" ]; then
            proxy_profile_class "Proxy$_n" "$_n"
            case "$PROXY_PROFILE" in
                canonical)
                    PROXY_IFACE="Proxy$_n"
                    log "Using existing canonical project proxy ${PROXY_IFACE}"
                    return 0
                    ;;
                legacy)
                    [ -n "$_legacy_proxy" ] || _legacy_proxy="Proxy$_n"
                    ;;
            esac
        fi
        _n=$((_n+1))
    done

    # 2) No canonical proxy exists: reuse the first legacy-compatible bridge.
    if [ -n "$_legacy_proxy" ]; then
        PROXY_IFACE="$_legacy_proxy"
        log "Using legacy-compatible proxy ${PROXY_IFACE}: SOCKS5 UDP -> 127.0.0.1:7890; existing description preserved"
        return 0
    fi

    # 3) No compatible proxy exists: create Proxy0 when the slot is free.
    proxy_state "Proxy0"
    if [ "$PROXY_STATE" = "NOT_FOUND" ]; then
        log "Creating project proxy Proxy0..."
        create_project_proxy "Proxy0"
        PROXY_IFACE="Proxy0"
        # Refresh the snapshot and VERIFY the creation took effect: a
        # component-less KeeneticOS (no "Proxy client") silently rejects
        # every Proxy* write above, and the failure must not hide until the
        # self-check. On a reload failure the creation result is UNKNOWN:
        # nothing is bound or assumed, verification is left to the
        # self-check (safe direction, no mutation).
        if ! load_rc_dump; then
            warn "Cannot re-validate running-config after create - creation result UNKNOWN; verify the project proxy manually"
            return 0
        fi
        proxy_state "Proxy0"
        if [ "$PROXY_STATE" != "FOUND" ]; then
            proxy_client_missing "Proxy0"
        fi
        if ! proxy_is_canonical "Proxy0" "0"; then
            err "Proxy0 appeared in running-config but the required project profile (mihomo t2s0 / SOCKS5 upstream 127.0.0.1:7890) did not fully apply"
        fi
        PROXY_CREATED_THIS_RUN=1
        kas_ledger_record owned proxy Proxy0 || err "Cannot journal newly created Proxy0; stop for audit."
        log "Project proxy Proxy0 created and verified"
        return 0
    fi

    # 3) Proxy0 is foreign: leave it untouched, take the first free ProxyN.
    _n=1
    while [ "$_n" -lt "$MAX_PROXY_PROBE" ]; do
        proxy_state "Proxy$_n"
        if [ "$PROXY_STATE" = "NOT_FOUND" ]; then
            break
        fi
        _n=$((_n+1))
    done

    if [ "$_n" -ge "$MAX_PROXY_PROBE" ]; then
        warn "No free ProxyN within the ${MAX_PROXY_PROBE}-interface scan cap; existing proxy interfaces left untouched"
        # Empty PROXY_IFACE is the "no proxy" signal for the caller; the
        # function itself returns 0 so the bare top-level call stays
        # set -e-safe.
        return 0
    fi

    log "Proxy0 is not project-managed, creating project proxy Proxy${_n}..."
    create_project_proxy "Proxy${_n}"
    PROXY_IFACE="Proxy${_n}"
    # Same verification as in step 2: the new interface must be visible to
    # ensure_bypass_policy_exit, and its absence after the create is the
    # missing-Proxy-client signature (fail before the bypass_wa binding).
    if ! load_rc_dump; then
        warn "Cannot re-validate running-config after create - creation result UNKNOWN; verify the project proxy manually"
        return 0
    fi
    proxy_state "Proxy${_n}"
    if [ "$PROXY_STATE" != "FOUND" ]; then
        proxy_client_missing "Proxy${_n}"
    fi
    if ! proxy_is_canonical "Proxy${_n}" "$_n"; then
        err "Proxy${_n} appeared in running-config but the required project profile (mihomo t2s${_n} / SOCKS5 upstream 127.0.0.1:7890) did not fully apply"
    fi
    PROXY_CREATED_THIS_RUN=1
    kas_ledger_record owned proxy "Proxy${_n}" || err "Cannot journal newly created Proxy${_n}; stop for audit."
    log "Project proxy Proxy${_n} created and verified"
}

select_project_proxy

# ---------------------------
# BYPASS_WA POLICY EXIT
# ---------------------------
# Keenetic routes traffic marked with a policy mark through the interfaces in
# that policy's permit list (permit global <iface>); an empty policy has no
# default route, so the VoIP bypass silently goes nowhere (docs/05). Add the
# selected project proxy (Proxy0 or a free ProxyN) to the bypass_wa permit
# list. Existing permits are never removed or reordered: if the policy
# already permits other interfaces (e.g. a VPN tunnel bound manually), they
# keep working and the route order remains the user's choice.
ensure_bypass_policy_exit() {
    _px="$1"

    if [ -z "$_px" ]; then
        warn "No project proxy selected, bypass_wa exit binding skipped"
        return 0
    fi
    _num="${_px#Proxy}"

    # Bind only a project-managed proxy interface. Both markers are checked
    # in the validated running-config snapshot: the upstream port is not
    # visible in "show interface". A foreign Proxy interface is never
    # modified and never used as the bypass_wa exit — the policy keeps
    # exactly the exits its owner configured.
    proxy_state "$_px"
    if [ "$PROXY_STATE" != "FOUND" ]; then
        warn "${_px} not available, bypass_wa exit binding skipped"
        return 0
    fi
    if ! proxy_is_compatible "$_px" "$_num"; then
        warn "Existing ${_px} is not a compatible Mihomo SOCKS5-UDP bridge to 127.0.0.1:7890, bypass_wa exit binding skipped"
        return 0
    fi

    # Find the policy block by its description (the policy NAME may differ,
    # e.g. Policy0 when created via web UI). Prints the policy name when it
    # lacks the project permit, "BOUND" when the permit already exists, and
    # nothing when no bypass_wa policy exists. Read from the same validated
    # snapshot that approved the ownership check, so both decisions see the
    # same configuration state. Running-config nests policy directives, so
    # a plain grep would false-positive on other policies' permit lists;
    # block state is evaluated when each block closes, not at END.
    _pol_state=$(printf '%s\n' "$RC_DUMP" | awk -v px="$_px" '
        /^ip policy / {if (inblk && pdesc && !ppermit) target=pname; if (inblk && pdesc && ppermit) bound=1; pname=$3; pdesc=0; ppermit=0; inblk=1; next}
        inblk && /^ *description bypass_wa *$/ {pdesc=1}
        inblk && $0 ~ "^ *permit global " px " *$" {ppermit=1}
        /^!/ {if (inblk && pdesc) {if (!ppermit) target=pname; else bound=1} inblk=0}
        END {if (inblk && pdesc) {if (!ppermit) target=pname; else bound=1}; if (target != "") print target; else if (bound) print "BOUND"}
    ')

    case "$_pol_state" in
        "")    warn "bypass_wa policy not found, exit binding skipped" ; return 0 ;;
        BOUND) log "bypass_wa policy exit already set" ; return 0 ;;
    esac

    if ndmc -c "ip policy ${_pol_state} permit global ${_px}" >/dev/null 2>&1; then
        log "bypass_wa policy bound to ${_px} (mihomo t2s${_num})"
        ndmc -c "system configuration save" >/dev/null 2>&1 || warn "Failed to save configuration"
    else
        warn "Failed to bind bypass_wa policy to ${_px}"
    fi
}

ensure_bypass_policy_exit "$PROXY_IFACE"

# BEGIN MAGITRICKLE RUNTIME STATE v1
# FIELD (MagiTrickle runtime gate): a 'done' from the MagiTrickle init script is not proof of a
# live daemon. Same standalone contract as the Mihomo process state:
# 0 running, 1 stopped, 2 unknown. A restricted proc view is unknown, never
# absence. Process identity only - never DNS/Netfilter functional health
# (the read-only Doctor owns that distinction).
MT_CFG_PATH="/opt/var/lib/magitrickle/config.yaml"
mt_runtime_state() {
    local rc p exe flags state seen uncertain
    MT_PIDS=""
    if command -v pidof >/dev/null 2>&1; then
        if MT_PIDS=$(pidof magitrickled 2>/dev/null); then
            [ -n "$MT_PIDS" ] || { MT_PIDS=""; return 2; }
            seen=0
            for p in $MT_PIDS; do
                seen=1
                case "$p" in ''|0|*[!0-9]*) MT_PIDS=""; return 2 ;; esac
            done
            [ "$seen" -eq 1 ] || { MT_PIDS=""; return 2; }
            return 0
        else
            rc=$?
            MT_PIDS=""
            [ "$rc" -eq 1 ] && return 1
            return 2
        fi
    fi
    # A restricted/incomplete proc view cannot establish absence.
    [ -r /proc/self/stat ] && [ -d /proc/1 ] && [ -r /proc/mounts ] || return 2
    if grep -Eq 'hidepid=([1-9]|invisible|noaccess)' /proc/mounts; then
        return 2
    fi
    seen=0; uncertain=0
    for p in /proc/[0-9]*; do
        [ -d "$p" ] || continue
        seen=1
        if exe=$(readlink "$p/exe" 2>/dev/null); then
            exe=${exe% (deleted)}
            case "$exe" in
                /opt/bin/magitrickled|*/magitrickled)
                    MT_PIDS="$MT_PIDS ${p##*/}" ;;
            esac
            continue
        fi
        state=$(cat "$p/comm" 2>/dev/null)
        if [ "$state" = "magitrickled" ]; then
            MT_PIDS="$MT_PIDS ${p##*/}"
            continue
        fi
        # Vanished processes, zombies and kernel threads execute no userspace ELF.
        [ -d "$p" ] || continue
        if state=$(cat "$p/stat" 2>/dev/null); then
            state=${state##*) }
            case "${state%% *}" in Z|X) continue ;; esac
            flags=$(printf '%s\n' "$state" | awk 'NF >= 7 {print $7}')
            case "$flags" in
                ''|*[!0-9]*) ;;
                *) [ $((flags & 2097152)) -ne 0 ] && continue ;;
            esac
        fi
        uncertain=1
    done
    [ "$seen" -eq 1 ] || return 2
    # A positively identified real daemon is stronger evidence than inability
    # to inspect UNRELATED /proc entries (e.g. different-user processes).
    # Unknown must still win when no valid magitrickled process was found.
    [ -n "$MT_PIDS" ] && return 0
    [ "$uncertain" -eq 0 ] || return 2
    return 1
}
# Bounded post-start wait: return as soon as the daemon is running, keep
# polling a stopped/unknown state for the remaining window because a slow
# start is normal on constrained routers, and never wait beyond ~5 seconds.
mt_wait_runtime() {
    _mt_wait_state=2
    _mt_try=0
    while [ "$_mt_try" -le 5 ]; do
        mt_runtime_state; _mt_wait_state=$?
        [ "$_mt_wait_state" -eq 0 ] && return 0
        [ "$_mt_try" -eq 5 ] && break
        _mt_try=$((_mt_try + 1))
        sleep 1
    done
    return "$_mt_wait_state"
}
# Effective DNS interception settings from the MagiTrickle config.
# 0.9.0 adds dnsProxy.mode (auto|nfqueue|proxy), nested host.port and
# nfqueue.queueNum; 0.8.x has no mode and uses the DNS proxy with a flat or
# nested port. Never write this file or toggle modes from diagnostics.
#
# configured != observed: a configured mode is only an expectation. The
# observed mechanism is derived from live rules/listeners. A bare or residual
# <prefix>DNSQ chain is not NFQUEUE interception; the chain must contain an
# NFQUEUE target with the configured queue number and be jumped to from a
# real chain. Rule/listener presence is still not proof of functional DNS
# routing.
MT_PKG_VER="${MT_PKG_VER:-}"
MT_DNS_MODE=""
MT_DNS_OBSERVED=unknown
MT_DNS_STATE=UNKNOWN
MT_DNS_PORT=3553
MT_NFQ_NUM=3553
MT_CHAIN="MT_"
MT_REMAP="false"
MT_DNS_LISTENER_RC=2
MT_DNS_NFQ_RC=2
MT_DNS_DNAT=0

magitrickle_pkg_version() {
    if [ -z "$MT_PKG_VER" ] && command -v opkg >/dev/null 2>&1; then
        MT_PKG_VER=$(opkg list-installed 2>/dev/null |
            awk '$1 == "magitrickle" { if ($2 == "-" && $3 != "") print $3; else print $2; exit }')
    fi
}
magitrickle_version_is_090_plus() {
    magitrickle_pkg_version
    case "$MT_PKG_VER" in
        0.9.*|0.1[0-9].*|[1-9].*) return 0 ;;
    esac
    return 1
}
magitrickle_dns_config() {
    MT_DNS_MODE=""
    MT_DNS_PORT=3553
    MT_NFQ_NUM=3553
    MT_CHAIN="MT_"
    MT_REMAP="false"
    if [ ! -r "$MT_CFG_PATH" ]; then
        MT_DNS_MODE=proxy
        _mt_dns_port=$MT_DNS_PORT
        return 0
    fi
    _mt_v=$(awk '/^  dnsProxy:/{f=1;next} /^  [^[:space:]#]/{f=0} f&&/^    mode:/{print $2; exit}' "$MT_CFG_PATH")
    [ -n "$_mt_v" ] && MT_DNS_MODE=$(printf '%s' "$_mt_v" | tr -d '"\r')
    _mt_v=$(awk '/^  dnsProxy:/{d=1;next} /^  [^[:space:]#]/{d=0} d&&/^    host:/{f=1;next} f&&/^    [^[:space:]#]/{f=0} f&&/^      port:/{print $2; exit}' "$MT_CFG_PATH")
    case "$_mt_v" in ''|*[!0-9]*) ;; *) MT_DNS_PORT=$_mt_v ;; esac
    if [ "$MT_DNS_PORT" = 3553 ]; then
        # Legacy flat dnsProxy.port (0.8.x or older custom configs).
        _mt_v=$(awk '/^  dnsProxy:/{f=1;next} /^  [^[:space:]#]/{f=0} f&&/^    port:/{print $2; exit}' "$MT_CFG_PATH")
        case "$_mt_v" in ''|*[!0-9]*) ;; *) MT_DNS_PORT=$_mt_v ;; esac
    fi
    _mt_v=$(awk '/^  dnsProxy:/{d=1;next} /^  [^[:space:]#]/{d=0} d&&/^    nfqueue:/{f=1;next} f&&/^    [^[:space:]#]/{f=0} f&&/^      queueNum:/{print $2; exit}' "$MT_CFG_PATH")
    case "$_mt_v" in ''|*[!0-9]*) ;; *) MT_NFQ_NUM=$_mt_v ;; esac
    _mt_v=$(awk '/^      chainPrefix:/{print $2; exit}' "$MT_CFG_PATH")
    [ -n "$_mt_v" ] && MT_CHAIN=$(printf '%s' "$_mt_v" | tr -d '"\r')
    _mt_v=$(awk '/^    disableRemap53:/{print $2; exit}' "$MT_CFG_PATH")
    [ -n "$_mt_v" ] && MT_REMAP=$(printf '%s' "$_mt_v" | tr -d '\r')
    if [ -z "$MT_DNS_MODE" ]; then
        # 0.9.0 unmarshals a legacy config into DefaultAppConfig, so a missing
        # mode is auto and a missing nfqueue section keeps queueNum 3553.
        # 0.8.x has no mode at all and only the DNS proxy.
        if magitrickle_version_is_090_plus; then
            MT_DNS_MODE=auto
        else
            MT_DNS_MODE=proxy
        fi
    fi
    _mt_dns_port=$MT_DNS_PORT
}
magitrickle_dns_port() {
    magitrickle_dns_config
}
magitrickle_dns_listening() {
    if command -v netstat >/dev/null 2>&1; then
        netstat -tln 2>/dev/null | grep -Eq ":${_mt_dns_port}[[:space:]]"
        return $?
    fi
    if command -v ss >/dev/null 2>&1; then
        ss -tln 2>/dev/null | grep -Eq ":${_mt_dns_port}[[:space:]]"
        return $?
    fi
    return 2
}
# NFQUEUE is observed only with all three pieces: the chain definition, an
# NFQUEUE target in that chain with the configured queue number, and a jump
# into the chain from another chain. An empty/residual chain or a chain with
# no jump is not effective interception.
magitrickle_dnsq_observed() {
    command -v iptables >/dev/null 2>&1 || return 2
    _mt_q_dump=$(iptables -t mangle -S 2>/dev/null) || return 2
    printf '%s\n' "$_mt_q_dump" | awk -v chain="${MT_CHAIN}DNSQ" -v q="${MT_NFQ_NUM}" '
        function boundary(s, p, n,   r) {
            r = substr(s, p + n, 1)
            return r == "" || r == " "
        }
        $1 == "-N" && $2 == chain { defined = 1 }
        $1 == "-A" && $2 == chain {
            if (index($0, "-j NFQUEUE")) {
                p = index($0, "--queue-num " q)
                if (p && boundary($0, p, length("--queue-num " q))) target = 1
                p = index($0, "--queue-num=" q)
                if (p && boundary($0, p, length("--queue-num=" q))) target = 1
            }
        }
        $1 == "-A" && $2 != chain {
            p = index($0, "-j " chain)
            if (p && boundary($0, p, 3 + length(chain))) jumped = 1
        }
        END { exit !(defined && target && jumped) }
    '
}
magitrickle_dns_observe() {
    MT_DNS_OBSERVED=unknown
    MT_DNS_NFQ_RC=2
    MT_DNS_LISTENER_RC=2
    MT_DNS_DNAT=0
    # Nonzero probe statuses are observations, not fatal installer errors.
    # Capture them in conditional context: the final self-check runs under set -e.
    if magitrickle_dnsq_observed; then MT_DNS_NFQ_RC=0; else MT_DNS_NFQ_RC=$?; fi
    if magitrickle_dns_listening; then MT_DNS_LISTENER_RC=0; else MT_DNS_LISTENER_RC=$?; fi
    _mt_nat_rc=1
    if command -v iptables >/dev/null 2>&1; then
        _mt_nat=$(iptables -t nat -S 2>/dev/null) && _mt_nat_rc=0 || _mt_nat_rc=1
        if [ "$_mt_nat_rc" -eq 0 ]; then
            if printf '%s\n' "$_mt_nat" | grep -Fq -- "dport 53" &&
               printf '%s\n' "$_mt_nat" | grep -Eq "DNAT.*:${MT_DNS_PORT}( |$)"; then
                MT_DNS_DNAT=1
            fi
        fi
    fi
    _mt_proxy=0
    [ "$MT_DNS_DNAT" -eq 1 ] && _mt_proxy=1
    [ "$MT_DNS_LISTENER_RC" -eq 0 ] && _mt_proxy=1
    if [ "$MT_DNS_NFQ_RC" -eq 0 ] && [ "$_mt_proxy" -eq 1 ]; then
        MT_DNS_OBSERVED=ambiguous
    elif [ "$MT_DNS_NFQ_RC" -eq 0 ]; then
        MT_DNS_OBSERVED=nfqueue
    elif [ "$_mt_proxy" -eq 1 ]; then
        MT_DNS_OBSERVED=proxy
    elif [ "$MT_DNS_NFQ_RC" -eq 2 ] || [ "$_mt_nat_rc" -ne 0 ]; then
        MT_DNS_OBSERVED=unknown
    else
        MT_DNS_OBSERVED=none
    fi
}
magitrickle_dns_state() {
    MT_DNS_STATE=UNKNOWN
    case "$MT_DNS_OBSERVED" in
        ambiguous)
            MT_DNS_STATE=AMBIGUOUS
            return 0 ;;
        unknown)
            MT_DNS_STATE=UNKNOWN
            return 0 ;;
    esac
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
        *)
            MT_DNS_STATE=UNKNOWN ;;
    esac
}
# Bounded post-start runtime confirmation, read-only toward the service: the
# installer performs exactly ONE managed start above and this gate never
# issues a second start. FIELD (MagiTrickle runtime gate) owner review: upstream S99magitrickle
# start returns success before the daemon exists during early boot
# (uptime <= 300 keeps an unmanaged 'startup_loop &' retrying every 5 s), so
# an automatic retry here would race that background starter and can create
# duplicate startup loops. A missing process is reported honestly and re-read
# at the final checkpoint; UNKNOWN never triggers any start; never an
# unconditional 'installed and started' claim without a confirmed process.
mt_confirm_after_start() {
    mt_wait_runtime; _mt_state=$?
    if [ "$_mt_state" -eq 0 ]; then
        magitrickle_dns_config
        magitrickle_dns_observe
        magitrickle_dns_state
        case "$MT_DNS_STATE" in
            CONFIRMED)
                case "$MT_DNS_MODE" in
                    nfqueue)
                        log "MagiTrickle installed and started (magitrickled running; configured nfqueue; observed complete ${MT_CHAIN}DNSQ chain with NFQUEUE queue ${MT_NFQ_NUM} and a jump; rule presence is not functional DNS proof)" ;;
                    proxy)
                        if [ "$MT_REMAP" = "true" ]; then
                            log "MagiTrickle installed and started (magitrickled running; configured proxy with disableRemap53=true; observed DNS listener on port $_mt_dns_port confirmed; DNAT intentionally off; listener presence is not functional DNS proof)"
                        else
                            log "MagiTrickle installed and started (magitrickled running; configured proxy; observed DNS listener on port $_mt_dns_port confirmed and/or port-53 DNAT; presence is not functional DNS proof)"
                        fi ;;
                esac
                return 0 ;;
            CONFIGURED_ONLY)
                case "$MT_DNS_MODE" in
                    nfqueue)
                        warn "MT_DNSQ_INCOMPLETE: configured nfqueue but no complete observed ${MT_CHAIN}DNSQ chain with NFQUEUE queue ${MT_NFQ_NUM} and a jump; empty or residual chains do not prove interception" ;;
                    proxy)
                        if [ "$MT_DNS_LISTENER_RC" -eq 1 ]; then
                            if [ "$MT_REMAP" = "true" ]; then
                                warn "MT_LISTENER_MISSING: configured proxy with disableRemap53=true but DNS listener on port $_mt_dns_port is not listening; DNAT is intentionally off"
                            else
                                warn "MT_LISTENER_MISSING: configured proxy but DNS listener on port $_mt_dns_port is not listening and no DNAT was observed"
                            fi
                        elif [ "$MT_DNS_LISTENER_RC" -eq 2 ]; then
                            log "MagiTrickle installed and started (magitrickled process confirmed; configured proxy but DNS listener check is unavailable and no DNAT was observed; effective mode not confirmed)"
                        else
                            warn "MT_DNS_PROXY_UNCONFIRMED: configured proxy but neither DNS listener nor DNAT was observed"
                        fi ;;
                esac
                return 0 ;;
            MISMATCH)
                warn "MT_DNS_MODE_MISMATCH: configured $MT_DNS_MODE but observed $MT_DNS_OBSERVED; neither state proves functional DNS routing"
                return 0 ;;
            AMBIGUOUS)
                warn "MT_DNS_MODE_AMBIGUOUS: both complete NFQUEUE evidence and proxy listener/DNAT evidence were observed; stale or mixed rules require review"
                return 0 ;;
            OBSERVED_nfqueue)
                log "MagiTrickle installed and started (magitrickled running; configured auto; observed nfqueue: complete ${MT_CHAIN}DNSQ chain with NFQUEUE queue ${MT_NFQ_NUM} and a jump; rule presence is not functional DNS proof)"
                return 0 ;;
            OBSERVED_proxy)
                if [ "$MT_REMAP" = "true" ]; then
                    log "MagiTrickle installed and started (magitrickled running; configured auto; observed proxy with disableRemap53=true and DNS listener on port $_mt_dns_port; DNAT intentionally off; listener presence is not functional DNS proof)"
                else
                    log "MagiTrickle installed and started (magitrickled running; configured auto; observed proxy listener/DNAT; presence is not functional DNS proof)"
                fi
                return 0 ;;
            NONE)
                warn "MT_DNS_MODE_UNCONFIRMED: configured auto but neither a complete ${MT_CHAIN}DNSQ NFQUEUE rule set nor a DNS listener/DNAT was observed"
                return 0 ;;
            *)
                case "$MT_DNS_MODE" in
                    nfqueue)
                        if [ "$MT_DNS_NFQ_RC" -eq 1 ]; then
                            warn "MT_DNSQ_INCOMPLETE: configured nfqueue but no complete observed ${MT_CHAIN}DNSQ chain with NFQUEUE queue ${MT_NFQ_NUM} and a jump"
                        else
                            log "MagiTrickle installed and started (magitrickled process confirmed; configured nfqueue but NFQUEUE rules cannot be read; effective mode not confirmed)"
                        fi ;;
                    proxy)
                        if [ "$MT_DNS_LISTENER_RC" -eq 1 ]; then
                            if [ "$MT_REMAP" = "true" ]; then
                                warn "MT_LISTENER_MISSING: configured proxy with disableRemap53=true but DNS listener on port $_mt_dns_port is not listening; DNAT is intentionally off"
                            else
                                warn "MT_LISTENER_MISSING: configured proxy but DNS listener on port $_mt_dns_port is not listening"
                            fi
                        elif [ "$MT_DNS_LISTENER_RC" -eq 2 ]; then
                            log "MagiTrickle installed and started (magitrickled process confirmed; DNS listener check unavailable on this system; effective mode not confirmed)"
                        else
                            warn "MT_DNS_PROXY_UNCONFIRMED: configured proxy but neither DNS listener nor DNAT was observed"
                        fi ;;
                    *)
                        warn "MT_DNS_MODE_UNKNOWN: magitrickled is running but DNS interception mode cannot be confirmed (configured ${MT_DNS_MODE:-unknown})" ;;
                esac
                return 0 ;;
        esac
    fi
    if [ "$_mt_state" -eq 1 ]; then
        warn "MT_RUNTIME_STOPPED: MagiTrickle init start returned success but magitrickled is not running after the bounded wait"
        warn "MT_RUNTIME_ASYNC: the daemon may still be starting asynchronously - early boot keeps an unmanaged startup loop until uptime 300 s and a second start would race it; this gate never starts MagiTrickle twice; re-check with 'pidof magitrickled' or the final checkpoint below"
        return 1
    fi
    warn "MT_RUNTIME_UNKNOWN: magitrickled process state cannot be determined (pidof missing or restricted /proc); verify manually: pidof magitrickled"
    return 2
}
# Final checkpoint uses the same configured/observed/state model as the
# post-start gate. In nfqueue mode the DNS listener is intentionally absent;
# proxy (including 0.8.x) still requires a listener or DNAT, and UNKNOWN is
# reported as UNKNOWN rather than as a proxy failure.
mt_final_dns_check() {
    magitrickle_dns_config
    magitrickle_dns_observe
    magitrickle_dns_state
    case "$MT_DNS_STATE" in
        CONFIRMED)
            case "$MT_DNS_MODE" in
                nfqueue)
                    check_ok "MagiTrickle DNS interception confirmed: configured nfqueue; complete ${MT_CHAIN}DNSQ chain with NFQUEUE queue ${MT_NFQ_NUM} and a jump observed" ;;
                proxy)
                    if [ "$MT_DNS_LISTENER_RC" -eq 0 ]; then
                        if [ "$MT_REMAP" = "true" ]; then
                            check_ok "MagiTrickle DNS listener on port $_mt_dns_port confirmed; disableRemap53=true, DNAT intentionally off"
                        else
                            check_ok "MagiTrickle DNS listener on port $_mt_dns_port confirmed"
                        fi
                    elif [ "$MT_DNS_DNAT" -eq 1 ]; then
                        check_ok "MagiTrickle DNS interception confirmed: configured proxy; port-53 DNAT observed"
                    else
                        check_ok "MagiTrickle DNS interception confirmed: configured proxy"
                    fi ;;
            esac ;;
        CONFIGURED_ONLY)
            case "$MT_DNS_MODE" in
                nfqueue)
                    check_warn "MT_DNSQ_INCOMPLETE: configured nfqueue but no complete observed ${MT_CHAIN}DNSQ chain with NFQUEUE queue ${MT_NFQ_NUM} and a jump; empty or residual chains do not prove interception" ;;
                proxy)
                    if [ "$MT_DNS_LISTENER_RC" -eq 1 ]; then
                        if [ "$MT_REMAP" = "true" ]; then
                            check_warn "MT_LISTENER_MISSING: configured proxy with disableRemap53=true but DNS listener on port $_mt_dns_port is not listening; DNAT is intentionally off"
                        else
                            check_warn "MT_LISTENER_MISSING: configured proxy but DNS listener on port $_mt_dns_port is not listening and no DNAT was observed"
                        fi
                    elif [ "$MT_DNS_LISTENER_RC" -eq 2 ]; then
                        check_info "MagiTrickle DNS listener check skipped - neither netstat nor ss is available (configured proxy; effective mode not confirmed)"
                    else
                        check_warn "MT_DNS_PROXY_UNCONFIRMED: configured proxy but neither DNS listener nor DNAT was observed"
                    fi ;;
            esac ;;
        MISMATCH)
            check_warn "MT_DNS_MODE_MISMATCH: configured $MT_DNS_MODE but observed $MT_DNS_OBSERVED; neither state proves functional DNS routing" ;;
        AMBIGUOUS)
            check_warn "MT_DNS_MODE_AMBIGUOUS: both complete NFQUEUE evidence and proxy listener/DNAT evidence were observed; stale or mixed rules require review" ;;
        OBSERVED_nfqueue)
            check_ok "MagiTrickle DNS interception confirmed: configured auto; observed nfqueue: complete ${MT_CHAIN}DNSQ chain with NFQUEUE queue ${MT_NFQ_NUM} and a jump" ;;
        OBSERVED_proxy)
            if [ "$MT_DNS_LISTENER_RC" -eq 0 ]; then
                if [ "$MT_REMAP" = "true" ]; then
                    check_ok "MagiTrickle DNS listener on port $_mt_dns_port confirmed; disableRemap53=true, DNAT intentionally off"
                else
                    check_ok "MagiTrickle DNS listener on port $_mt_dns_port confirmed"
                fi
            elif [ "$MT_DNS_DNAT" -eq 1 ]; then
                check_ok "MagiTrickle DNS interception confirmed: configured auto; observed proxy port-53 DNAT"
            else
                check_ok "MagiTrickle DNS interception confirmed: configured auto; observed proxy"
            fi ;;
        NONE)
            check_warn "MT_DNS_MODE_UNCONFIRMED: configured auto but neither a complete ${MT_CHAIN}DNSQ NFQUEUE rule set nor a DNS listener/DNAT was observed" ;;
        *)
            case "$MT_DNS_MODE" in
                nfqueue)
                    if [ "$MT_DNS_NFQ_RC" -eq 1 ]; then
                        check_warn "MT_DNSQ_INCOMPLETE: configured nfqueue but no complete observed ${MT_CHAIN}DNSQ chain with NFQUEUE queue ${MT_NFQ_NUM} and a jump"
                    else
                        check_info "MagiTrickle DNS interception check unavailable: configured nfqueue but NFQUEUE rules cannot be read; effective mode not confirmed"
                    fi ;;
                proxy)
                    if [ "$MT_DNS_LISTENER_RC" -eq 1 ]; then
                        if [ "$MT_REMAP" = "true" ]; then
                            check_warn "MT_LISTENER_MISSING: configured proxy with disableRemap53=true but DNS listener on port $_mt_dns_port is not listening; DNAT is intentionally off"
                        else
                            check_warn "MT_LISTENER_MISSING: configured proxy but DNS listener on port $_mt_dns_port is not listening"
                        fi
                    elif [ "$MT_DNS_LISTENER_RC" -eq 2 ]; then
                        check_info "MagiTrickle DNS listener check skipped - neither netstat nor ss is available (configured proxy; effective mode not confirmed)"
                    else
                        check_warn "MT_DNS_PROXY_UNCONFIRMED: configured proxy but neither DNS listener nor DNAT was observed"
                    fi ;;
                *)
                    check_warn "MT_DNS_MODE_UNKNOWN: magitrickled is running but DNS interception mode cannot be confirmed (configured ${MT_DNS_MODE:-unknown})" ;;
            esac ;;
    esac
}
# END MAGITRICKLE RUNTIME STATE v1

# BEGIN MAGITRICKLE KN FALLBACK v1 (issue #505)
# Strictly use official Entware _kn builds. GitHub is 0.8.2-2 and GitLab
# is 0.8.2-1: same upstream core version, DIFFERENT package revisions.
# Never replace or downgrade an existing MagiTrickle during fallback.
mt_select_kn_arch() {
    MT_KN_ARCH=""
    _mt_arch_list=$(opkg print-architecture 2>/dev/null) || return 1
    while read -r _mt_type _mt_candidate _mt_prio _mt_extra; do
        [ "$_mt_type" = arch ] && [ -z "$_mt_extra" ] || continue
        case "$_mt_candidate" in
            aarch64-3.10_kn|mips-3.4_kn|mipsel-3.4_kn)
                [ -z "$MT_KN_ARCH" ] || return 1
                MT_KN_ARCH=$_mt_candidate ;;
        esac
    done <<EOF
$_mt_arch_list
EOF
    [ -n "$MT_KN_ARCH" ]
}

mt_verify_installed_kn() {
    _mt_status=$(opkg status magitrickle 2>/dev/null) || return 1
    _mt_inst_arch=$(printf '%s\n' "$_mt_status" |
        awk -F ': ' '$1 == "Architecture" { print $2; exit }')
    [ "$_mt_inst_arch" = "$MT_KN_ARCH" ]
}

mt_verified_kn_fallback() {
    # Only for clean installs; opkg failure/partial transaction is a hard stop.
    pkg_is_installed magitrickle && return 1
    command -v sha256sum >/dev/null 2>&1 || return 1
    _mt_dir=$(mktemp -d "$TMP_DIR/kas-mt-kn.XXXXXXXX") || return 1
    _mt_ipk="$_mt_dir/magitrickle.ipk"
    case "$MT_KN_ARCH" in
        aarch64-3.10_kn)
            _mt_github_sha=d3423385f542b012fb583f1135ce9c10ff90b4570a03af4bc2e272fa18d783ef
            _mt_github_size=2548308
            _mt_gitlab_sha=9ae3df3c33f8c836aa1adc34f79c5de4fd620dee5da96cef26015b0cec186c9b
            _mt_gitlab_size=2547127 ;;
        mips-3.4_kn)
            _mt_github_sha=4fe3a712196e7498e336589c65240c0f109f63b3be4bc50473344c043a68b10b
            _mt_github_size=2379639
            _mt_gitlab_sha=21eb0d8e2a97fbe571998cdcc963c771c314d1bb4ea3e044e4951711162de9ea
            _mt_gitlab_size=2380080 ;;
        mipsel-3.4_kn)
            _mt_github_sha=ad2732a4ab3d25abbf38a65ab8306d22138a959173234f6b2deb5326923fcd93
            _mt_github_size=2418194
            _mt_gitlab_sha=5a10083cc063731536d8c7820c008348e99a16cf821534f51f1a415f50421c0e
            _mt_gitlab_size=2418259 ;;
        *) rmdir "$_mt_dir" 2>/dev/null || true; return 1 ;;
    esac
    _mt_ok=1
    for _mt_source in github gitlab; do
        rm -f "$_mt_ipk"
        case "$_mt_source" in
            github)
                _mt_expected=$_mt_github_sha
                _mt_size=$_mt_github_size
                _mt_revision=0.8.2-2
                _mt_url="https://github.com/MagiTrickle/MagiTrickle/releases/download/0.8.2-rev2/magitrickle_0.8.2-2_entware_$MT_KN_ARCH.ipk" ;;
            gitlab)
                _mt_expected=$_mt_gitlab_sha
                _mt_size=$_mt_gitlab_size
                _mt_revision=0.8.2-1
                _mt_url="https://gitlab.com/api/v4/projects/69165954/packages/generic/magitrickle/0.8.2/magitrickle_0.8.2-1_entware_$MT_KN_ARCH.ipk" ;;
        esac
        log "MT backup $_mt_source: $_mt_revision for $MT_KN_ARCH"
        if command -v curl >/dev/null 2>&1; then
            # HTTPS-only, including redirects: the pinned candidates are
            # GitHub/GitLab https URLs and must never follow a downgrade.
            if ! curl -q -fSsL --proto =https --proto-redir =https --connect-timeout 7 --max-time 50 "$_mt_url" -o "$_mt_ipk"; then
                warn "MT backup $_mt_source download failed"
                continue
            fi
        elif command -v wget >/dev/null 2>&1; then
            if ! wget -q -T 50 -O "$_mt_ipk" "$_mt_url"; then
                warn "MT backup $_mt_source download failed"
                continue
            fi
        else
            warn "MT backup needs curl or wget"
            break
        fi
        _mt_actual_size=$(wc -c < "$_mt_ipk" 2>/dev/null) || _mt_actual_size=""
        _mt_actual_sha=$(sha256sum "$_mt_ipk" 2>/dev/null | awk '{print $1}') || _mt_actual_sha=""
        if [ "$_mt_actual_size" != "$_mt_size" ] || [ "$_mt_actual_sha" != "$_mt_expected" ]; then
            warn "MT backup $_mt_source SHA256/size mismatch; refusing unverified IPK"
            continue
        fi
        log "MT backup $_mt_source hash OK; installing verified $MT_KN_ARCH IPK"
        if opkg install "$_mt_ipk" && pkg_is_installed magitrickle &&
           mt_verify_installed_kn; then
            _mt_ok=0
        else
            warn "MT backup opkg/architecture failure: inspect partial package state"
        fi
        # Never retry a different package revision after an opkg transaction.
        break
    done
    rm -f "$_mt_ipk"
    rmdir "$_mt_dir" 2>/dev/null || true
    return "$_mt_ok"
}
# END MAGITRICKLE KN FALLBACK v1

# BEGIN MAGITRICKLE KN ARCH PREP v1 (issue #505 follow-up: fresh Entware)
# mt_select_kn_arch requires a registered *_kn opkg architecture, but a
# fresh Entware stack registers only the plain platform architecture and
# the upstream add_repo.sh helper never registers any architecture. The
# unconditional gate that used to sit here aborted the whole installer on
# every fresh device. The derivation below is deliberately narrow:
#   - the plain arch must already be registered by Entware itself
#     (platform truth from opkg print-architecture, never uname/model);
#   - the _kn name is the exact upstream-published variant of that plain
#     arch (whitelist-guarded base name plus "_kn" suffix);
#   - package bytes still pass the pinned SHA256/size gate and the
#     post-install architecture re-check.
# Registration writes a KAS-owned fragment that the official opkg reads
# through its /opt/etc/opkg/*.conf glob in default-mode runs, which is how
# install.sh invokes opkg on a device (verified against the official
# Entware opkg binary; --offline-root disables the glob, a lab-rig quirk
# only). Entware's opkg.conf and the helper-managed magitrickle.conf are
# never modified. opkg remove needs the fragment to still exist: KAS
# uninstall must remove the magitrickle package BEFORE this file.
mt_arch_conf_path() {
    printf '%s\n' "${KAS_MT_ARCH_CONF:-/opt/etc/opkg/kas-mt-arch.conf}"
}

mt_installed_mt_arch() {
    # Print the single Architecture value of the installed magitrickle.
    # rc 0 = value printed; rc 1 = not installed / not parseable;
    # rc 2 = ambiguous distinct values (refuse to guess).
    _mt_ima_status=$(opkg status magitrickle 2>/dev/null) || return 1
    _mt_ima_found=""
    _mt_ima_ambig=0
    while IFS= read -r _mt_ima_line; do
        case "$_mt_ima_line" in
            "Architecture: "*)
                _mt_ima_value=${_mt_ima_line#"Architecture: "}
                [ -n "$_mt_ima_value" ] || continue
                if [ -z "$_mt_ima_found" ]; then
                    _mt_ima_found=$_mt_ima_value
                elif [ "$_mt_ima_found" != "$_mt_ima_value" ]; then
                    _mt_ima_ambig=1
                fi ;;
        esac
    done <<EOF
$_mt_ima_status
EOF
    [ "$_mt_ima_ambig" -eq 0 ] || return 2
    [ -n "$_mt_ima_found" ] || return 1
    printf '%s\n' "$_mt_ima_found"
}

mt_register_kn_arch() {
    # Append "arch $MT_KN_ARCH <prio>" exactly once. The priority sits one
    # above the registered plain arch so the Keenetic variant wins
    # equal-version candidate ties during later manual opkg updates; when
    # print-architecture offers no priority, 500 stays above every
    # realistic Entware priority. Returns 1 when the fragment cannot be
    # written, 2 when the creation cannot be journaled (a mutation must
    # never stay unowned).
    _mt_rk_conf=$(mt_arch_conf_path)
    if [ -f "$_mt_rk_conf" ]; then
        while IFS= read -r _mt_rk_line; do
            case "$_mt_rk_line" in
                "arch $MT_KN_ARCH"|"arch $MT_KN_ARCH "*) return 0 ;;
            esac
        done < "$_mt_rk_conf"
    fi
    _mt_rk_prio=""
    _mt_rk_plain=${MT_KN_ARCH%_kn}
    _mt_rk_list=$(opkg print-architecture 2>/dev/null) || _mt_rk_list=""
    while read -r _mt_rk_t _mt_rk_n _mt_rk_p _mt_rk_x; do
        [ "$_mt_rk_t" = arch ] || continue
        [ "$_mt_rk_n" = "$_mt_rk_plain" ] || continue
        case "$_mt_rk_p" in
            ''|*[!0-9]*) _mt_rk_p="" ;;
        esac
        [ -n "$_mt_rk_p" ] && _mt_rk_prio=$_mt_rk_p
    done <<EOF
$_mt_rk_list
EOF
    if [ -n "$_mt_rk_prio" ]; then
        _mt_rk_prio=$((_mt_rk_prio + 1))
    else
        _mt_rk_prio=500
    fi
    printf 'arch %s %s\n' "$MT_KN_ARCH" "$_mt_rk_prio" >> "$_mt_rk_conf" || return 1
    log "Registered Keenetic Entware architecture: arch $MT_KN_ARCH $_mt_rk_prio ($_mt_rk_conf)"
    kas_ledger_record owned repository kas-mt-arch.conf || return 2
}

mt_prepare_kn_arch() {
    # rc 0 = provisioning may proceed with MT_KN_ARCH set; rc 1 = skip the
    # whole MagiTrickle section with a warning. A device that cannot host
    # a verified _kn package (fresh armv7/unknown arch, foreign generic
    # install, unreadable state) must never abort the rest of the
    # installer; an installed working MagiTrickle is never touched.
    MT_KN_ARCH=""
    if pkg_is_installed magitrickle; then
        _mt_prep_arch=$(mt_installed_mt_arch); _mt_prep_rc=$?
        if [ "$_mt_prep_rc" -eq 2 ]; then
            warn "Installed MagiTrickle reports an ambiguous opkg architecture; refusing to guess, skipping MagiTrickle provisioning"
            return 1
        fi
        if [ "$_mt_prep_rc" -eq 1 ]; then
            warn "MagiTrickle is installed but its opkg architecture is not readable; leaving it untouched, skipping MagiTrickle provisioning"
            return 1
        fi
        case "$_mt_prep_arch" in
            aarch64-3.10_kn|mips-3.4_kn|mipsel-3.4_kn)
                MT_KN_ARCH=$_mt_prep_arch
                return 0 ;;
            *)
                warn "MagiTrickle is installed with non-Keenetic architecture '$_mt_prep_arch'; KAS never replaces a working installation and never migrates generic builds; skipping MagiTrickle provisioning"
                return 1 ;;
        esac
    fi
    if mt_select_kn_arch; then
        return 0
    fi
    # Fresh (or unregistered) device: derive the single supported _kn
    # architecture from the plain platform architecture Entware itself
    # registered, then register it in the KAS-owned fragment.
    _mt_prep_plain=""
    _mt_prep_ambig=0
    _mt_prep_list=$(opkg print-architecture 2>/dev/null) || _mt_prep_list=""
    while read -r _mt_prep_t _mt_prep_n _mt_prep_p _mt_prep_x; do
        [ "$_mt_prep_t" = arch ] && [ -z "$_mt_prep_x" ] || continue
        case "$_mt_prep_n" in
            aarch64-3.10|mips-3.4|mipsel-3.4)
                [ -n "$_mt_prep_plain" ] && [ "$_mt_prep_plain" != "$_mt_prep_n" ] &&
                    _mt_prep_ambig=1
                _mt_prep_plain=$_mt_prep_n ;;
        esac
    done <<EOF
$_mt_prep_list
EOF
    if [ "$_mt_prep_ambig" -ne 0 ] || [ -z "$_mt_prep_plain" ]; then
        warn "No supported Keenetic Entware _kn architecture is derivable from the registered opkg architectures; upstream publishes no _kn build for this platform (e.g. armv7-3.2) and generic MagiTrickle IPKs are forbidden; skipping MagiTrickle provisioning, install manually via upstream if needed"
        return 1
    fi
    MT_KN_ARCH="${_mt_prep_plain}_kn"
    _mt_reg_rc=0
    mt_register_kn_arch || _mt_reg_rc=$?
    if [ "$_mt_reg_rc" -eq 2 ]; then
        err "Cannot journal the KAS MagiTrickle architecture registration; installation aborted"
    fi
    if [ "$_mt_reg_rc" -ne 0 ]; then
        MT_KN_ARCH=""
        warn "Could not register the derived Keenetic Entware architecture; skipping MagiTrickle provisioning"
        return 1
    fi
    mt_select_kn_arch || {
        MT_KN_ARCH=""
        warn "Registration did not yield a unique supported Keenetic Entware _kn architecture; skipping MagiTrickle provisioning"
        return 1
    }
    return 0
}
# END MAGITRICKLE KN ARCH PREP v1

# ---------------------------
# MAGITRICKLE
# ---------------------------
# Keep running the upstream helper on every installer run so future feed-layout
# changes can still be applied. A second full opkg update is needed only when
# that helper actually changes the opkg repository configuration: otherwise the
# initial opkg update above has already refreshed the existing MagiTrickle feeds.
opkg_repo_snapshot() {
    for _opkg_conf in /opt/etc/opkg/*.conf; do
        [ -f "$_opkg_conf" ] || continue
        printf '%s\n' "### $_opkg_conf"
        cat "$_opkg_conf" 2>/dev/null || true
    done
}

# BEGIN MAGITRICKLE PROVISION v1
mt_provision_install() {
    _kas_mt_repo_existed=0
    if [ -e /opt/etc/opkg/magitrickle.conf ] || [ -L /opt/etc/opkg/magitrickle.conf ]; then
        _kas_mt_repo_existed=1
    fi
    MAGITRICKLE_REPO_BEFORE=$(opkg_repo_snapshot)
    _mt_repo_usable=1

    log "Ensuring MagiTrickle package repository..."
    # The upstream helper prints an interactive "do not forget to install magitrickle"
    # reminder. install.sh performs that step itself, so suppress helper stdout to avoid
    # telling users to repeat an action that is already automated. Keep stderr visible.
    rm -f "$MAGITRICKLE_REPO_STAGE" 2>/dev/null || true
    # Small script payload: bounded metadata budget with explicit transport
    # classification (small-transfer tracking). The helper below keeps the downloaded
    # bytes unexecuted until the shell syntax check below; sh -n remains the
    # authenticity gate. A MagiTrickle feed outage alone must not abort the whole
    # install: the pinned fallback below covers a first install when the
    # repository cannot be prepared.
    if ! download_small_file_bounded "https://bin.magitrickle.dev/packages/add_repo.sh" "$MAGITRICKLE_REPO_STAGE"; then
        warn "MT upstream helper unavailable; pinned backup may be used for first install"
        _mt_repo_usable=0
    elif ! sh -n "$MAGITRICKLE_REPO_STAGE"; then
        warn "MT helper failed shell validation; refusing to execute"
        _mt_repo_usable=0
    elif ! sh "$MAGITRICKLE_REPO_STAGE" >/dev/null; then
        warn "MT repository helper failed; pinned backup may be used for first install"
        _mt_repo_usable=0
    fi
    rm -f "$MAGITRICKLE_REPO_STAGE" 2>/dev/null || true

    if [ "$_mt_repo_usable" -eq 1 ]; then
        MAGITRICKLE_REPO_AFTER=$(opkg_repo_snapshot)
        if [ "$_kas_mt_repo_existed" -eq 0 ] &&
           [ -f /opt/etc/opkg/magitrickle.conf ] && [ ! -L /opt/etc/opkg/magitrickle.conf ]; then
            kas_ledger_record owned repository magitrickle.conf ||
                err "Cannot journal newly created MagiTrickle OPKG source."
        fi
        if [ "$MAGITRICKLE_REPO_BEFORE" != "$MAGITRICKLE_REPO_AFTER" ]; then
            log "MagiTrickle repository configuration changed - refreshing package metadata..."
            if ! retry opkg update; then
                warn "MT feed refresh failed; pinned backup may be used for first install"
                _mt_repo_usable=0
            fi
        else
            log "MagiTrickle repository configuration unchanged - initial opkg update already refreshed its metadata"
        fi
    fi

    if pkg_is_installed magitrickle; then
        mt_verify_installed_kn ||
            err "Installed MagiTrickle architecture does not match Keenetic _kn; no automatic replacement"
        log "MagiTrickle already installed with matching Keenetic _kn architecture"
    else
        if [ "$_mt_repo_usable" -eq 1 ]; then
            # The official helper registers both the plain and the _kn feed,
            # so "opkg info magitrickle" legitimately lists two stanzas
            # (e.g. aarch64-3.10 and aarch64-3.10_kn). Ask opkg's own planner
            # which package it would install: opkg selects by version first,
            # then by architecture priority on equal versions. Require exactly
            # one magitrickle IPK and require its architecture to be MT_KN_ARCH.
            # A generic or ambiguous plan is refused before any package
            # transaction; the pinned _kn fallback remains the safe path.
            _mt_plan=$(opkg --noaction install magitrickle 2>&1) || _mt_plan=""
            _mt_plan_ipk=$(printf '%s\n' "$_mt_plan" |
                sed -n 's#.*/\(magitrickle_[^/]*\.ipk\).*#\1#p' | sort -u)
            _mt_plan_count=$(printf '%s\n' "$_mt_plan_ipk" | sed '/^$/d' | wc -l | tr -d ' ')
            if [ "$_mt_plan_count" -ne 1 ] ||
               [ "${_mt_plan_ipk##*_entware_}" != "${MT_KN_ARCH}.ipk" ]; then
                warn "MagiTrickle OPKG plan is missing/ambiguous/non-_kn; using pinned _kn backup instead"
                _mt_repo_usable=0
            else
                log "MagiTrickle OPKG plan selects $_mt_plan_ipk"
            fi
        fi
        if [ "$_mt_repo_usable" -eq 1 ]; then
            log "Installing MagiTrickle from official OPKG feed..."
            if ! opkg install magitrickle; then
                err "MT official OPKG install failed; refusing revision-switch after possible partial transaction"
            fi
            pkg_is_installed magitrickle ||
                err "MagiTrickle OPKG install returned success but package is absent"
            mt_verify_installed_kn ||
                err "Official feed selected non-_kn MagiTrickle; refusing to mark installation successful"
        else
            log "Trying pinned Keenetic MagiTrickle GitHub, then GitLab backup..."
            mt_verified_kn_fallback ||
                err "No verified _kn MagiTrickle backup could be installed"
        fi
    fi

    pkg_is_installed magitrickle || err "MagiTrickle is absent after installation"
    if kas_package_was_absent magitrickle; then
        kas_ledger_record owned package magitrickle || err "Cannot journal new MagiTrickle package installation."
    fi
    [ -x /opt/etc/init.d/S99magitrickle ] || err "MagiTrickle init script missing after installation"

    log "Starting MagiTrickle..."
    /opt/etc/init.d/S99magitrickle start || err "MagiTrickle start failed"
    # FIELD (MagiTrickle runtime gate): the init script result alone is not runtime proof; the
    # confirmation gate below is read-only (exactly one managed start above,
    # never an automatic retry that could race the upstream startup loop).
    magitrickle_dns_port
    mt_confirm_after_start || true
}
# END MAGITRICKLE PROVISION v1

if mt_prepare_kn_arch; then
    mt_provision_install
else
    log "MagiTrickle provisioning skipped; continuing with the rest of the install"
fi

# ---------------------------
# BYPASS RULES
# ---------------------------
log "Installing bypass rules..."

kas_trusted_directory /opt/etc /opt || err "Cannot verify the Entware configuration directory."
_kas_ndm_dir="$kas_trusted_path/ndm"
if [ -e "$_kas_ndm_dir" ] || [ -L "$_kas_ndm_dir" ]; then
    kas_trusted_directory /opt/etc/ndm /opt || err "Cannot verify the Netfilter parent directory."
    [ "$kas_trusted_path" = "$_kas_ndm_dir" ] || err "Entware root changed during hook delivery."
fi
if [ ! -e "$_kas_ndm_dir/netfilter.d" ] && [ ! -L "$_kas_ndm_dir/netfilter.d" ]; then
    mkdir -p "$_kas_ndm_dir/netfilter.d" || err "Cannot create the Netfilter hook directory."
fi
kas_trusted_directory /opt/etc/ndm/netfilter.d /opt || err "Cannot verify the Netfilter hook directory."
[ "$kas_trusted_path" = "$_kas_ndm_dir/netfilter.d" ] || err "Entware root changed during hook delivery."

_kas_bypass_hook_existed=0
_kas_bypass_hook="$kas_trusted_path/020-bypass_wa.sh"
if [ -e "$_kas_bypass_hook" ] || [ -L "$_kas_bypass_hook" ]; then
    [ ! -L "$_kas_bypass_hook" ] && [ -f "$_kas_bypass_hook" ] ||
        err "Existing Netfilter hook path is not a regular file."
    _kas_bypass_hook_existed=1
fi
# A hook already present in the trusted directory is reused without a second
# download only when it is a regular executable file whose sha256 matches the
# pinned installer revision. Every other case goes through the verified
# download chain below and stays fail-closed.
if [ "$_kas_bypass_hook_existed" -eq 1 ] &&
    project_script_reuse_pinned "$_kas_bypass_hook" "$KAS_BYPASS_HOOK_SHA256"; then
    log "Existing bypass hook matches the pinned installer revision; re-download skipped"
else
    if project_script_download "020-bypass-wa.sh" "$_kas_bypass_hook" "$KAS_BYPASS_HOOK_SHA256"; then
        chmod +x "$_kas_bypass_hook"
        if [ "$_kas_bypass_hook_existed" -eq 0 ]; then
            kas_ledger_record owned hook 020-bypass_wa.sh || err "Cannot journal newly installed Netfilter hook."
        fi
    else
        err "No verified bypass hook from the installer revision after raw/curl, raw/wget and GitHub API fallbacks."
    fi
fi

# On a first install, the KeeneticOS proxy configuration may survive a
# wiped/reinstalled Entware. Re-applying a verified project-owned ProxyN UP
# transition may trigger native netfilter.d hook application without reboot.
# On an existing Entware stack, never bounce reused ProxyN automatically.
# This is deliberately placed after hook delivery and before Mihomo startup.
#
# Issue #310 field finding: a fresh Entware stack often reuses a
# legacy-compatible Proxy0 left over from a previous installation. It is
# already trusted as the bypass_wa policy exit (proxy_is_compatible in
# ensure_bypass_policy_exit), so refusing only the interface toggle left the
# delivered hook unapplied: nothing else invoked netfilter.d, _CUST_BYPASS_WA_
# stayed absent and the installation failed. The trigger therefore accepts the
# SAME verified functional compatibility the routing decision accepts
# (canonical or legacy; foreign profiles are still refused) — still only on a
# fresh stack or a proxy created this run, and only when the interface is
# explicitly UP. The legacy description is never renamed.
activate_bypass_on_fresh_proxy() {
    [ -n "$PROXY_IFACE" ] || return 0
    if [ "$PROXY_CREATED_THIS_RUN" -ne 1 ] && [ "$PROXY_FRESH_ENTWARE" -ne 1 ]; then
        log "Skipping proxy activation: existing project stack and reused interface"
        return 0
    fi
    if ! load_rc_dump; then
        warn "Cannot re-check project ProxyN before activation; no interface toggle"
        return 0
    fi
    proxy_state "$PROXY_IFACE"
    if [ "$PROXY_STATE" != "FOUND" ] ||
       ! proxy_is_compatible "$PROXY_IFACE" "${PROXY_IFACE#Proxy}"; then
        warn "ProxyN is not a verified compatible project bridge (foreign or unverified); no interface toggle"
        return 0
    fi
    # Do not change an intentionally disabled proxy to UP. An existing
    # canonical proxy must explicitly have 'up' in running-config.
    if ! printf '%s\n' "$RC_DUMP" | awk -v iface="$PROXY_IFACE" '
        $0 == "interface " iface {block=1; next}
        block && /^!/ {exit !enabled}
        block && /^ *up *$/ {enabled=1}
        END {if (!enabled) exit 1}
    '; then
        warn "Project proxy is not explicitly UP; activation skipped to preserve owner configuration"
        return 0
    fi

    # A non-empty pending marker makes the EXIT/TERM/INT cleanup attempt
    # to re-enable the interface if anything fails after the DOWN step.
    PROXY_RESTORE_PENDING="$PROXY_IFACE"
    log "Reapplying newly installed bypass hook via project ${PROXY_IFACE} down/up (first-install profile)"
    if ! ndmc -c "interface ${PROXY_IFACE} down" >/dev/null 2>&1; then
        ndmc -c "interface ${PROXY_IFACE} up" >/dev/null 2>&1 || true
        PROXY_RESTORE_PENDING=""
        warn "ProxyN DOWN transition failed; Netfilter hook readiness still needs verification"
        return 0
    fi
    _ap_up_ok=0
    for _ap_attempt in 1 2 3; do
        if ndmc -c "interface ${PROXY_IFACE} up" >/dev/null 2>&1; then
            _ap_up_ok=1
            break
        fi
        sleep 1
    done
    if [ "$_ap_up_ok" -ne 1 ]; then
        err "Unable to restore ${PROXY_IFACE} UP after Netfilter hook trigger; installer will retry during cleanup"
    fi
    PROXY_RESTORE_PENDING=""
    log "Project ${PROXY_IFACE} UP restored; verifying bypass Netfilter in self-check"
}
if [ -x /opt/etc/ndm/netfilter.d/020-bypass_wa.sh ]; then
    activate_bypass_on_fresh_proxy
fi

# ---------------------------
# WATCHDOG
# ---------------------------
# Layout: the canonical watchdog lives at /opt/bin/mihomo_watchdog.sh;
# /opt/etc/cron.5mins/mihomo_watchdog is only a thin scheduler wrapper
# (exec). The installer installs the new layout on a clean router,
# accepts an existing new layout, and never touches legacy or unknown
# installations — update-watchdog.sh migrates; the installer installs
# and recognizes.
log "Installing watchdog..."

WATCHDOG_BIN="/opt/bin/mihomo_watchdog.sh"
WATCHDOG_CRON="/opt/etc/cron.5mins/mihomo_watchdog"
CRONTAB_FILE="/opt/etc/crontab"
WRAPPER_STAGE="/opt/etc/cron.5mins/.mihomo_watchdog.new.$$"
CRONTAB_STAGE="/opt/etc/.mihomo-crontab.new.$$"
CRON_CANDIDATE="/tmp/mihomo-crontab.new.$$"
BACKUP_STAGE="/opt/etc/.mihomo-watchdog-backup.new.$$"
# BEGIN WATCHDOG MANAGED FILES v1
# Shared by installer and updater, both under the existing lifecycle lock.
# Keenetic BusyBox stat does not provide GNU -c formatting.
wd_file_state() {
    local listing perms uid gid
    [ -f "$1" ] && [ ! -L "$1" ] || return 1
    listing=$(LC_ALL=C ls -ldn "$1" 2>/dev/null) || return 1
    set -- $listing
    [ "$#" -ge 4 ] || return 1
    perms="$1"; uid="$3"; gid="$4"
    printf '%s:%s:%s\n' "$uid" "$gid" "$perms"
}

wd_permissions() {
    local expected
    case "$2" in
        755) expected='-rwxr-xr-x' ;;
        600) expected='-rw-------' ;;
        *) return 1 ;;
    esac
    if [ "$(wd_file_state "$1")" != "0:0:$expected" ]; then
        chown 0:0 "$1" && chmod "$2" "$1" || return 1
    fi
    [ "$(wd_file_state "$1")" = "0:0:$expected" ]
}

wd_wrapper_install() {
    mkdir -p /opt/etc/cron.5mins || return 1
    [ ! -L "$WATCHDOG_CRON" ] || return 1
    if [ -f "$WATCHDOG_CRON" ] &&
       [ "$(cat "$WATCHDOG_CRON")" = "$(printf '#!/bin/sh\nexec /opt/bin/mihomo_watchdog.sh "$@"\n')" ]; then
        wd_permissions "$WATCHDOG_CRON" 755
        return $?
    fi
    (umask 077; printf '#!/bin/sh\nexec /opt/bin/mihomo_watchdog.sh "$@"\n' > "$WRAPPER_STAGE") || return 1
    sh -n "$WRAPPER_STAGE" && wd_permissions "$WRAPPER_STAGE" 755 || return 1
    mv -f "$WRAPPER_STAGE" "$WATCHDOG_CRON"
}

wd_normalize_cron() {
    # Only recognized five-minute project routes are normalized. Unknown active
    # references are preserved and require operator review; comments are inert.
    [ -f "$CRONTAB_FILE" ] && [ ! -L "$CRONTAB_FILE" ] || return 1
    if ! awk -v direct='*/5 * * * * root /bin/sh /opt/etc/cron.5mins/mihomo_watchdog' '
    /^[[:space:]]*#/ || /^[[:space:]]*$/ {lines[++n]=$0; next}
    {
        line=$0; norm=$0; gsub(/^[ \t]+|[ \t]+$/, "", norm); gsub(/[ \t]+/, " ", norm)
        prefix="*/5 * * * * root "
        cmd=substr(norm,length(prefix)+1)
        if (substr(norm,1,length(prefix)) == prefix) {
            if (cmd == "run-parts /opt/etc/cron.5mins" || cmd == "/opt/bin/run-parts /opt/etc/cron.5mins") {
                if (!route) route=line
                next
            }
            if (cmd == "/bin/sh /opt/etc/cron.5mins/mihomo_watchdog" || cmd == "/opt/etc/cron.5mins/mihomo_watchdog" ||
                cmd == "/bin/sh /opt/bin/mihomo_watchdog.sh" || cmd == "/opt/bin/mihomo_watchdog.sh") next
        }
        if (index(norm,"mihomo_watchdog") || index(norm,"cron.5mins")) unknown=1
        lines[++n]=line
    }
    END {
        if (unknown) exit 2
        for (i=1;i<=n;i++) print lines[i]
        if (route) print route; else print direct
    }' "$CRONTAB_FILE" > "$CRON_CANDIDATE"; then
        return 1
    fi
    if cmp -s "$CRONTAB_FILE" "$CRON_CANDIDATE"; then
        rm -f "$CRON_CANDIDATE"
        return 0
    fi
    cp -p "$CRONTAB_FILE" "$CRONTAB_STAGE" &&
        cat "$CRON_CANDIDATE" > "$CRONTAB_STAGE" || return 1
    mv -f "$CRONTAB_STAGE" "$CRONTAB_FILE" || return 1
    rm -f "$CRON_CANDIDATE"
    if [ -x /opt/etc/init.d/S10cron ]; then /opt/etc/init.d/S10cron restart || return 1; fi
}
# END WATCHDOG MANAGED FILES v1


watchdog_is_canonical() {
    [ -f "$1" ] && grep -q "MIHOMO WATCHDOG SCRIPT" "$1" 2>/dev/null
}

install_watchdog_bin() {
    mkdir -p /opt/bin || return 1
    if ! project_script_download "mihomo-watchdog.sh" "$TMP_DIR/mihomo-watchdog.new" "$KAS_WATCHDOG_SHA256"; then
        warn "Watchdog download failed after raw/curl, raw/wget and GitHub API fallbacks"
        return 1
    fi
    # Same watchdog-specific sanity marker as update-watchdog.sh; generic shell
    # syntax validation already ran inside project_script_download().
    if ! grep -q "MIHOMO WATCHDOG SCRIPT" "$TMP_DIR/mihomo-watchdog.new"; then
        warn "Watchdog sanity marker missing, not installed"
        return 1
    fi
    # Same-filesystem staging: copy the validated candidate next to its
    # destination, then commit with one atomic rename. The canonical
    # watchdog never passes through a partially copied state; a crash
    # mid-copy leaves only this updater's stage file, which the next
    # install.sh or update-watchdog.sh run removes.
    if ! cp -f "$TMP_DIR/mihomo-watchdog.new" "$WATCHDOG_STAGE"; then
        warn "Failed to stage the new watchdog at $WATCHDOG_STAGE"
        return 1
    fi
    wd_permissions "$WATCHDOG_STAGE" 755 || return 1
    if ! mv -f "$WATCHDOG_STAGE" "$WATCHDOG_BIN"; then
        warn "Failed to install $WATCHDOG_BIN"
        return 1
    fi
    return 0
}

ensure_watchdog_cron() {
    wd_wrapper_install || return 1
    mkdir -p /opt/var/log
    touch /opt/var/log/mihomo_watchdog.log
    chmod 666 /opt/var/log/mihomo_watchdog.log
    wd_normalize_cron || return 1
}

_kas_wd_bin_existed=0
_kas_wd_wrapper_existed=0
if [ -e "$WATCHDOG_BIN" ] || [ -L "$WATCHDOG_BIN" ]; then _kas_wd_bin_existed=1; fi
if [ -e "$WATCHDOG_CRON" ] || [ -L "$WATCHDOG_CRON" ]; then _kas_wd_wrapper_existed=1; fi
if watchdog_is_canonical "$WATCHDOG_BIN"; then
    wd_permissions "$WATCHDOG_BIN" 755 || err "Watchdog permissions need repair"
    # Canonical binary present: accept the new layout, keep one cron route.
    # A wrapper is recognized by its exec line, so a full watchdog that
    # merely mentions the canonical path in its header is not mistaken
    # for one.
    if [ -f "$WATCHDOG_CRON" ] && ! grep -q "^exec $WATCHDOG_BIN" "$WATCHDOG_CRON" 2>/dev/null; then
        warn "Unknown file at $WATCHDOG_CRON, left unchanged"
    elif [ -f "$WATCHDOG_CRON" ]; then
        wd_permissions "$WATCHDOG_BIN" 755 && wd_permissions "$WATCHDOG_CRON" 755 &&
            wd_normalize_cron || err "Watchdog permissions/schedule need repair"
        log "New watchdog layout already in place"
    else
        log "Canonical watchdog present, installing cron wrapper"
        ensure_watchdog_cron || warn "Watchdog cron wrapper installation failed"
    fi
elif watchdog_is_canonical "$WATCHDOG_CRON"; then
    # Old project layout (full watchdog in cron.5mins): not the installer's
    # job to migrate — the updater owns that transition.
    warn "Legacy watchdog installation detected."
    warn "Left unchanged."
    warn "Use update-watchdog.sh to migrate/update it safely."
elif [ -e "$WATCHDOG_BIN" ] || [ -e "$WATCHDOG_CRON" ]; then
    warn "Unrecognized watchdog installation, left unchanged"
else
    log "Installing canonical watchdog to $WATCHDOG_BIN"
    if install_watchdog_bin && ensure_watchdog_cron; then
        log "Watchdog installed (new layout)"
    else
        warn "Watchdog installation incomplete"
    fi
fi

# Record only files that were absent at entry and now match project signatures.
if [ "$_kas_wd_bin_existed" -eq 0 ] && watchdog_is_canonical "$WATCHDOG_BIN"; then
    kas_ledger_record owned watchdog binary || err "Cannot journal new watchdog binary."
fi
if [ "$_kas_wd_wrapper_existed" -eq 0 ] && [ -f "$WATCHDOG_CRON" ] &&
   [ ! -L "$WATCHDOG_CRON" ] &&
   [ "$(cat "$WATCHDOG_CRON")" = "$(printf '#!/bin/sh\nexec /opt/bin/mihomo_watchdog.sh "$@"\n')" ]; then
    kas_ledger_record owned watchdog wrapper || err "Cannot journal new watchdog wrapper."
fi

# ---------------------------
# MIHOMO SERVICE STATE
# ---------------------------
# A repeat install with an unchanged Mihomo binary/config should be a true
# no-op for the running service. Restart only when this installer changed
# something Mihomo must reload. If the service is stopped, start it so the
# installer can still satisfy its working-stack contract.
# The init script is resolved by the guarded contract
# (S28mihomo or S99mihomo, exactly one authoritative script, ambiguity
# fails closed) instead of the literal S99 path.
mp_known || err "Runtime UNKNOWN; service action aborted."
MIHOMO_SERVICE_ACTION=none
if resolve_mihomo_init; then
    MIHOMO_INIT_SCRIPT="$MIHOMO_INIT_RESOLVED"
    if [ "$MIHOMO_RESTART_NEEDED" -eq 1 ]; then
        if mihomo_running; then
            log "Mihomo binary/config changed - restarting service"
            "$MIHOMO_INIT_SCRIPT" restart || warn "Mihomo restart failed"
            MIHOMO_SERVICE_ACTION=restart
        else
            log "Mihomo binary/config changed and service is stopped - starting service"
            mp_stopped || err "Cannot prove stop before service start."
            "$MIHOMO_INIT_SCRIPT" start || warn "Mihomo start failed"
            MIHOMO_SERVICE_ACTION=start
        fi
    elif mihomo_running; then
        log "Mihomo binary/config unchanged and daemon is running - restart skipped"
    else
        log "Mihomo binary/config unchanged but daemon is stopped - starting service"
        mp_stopped || err "Cannot prove stop before service start."
        "$MIHOMO_INIT_SCRIPT" start || warn "Mihomo start failed"
        MIHOMO_SERVICE_ACTION=start
    fi
else
    case "$MIHOMO_INIT_STATE" in
        absent)
            warn "Mihomo init script not found (expected S28mihomo or S99mihomo), cannot manage Mihomo service"
            ;;
        ambiguous)
            warn "Both /opt/etc/init.d/S28mihomo and /opt/etc/init.d/S99mihomo exist; ownership is ambiguous and the installer will not pick one. Remove the stale leftover so exactly one Mihomo init script remains."
            ;;
        *)
            warn "Mihomo init script unusable (${MIHOMO_INIT_STATE%%:*}): ${MIHOMO_INIT_STATE#*:}, cannot manage Mihomo service"
            ;;
    esac
fi

if [ "$MIHOMO_SERVICE_ACTION" != "none" ]; then
    sleep 2
    mp_running || err "Mihomo start/restart could not be confirmed."
fi

# ---------------------------
# POST-INSTALL SELF-CHECK
# ---------------------------
# Validates what this installer promises to install. install.sh leaves a
# bootstrap config.yaml (mixed-port 7890) in place unless a user config
# already exists. Missing config.yaml means bootstrap creation failed — FAIL.
# Port 7890 is checked whenever a config exists: the bootstrap must
# listen on 7890, so a miss here means Mihomo is not running properly (or a
# user config does not define the contract port) — never a package
# placeholder, which install.sh replaces.
FAILS=0
WARNS=0

check_ok()   { status_out "$COLOR_GREEN" "[ok] $1"; }
check_warn() { status_out "$COLOR_YELLOW" "[WARN] $1"; WARNS=$((WARNS+1)); }
check_fail() { status_out "$COLOR_RED" "[FAIL] $1"; FAILS=$((FAILS+1)); }
check_info() { status_out "$COLOR_CYAN" "[info] $1"; }

# One-Mihomo invariant: executable self-check probes reuse the conservative
# mihomo_running() guard defined before the Mihomo install section.

mihomo_contract_port_listening() {
    if command -v netstat >/dev/null 2>&1; then
        netstat -tln 2>/dev/null | grep -q 7890
        return $?
    fi
    if command -v ss >/dev/null 2>&1; then
        ss -tln 2>/dev/null | grep -q 7890
        return $?
    fi
    return 2
}

wait_for_mihomo_contract_port() {
    # Some constrained routers (observed on KN-1010 / MT7621) return from the
    # init-script start before Mihomo has opened its listening socket. Check
    # immediately, then allow up to five seconds for the contract port to
    # appear. Fast devices pay no delay.
    _wp_try=0
    while [ "$_wp_try" -le 5 ]; do
        if mihomo_contract_port_listening; then
            return 0
        else
            _wp_rc=$?
        fi
        [ "$_wp_rc" -eq 2 ] && return 2
        [ "$_wp_try" -eq 5 ] && break
        _wp_try=$((_wp_try + 1))
        sleep 1
    done
    return 1
}

CONFIG="/opt/etc/mihomo/config.yaml"

# Mihomo binary + version
MIHOMO_BIN=$(resolve_installed_mihomo 2>/dev/null || true)
if [ -n "$MIHOMO_BIN" ]; then
    if ! mp_stopped; then
        check_info "Mihomo daemon is running or unknown - binary probe (-v) skipped (one-Mihomo invariant); runtime execution is not verified by this probe"
    elif MIHOMO_VERSION_OUTPUT=$("$MIHOMO_BIN" -v 2>/dev/null); then
        check_ok "Mihomo binary: $(printf '%s\n' "$MIHOMO_VERSION_OUTPUT" | head -1)"
    else
        check_fail "Mihomo binary exists but 'mihomo -v' failed"
    fi
else
    check_fail "Mihomo binary not found (/opt/sbin/mihomo or /opt/bin/mihomo)"
fi

# Mihomo init script (guarded S28/S99 resolution)
if resolve_mihomo_init; then
    check_ok "Mihomo init script present: $MIHOMO_INIT_RESOLVED"
else
    case "$MIHOMO_INIT_STATE" in
        absent)
            check_fail "Mihomo init script missing (expected /opt/etc/init.d/S28mihomo or /opt/etc/init.d/S99mihomo)"
            ;;
        ambiguous)
            check_fail "Both /opt/etc/init.d/S28mihomo and /opt/etc/init.d/S99mihomo exist (ambiguous ownership; remove the stale leftover)"
            ;;
        *)
            check_fail "Mihomo init script unusable (${MIHOMO_INIT_STATE%%:*}): ${MIHOMO_INIT_STATE#*:}"
            ;;
    esac
fi

# Project proxy — canonical or legacy-compatible ProxyN. Compatibility is
# verified against a freshly validated running-config snapshot by SOCKS5 +
# socks5-udp + 127.0.0.1:7890. Legacy descriptions are informational only and
# are never rewritten. An ndmc failure here is UNKNOWN: reported as FAIL.
if [ -z "$PROXY_IFACE" ]; then
    check_fail "No project proxy (ndmc read failed during selection, or no free ProxyN with foreign Proxy0)"
elif ! load_rc_dump; then
    check_fail "Proxy state cannot be determined (running-config read failed)"
else
    proxy_state "$PROXY_IFACE"
    if [ "$PROXY_STATE" = "FOUND" ]; then
        proxy_profile_class "$PROXY_IFACE" "${PROXY_IFACE#Proxy}"
        case "$PROXY_PROFILE" in
            canonical)
                check_ok "Project proxy ${PROXY_IFACE}: canonical mihomo t2s${PROXY_IFACE#Proxy}, SOCKS5 UDP -> 127.0.0.1:7890"
                ;;
            legacy)
                check_ok "Project proxy ${PROXY_IFACE}: legacy-compatible SOCKS5 UDP -> 127.0.0.1:7890"
                check_info "Legacy Proxy description preserved as-is; rename to mihomo t2s${PROXY_IFACE#Proxy} is not required"
                ;;
            *)
                check_fail "Project proxy ${PROXY_IFACE} does not match the compatible SOCKS5-UDP 127.0.0.1:7890 profile"
                ;;
        esac
    else
        check_fail "Project proxy ${PROXY_IFACE} is missing"
    fi
fi

# DNS transit interception
if ndmc -c "show running-config" 2>/dev/null | grep -q "intercept enable"; then
    check_ok "DNS transit interception enabled"
else
    check_fail "DNS transit interception (dns-proxy intercept enable) not found"
fi

# Bypass rules: prove the live Netfilter capability, not merely a file.
# -C is a read-only exact rule check and is independent of iptables -S print
# normalization (--set-mark vs --set-xmark). Keep a bounded policy API probe.
check_bypass_netfilter_runtime() {
    _br_hook=/opt/etc/ndm/netfilter.d/020-bypass_wa.sh
    _br_chain=_CUST_BYPASS_WA_
    _br_ports=1400,3478,3482
    if [ ! -x "$_br_hook" ]; then
        check_fail "bypass_wa hook missing or not executable ($_br_hook)"
        return 0
    fi
    check_ok "bypass_wa hook installed and executable (does not prove live rules)"

    if ! command -v iptables >/dev/null 2>&1; then
        check_fail "bypass_wa runtime cannot be verified: iptables not found"
        return 0
    fi
    if ! command -v curl >/dev/null 2>&1 || ! command -v jq >/dev/null 2>&1; then
        check_fail "bypass_wa runtime policy mark cannot be verified: curl/jq missing"
        return 0
    fi
    if ! _br_api=$(curl -fSs --connect-timeout 3 --max-time 5 http://localhost:79/rci/show/ip/policy 2>/dev/null); then
        check_fail "bypass_wa runtime policy mark unavailable: Keenetic API query failed"
        return 0
    fi
    if ! _br_mark=$(printf '%s\n' "$_br_api" |
        jq -er '[.[] | select(.description == "bypass_wa") | .mark] | if length == 1 then .[0] else empty end' 2>/dev/null); then
        check_fail "bypass_wa runtime policy mark unavailable or ambiguous"
        return 0
    fi
    case "$_br_mark" in
        ''|*[!0123456789abcdefABCDEF]*)
            check_fail "bypass_wa runtime policy mark is invalid (expected hexadecimal)"
            return 0
            ;;
    esac

    # -C and -S can disagree for extension matches on some Keenetic
    # xtables builds: the NC-1812 field A/B proved all three mangle rules
    # while -C returned negative. Read-only -S is also what Doctor uses.
    # Validate the complete serialized chain, including exact policy mark,
    # full mark masks and MARK -> CONNMARK -> RETURN order. Do not accept an
    # empty chain, partial rules, duplicates or unrelated extra rules.
    # Netfilter rewrite callbacks are asynchronous on some devices.
    # Bound the read-only verification to eight snapshots (~14 seconds max).
    # A real missing/incomplete chain remains a hard FAIL; no firewall writes,
    # reloads or interface toggles occur during these retries.
    _br_probe_once() {
    _br_chain_dump=""
    if ! _br_chain_dump=$(iptables -t mangle -S "$_br_chain" 2>&1); then
        # The probe previously collapsed every nonzero answer into one fault
        # (issue #310): a not-yet-created chain, a concurrent KeeneticOS
        # firewall rebuild holding the xtables lock and a genuine read error
        # all reported identically. Classify from the captured stderr so the
        # final message names the real cause and a safe next step.
        case "$_br_chain_dump" in
            *"No chain/target/match"*|*"no chain/target/match"*|*"Chain does not exist"*|*"chain does not exist"*)
                _br_last_fault="chain absent (netfilter hook has not applied yet)"
                ;;
            *"Resource temporarily unavailable"*|*"Resource busy"*|*"xtables.lock"*)
                _br_last_fault="iptables busy (firewall rebuild or xtables lock in progress)"
                ;;
            *)
                _br_last_fault="chain cannot be inspected"
                ;;
        esac
        return 1
    fi
    if ! _br_pre=$(iptables -t mangle -S PREROUTING 2>&1); then
        _br_last_fault="PREROUTING cannot be inspected"
        return 1
    fi
    if ! printf '%s\n' "$_br_pre" | awk -v chain="$_br_chain" '
        $1=="-A" && $2=="PREROUTING" && $3=="-m" &&
        $4=="mark" && $5=="--mark" && ($6=="0x0" || $6=="0x0/0xffffffff") &&
        $7=="-j" && $8==chain && NF==8 {hits++}
        END {exit !(hits==1)}
    '; then
        _br_last_fault="PREROUTING link missing or ambiguous"
        return 1
    fi

    if ! printf '%s\n' "$_br_chain_dump" | awk -v chain="$_br_chain" -v ports="$_br_ports" -v mark="$_br_mark" '
        BEGIN {wanted=tolower("0x" mark)}
        function base() {
            return NF>=10 && $1=="-A" && $2==chain &&
                $3=="-p" && $4=="udp" && $5=="-m" &&
                $6=="multiport" && $7=="--dports" &&
                $8==ports && $9=="-j"
        }
        $1=="-N" && $2==chain && NF==2 {headers++; next}
        $1=="-A" && $2==chain {
            rules++
            if (!base()) {bad++; next}
            if (rules==1 && $10=="MARK" && NF==12 &&
                (($11=="--set-mark" && tolower($12)==wanted) ||
                 ($11=="--set-xmark" &&
                  (tolower($12)==wanted || tolower($12)==wanted "/0xffffffff")))) {
                good_mark++; next
            }
            if (rules==2 && $10=="CONNMARK" && $11=="--save-mark" &&
                (NF==11 || (NF==15 && $12=="--nfmask" &&
                 tolower($13)=="0xffffffff" && $14=="--ctmask" &&
                 tolower($15)=="0xffffffff"))) {
                good_connmark++; next
            }
            if (rules==3 && $10=="RETURN" && NF==10) {
                good_return++; next
            }
            bad++
            next
        }
        NF {bad++}
        END {
            exit !(headers==1 && rules==3 && bad==0 &&
                   good_mark==1 && good_connmark==1 && good_return==1)
        }
    '; then
        _br_last_fault="chain incomplete, wrong mark/mask, wrong order or unverified"
        return 1
    fi
        return 0
    }
    _br_round=1
    _br_max_rounds=8
    while :; do
        if _br_probe_once; then
            check_ok "bypass_wa LIVE Netfilter: PREROUTING + UDP multiport MARK(0x$_br_mark)/CONNMARK-save/RETURN verified via iptables -S"
            if [ "$_br_round" -gt 1 ]; then
                check_info "bypass_wa live rules became ready after $_br_round read-only checks (2s interval)"
            fi
            return 0
        fi
        [ "$_br_round" -lt "$_br_max_rounds" ] || break
        sleep 2
        _br_round=$((_br_round + 1))
    done
    check_fail "bypass_wa Netfilter not ready after $_br_round read-only checks: $_br_last_fault; required policy mark=0x$_br_mark"
    # One plain-language line with a safe next step, so a non-technical user
    # does not have to read the verbose log or run diagnostic commands.
    case "$_br_last_fault" in
        "chain absent"*)
            check_info "bypass_wa: KeeneticOS has not rebuilt the firewall since hook delivery. Safe next step: wait about 10 minutes and re-run mihomo-doctor.sh; rebuilding the firewall (a single router reboot also does that) lets the hook run again. Do not run iptables commands manually."
            ;;
        "iptables busy"*)
            check_info "bypass_wa: a firewall rebuild is holding iptables right now. Safe next step: re-run mihomo-doctor.sh in a few minutes."
            ;;
        *)
            check_info "bypass_wa: iptables returned an unexpected read error. Safe next step: re-run mihomo-doctor.sh and keep its output if the problem persists."
            ;;
    esac

}
check_bypass_netfilter_runtime

# bypass_wa policy exit: report specifically whether the selected project
# proxy is permitted; other permits (e.g. a manually bound VPN) are fine and
# preserved
_bp_state=$(ndmc -c "show running-config" 2>/dev/null | awk -v px="${PROXY_IFACE:-__none__}" '
    /^ip policy / {pdesc=0; ppermit=0; pother=0; inblk=1; next}
    inblk && /^ *description bypass_wa *$/ {pdesc=1}
    inblk && $0 ~ "^ *permit global " px " *$" {ppermit=1}
    inblk && /^ *permit global [A-Za-z0-9_-]+ *$/ {pother=1}
    /^!/ {if (inblk && pdesc) {if (ppermit) st="bound"; else if (pother) st="other"} inblk=0}
    END {if (inblk && pdesc) {if (ppermit) st="bound"; else if (pother) st="other"}; print st""}
')
case "$_bp_state" in
    bound) check_ok "bypass_wa policy has permit global ${PROXY_IFACE}" ;;
    other) check_warn "bypass_wa policy has interface permits but not ${PROXY_IFACE:-the project proxy} — VoIP exit is not the project proxy" ;;
    *)     check_warn "bypass_wa policy missing or has no interface permit — VoIP bypass has no exit route" ;;
esac

# Watchdog: canonical binary + cron wrapper (or a legacy layout we left alone)
if watchdog_is_canonical "$WATCHDOG_BIN"; then
    check_ok "watchdog canonical present ($WATCHDOG_BIN)"
    if [ -x "$WATCHDOG_CRON" ] && grep -q "^exec $WATCHDOG_BIN" "$WATCHDOG_CRON" 2>/dev/null; then
        check_ok "watchdog cron wrapper present"
    else
        check_fail "watchdog cron wrapper missing or does not point at $WATCHDOG_BIN"
    fi
elif watchdog_is_canonical "$WATCHDOG_CRON"; then
    check_warn "Legacy watchdog layout (full script in cron.5mins) — left unchanged, update-watchdog.sh migrates"
else
    check_fail "watchdog not installed (neither $WATCHDOG_BIN nor legacy cron layout found)"
fi
if grep -q "cron.5mins" /opt/etc/crontab 2>/dev/null || grep -q "mihomo_watchdog" /opt/etc/crontab 2>/dev/null; then
    check_ok "watchdog scheduled in crontab"
else
    check_fail "watchdog not scheduled (no cron.5mins/mihomo_watchdog entry in /opt/etc/crontab)"
fi

# Cron
if [ -x /opt/etc/init.d/S10cron ]; then
    check_ok "cron init script present"
    if ps 2>/dev/null | grep -q "[c]ron"; then
        check_ok "cron is running"
    else
        check_warn "cron process not visible in ps (init script present)"
    fi
else
    check_fail "cron init script /opt/etc/init.d/S10cron missing"
fi

# MagiTrickle
if opkg list-installed 2>/dev/null | grep -q "^magitrickle "; then
    check_ok "MagiTrickle installed"
    if [ -x /opt/etc/init.d/S99magitrickle ]; then
        check_ok "MagiTrickle init script present"
    else
        check_warn "MagiTrickle init script /opt/etc/init.d/S99magitrickle missing"
    fi
    # FIELD (MagiTrickle runtime gate): package/init-script presence is not runtime proof. The old
    # outcome could claim success while magitrickled was already stopped.
    if mt_runtime_state; then
        check_ok "MagiTrickle process running (magitrickled PID(s):$MT_PIDS; process check only, not DNS/Netfilter functional health)"
        mt_final_dns_check
    else
        _mt_final_state=$?
        if [ "$_mt_final_state" -eq 1 ]; then
            check_warn "MT_RUNTIME_STOPPED: magitrickled is not running at the final checkpoint (installer cannot confirm MagiTrickle started) - check read-only first: pidof magitrickled, cat /proc/uptime, then Doctor (MagiTrickle section)"
            check_info "MT_RUNTIME_ASYNC: for the first 300 s after boot the upstream init keeps a background startup loop retrying magitrickled, so do not run /opt/etc/init.d/S99magitrickle start while that loop may be active - a second start would create a duplicate loop; even after 300 s start manually only after confirming no startup loop is running and the daemon is still absent"
        else
            check_warn "MT_RUNTIME_UNKNOWN: magitrickled process state cannot be determined (pidof missing or restricted /proc) - verify manually: pidof magitrickled"
        fi
    fi
else
    check_fail "MagiTrickle package not installed"
fi

# S00ubifs (ram mode only): check actual protection rather than file presence.
if [ "$MODE" = "ram" ]; then
    if installer_tmpfs_protection_ready "$S00_SCRIPT" "$S00_ROOT" "$PROC_MOUNTS"; then
        check_ok "S00ubifs enabled; /opt/tmp, /opt/var/log and /opt/var/run are active tmpfs (ram mode)"
    else
        check_fail "S00ubifs RAM protection missing/disabled or required tmpfs unmounted (ram mode)"
    fi
fi

# Config.yaml: the bootstrap (mixed-port 7890) should always be present;
# port 7890 is checked whenever a config exists.
if [ -f "$CONFIG" ]; then
    if ! mp_stopped; then
        check_info "Mihomo config syntax check skipped - the daemon is running or unknown and 'mihomo -t' would execute a second Mihomo (one-Mihomo invariant); this probe does not verify the running config"
    elif ${MIHOMO_BIN} -t -d /opt/etc/mihomo -f "$CONFIG" >/dev/null 2>&1; then
        check_ok "Mihomo config syntax valid"
    else
        check_warn "Mihomo config syntax check (mihomo -t) failed"
    fi
    if wait_for_mihomo_contract_port; then
        check_ok "Port 7890 listening"
    else
        _wp_result=$?
        if [ "$_wp_result" -eq 2 ]; then
            check_info "Port 7890 listener check skipped — neither netstat nor ss is available"
        else
            check_warn "Port 7890 still not listening after 5s startup wait — verify Mihomo startup/config/logs"
        fi
    fi
else
    check_fail "config.yaml not found (required bootstrap missing) — project ProxyN cannot reach Mihomo on 7890"
fi

# Mihomo endpoint distinction (read-only): the project ProxyN upstream needs
# a SOCKS5/Mixed endpoint on 7890. A user config exposing only transparent
# proxy ports (tproxy/redir) cannot feed ProxyN; the installer never
# modifies the user config — reported so the gap is visible immediately.
if [ -f "$CONFIG" ] &&    grep -qE '^[[:space:]]*(tproxy-port|redir-port):' "$CONFIG" &&    ! grep -qE '^[[:space:]]*(mixed-port|socks-port|port):' "$CONFIG"; then
    check_warn "config.yaml defines only transparent-proxy ports (tproxy/redir) and no SOCKS5/Mixed endpoint — the project ProxyN upstream (127.0.0.1:7890) needs one, e.g. 'mixed-port: 7890' (user config is never modified by the installer)"
fi

# Free-space / update-staging headroom on /opt.
# Use the same model as update-mihomo.sh: current binary size + 4 MB margin.
# This avoids a fixed absolute threshold that is noisy on small internal
# Entware filesystems while still surfacing a real inability to stage an update.
AVAIL_KB=$(df -k /opt 2>/dev/null | awk 'NR==2 {print $4}')
BIN_SIZE_BYTES=$(wc -c < "$MIHOMO_BIN" 2>/dev/null || true)
_SPACE_VALID=1
case "$AVAIL_KB" in ''|*[!0-9]*) _SPACE_VALID=0 ;; esac
case "$BIN_SIZE_BYTES" in ''|*[!0-9]*) _SPACE_VALID=0 ;; esac
if [ "$_SPACE_VALID" -ne 1 ]; then
    check_info "Mihomo update staging headroom on /opt: cannot determine"
else
    BIN_SIZE_KB=$(( (BIN_SIZE_BYTES + 1023) / 1024 ))
    STAGE_NEED_KB=$((BIN_SIZE_KB + MIHOMO_STAGE_MARGIN_KB))
    if [ "$AVAIL_KB" -lt "$STAGE_NEED_KB" ]; then
        check_warn "Mihomo update staging headroom is insufficient on /opt: ${AVAIL_KB} KB available, current-binary estimate needs ~${STAGE_NEED_KB} KB (${BIN_SIZE_KB} KB binary + ${MIHOMO_STAGE_MARGIN_KB} KB margin)"
    else
        check_ok "Mihomo update staging headroom on /opt: ${AVAIL_KB} KB available; current-binary estimate needs ~${STAGE_NEED_KB} KB"
    fi
fi

# Verdict
if [ "$FAILS" -gt 0 ]; then
    status_out "$COLOR_RED" "[FAIL] $FAILS check(s) failed, $WARNS warning(s) — installation incomplete"
    exit 1
fi
if [ "$WARNS" -gt 0 ]; then
    status_out "$COLOR_GREEN" "[OK] Done ($WARNS warning(s))"
else
    status_out "$COLOR_GREEN" "[OK] Done"
fi

# Full-content EOF contract marker for staged validation (issue #232).
# KAS_EOF_V1
