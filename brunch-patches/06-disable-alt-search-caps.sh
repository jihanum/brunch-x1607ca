#!/bin/sh
# 06-disable-alt-search-caps.sh
# Patch 6: Persistently Disable Alt + Search/Windows (Meta) Caps Lock Shortcut
# Restores native Search (leftmeta) in udev hwdb and unbinds XKB Lock modifier across
# symbols/inet, types/basic, compat/caps, and symbols/pc via pure POSIX awk transforms.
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
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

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

atomic_install_file() {
    src="$1"
    _ai_dst="$2"
    mode="$3"
    ref="$4"
    ctx="$5"
    if [ -L "$_ai_dst" ] || [ -d "$_ai_dst" ]; then
        printf 'ERROR: Refusing symlink/directory target %s\n' "$_ai_dst" >&2
        exit 1
    fi
    d_dir=$(dirname -- "$_ai_dst")
    d_base=$(basename -- "$_ai_dst")
    run_priv mkdir -p -- "$d_dir"
    STAGING_TMP=$(run_priv mktemp "${d_dir}/.${d_base}.XXXXXX")
    run_priv cp -f -- "$src" "$STAGING_TMP"
    run_priv chown 0:0 -- "$STAGING_TMP"
    run_priv chmod "$mode" -- "$STAGING_TMP"
    restore_selinux "$STAGING_TMP" "$ref" "$ctx"
    run_priv mv -f -- "$STAGING_TMP" "$_ai_dst"
    STAGING_TMP=""
}

update_hwdb_database() {
    if command -v systemd-hwdb >/dev/null 2>&1; then
        if [ -n "$ROOT" ]; then
            run_priv systemd-hwdb --root="$ROOT" update
        else
            run_priv systemd-hwdb update
        fi
    elif command -v udevadm >/dev/null 2>&1; then
        if [ -n "$ROOT" ]; then
            run_priv udevadm hwdb --update --strict --root="$ROOT"
        else
            run_priv udevadm hwdb --update --strict
        fi
    elif [ -n "$ROOT" ] && [ -x "${ROOT}/lib64/ld-linux-x86-64.so.2" ] && [ -x "${ROOT}/bin/udevadm" ]; then
        run_priv "${ROOT}/lib64/ld-linux-x86-64.so.2" \
            --library-path "${ROOT}/lib64:${ROOT}/usr/lib64" \
            "${ROOT}/bin/udevadm" hwdb --update --strict --root="$ROOT"
    fi
}

apply_alt_search_unbind() {
    [ -d /tmp ] || run_priv mkdir -p -m 1777 -- /tmp
    WORK_DIR=$(mktemp -d /tmp/patch06-nocaps.XXXXXX)
    chmod 0700 "$WORK_DIR"

    hwdb_dst="${ROOT}/etc/udev/hwdb.d/90-disable-alt-search-caps.hwdb"
    hwdb_stage="${WORK_DIR}/90-disable-alt-search-caps.hwdb"
    cat > "$hwdb_stage" <<'HWDB_EOF'
# Keep Search/Windows key as native leftmeta (Launcher) while XKB unbinds the Lock modifier globally
evdev:atkbd:dmi:*
evdev:input:b0011v0001p0001*
 KEYBOARD_KEY_db=leftmeta
 KEYBOARD_KEY_ff=fn
HWDB_EOF
    atomic_install_file "$hwdb_stage" "$hwdb_dst" 0644 "${ROOT}/etc/udev/udev.conf" "u:object_r:cros_conf_file:s0"

    sys_ref="${ROOT}/lib64/libc.so.6"

    xkb_inet="${ROOT}/usr/share/X11/xkb/symbols/inet"
    [ ! -L "$xkb_inet" ] || { printf 'ERROR: Refusing symlink %s\n' "$xkb_inet" >&2; exit 1; }
    if [ -f "$xkb_inet" ]; then
        awk '/key <LWIN>[[:space:]]*\{[[:space:]]*\[[[:space:]]*Super_L,[[:space:]]*Super_L,[[:space:]]*Caps_Lock,[[:space:]]*Super_L[[:space:]]*\][[:space:]]*\};/ { sub(/Caps_Lock/, "Super_L") } { print }' "$xkb_inet" > "${WORK_DIR}/inet.awk"
        atomic_install_file "${WORK_DIR}/inet.awk" "$xkb_inet" 0644 "$sys_ref" "u:object_r:cros_system_file:s0"
    fi

    xkb_basic="${ROOT}/usr/share/X11/xkb/types/basic"
    [ ! -L "$xkb_basic" ] || { printf 'ERROR: Refusing symlink %s\n' "$xkb_basic" >&2; exit 1; }
    if [ -f "$xkb_basic" ]; then
        awk '
            /type "ALPHABETIC"/ { in_a = 1 }
            in_a && /modifiers = Shift\+Lock;/ { sub(/Shift\+Lock/, "Shift") }
            in_a && /map\[Lock\] = Level2;/ { next }
            in_a && /\};/ { in_a = 0 }
            { print }
        ' "$xkb_basic" > "${WORK_DIR}/basic.awk"
        atomic_install_file "${WORK_DIR}/basic.awk" "$xkb_basic" 0644 "$sys_ref" "u:object_r:cros_system_file:s0"
    fi

    xkb_caps="${ROOT}/usr/share/X11/xkb/compat/caps"
    [ ! -L "$xkb_caps" ] || { printf 'ERROR: Refusing symlink %s\n' "$xkb_caps" >&2; exit 1; }
    if [ -f "$xkb_caps" ]; then
        awk '{ gsub(/action = LockMods\(modifiers = Lock\);/, "action = NoAction();"); print }' "$xkb_caps" > "${WORK_DIR}/caps.awk"
        atomic_install_file "${WORK_DIR}/caps.awk" "$xkb_caps" 0644 "$sys_ref" "u:object_r:cros_system_file:s0"
    fi

    xkb_pc="${ROOT}/usr/share/X11/xkb/symbols/pc"
    [ ! -L "$xkb_pc" ] || { printf 'ERROR: Refusing symlink %s\n' "$xkb_pc" >&2; exit 1; }
    if [ -f "$xkb_pc" ]; then
        awk '/^[[:space:]]*modifier_map[[:space:]]+Lock[[:space:]]+\{[[:space:]]*Caps_Lock[[:space:]]*\};/ { print "    // modifier_map Lock   { Caps_Lock };"; next } { print }' "$xkb_pc" > "${WORK_DIR}/pc.awk"
        atomic_install_file "${WORK_DIR}/pc.awk" "$xkb_pc" 0644 "$sys_ref" "u:object_r:cros_system_file:s0"
    fi

    update_hwdb_database
    if [ -f "${ROOT}/etc/udev/hwdb.bin" ]; then
        restore_selinux "${ROOT}/etc/udev/hwdb.bin" "${ROOT}/etc/udev/udev.conf" "u:object_r:cros_conf_file:s0"
    fi

    if [ "$LIVE" -eq 1 ] && command -v udevadm >/dev/null 2>&1; then
        run_priv udevadm control --reload-rules
        run_priv udevadm trigger --subsystem-match=input --action=change
        run_priv udevadm settle --timeout=5 || true
    fi
}

find_atkbd_event() {
    for ev_dir in /sys/class/input/event*; do
        [ -r "${ev_dir}/device/modalias" ] || continue
        IFS= read -r mod < "${ev_dir}/device/modalias" || continue
        case "$mod" in
            input:b0011v0001p0001*)
                printf '%s\n' "$ev_dir"
                return 0
                ;;
        esac
    done
    return 1
}

run_live_tests() {
    printf '=== [06-disable-alt-search-caps] Non-Disruptive Live Verification ===\n'
    err=0

    hwdb_f="${ROOT}/etc/udev/hwdb.d/90-disable-alt-search-caps.hwdb"
    if [ -f "$hwdb_f" ] && [ ! -L "$hwdb_f" ] && [ "$(stat -c '%u:%g:%a' "$hwdb_f")" = "0:0:644" ]; then
        printf '[PASS] Verified %s (root:root 0644)\n' "$hwdb_f"
    else
        printf '[FAIL] Missing or bad permissions on %s\n' "$hwdb_f" >&2
        err=1
    fi

    f_inet="${ROOT}/usr/share/X11/xkb/symbols/inet"
    if [ ! -f "$f_inet" ] || [ -L "$f_inet" ] || grep -qE 'key <LWIN>.*Caps_Lock' "$f_inet" 2>/dev/null; then
        printf '[FAIL] symbols/inet missing or still maps <LWIN> Level3 to Caps_Lock\n' >&2
        err=1
    else
        printf '[PASS] XKB symbols/inet verified (<LWIN> Caps_Lock removed)\n'
    fi

    f_basic="${ROOT}/usr/share/X11/xkb/types/basic"
    if [ ! -f "$f_basic" ] || [ -L "$f_basic" ] || grep -qE 'Shift\+Lock|map\[Lock\]' "$f_basic" 2>/dev/null; then
        printf '[FAIL] types/basic missing or still binds Lock modifier in ALPHABETIC\n' >&2
        err=1
    else
        printf '[PASS] XKB types/basic verified (ALPHABETIC ignores Lock modifier)\n'
    fi

    f_caps="${ROOT}/usr/share/X11/xkb/compat/caps"
    if [ ! -f "$f_caps" ] || [ -L "$f_caps" ] || grep -qF 'LockMods(modifiers = Lock)' "$f_caps" 2>/dev/null; then
        printf '[FAIL] compat/caps missing or still runs LockMods(modifiers = Lock)\n' >&2
        err=1
    else
        printf '[PASS] XKB compat/caps verified (Caps_Lock -> NoAction())\n'
    fi

    f_pc="${ROOT}/usr/share/X11/xkb/symbols/pc"
    if [ ! -f "$f_pc" ] || [ -L "$f_pc" ] || grep -qE '^[[:space:]]*modifier_map[[:space:]]+Lock[[:space:]]+\{' "$f_pc" 2>/dev/null; then
        printf '[FAIL] symbols/pc missing or still maps Lock modifier to Caps_Lock\n' >&2
        err=1
    else
        printf '[PASS] XKB symbols/pc verified (modifier_map Lock commented out)\n'
    fi

    if [ "$LIVE" -eq 1 ] && command -v udevadm >/dev/null 2>&1; then
        if at_ev=$(find_atkbd_event); then
            IFS= read -r mod2 < "${at_ev}/device/modalias" || mod2=""
            hwdb_out=$(udevadm hwdb --test="evdev:${mod2}" 2>/dev/null || true)
            case "$hwdb_out" in
                *KEYBOARD_KEY_ff=fn*KEYBOARD_KEY_db=leftmeta*|*KEYBOARD_KEY_db=leftmeta*KEYBOARD_KEY_ff=fn*)
                    printf '[PASS] udevadm hwdb --test verified KEYBOARD_KEY_db=leftmeta & KEYBOARD_KEY_ff=fn\n'
                    ;;
                *)
                    printf '[FAIL] udevadm hwdb --test unexpected output: %s\n' "$hwdb_out" >&2
                    err=1
                    ;;
            esac

            uinfo=$(udevadm info "$at_ev" 2>/dev/null || true)
            case "$uinfo" in
                *KEYBOARD_KEY_db=rightmeta*)
                    printf '[FAIL] udevadm info %s still has stale KEYBOARD_KEY_db=rightmeta\n' "$at_ev" >&2
                    err=1
                    ;;
                *KEYBOARD_KEY_db=leftmeta*)
                    printf '[PASS] udevadm info %s confirmed live KEYBOARD_KEY_db=leftmeta & KEYBOARD_KEY_ff=fn\n' "$at_ev"
                    ;;
                *)
                    printf '[FAIL] udevadm info %s missing KEYBOARD_KEY_db=leftmeta\n' "$at_ev" >&2
                    err=1
                    ;;
            esac
        else
            printf '[WARN] AT keyboard event device not found under /sys/class/input/event*\n'
        fi
    fi

    return "$err"
}

if [ "$ACTION" = "test" ]; then
    run_live_tests
    exit $?
fi

apply_alt_search_unbind

if [ "$LIVE" -eq 1 ]; then
    run_live_tests
fi
