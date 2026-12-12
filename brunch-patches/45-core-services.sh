#!/bin/sh
# 45-core-services.sh
# Disable unsupported Chromebook services, preserve SELinux AVC/SECCOMP visibility in auditd,
# guard pciguard when Thunderbolt/PCI allowlist sysfs is absent, and deduplicate floss tmpfiles.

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

ret=0
mark_err() { ret=$((ret | $1)); }

TMP_FILE=""
cleanup() { [ -n "${TMP_FILE:-}" ] && rm -f -- "$TMP_FILE" || true; }
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

set_selinux_ctx() {
    dst="$1"
    ref="$2"
    ctx="$3"
    if [ -n "$ref" ] && [ -e "$ref" ] && [ ! -L "$ref" ] && command -v chcon >/dev/null 2>&1; then
        chcon -h --reference="$ref" -- "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        chcon -h -- "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if [ -n "$ref" ] && [ -e "$ref" ] && [ ! -L "$ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        ref_ctx=$(getfattr -h --only-values -n security.selinux -- "$ref" 2>/dev/null || true)
        if [ -n "$ref_ctx" ]; then
            setfattr -h -n security.selinux -v "$ref_ctx" -- "$dst" 2>/dev/null && return 0
        fi
    fi
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -h -n security.selinux -v "$ctx" -- "$dst" 2>/dev/null || \
        setfattr -n security.selinux -v "$ctx" -- "$dst" 2>/dev/null || true
    fi
    return 0
}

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
    if printf '# Disabled\n' > "$TMP_FILE" && chmod 0644 "$TMP_FILE"; then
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

# Harden auditd rate-limiting while preserving AVC, SELINUX_ERR, and SECCOMP audit events.
AUDIT_CONF="${ROOT}/etc/init/auditd.conf"
if [ -f "$AUDIT_CONF" ] && [ ! -L "$AUDIT_CONF" ]; then
    if ! TMP_FILE=$(mktemp "${ROOT}/etc/init/.auditd.conf.tmp.XXXXXX"); then
        TMP_FILE=""
        mark_err 4
    elif awk '
        /^[[:space:]]*post-start[[:space:]]+script[[:space:]]*$/ { in_ps = 1; print; next }
        in_ps && /^[[:space:]]*end[[:space:]]+script[[:space:]]*$/ && !done_ps {
            print "  # X1607CA_AUDIT_QUIET"
            print "  auditctl -a never,exclude -F msgtype!=AVC -F msgtype!=SELINUX_ERR -F msgtype!=SECCOMP || true"
            print "  auditctl -b 8192 -r 200 || true"
            done_ps = 1
            in_ps = 0
            skip_cont = 0
            print
            next
        }
        in_ps && skip_cont {
            if ($0 !~ /\\[[:space:]]*$/) skip_cont = 0
            next
        }
        in_ps && /^[[:space:]]*(# X1607CA_AUDIT_QUIET|auditctl[[:space:]])/ {
            if ($0 ~ /\\[[:space:]]*$/) skip_cont = 1
            next
        }
        /^[[:space:]]*post-start[[:space:]]+exec[[:space:]]+/ && !done_ps {
            sub(/^[[:space:]]*post-start[[:space:]]+exec[[:space:]]+/, "")
            print "post-start script"
            print "  " $0
            print "  # X1607CA_AUDIT_QUIET"
            print "  auditctl -a never,exclude -F msgtype!=AVC -F msgtype!=SELINUX_ERR -F msgtype!=SECCOMP || true"
            print "  auditctl -b 8192 -r 200 || true"
            print "end script"
            done_ps = 1
            next
        }
        { print }
        END {
            if (!done_ps) {
                print ""
                print "post-start script"
                print "  # X1607CA_AUDIT_QUIET"
                print "  auditctl -a never,exclude -F msgtype!=AVC -F msgtype!=SELINUX_ERR -F msgtype!=SECCOMP || true"
                print "  auditctl -b 8192 -r 200 || true"
                print "end script"
            }
        }
    ' "$AUDIT_CONF" > "$TMP_FILE" && chmod 0644 "$TMP_FILE"; then
        cur_ah=$(sha256sum "$AUDIT_CONF" 2>/dev/null | awk '{print $1}' || true)
        new_ah=$(sha256sum "$TMP_FILE" 2>/dev/null | awk '{print $1}' || true)
        if [ -n "$new_ah" ] && [ "$cur_ah" = "$new_ah" ]; then
            rm -f -- "$TMP_FILE" 2>/dev/null || true
            TMP_FILE=""
            set_selinux_ctx "$AUDIT_CONF" "$REF_CONF" "u:object_r:cros_conf_file:s0"
        else
            set_selinux_ctx "$TMP_FILE" "$REF_CONF" "u:object_r:cros_conf_file:s0"
            if mv -f -- "$TMP_FILE" "$AUDIT_CONF"; then
                TMP_FILE=""
            else
                rm -f -- "$TMP_FILE" 2>/dev/null || true
                TMP_FILE=""
                mark_err 4
            fi
        fi
    else
        rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err 4
    fi
fi

# Guard pciguard pre-start when Thunderbolt / PCI allowlist lockdown sysfs is absent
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
        # Consume the blank line emitted after our previous block.
        separator { separator = 0; if ($0 == "") next }
        /^[[:space:]]*pre-start[[:space:]]/ { exit 2 }
        /^[[:space:]]*exec[[:space:]]+minijail0([[:space:]]|$)/ {
            if (inserted) exit 2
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

# Deduplicate /var/lib/bluetooth/bluetooth-daemon.current between bluez.conf and floss.conf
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

# The driver also matches child events whose sysfs path has no intel_pmt subtree.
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

exit "$ret"
