#!/bin/sh

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
if [ -d /rootc/patches ]; then ROOTC=/rootc; else ROOTC=/mnt/a; fi
for trusted in "$ROOTC" "$ROOTC/patches" "$ROOTC/patches/lib" "$ROOTC/patches/lib/common.inc"; do
    [ ! -L "$trusted" ] && case "$(stat -c '%u:%g:%a' "$trusted")" in 0:0:755|0:0:700|0:0:644) true ;; *) false ;; esac ||
        { echo "Untrusted patch path $trusted" >&2; exit 1; }
done
. "$ROOTC/patches/lib/common.inc" || exit 1

ret=0
mark_err() { ret=$((ret | $1)); }

TMP_FILE=""
cleanup() { [ -n "${TMP_FILE:-}" ] && rm -f -- "$TMP_FILE" || true; }
trap 'patch_result "$?"; cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

REF_CONF="${ROOT}/etc/init/cras.conf"
[ -f "$REF_CONF" ] && [ ! -L "$REF_CONF" ] || REF_CONF="${ROOT}/etc/init/ui.conf"
[ -f "$REF_CONF" ] && [ ! -L "$REF_CONF" ] || REF_CONF=""

disable_svc() {
    svc_file="${ROOT}/etc/init/$1"
    err_bit="$2"
    [ -f "$svc_file" ] && [ ! -L "$svc_file" ] || return 0
    if ! TMP_FILE=$(mktemp "${ROOT}/etc/init/.${1}.tmp.XXXXXX"); then
        TMP_FILE=""
        mark_err "$err_bit"
        return 0
    fi
    if printf '\n' > "$TMP_FILE" && chmod 0644 "$TMP_FILE"; then
        set_selinux_ctx "$TMP_FILE" "$REF_CONF" "u:object_r:cros_conf_file:s0"
        if mv -f -- "$TMP_FILE" "$svc_file"; then
            TMP_FILE=""
        else
            rm -f -- "$TMP_FILE" 2>/dev/null || true
            TMP_FILE=""
            mark_err "$err_bit"
        fi
    else
        rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err "$err_bit"
    fi
}

disable_svc "console-ttyS0.conf" 1
disable_svc "ipf.conf" 2


stage_audit_format() {
    [ "$LIVE" = 0 ] || return 0
    adir="$ROOT/etc/audit"
    cfg="$adir/auditd.conf"
    [ -e "$cfg" ] || return 0
    [ "$(readlink -f "$cfg")" = "$cfg" ] && [ -f "$cfg" ] || return 1
    [ "$(grep -ic '^[[:space:]]*log_format[[:space:]]*=' "$cfg")" = 1 ] || return 1
    grep -Eiq '^[[:space:]]*log_format[[:space:]]*=[[:space:]]*RAW[[:space:]]*$' "$cfg" && return 0
    grep -Eq '^[[:space:]]*log_format[[:space:]]*=[[:space:]]*ENRICHED[[:space:]]*$' "$cfg" || return 1
    TMP_FILE=$(mktemp "$adir/.auditd.XXXXXXXX") || return 1
    sed '/^[[:space:]]*log_format[[:space:]]*=/s/ENRICHED/RAW/' "$cfg" > "$TMP_FILE" &&
        chmod 0640 "$TMP_FILE" &&
        set_selinux_ctx "$TMP_FILE" "" u:object_r:cros_conf_file:s0 &&
        mv -fT "$TMP_FILE" "$cfg" || return 1
    TMP_FILE=""
}

if ! stage_audit_format; then
    echo '45: cannot verify or stage auditd RAW format, retaining original configuration' >&2
    exit 4
fi

PCIGUARD_CONF="${ROOT}/etc/init/pciguard.conf"
if [ -f "$PCIGUARD_CONF" ] && [ ! -L "$PCIGUARD_CONF" ]; then
    if ! TMP_FILE=$(mktemp "${ROOT}/etc/init/.pciguard.conf.tmp.XXXXXX"); then
        TMP_FILE=""
        mark_err 8
    elif awk '
        /^# BEGIN_X1607CA_PCIGUARD_GUARD$/ { if (seen++) exit 2; skip = 1; next }
        /^# END_X1607CA_PCIGUARD_GUARD$/ {
            if (!skip) exit 2
            skip = 0
            separator = 1
            next
        }
        skip { next }
        separator { separator = 0; if ($0 == "") next }
        /^[[:space:]]*pre-start[[:space:]]/ { exit 2 }
        /^[[:space:]]*exec[[:space:]]+minijail0([[:space:]]|$)/ {
            if (inserted) exit 2
            print "# BEGIN_X1607CA_PCIGUARD_GUARD"
            print "pre-start script"
            print "  if [ ! -d /sys/bus/thunderbolt/devices ] || [ ! -e /sys/bus/pci/drivers_allowlist ] || [ ! -e /sys/bus/pci/drivers_allowlist_lockdown ]; then"
            print "    logger -t pciguard \"External PCI protection unavailable. Check Thunderbolt sysfs and PCI driver lockdown support in this kernel.\""
            print "    stop"
            print "    exit 0"
            print "  fi"
            print "end script"
            print "# END_X1607CA_PCIGUARD_GUARD"
            print ""
            inserted = 1
        }
        { print }
        END { if (skip || !inserted) exit 2 }
    ' "$PCIGUARD_CONF" > "$TMP_FILE" && chmod 0644 "$TMP_FILE"; then
        cur_ph=$(sha256sum "$PCIGUARD_CONF" 2>/dev/null | awk '{print $1}' || true)
        new_ph=$(sha256sum "$TMP_FILE" 2>/dev/null | awk '{print $1}' || true)
        if [ -n "$new_ph" ] && [ "$cur_ph" = "$new_ph" ]; then
            rm -f -- "$TMP_FILE" 2>/dev/null || true
            TMP_FILE=""
            set_selinux_ctx "$PCIGUARD_CONF" "$REF_CONF" "u:object_r:cros_conf_file:s0"
        else
            set_selinux_ctx "$TMP_FILE" "$REF_CONF" "u:object_r:cros_conf_file:s0"
            if mv -f -- "$TMP_FILE" "$PCIGUARD_CONF"; then
                TMP_FILE=""
            else
                rm -f -- "$TMP_FILE" 2>/dev/null || true
                TMP_FILE=""
                mark_err 8
            fi
        fi
    else
        rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err 8
    fi
fi

FLOSS_CONF="${ROOT}/usr/lib/tmpfiles.d/floss.conf"
BLUEZ_CONF="${ROOT}/usr/lib/tmpfiles.d/bluez.conf"
if [ -f "$FLOSS_CONF" ] && [ ! -L "$FLOSS_CONF" ] && [ -f "$BLUEZ_CONF" ] && [ ! -L "$BLUEZ_CONF" ]; then
    if grep -Eq '^[[:space:]]*[^#[:space:]].*/var/lib/bluetooth/bluetooth-daemon\.current([[:space:]]|$)' "$FLOSS_CONF"; then
        if ! TMP_FILE=$(mktemp "${ROOT}/usr/lib/tmpfiles.d/.floss.conf.tmp.XXXXXX"); then
            TMP_FILE=""
            mark_err 16
        elif awk '
            /^[[:space:]]*[^#[:space:]].*\/var\/lib\/bluetooth\/bluetooth-daemon\.current([[:space:]]|$)/ {
                print "# X1607CA_DEDUP: " $0
                next
            }
            { print }
        ' "$FLOSS_CONF" > "$TMP_FILE" && chmod 0644 "$TMP_FILE"; then
            set_selinux_ctx "$TMP_FILE" "$BLUEZ_CONF" "u:object_r:cros_system_file:s0"
            if mv -f -- "$TMP_FILE" "$FLOSS_CONF"; then
                TMP_FILE=""
            else
                rm -f -- "$TMP_FILE" 2>/dev/null || true
                TMP_FILE=""
                mark_err 16
            fi
        else
            rm -f -- "$TMP_FILE" 2>/dev/null || true
            TMP_FILE=""
            mark_err 16
        fi
    fi
fi

pmt_rules="${ROOT}/lib/udev/rules.d/99-intel-pmt-permissions.rules"
pmt_line='DRIVERS=="pmt_telemetry", ACTION=="add", \'
if [ -f "$pmt_rules" ] && [ ! -L "$pmt_rules" ] && grep -Fqx "$pmt_line" "$pmt_rules"; then
    TMP_FILE=$(mktemp "${pmt_rules%/*}/.pmt-rules.XXXXXX") || exit 1
    if sed '/^DRIVERS=="pmt_telemetry", ACTION=="add", \\$/s/ACTION=="add",/ACTION=="add", TEST=="intel_pmt",/' "$pmt_rules" > "$TMP_FILE" &&
       chmod 0644 "$TMP_FILE"; then
        set_selinux_ctx "$TMP_FILE" "$pmt_rules" "u:object_r:cros_system_file:s0"
        mv -f -- "$TMP_FILE" "$pmt_rules" || exit 1
        TMP_FILE=""
    else
        exit 1
    fi
fi

stage_secagent_freezer() {
    [ "$LIVE" = 0 ] || return 0
    sa_job=$ROOT/etc/init/secagentd.conf
    sa_rule=$ROOT/usr/lib/tmpfiles.d/on-demand/secagentd_freezer.conf
    [ -e "$sa_job" ] || [ -L "$sa_job" ] || return 0
    [ -f "$sa_job" ] && [ "$(readlink -f "$sa_job")" = "$sa_job" ] || return 1
    grep -q '^env SECAGENTD_FREEZER_CGROUP_DIR=' "$sa_job" || return 0
    [ "$(grep -c '^env SECAGENTD_FREEZER_CGROUP_DIR=' "$sa_job")" = 1 ] &&
        grep -Fxq 'env SECAGENTD_FREEZER_CGROUP_DIR=/sys/fs/cgroup/freezer/secagentd' "$sa_job" &&
        [ -f "$sa_rule" ] && [ "$(readlink -f "$sa_rule")" = "$sa_rule" ] &&
        grep -Eq '^d=?[[:space:]]+/sys/fs/cgroup/freezer/secagentd([[:space:]]|$)' "$sa_rule" || return 1
    grep -Eq '^[[:space:]]*tmpfiles[[:space:]]+/usr/lib/tmpfiles.d/on-demand/secagentd_freezer\.conf[[:space:]]*$' "$sa_job" && return 0
    TMP_FILE=$(mktemp "$ROOT/etc/init/.secagentd.XXXXXXXX") || return 1
    sed '/^env SECAGENTD_FREEZER_CGROUP_DIR=/a\
tmpfiles /usr/lib/tmpfiles.d/on-demand/secagentd_freezer.conf' "$sa_job" > "$TMP_FILE" || return 1
    chmod 0644 "$TMP_FILE" &&
        set_selinux_ctx "$TMP_FILE" "" u:object_r:cros_conf_file:s0 &&
        mv -fT "$TMP_FILE" "$sa_job" || return 1
    TMP_FILE=""
}
if ! stage_secagent_freezer; then
    echo '45: secagentd freezer setup failed, retaining the existing job' >&2
    mark_err 32
fi

configure_crosh() (
    set -eu
    OPTIONS=${1:-}
    UI_CONF=$ROOT/etc/init/ui.conf
    [ -f "$UI_CONF" ] && [ ! -L "$UI_CONF" ] || exit 1
    tmp_ui=$(mktemp "$ROOT/etc/init/.brunch-ui.XXXXXXXX")
    trap 'rm -f "$tmp_ui"' EXIT
    crosh_preload=""
    if has_opt enable_crosh_sudo; then
        for lib in /usr/lib/brunch-base/minioverride.so /usr/lib64/brunch-base/minioverride.so; do
            if [ -f "${ROOT}${lib}" ]; then
                crosh_preload="env LD_PRELOAD=${lib}"
                break
            fi
        done
        if [ -z "$crosh_preload" ]; then
            printf '%s\n' 'enable_crosh_sudo requires the Brunch minioverride.so in the target image' >&2
            exit 1
        fi
    fi
    awk -v preload="$crosh_preload" '
        $0 == "env LD_PRELOAD=/usr/lib/brunch-base/minioverride.so" ||
        $0 == "env LD_PRELOAD=/usr/lib64/brunch-base/minioverride.so" { next }
        /^[[:space:]]*env[[:space:]]+LD_PRELOAD([[:space:]=]|$)/ && preload != "" {
            exit 42
        }
        /^[[:space:]]*"--chrome-command=\/opt\/google\/chrome\/chrome --ash-debug-shortcuts / &&
        / --feature-management-level=1 / && / --mahi-restrictions-override( |")/ {
            sub(/"--chrome-command=[^"]*"/, "\"${CHROME_COMMAND_FLAG}\"")
        }
        { print }
        END {
            if (preload != "") print preload
        }
    ' "$UI_CONF" > "$tmp_ui" || {
        rc=$?
        if [ "$rc" -eq 42 ]; then
            printf '%s\n' 'enable_crosh_sudo conflicts with the existing LD_PRELOAD in ui.conf' >&2
        fi
        exit "$rc"
    }
    if [ "$(sha256sum < "$UI_CONF")" != "$(sha256sum < "$tmp_ui")" ]; then
        chmod 0644 "$tmp_ui" && set_selinux_ctx "$tmp_ui" "" u:object_r:cros_conf_file:s0 &&
            mv -fT "$tmp_ui" "$UI_CONF" || exit 1
    fi
)
configure_crosh "${1:-}" || { echo "Cannot configure crosh" >&2; mark_err 64; }

exit "$ret"
