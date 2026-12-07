#!/bin/sh
# 11-x1607ca-pciguard-fix.sh
# Guard /etc/init/pciguard.conf pre-start when Thunderbolt/PCI-allowlist sysfs interfaces are absent
# so pciguard does not crash-loop 4x and trigger pciguard-watchdog at every boot.
# Pure POSIX /bin/sh - Zero Python - Zero External Dependencies

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
    [ -z "$ROOT" ] && LIVE=1 || LIVE=0
elif [ -d /roota/etc ]; then
    ROOT="/roota"
    LIVE=0
else
    ROOT=""
    LIVE=1
fi

ACTION="apply"
while [ $# -gt 0 ]; do
    case "$1" in
        --test) ACTION="test" ;;
        *) ;;
    esac
    shift
done

WORK_DIR=""
STAGING_TMP=""
REMOUNTED_RO=0

run_priv() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

cleanup() {
    if [ -n "${STAGING_TMP:-}" ] && [ -e "$STAGING_TMP" ]; then
        run_priv rm -f -- "$STAGING_TMP" 2>/dev/null || true
    fi
    if [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR" 2>/dev/null || true
    fi
    if [ "${REMOUNTED_RO:-0}" -eq 1 ]; then
        run_priv sync 2>/dev/null || true
        run_priv mount -o remount,ro / 2>/dev/null || true
    fi
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

ensure_workdir() {
    if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
        [ -d /tmp ] || run_priv mkdir -p -m 1777 -- /tmp
        WORK_DIR=$(mktemp -d /tmp/patch11-pciguard.XXXXXX)
        chmod 0700 -- "$WORK_DIR"
    fi
}

restore_selinux() {
    dst="$1"
    ref="$2"
    ctx="$3"
    if [ -n "$ref" ] && [ -e "$ref" ] && [ ! -L "$ref" ] && command -v chcon >/dev/null 2>&1; then
        run_priv chcon -h --reference="$ref" -- "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        run_priv chcon -h -- "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if [ -n "$ref" ] && [ -e "$ref" ] && [ ! -L "$ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        ref_ctx=$(getfattr -h --only-values -n security.selinux -- "$ref" 2>/dev/null || true)
        if [ -n "$ref_ctx" ]; then
            run_priv setfattr -h -n security.selinux -v "$ref_ctx" -- "$dst" 2>/dev/null && return 0
        fi
    fi
    if command -v setfattr >/dev/null 2>&1; then
        run_priv setfattr -h -n security.selinux -v "$ctx" -- "$dst" 2>/dev/null || \
        run_priv setfattr -n security.selinux -v "$ctx" -- "$dst" 2>/dev/null || true
    fi
    return 0
}

install_guard() {
    conf="${ROOT}/etc/init/pciguard.conf"
    if [ ! -f "$conf" ] || [ -L "$conf" ]; then
        printf 'INFO: %s missing or symlink; skipping pciguard guard\n' "$conf"
        return 0
    fi

    ensure_workdir
    tmp_conf="${WORK_DIR}/pciguard.conf"
    if ! awk '
        BEGIN { skip = 0; inserted = 0 }
        /^# BEGIN_X1607CA_PCIGUARD_GUARD$/ { skip = 1; next }
        /^# END_X1607CA_PCIGUARD_GUARD$/ { skip = 0; next }
        skip { next }
        /^[[:space:]]*exec[[:space:]]+minijail0/ && !inserted {
            print "# BEGIN_X1607CA_PCIGUARD_GUARD"
            print "pre-start script"
            print "  if [ ! -d /sys/bus/thunderbolt/devices ] || [ ! -e /sys/bus/pci/drivers_allowlist_lockdown ]; then"
            print "    stop"
            print "    exit 0"
            print "  fi"
            print "end script"
            print "# END_X1607CA_PCIGUARD_GUARD"
            print ""
            inserted = 1
        }
        { print }
        END { if (!inserted) exit 2 }
    ' "$conf" > "$tmp_conf"; then
        printf 'ERROR: Could not find exec minijail0 line in %s\n' "$conf" >&2
        exit 1
    fi

    cur_h=$(sha256sum "$conf" 2>/dev/null | awk '{print $1}' || true)
    new_h=$(sha256sum "$tmp_conf" 2>/dev/null | awk '{print $1}' || true)

    ref_conf="${ROOT}/etc/init/cras.conf"
    [ -f "$ref_conf" ] && [ ! -L "$ref_conf" ] || ref_conf="${ROOT}/etc/init/ui.conf"
    [ -f "$ref_conf" ] && [ ! -L "$ref_conf" ] || ref_conf=""

    if [ -n "$new_h" ] && [ "$cur_h" = "$new_h" ]; then
        restore_selinux "$conf" "$ref_conf" "u:object_r:cros_conf_file:s0"
        return 0
    fi

    d_dir=$(dirname -- "$conf")
    STAGING_TMP=$(run_priv mktemp "${d_dir}/.pciguard.conf.XXXXXX")
    run_priv cp -f -- "$tmp_conf" "$STAGING_TMP"
    run_priv chown 0:0 -- "$STAGING_TMP"
    run_priv chmod 0644 -- "$STAGING_TMP"
    restore_selinux "$STAGING_TMP" "$ref_conf" "u:object_r:cros_conf_file:s0"
    run_priv mv -f -- "$STAGING_TMP" "$conf"
    STAGING_TMP=""
}

run_tests() {
    printf '=== [11-x1607ca-pciguard-fix] Verification ===\n'
    err=0
    conf="${ROOT}/etc/init/pciguard.conf"
    if [ ! -f "$conf" ] || [ -L "$conf" ]; then
        printf '[FAIL] %s missing or symlink\n' "$conf" >&2
        return 1
    fi

    meta=$(stat -c '%u:%g %a' -- "$conf" 2>/dev/null || printf '')
    if [ "$meta" = "0:0 644" ]; then
        printf '[PASS] %s owner/mode 0:0 644\n' "$conf"
    else
        printf '[FAIL] %s owner/mode expected 0:0 644, got %s\n' "$conf" "$meta" >&2
        err=1
    fi

    if [ "$LIVE" -eq 1 ] && [ -e /sys/fs/selinux/enforce ]; then
        zctx=$(ls -dZ -- "$conf" 2>/dev/null | awk '{ print $1 }' || printf '')
        case "$zctx" in
            *cros_conf_file*) printf '[PASS] %s SELinux context %s\n' "$conf" "$zctx" ;;
            *) printf '[FAIL] %s SELinux context expected cros_conf_file, got %s\n' "$conf" "$zctx" >&2; err=1 ;;
        esac
    fi

    if awk '
        /^# BEGIN_X1607CA_PCIGUARD_GUARD$/ { b++; bl = NR }
        /^# END_X1607CA_PCIGUARD_GUARD$/ { e++; el = NR }
        /^[[:space:]]*exec[[:space:]]+minijail0/ { if (!xl) xl = NR }
        /drivers_allowlist_lockdown/ { chk++ }
        END {
            exit (b == 1 && e == 1 && bl > 0 && el > bl && xl > el && chk == 1) ? 0 : 1
        }
    ' "$conf"; then
        printf '[PASS] Pre-start Thunderbolt/PCI-allowlist guard placed cleanly before exec minijail0\n'
    else
        printf '[FAIL] Guard block missing, duplicated, or misplaced in %s\n' "$conf" >&2
        err=1
    fi

    if [ "$LIVE" -eq 1 ] && [ ! -e /sys/bus/pci/drivers_allowlist_lockdown ]; then
        pci_st=$(/sbin/initctl status pciguard 2>/dev/null || printf 'unknown')
        case "$pci_st" in
            *start/*)
                printf '[FAIL] Live pciguard running despite missing allowlist: %s\n' "$pci_st" >&2
                err=1
                ;;
            *)
                printf '[PASS] Live pciguard status cleanly waiting/stopped (%s)\n' "$pci_st"
                ;;
        esac
    fi

    return "$err"
}

if [ "$ACTION" = "test" ]; then
    run_tests
    exit $?
fi

if [ "$LIVE" -eq 1 ]; then
    if awk '$5 == "/" && ($4 ~ /^ro(,|$)/ || $6 ~ /(^|,)ro(,|$)/) { exit 0 } END { exit 1 }' /proc/self/mountinfo 2>/dev/null; then
        run_priv mount -o remount,rw /
        REMOUNTED_RO=1
    fi
fi

install_guard

if [ "$LIVE" -eq 1 ]; then
    run_tests
fi
