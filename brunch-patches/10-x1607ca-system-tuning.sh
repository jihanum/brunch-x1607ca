#!/bin/sh
# 10-x1607ca-system-tuning.sh
# Install NVMe/SSD/loop 'none' I/O scheduler rules, TCP BBR + FQ + VM efficiency sysctls,
# boot Upstart tuning task, and read-only /usr/sbin/x1607ca-healthcheck diagnostic tool.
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
        WORK_DIR=$(mktemp -d /tmp/patch10-tuning.XXXXXX)
        chmod 0700 -- "$WORK_DIR"
    fi
}

restore_selinux() {
    _rs_dst="$1"
    _rs_ref="$2"
    _rs_ctx="$3"
    if [ -n "$_rs_ref" ] && [ -e "$_rs_ref" ] && [ ! -L "$_rs_ref" ] && command -v chcon >/dev/null 2>&1; then
        run_priv chcon -h --reference="$_rs_ref" -- "$_rs_dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        run_priv chcon -h -- "$_rs_ctx" "$_rs_dst" 2>/dev/null && return 0
    fi
    if [ -n "$_rs_ref" ] && [ -e "$_rs_ref" ] && [ ! -L "$_rs_ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        _rs_rctx=$(getfattr -h --only-values -n security.selinux -- "$_rs_ref" 2>/dev/null || true)
        if [ -n "$_rs_rctx" ]; then
            run_priv setfattr -h -n security.selinux -v "$_rs_rctx" -- "$_rs_dst" 2>/dev/null && return 0
        fi
    fi
    if command -v setfattr >/dev/null 2>&1; then
        run_priv setfattr -h -n security.selinux -v "$_rs_ctx" -- "$_rs_dst" 2>/dev/null || \
        run_priv setfattr -n security.selinux -v "$_rs_ctx" -- "$_rs_dst" 2>/dev/null || true
    fi
    return 0
}

ensure_dir_ctx() {
    dir_p="$1"
    ref_p="$2"
    ctx_p="$3"
    if [ -L "$dir_p" ]; then
        printf 'ERROR: Refusing symlink directory %s\n' "$dir_p" >&2
        exit 1
    fi
    if [ ! -d "$dir_p" ]; then
        ( ensure_dir_ctx "$(dirname -- "$dir_p")" "$ref_p" "$ctx_p" ) || exit 1
        run_priv mkdir -p -m 0755 -- "$dir_p"
        run_priv chown 0:0 -- "$dir_p"
        restore_selinux "$dir_p" "$ref_p" "$ctx_p"
    fi
}

atomic_install_file() {
    src="$1"
    _ai_dst="$2"
    mode="$3"
    ref="$4"
    ctx="$5"
    dir_ref="$6"
    dir_ctx="$7"
    if [ -L "$_ai_dst" ] || [ -d "$_ai_dst" ]; then
        printf 'ERROR: Refusing symlink/directory target %s\n' "$_ai_dst" >&2
        exit 1
    fi
    d_dir=$(dirname -- "$_ai_dst")
    d_base=$(basename -- "$_ai_dst")
    ensure_dir_ctx "$d_dir" "$dir_ref" "$dir_ctx"
    STAGING_TMP=$(run_priv mktemp "${d_dir}/.${d_base}.XXXXXX")
    run_priv cp -f -- "$src" "$STAGING_TMP"
    run_priv chown 0:0 -- "$STAGING_TMP"
    run_priv chmod "$mode" -- "$STAGING_TMP"
    restore_selinux "$STAGING_TMP" "$ref" "$ctx"
    run_priv mv -f -- "$STAGING_TMP" "$_ai_dst"
    STAGING_TMP=""
}

apply_live_tuning() {
    run_priv modprobe -q tcp_bbr 2>/dev/null || true
    run_priv modprobe -q sch_fq 2>/dev/null || true
    if [ -f /etc/sysctl.d/99-x1607ca-efficiency.conf ] && [ ! -L /etc/sysctl.d/99-x1607ca-efficiency.conf ]; then
        run_priv /usr/sbin/sysctl -q -p /etc/sysctl.d/99-x1607ca-efficiency.conf
    fi
    if command -v udevadm >/dev/null 2>&1; then
        run_priv udevadm control --reload-rules 2>/dev/null || true
    fi
    for qdir in /sys/block/nvme* /sys/block/sd* /sys/block/loop*; do
        [ -r "${qdir}/queue/rotational" ] && [ -e "${qdir}/queue/scheduler" ] || continue
        rot=$(cat "${qdir}/queue/rotational" 2>/dev/null || printf '')
        [ "$rot" = "0" ] || continue
        scheds=" $(cat "${qdir}/queue/scheduler" 2>/dev/null || printf '') "
        case "$scheds" in
            *" [none] "*) ;;
            *" none "*)
                printf 'none\n' | run_priv tee "${qdir}/queue/scheduler" >/dev/null
                ;;
        esac
    done
}

install_tuning() {
    ensure_workdir

    ref_conf="${ROOT}/etc/init/cras.conf"
    [ -f "$ref_conf" ] && [ ! -L "$ref_conf" ] || ref_conf="${ROOT}/etc/init/ui.conf"
    [ -f "$ref_conf" ] && [ ! -L "$ref_conf" ] || ref_conf=""

    ref_udev="${ROOT}/lib/udev/rules.d/10-dm.rules"
    [ -f "$ref_udev" ] && [ ! -L "$ref_udev" ] || ref_udev=""

    tmp_sysctl="${WORK_DIR}/99-x1607ca-efficiency.conf"
    cat > "$tmp_sysctl" <<'SYSCTLEOF'
# ASUS X1607CA network & memory efficiency tuning
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
vm.dirty_ratio = 20
vm.dirty_background_ratio = 5
vm.vfs_cache_pressure = 50
SYSCTLEOF
    atomic_install_file "$tmp_sysctl" "${ROOT}/etc/sysctl.d/99-x1607ca-efficiency.conf" 0644 "$ref_conf" "u:object_r:cros_conf_file:s0" "$ref_conf" "u:object_r:cros_conf_file:s0"

    tmp_udev="${WORK_DIR}/60-x1607ca-iosched.rules"
    cat > "$tmp_udev" <<'UDEVEOF'
# Use zero-overhead 'none' I/O scheduler on solid-state NVMe, USB SSD (sdz), and loop devices
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="nvme[0-9]*n[0-9]*", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="none"
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="sd[a-z]", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="none"
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="loop[0-9]*", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}="none"
UDEVEOF
    atomic_install_file "$tmp_udev" "${ROOT}/lib/udev/rules.d/60-x1607ca-iosched.rules" 0644 "$ref_udev" "u:object_r:cros_system_file:s0" "$ref_udev" "u:object_r:cros_system_file:s0"

    tmp_init="${WORK_DIR}/x1607ca-system-tuning.conf"
    cat > "$tmp_init" <<'INITEOF'
description "Apply X1607CA BBR/VM sysctls and zero-overhead block I/O schedulers"
author "Brunch Patch"

start on started boot-services
task

script
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    modprobe -q tcp_bbr 2>/dev/null || true
    modprobe -q sch_fq 2>/dev/null || true
    if [ -f /etc/sysctl.d/99-x1607ca-efficiency.conf ] && [ ! -L /etc/sysctl.d/99-x1607ca-efficiency.conf ]; then
        /usr/sbin/sysctl -q -p /etc/sysctl.d/99-x1607ca-efficiency.conf 2>/dev/null || true
    fi
    for qdir in /sys/block/nvme* /sys/block/sd* /sys/block/loop*; do
        [ -r "${qdir}/queue/rotational" ] && [ -w "${qdir}/queue/scheduler" ] || continue
        rot=$(cat "${qdir}/queue/rotational" 2>/dev/null || printf '')
        [ "$rot" = "0" ] || continue
        case " $(cat "${qdir}/queue/scheduler" 2>/dev/null || printf '') " in
            *" none "*|*" [none] "*)
                printf 'none\n' > "${qdir}/queue/scheduler" 2>/dev/null || true
                ;;
        esac
    done
end script
INITEOF
    atomic_install_file "$tmp_init" "${ROOT}/etc/init/x1607ca-system-tuning.conf" 0644 "$ref_conf" "u:object_r:cros_conf_file:s0" "$ref_conf" "u:object_r:cros_conf_file:s0"

    tmp_hc="${WORK_DIR}/x1607ca-healthcheck"
    cat > "$tmp_hc" <<'HCEOF'
#!/bin/sh
# Read-only healthcheck utility for ASUS X1607CA ChromeOS + Brunch patches.
# Pure POSIX /bin/sh - works cleanly as chronos or root.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

err=0
pass() { printf '[PASS] %s\n' "$1"; }
fail() { printf '[FAIL] %s\n' "$1" >&2; err=1; }
info() { printf '[INFO] %s\n' "$1"; }

printf '=== X1607CA System Healthcheck ===\n'

# 1. Block I/O schedulers
for qdir in /sys/block/nvme* /sys/block/sd* /sys/block/loop0; do
    [ -r "${qdir}/queue/rotational" ] && [ -r "${qdir}/queue/scheduler" ] || continue
    rot=$(cat "${qdir}/queue/rotational" 2>/dev/null || printf '')
    [ "$rot" = "0" ] || continue
    scheds=$(cat "${qdir}/queue/scheduler" 2>/dev/null || printf '')
    bname=$(basename -- "$qdir")
    case " $scheds " in
        *" [none] "*) pass "I/O scheduler ${bname}: ${scheds}" ;;
        *) fail "I/O scheduler ${bname}: expected [none], got '${scheds}'" ;;
    esac
done

# 2. Sysctl BBR + FQ + VM parameters
check_proc_sys() {
    p="$1"
    want="$2"
    got=$(cat "$p" 2>/dev/null || printf 'MISSING')
    if [ "$got" = "$want" ]; then
        pass "${p}=${got}"
    else
        fail "${p}: expected '${want}', got '${got}'"
    fi
}
check_proc_sys /proc/sys/net/ipv4/tcp_congestion_control bbr
check_proc_sys /proc/sys/net/core/default_qdisc fq
check_proc_sys /proc/sys/vm/dirty_ratio 20
check_proc_sys /proc/sys/vm/dirty_background_ratio 5
check_proc_sys /proc/sys/vm/vfs_cache_pressure 50

# 3. pciguard crash-loop guard
if [ -f /etc/init/pciguard.conf ] && [ ! -L /etc/init/pciguard.conf ] && \
   grep -qF '# BEGIN_X1607CA_PCIGUARD_GUARD' /etc/init/pciguard.conf 2>/dev/null; then
    pass 'pciguard non-Thunderbolt pre-start guard installed'
else
    fail 'pciguard guard missing in /etc/init/pciguard.conf'
fi
if [ ! -e /sys/bus/pci/drivers_allowlist_lockdown ]; then
    pci_st=$(/sbin/initctl status pciguard 2>/dev/null || printf 'unknown')
    case "$pci_st" in
        *start/*) fail "pciguard unexpectedly running: ${pci_st}" ;;
        *) pass "pciguard status=${pci_st}" ;;
    esac
fi

# 4. Power profile utility
if [ -x /usr/bin/x1607ca-power ] && [ ! -L /usr/bin/x1607ca-power ]; then
    if p_out=$(/usr/bin/x1607ca-power status 2>/dev/null); then
        p_mode=$(printf '%s\n' "$p_out" | awk -F': ' '/^Selected mode:/ { print $2; exit }')
        pass "x1607ca-power status ok (Selected mode: ${p_mode:-ok})"
    else
        fail 'x1607ca-power status exited non-zero'
    fi
else
    info 'x1607ca-power not installed'
fi

# 5. Camera control utility
if [ -x /usr/bin/cros-camera-ctrl ] && [ ! -L /usr/bin/cros-camera-ctrl ]; then
    if c_out=$(/usr/bin/cros-camera-ctrl --list 2>/dev/null); then
        c_first=$(printf '%s\n' "$c_out" | head -n 1)
        pass "cros-camera-ctrl --list ok (${c_first:-listed})"
    else
        fail 'cros-camera-ctrl --list exited non-zero'
    fi
else
    info 'cros-camera-ctrl not installed'
fi

# 6. Internal NVMe USB-only UDISKS_IGNORE guard
if [ -b /dev/nvme0n1 ] && command -v udevadm >/dev/null 2>&1; then
    u_val=$(udevadm info -q property -n /dev/nvme0n1 2>/dev/null | awk -F= '$1=="UDISKS_IGNORE" { print $2; exit }')
    if [ "$u_val" = "1" ]; then
        pass 'nvme0n1 UDISKS_IGNORE=1 active'
    else
        fail "nvme0n1 UDISKS_IGNORE expected 1, got '${u_val:-unset}'"
    fi
fi

# 7. SELinux unlabeled check on managed patch files
if [ -e /sys/fs/selinux/enforce ] && command -v ls >/dev/null 2>&1; then
    bad_labels=""
    set +f
    for pfile in \
        /etc/sysctl.d/99-* \
        /etc/init/brunch* \
        /etc/init/fn-lock* \
        /etc/init/pciguard.conf \
        /etc/init/swtpm* \
        /etc/init/x1607ca* \
        /lib/udev/rules.d/60-* \
        /lib/udev/rules.d/99-* \
        /etc/udev/rules.d/99-* \
        /usr/lib/tmpfiles.d/99-* \
        /usr/sbin/x1607ca* \
        /usr/bin/x1607ca* \
        /usr/sbin/update \
        /usr/bin/cros-camera-ctrl \
        /usr/sbin/cros-camera-v4l2 \
        /usr/sbin/brunch-cbx-patch \
        /etc/chrome_dev.conf
    do
        [ -e "$pfile" ] || continue
        zline=$(ls -dZ -- "$pfile" 2>/dev/null || printf '')
        case "$zline" in
            *":unlabeled:"*|*":cros_udev_rules_file:"*|*":chromeos_startup_exec:"*)
                bad_labels="${bad_labels:+${bad_labels}; }${zline}"
                ;;
        esac
    done
    if [ -n "$bad_labels" ]; then
        fail "Invalid/unlabeled SELinux contexts found: ${bad_labels}"
    else
        pass 'Zero unlabeled/invalid SELinux contexts on managed patch files'
    fi
fi

exit "$err"
HCEOF
    atomic_install_file "$tmp_hc" "${ROOT}/usr/sbin/x1607ca-healthcheck" 0755 "" "u:object_r:cros_unconfined_exec:s0" "" "u:object_r:cros_unconfined_exec:s0"
}

check_file_meta() {
    f="$1"
    want_mode="$2"
    want_ctx="$3"
    if [ ! -f "$f" ] || [ -L "$f" ]; then
        printf '[FAIL] %s missing or is a symlink\n' "$f" >&2
        return 1
    fi
    meta=$(stat -c '%u:%g %a' -- "$f" 2>/dev/null || printf '')
    if [ "$meta" != "0:0 ${want_mode}" ]; then
        printf '[FAIL] %s owner/mode expected 0:0 %s, got %s\n' "$f" "$want_mode" "$meta" >&2
        return 1
    fi
    if [ "$LIVE" -eq 1 ] && [ -e /sys/fs/selinux/enforce ]; then
        zctx=$(ls -dZ -- "$f" 2>/dev/null | awk '{ print $1 }' || printf '')
        case "$zctx" in
            *"${want_ctx}"*) ;;
            *)
                printf '[FAIL] %s SELinux context expected %s, got %s\n' "$f" "$want_ctx" "$zctx" >&2
                return 1
                ;;
        esac
    fi
    return 0
}

run_tests() {
    printf '=== [10-x1607ca-system-tuning] Verification ===\n'
    err=0

    sysctl_f="${ROOT}/etc/sysctl.d/99-x1607ca-efficiency.conf"
    udev_f="${ROOT}/lib/udev/rules.d/60-x1607ca-iosched.rules"
    init_f="${ROOT}/etc/init/x1607ca-system-tuning.conf"
    hc_f="${ROOT}/usr/sbin/x1607ca-healthcheck"

    if check_file_meta "$sysctl_f" 644 'cros_conf_file' && \
       grep -q '^net\.ipv4\.tcp_congestion_control = bbr$' "$sysctl_f" 2>/dev/null && \
       grep -q '^net\.core\.default_qdisc = fq$' "$sysctl_f" 2>/dev/null; then
        printf '[PASS] Sysctl efficiency config verified: %s\n' "$sysctl_f"
    else
        printf '[FAIL] Sysctl efficiency config invalid: %s\n' "$sysctl_f" >&2
        err=1
    fi

    if check_file_meta "$udev_f" 644 'cros_system_file' && \
       grep -q 'ATTR{queue/scheduler}="none"' "$udev_f" 2>/dev/null; then
        printf '[PASS] Block I/O scheduler udev rules verified: %s\n' "$udev_f"
    else
        printf '[FAIL] Block I/O scheduler udev rules invalid: %s\n' "$udev_f" >&2
        err=1
    fi

    if check_file_meta "$init_f" 644 'cros_conf_file' && \
       grep -q '99-x1607ca-efficiency.conf' "$init_f" 2>/dev/null; then
        printf '[PASS] Upstart tuning job verified: %s\n' "$init_f"
    else
        printf '[FAIL] Upstart tuning job invalid: %s\n' "$init_f" >&2
        err=1
    fi

    if check_file_meta "$hc_f" 755 'cros_unconfined_exec' && { cat -- "$hc_f" | sh -n; } 2>/dev/null; then
        printf '[PASS] Healthcheck tool verified: %s\n' "$hc_f"
    else
        printf '[FAIL] Healthcheck tool invalid: %s\n' "$hc_f" >&2
        err=1
    fi

    if [ "$LIVE" -eq 1 ]; then
        for kv in \
            "/proc/sys/net/ipv4/tcp_congestion_control:bbr" \
            "/proc/sys/net/core/default_qdisc:fq" \
            "/proc/sys/vm/dirty_ratio:20" \
            "/proc/sys/vm/dirty_background_ratio:5" \
            "/proc/sys/vm/vfs_cache_pressure:50"
        do
            p=${kv%%:*}
            want=${kv#*:}
            got=$(cat "$p" 2>/dev/null || printf '')
            if [ "$got" = "$want" ]; then
                printf '[PASS] Live %s=%s\n' "$p" "$got"
            else
                printf '[FAIL] Live %s=%s (expected %s)\n' "$p" "$got" "$want" >&2
                err=1
            fi
        done

        for qdir in /sys/block/nvme* /sys/block/sd* /sys/block/loop0; do
            [ -r "${qdir}/queue/rotational" ] && [ -r "${qdir}/queue/scheduler" ] || continue
            rot=$(cat "${qdir}/queue/rotational" 2>/dev/null || printf '')
            [ "$rot" = "0" ] || continue
            scheds=$(cat "${qdir}/queue/scheduler" 2>/dev/null || printf '')
            case " $scheds " in
                *" [none] "*)
                    printf '[PASS] Live %s/queue/scheduler: %s\n' "$qdir" "$scheds"
                    ;;
                *)
                    printf '[FAIL] Live %s/queue/scheduler: %s (expected [none])\n' "$qdir" "$scheds" >&2
                    err=1
                    ;;
            esac
        done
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

install_tuning

if [ "$LIVE" -eq 1 ]; then
    apply_live_tuning
    run_tests
fi
