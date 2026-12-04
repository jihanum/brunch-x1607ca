#!/bin/sh
# Replace board-specific power_manager settings with generic Brunch defaults.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="${TARGET_ROOT%/}"
elif [ -d /roota/etc ]; then
    ROOT="/roota"
else
    ROOT=""
fi
OPTIONS="${1:-}"

case ",${OPTIONS}," in
    *,native_chromebook_image,*) exit 0 ;;
esac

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
        chcon --reference="$ref" "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        chcon "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if [ -n "$ref" ] && [ -e "$ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        ref_ctx=$(getfattr --only-values -n security.selinux "$ref" 2>/dev/null || true)
        if [ -n "$ref_ctx" ]; then
            setfattr -n security.selinux -v "$ref_ctx" "$dst" 2>/dev/null && return 0
        fi
    fi
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -n security.selinux -v "$ctx" "$dst" 2>/dev/null || true
    fi
    return 0
}

PM_BASE="${ROOT}/usr/share/power_manager"
if [ -L "$PM_BASE" ]; then
    mark_err 1
    exit "$ret"
fi

PM_DIR="${PM_BASE}/board_specific"
if [ -L "$PM_DIR" ]; then
    rm -f -- "$PM_DIR"
elif [ -d "$PM_DIR" ]; then
    rm -rf -- "$PM_DIR"
fi

if ! mkdir -p "$PM_DIR"; then
    mark_err 1
    exit "$ret"
fi

write_pm_val() {
    dst="${PM_DIR}/$1"
    if [ -L "$dst" ]; then
        mark_err "$3"
        return 0
    fi
    TMP_FILE=$(mktemp "${PM_DIR}/.${1}.tmp.XXXXXX")
    if printf '%s\n' "$2" > "$TMP_FILE" && chmod 0644 "$TMP_FILE" && mv -f "$TMP_FILE" "$dst"; then
        TMP_FILE=""
        set_selinux_ctx "$dst" "" "u:object_r:cros_system_file:s0"
        return 0
    fi
    rm -f -- "$TMP_FILE" 2>/dev/null || true
    TMP_FILE=""
    mark_err "$3"
    return 0
}

write_pm_val "has_ambient_light_sensor" "0" 2
write_pm_val "has_keyboard_backlight" "0" 4
write_pm_val "multiple_batteries" "0" 8
write_pm_val "low_battery_shutdown_percent" "4" 16
write_pm_val "battery_poll_interval_ms" "60000" 32
write_pm_val "disable_dark_resume" "1" 64

exit "$ret"
