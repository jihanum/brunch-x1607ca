apply_s2idle() {
    ensure_workdir
    run_priv rm -f -- "${ROOT}/etc/udev/rules.d/99-lnl-usb-pm.rules" "${ROOT}/etc/udev/rules.d/99-lnl-runtime-pm.rules"
    run_priv rm -f -- "${ROOT}/etc/modprobe.d/lnl-runtime-pm.conf" "${ROOT}/etc/init/lnl-runtime-pm.conf"

    udev_rules='ACTION=="add|change", SUBSYSTEM=="usb", ATTR{idVendor}=="3277", ATTR{idProduct}=="0018", TEST=="power/control", ATTR{power/control}="on"
ACTION=="add|change", SUBSYSTEM=="i2c", ATTR{name}=="ASUE120B*", TEST=="power/wakeup", ATTR{power/wakeup}="enabled"'
    write_atomic_text "${ROOT}/lib/udev/rules.d/99-lnl-s2idle.rules" 0644 "$udev_rules" "$REF_UDEV" "u:object_r:cros_system_file:s0" || mark_err 2

    modprobe_conf='options snd_hda_intel power_save=1 power_save_controller=Y
options pcie_aspm policy=powersupersave
options nvme_core default_ps_max_latency_us=100000'
    write_atomic_text "${ROOT}/etc/modprobe.d/lnl-s2idle.conf" 0644 "$modprobe_conf" "$REF_INIT" "u:object_r:cros_conf_file:s0" || mark_err 2

    tmp_s2d="${WORK_DIR}/lnl-s2idle-apply"
    cat > "$tmp_s2d" <<'DAEMON_EOF'
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

SYSFS="${S2IDLE_SYSFS:-/sys}"
DEBUGFS="${S2IDLE_DEBUGFS:-/sys/kernel/debug}"

_CR=$(printf '\r')
_sval=""

read_sysfs_var() {
    _sval=""
    [ -r "$1" ] || return 0
    IFS= read -r _sval < "$1" 2>/dev/null || true
    _sval=${_sval%"$_CR"}
    _sval=${_sval#"${_sval%%[![:space:]]*}"}
    _sval=${_sval%"${_sval##*[![:space:]]}"}
    return 0
}

write_sysfs() {
    [ -e "$1" ] || return 0
    { printf '%s\n' "$2" > "$1"; } 2>/dev/null || true
    return 0
}

configure_usb_pm() {
    for u in "${SYSFS}/bus/usb/devices/"*; do
        [ -d "$u" ] || continue
        base=${u##*/}
        case "$base" in *:*) continue ;; esac
        ctrl_path="${u}/power/control"
        [ -e "$ctrl_path" ] || continue
        read_sysfs_var "${u}/idVendor"; vid="$_sval"
        case "$vid" in *[A-Z]*) vid=$(printf '%s' "$vid" | tr '[:upper:]' '[:lower:]') ;; esac
        read_sysfs_var "${u}/idProduct"; pid="$_sval"
        case "$pid" in *[A-Z]*) pid=$(printf '%s' "$pid" | tr '[:upper:]' '[:lower:]') ;; esac
        wake_path="${u}/power/wakeup"
        if { [ "$vid" = "8087" ] && [ "$pid" = "0026" ]; } || { [ "$vid" = "3277" ] && [ "$pid" = "0018" ]; }; then
            if [ -e "$wake_path" ]; then
                read_sysfs_var "$wake_path"
                [ "$_sval" = "enabled" ] && write_sysfs "$wake_path" "disabled"
            fi
            if [ "$vid:$pid" = 8087:0026 ] && is_quirked_board; then continue; fi
            read_sysfs_var "$ctrl_path"
            [ "$_sval" != "on" ] && write_sysfs "$ctrl_path" "on"
            continue
        fi
    done
    return 0
}

is_quirked_board() {
    read_sysfs_var "${SYSFS}/class/dmi/id/board_name"
    [ "$_sval" = X1607CA ] || return 1
    read_sysfs_var "${SYSFS}/class/dmi/id/sys_vendor"
    [ "$_sval" = "ASUSTeK COMPUTER INC." ]
}

apply_all() {
    write_sysfs "${SYSFS}/module/pcie_aspm/parameters/policy" "powersupersave"
    for nvme_d3 in "${SYSFS}"/class/nvme/nvme*/device/d3cold_allowed; do
        [ -e "$nvme_d3" ] && write_sysfs "$nvme_d3" "0"
    done
    write_sysfs "${SYSFS}/module/snd_hda_intel/parameters/power_save" "1"

    for lat in \
        "${SYSFS}"/class/nvme/nvme*/default_ps_max_latency_us \
        "${SYSFS}"/class/nvme/nvme*/power/default_ps_max_latency_us \
        "${SYSFS}/module/nvme_core/parameters/default_ps_max_latency_us"
    do
        if [ -e "$lat" ]; then
            write_sysfs "$lat" "100000"
        fi
    done

    if command -v iw >/dev/null 2>&1; then
        for phy in "${SYSFS}/class/ieee80211/"*; do
            if [ -e "$phy" ]; then
                iw "${phy##*/}" wowlan enable disconnect >/dev/null 2>&1 || true
            fi
        done
    fi

    configure_usb_pm

    return 0
}

resolve_ltr_indices() {
    if [ -r "${DEBUGFS}/pmc_core/ltr_show" ]; then
        awk '
            $1 ~ /^[0-9]+$/ && $2 ~ /^PMC[0-9]+:(GIGABIT_ETHERNET|XHCI|ME|HD_AUDIO|CNV|LPSS|SOUTHPORT_D|ESPI|ISH|THC0|THC1|ESE)$/ {
                out = (out == "" ? $1 : out " " $1)
            }
            END { if (out != "") print out }
        ' "${DEBUGFS}/pmc_core/ltr_show" 2>/dev/null || true
    fi
}

apply_ltr_ignore() {
    is_quirked_board || return 0
    ltr_list=$(resolve_ltr_indices)
    [ -n "$ltr_list" ] || return 0
    write_sysfs "${SYSFS}/module/intel_pmc_core/parameters/ltr_ignore_all_suspend" "N"
    set -f
    for idx in $ltr_list; do
        write_sysfs "${DEBUGFS}/pmc_core/ltr_ignore" "$idx"
    done
    set +f
    return 0
}

case "${1:-}" in
    --once) apply_ltr_ignore; apply_all; exit 0 ;;
    --usb) configure_usb_pm; exit 0 ;;
esac

if is_quirked_board; then
    wait_cnt=0
    while [ "$wait_cnt" -lt 60 ] && [ ! -e "${DEBUGFS}/pmc_core/ltr_ignore" ]; do
        wait_cnt=$((wait_cnt + 1))
        sleep 1
    done
    apply_ltr_ignore
fi

apply_all
DAEMON_EOF
    atomic_install_file "$tmp_s2d" "${ROOT}/usr/sbin/lnl-s2idle-apply" 0755 "$REF_BIN" "u:object_r:cros_unconfined_exec:s0" || mark_err 2

    tmp_s2c="${WORK_DIR}/lnl-s2idle.conf"
    cat > "$tmp_s2c" <<'S2CEOF'
description "X1607CA suspend and device power quirks"
author "brunch-arl-lnl"

start on starting powerd
task

env PATH="/usr/sbin:/usr/bin:/sbin:/bin"

pre-start script
    set +e
    [ -w /sys/power/mem_sleep ] && printf 's2idle\n' > /sys/power/mem_sleep 2>/dev/null || true
    [ -w /sys/power/pm_test ] && printf 'none\n' > /sys/power/pm_test 2>/dev/null || true
    [ -w /sys/power/pm_trace ] && printf '0\n' > /sys/power/pm_trace 2>/dev/null || true

    if [ -r /proc/acpi/wakeup ] && [ -w /proc/acpi/wakeup ]; then
        if grep -q "^RP10[[:space:]].*\*enabled" /proc/acpi/wakeup; then
            printf 'RP10\n' > /proc/acpi/wakeup 2>/dev/null || true
        fi
        for dev in XHCI TXHC CNVW LID0; do
            if grep -q "^${dev}[[:space:]].*\*disabled" /proc/acpi/wakeup; then
                printf '%s\n' "$dev" > /proc/acpi/wakeup 2>/dev/null || true
            fi
        done
    fi

    if command -v iw >/dev/null 2>&1; then
        for phy in /sys/class/ieee80211/*; do
            [ -e "$phy" ] && iw "${phy##*/}" wowlan enable disconnect 2>/dev/null || true
        done
    fi

    if [ -d /var/lib/power_manager ] && [ ! -L /var/lib/power_manager ]; then
        if command -v minijail0 >/dev/null 2>&1 && id power >/dev/null 2>&1; then
            minijail0 -u power -g power -- /bin/sh -c '
                for kv in "suspend_to_idle:1" "suspend_mode:s2idle" "use_lid:1" "ignore_external_policy:1"; do
                    k=${kv%%:*}; v=${kv#*:}; dst="/var/lib/power_manager/${k}"
                    [ ! -L "$dst" ] || continue
                    tmp_pm=$(mktemp "/var/lib/power_manager/.${k}.tmp.XXXXXX") || continue
                    if printf "%s\n" "$v" > "$tmp_pm" && chmod 0644 "$tmp_pm" && mv -f -- "$tmp_pm" "$dst"; then
                        :
                    else
                        rm -f -- "$tmp_pm" 2>/dev/null || true
                    fi
                done
            ' 2>/dev/null || true
        fi
        restorecon -R /var/lib/power_manager 2>/dev/null || true
    fi
end script

exec /usr/sbin/lnl-s2idle-apply --once
S2CEOF
    atomic_install_file "$tmp_s2c" "${ROOT}/etc/init/lnl-s2idle.conf" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0" || mark_err 2
}

