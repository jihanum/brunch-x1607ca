apply_system_tuning_and_zram() {
    ensure_workdir
    tmp_sysctl="${WORK_DIR}/99-x1607ca-efficiency.conf"
    cat > "$tmp_sysctl" <<'SYSCTLEOF'
net.core.default_qdisc = fq
net.ipv4.tcp_congestion_control = bbr
vm.dirty_ratio = 20
vm.dirty_background_ratio = 5
vm.vfs_cache_pressure = 50
SYSCTLEOF
    atomic_install_file "$tmp_sysctl" "${ROOT}/etc/sysctl.d/99-x1607ca-efficiency.conf" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0" || mark_err 16

    tmp_udev="${WORK_DIR}/60-x1607ca-iosched.rules"
    cat > "$tmp_udev" <<'UDEVEOF'
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="nvme[0-9]*n[0-9]*", ENV{DEVTYPE}=="disk", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}=="*none*", ATTR{queue/scheduler}="none"
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="sd[a-z]*", ENV{DEVTYPE}=="disk", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}=="*none*", ATTR{queue/scheduler}="none"
ACTION=="add|change", SUBSYSTEM=="block", KERNEL=="loop[0-9]*", ENV{DEVTYPE}=="disk", ATTR{queue/rotational}=="0", ATTR{queue/scheduler}=="*none*", ATTR{queue/scheduler}="none"
UDEVEOF
    atomic_install_file "$tmp_udev" "${ROOT}/lib/udev/rules.d/60-x1607ca-iosched.rules" 0644 "$REF_UDEV" "u:object_r:cros_system_file:s0" || mark_err 16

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
    atomic_install_file "$tmp_init" "${ROOT}/etc/init/x1607ca-system-tuning.conf" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0" || mark_err 16

    tmp_hc="${WORK_DIR}/x1607ca-healthcheck"
    cat > "$tmp_hc" <<'HCEOF'
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

err=0
pass() { printf '[PASS] %s\n' "$1"; }
fail() { printf '[FAIL] %s\n' "$1" >&2; err=1; }
info() { printf '[INFO] %s\n' "$1"; }

printf '=== X1607CA System Healthcheck ===\n'

for qdir in /sys/block/nvme* /sys/block/sd* /sys/block/loop*; do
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

if [ -x /usr/sbin/brunch-gpu-boost ] && [ ! -L /usr/sbin/brunch-gpu-boost ]; then
    if a_out=$(/usr/sbin/brunch-gpu-boost --check 2>/dev/null); then
        a_first=$(printf '%s\n' "$a_out" | head -n 1)
        pass "brunch-gpu-boost check ok (${a_first:-ok})"
    else
        fail 'brunch-gpu-boost --check exited non-zero'
    fi
else
    info 'brunch-gpu-boost not installed'
fi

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

if command -v udevadm >/dev/null 2>&1 && command -v brunch-boot-nvme >/dev/null 2>&1 &&
   nvme_disk=$(brunch-boot-nvme 2>/dev/null); then
    u_val=$(udevadm info -q property -n "/dev/$nvme_disk" 2>/dev/null | awk -F= '$1=="UDISKS_IGNORE" { print $2; exit }')
    if [ "$u_val" = "1" ]; then
        pass "$nvme_disk UDISKS_IGNORE=1 active"
    else
        fail "$nvme_disk UDISKS_IGNORE expected 1, got '${u_val:-unset}'"
    fi
fi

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
        /usr/sbin/brunch-gpu-boost \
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
    atomic_install_file "$tmp_hc" "${ROOT}/usr/sbin/x1607ca-healthcheck" 0755 "" "u:object_r:cros_unconfined_exec:s0" || mark_err 16

    tmp_zram="${WORK_DIR}/x1607ca-zram-check.conf"
    cat > "$tmp_zram" <<'ZRAMEOF'
description "Check ChromeOS zram activation without altering active swap"
author "Brunch Patch"

start on stopped swap_start
task

script
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    if [ ! -r /proc/swaps ] || ! awk '$1 ~ /^\/dev\/zram[0-9]+$/ && $3+0 > 0 {found=1} END {exit !found}' /proc/swaps; then
        echo "Brunch: no active zram after swap_start. Check swap_management and swap policy." >&2
        exit 1
    fi
end script
ZRAMEOF
    atomic_install_file "$tmp_zram" "${ROOT}/etc/init/x1607ca-zram-check.conf" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0" || mark_err 16
    old_job="$ROOT/etc/init/x1607ca-zram-zstd.conf"
    if [ -f "$old_job" ] && [ ! -L "$old_job" ] &&
       grep -Fqx 'description "Check ChromeOS zram activation without altering active swap"' "$old_job"; then
        run_priv rm -f -- "$old_job" || mark_err 16
    fi
}

