#!/bin/sh
# Replace board-specific power_manager settings with generic Brunch defaults.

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

PM_BASE="${ROOT}/usr/share/power_manager"
if [ -L "$PM_BASE" ]; then
    mark_err 1
    exit "$ret"
fi

PM_DIR="${PM_BASE}/board_specific"
SAVED_LEGACY_PB=""
if [ -f "${PM_DIR}/legacy_power_button" ] && [ ! -L "${PM_DIR}/legacy_power_button" ]; then
    SAVED_LEGACY_PB=$(head -c 16 "${PM_DIR}/legacy_power_button" 2>/dev/null | tr -cd '0-9' || true)
fi
if [ -L "$PM_DIR" ]; then
    rm -f -- "$PM_DIR"
elif [ -d "$PM_DIR" ]; then
    rm -rf -- "$PM_DIR"
elif [ -e "$PM_DIR" ]; then
    rm -f -- "$PM_DIR"
fi

if ! mkdir -p "$PM_DIR"; then
    mark_err 1
    exit "$ret"
fi
chmod 0755 "$PM_DIR" 2>/dev/null || true
set_selinux_ctx "$PM_DIR" "" "u:object_r:cros_usr_dirs:s0"

write_pm_val() {
    dst="${PM_DIR}/$1"
    if [ -L "$dst" ]; then
        mark_err "$3"
        return 0
    fi
    if ! TMP_FILE=$(mktemp "${PM_DIR}/.${1}.tmp.XXXXXX"); then
        TMP_FILE=""
        mark_err "$3"
        return 0
    fi
    if printf '%s\n' "$2" > "$TMP_FILE" && chmod 0644 "$TMP_FILE"; then
        set_selinux_ctx "$TMP_FILE" "" "u:object_r:cros_usr_dirs:s0"
        if mv -f -- "$TMP_FILE" "$dst"; then
            TMP_FILE=""
            return 0
        fi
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
if [ -n "$SAVED_LEGACY_PB" ]; then
    write_pm_val "legacy_power_button" "$SAVED_LEGACY_PB" 128
fi

exit "$ret"
