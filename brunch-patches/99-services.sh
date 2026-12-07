#!/bin/sh
# Disable services that should not run on non-Chromebook hardware.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
elif [ -d /roota/etc ]; then
    ROOT="/roota"
else
    ROOT=""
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
    if [ -n "$ref" ] && [ -e "$ref" ] && command -v chcon >/dev/null 2>&1; then
        chcon -h --reference="$ref" -- "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        chcon -h -- "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if [ -n "$ref" ] && [ -e "$ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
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
        set_selinux_ctx "$TMP_FILE" "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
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

AUDIT_CONF="${ROOT}/etc/init/auditd.conf"
if [ -f "$AUDIT_CONF" ] && [ ! -L "$AUDIT_CONF" ] && ! grep -Eq '^[[:space:]]*auditctl -b 8192 -r 100' "$AUDIT_CONF"; then
    if ! TMP_FILE=$(mktemp "${ROOT}/etc/init/.auditd.conf.tmp.XXXXXX"); then
        TMP_FILE=""
        mark_err 4
    elif awk '
        /^[[:space:]]*post-start[[:space:]]+script[[:space:]]*$/ { in_ps = 1 }
        in_ps && /^[[:space:]]*end[[:space:]]+script[[:space:]]*$/ && !done_ps {
            print "  auditctl -b 8192 -r 100 || true"
            done_ps = 1
            in_ps = 0
            print
            next
        }
        /^[[:space:]]*post-start[[:space:]]+exec[[:space:]]+/ && !done_ps {
            sub(/^[[:space:]]*post-start[[:space:]]+exec[[:space:]]+/, "")
            print "post-start script"
            print "  " $0
            print "  auditctl -b 8192 -r 100 || true"
            print "end script"
            done_ps = 1
            next
        }
        { print }
        END {
            if (!done_ps) {
                print ""
                print "post-start script"
                print "  auditctl -b 8192 -r 100 || true"
                print "end script"
            }
        }
    ' "$AUDIT_CONF" > "$TMP_FILE" && chmod 0644 "$TMP_FILE"; then
        set_selinux_ctx "$TMP_FILE" "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
        if mv -f -- "$TMP_FILE" "$AUDIT_CONF"; then
            TMP_FILE=""
        else
            rm -f -- "$TMP_FILE" 2>/dev/null || true
            TMP_FILE=""
            mark_err 4
        fi
    else
        rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err 4
    fi
fi

exit "$ret"
