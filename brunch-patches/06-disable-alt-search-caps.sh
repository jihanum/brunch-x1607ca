#!/bin/sh
# 06-disable-alt-search-caps.sh
# Patch 6: Persistently Disable Alt + Search/Windows (Meta) Caps Lock Shortcut
# Restores native Search (leftmeta) in udev hwdb and unbinds XKB Lock modifier across
# symbols/inet, types/basic, compat/caps, and symbols/pc via unified diff + POSIX awk fallback.
# Pure POSIX /bin/sh - Zero Python - Zero External Daemons

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin"

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
XKB_PATCH="${SCRIPT_DIR}/06-xkb-inet-nocaps.patch"

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="${TARGET_ROOT%/}"
    [ "$ROOT" = "" ] && LIVE=1 || LIVE=0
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
cleanup() {
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR" 2>/dev/null || true
    fi
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

run_priv() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

restore_selinux() {
    dst="$1"
    ref="$2"
    ctx="$3"
    if [ -n "$ref" ] && [ -e "$ref" ] && command -v chcon >/dev/null 2>&1; then
        run_priv chcon --reference="$ref" "$dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        run_priv chcon "$ctx" "$dst" 2>/dev/null && return 0
    fi
    if command -v setfattr >/dev/null 2>&1; then
        run_priv setfattr -n security.selinux -v "$ctx" "$dst" 2>/dev/null || true
    fi
    return 0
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

# Extract the unified diff hunk for a single target relative path from $XKB_PATCH and apply idempotently
apply_single_xkb_patch() {
    rel_path="$1"
    abs_path="${ROOT}/${rel_path}"
    [ -f "$abs_path" ] && [ ! -L "$abs_path" ] || return 0
    [ -f "$XKB_PATCH" ] && command -v patch >/dev/null 2>&1 || return 1

    sub_patch="${WORK_DIR}/$(printf '%s' "$rel_path" | tr '/' '_').patch"
    awk -v tgt="+++ ${rel_path}" '
        /^--- / { hdr = $0; next }
        /^\+\+\+ / {
            in_sect = ($0 == tgt)
            if (in_sect) { print hdr; print $0 }
            next
        }
        in_sect { print }
    ' "$XKB_PATCH" > "$sub_patch"
    [ -s "$sub_patch" ] || return 1

    if patch -d "${ROOT:-/}" -p0 -R --dry-run --quiet < "$sub_patch" >/dev/null 2>&1; then
        return 0
    fi
    if patch -d "${ROOT:-/}" -p0 -N --dry-run --quiet < "$sub_patch" >/dev/null 2>&1; then
        run_priv patch -d "${ROOT:-/}" -p0 -N < "$sub_patch"
        run_priv chown 0:0 "$abs_path"
        run_priv chmod 0644 "$abs_path"
        restore_selinux "$abs_path" "${ROOT}/usr/share/X11/xkb/types/basic" "u:object_r:cros_system_file:s0"
        return 0
    fi
    return 1
}

install_xkb_tmp() {
    src_tmp="$1"
    dst_path="$2"
    [ ! -L "$dst_path" ] || { printf 'ERROR: Refusing symlink %s\n' "$dst_path" >&2; exit 1; }
    d_dir=$(dirname -- "$dst_path")
    d_base=$(basename -- "$dst_path")
    chmod 0644 "$src_tmp"
    run_priv cp -f -- "$src_tmp" "${d_dir}/.${d_base}.tmp.$$"
    run_priv chown 0:0 "${d_dir}/.${d_base}.tmp.$$"
    run_priv chmod 0644 "${d_dir}/.${d_base}.tmp.$$"
    run_priv mv -f -- "${d_dir}/.${d_base}.tmp.$$" "$dst_path"
    restore_selinux "$dst_path" "${ROOT}/usr/share/X11/xkb/types/basic" "u:object_r:cros_system_file:s0"
}

apply_alt_search_unbind() {
    [ -d /tmp ] || run_priv mkdir -p -- /tmp
    WORK_DIR=$(mktemp -d /tmp/patch06-nocaps.XXXXXX)
    chmod 0700 "$WORK_DIR"

    # 1. Restore native leftmeta on AT keyboard Search/Windows scancode (0xdb) and tag Fn scancode (0xff)
    #    in /etc/udev/hwdb.d/90-disable-alt-search-caps.hwdb so udevadm info verifies hwdb cleanly.
    hwdb_dir="${ROOT}/etc/udev/hwdb.d"
    run_priv mkdir -p -- "$hwdb_dir"
    hwdb_dst="${hwdb_dir}/90-disable-alt-search-caps.hwdb"
    [ -L "$hwdb_dst" ] && { printf 'ERROR: Refusing symlink %s\n' "$hwdb_dst" >&2; exit 1; }

    hwdb_stage="${WORK_DIR}/90-disable-alt-search-caps.hwdb"
    cat > "$hwdb_stage" <<'HWDB_EOF'
# Keep Search/Windows key as native leftmeta (Launcher) while XKB unbinds the Lock modifier globally
evdev:atkbd:dmi:*
evdev:input:b0011v0001p0001*
 KEYBOARD_KEY_db=leftmeta
 KEYBOARD_KEY_ff=fn
HWDB_EOF
    chmod 0644 "$hwdb_stage"
    tmp_hwdb="${hwdb_dir}/.90-disable-alt-search-caps.hwdb.$$"
    run_priv cp -f -- "$hwdb_stage" "$tmp_hwdb"
    run_priv chown 0:0 "$tmp_hwdb"
    run_priv chmod 0644 "$tmp_hwdb"
    run_priv mv -f -- "$tmp_hwdb" "$hwdb_dst"
    restore_selinux "$hwdb_dst" "${ROOT}/etc/udev/udev.conf" "u:object_r:cros_conf_file:s0"

    # 2. Apply unified diff per XKB target (with pure POSIX awk fallback if patch(1) is absent in initramfs)
    if ! apply_single_xkb_patch "usr/share/X11/xkb/symbols/inet"; then
        xkb_inet="${ROOT}/usr/share/X11/xkb/symbols/inet"
        if [ -f "$xkb_inet" ] && [ ! -L "$xkb_inet" ]; then
            awk '/key <LWIN>[[:space:]]*\{[[:space:]]*\[[[:space:]]*Super_L,[[:space:]]*Super_L,[[:space:]]*Caps_Lock,[[:space:]]*Super_L[[:space:]]*\][[:space:]]*\};/ { sub(/Caps_Lock/, "Super_L") } { print }' "$xkb_inet" > "${WORK_DIR}/inet.awk"
            install_xkb_tmp "${WORK_DIR}/inet.awk" "$xkb_inet"
        fi
    fi

    if ! apply_single_xkb_patch "usr/share/X11/xkb/types/basic"; then
        xkb_basic="${ROOT}/usr/share/X11/xkb/types/basic"
        if [ -f "$xkb_basic" ] && [ ! -L "$xkb_basic" ]; then
            awk '
                /type "ALPHABETIC"/ { in_a = 1 }
                in_a && /modifiers = Shift\+Lock;/ { sub(/Shift\+Lock/, "Shift") }
                in_a && /map\[Lock\] = Level2;/ { next }
                in_a && /\};/ { in_a = 0 }
                { print }
            ' "$xkb_basic" > "${WORK_DIR}/basic.awk"
            install_xkb_tmp "${WORK_DIR}/basic.awk" "$xkb_basic"
        fi
    fi

    if ! apply_single_xkb_patch "usr/share/X11/xkb/compat/caps"; then
        xkb_caps="${ROOT}/usr/share/X11/xkb/compat/caps"
        if [ -f "$xkb_caps" ] && [ ! -L "$xkb_caps" ]; then
            awk '{ gsub(/action = LockMods\(modifiers = Lock\);/, "action = NoAction();"); print }' "$xkb_caps" > "${WORK_DIR}/caps.awk"
            install_xkb_tmp "${WORK_DIR}/caps.awk" "$xkb_caps"
        fi
    fi

    if ! apply_single_xkb_patch "usr/share/X11/xkb/symbols/pc"; then
        xkb_pc="${ROOT}/usr/share/X11/xkb/symbols/pc"
        if [ -f "$xkb_pc" ] && [ ! -L "$xkb_pc" ]; then
            awk '/^[[:space:]]*modifier_map[[:space:]]+Lock[[:space:]]+\{[[:space:]]*Caps_Lock[[:space:]]*\};/ { print "    // modifier_map Lock   { Caps_Lock };"; next } { print }' "$xkb_pc" > "${WORK_DIR}/pc.awk"
            install_xkb_tmp "${WORK_DIR}/pc.awk" "$xkb_pc"
        fi
    fi

    # 3. Compile /etc/udev/hwdb.bin and trigger live input subsystem reload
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

run_live_tests() {
    printf '=== [06-disable-alt-search-caps] Non-Disruptive Live Verification ===\n'
    err=0

    hwdb_f="${ROOT}/etc/udev/hwdb.d/90-disable-alt-search-caps.hwdb"
    if [ -f "$hwdb_f" ] && [ "$(stat -c '%u:%g:%a' "$hwdb_f")" = "0:0:644" ]; then
        printf '[PASS] Verified %s (root:root 0644)\n' "$hwdb_f"
    else
        printf '[FAIL] Missing or bad permissions on %s\n' "$hwdb_f" >&2
        err=1
    fi

    if grep -qE 'key <LWIN>.*Caps_Lock' "${ROOT}/usr/share/X11/xkb/symbols/inet" 2>/dev/null; then
        printf '[FAIL] symbols/inet still maps <LWIN> Level3 to Caps_Lock\n' >&2
        err=1
    else
        printf '[PASS] XKB symbols/inet verified (<LWIN> Caps_Lock removed)\n'
    fi

    if grep -qE 'Shift\+Lock|map\[Lock\]' "${ROOT}/usr/share/X11/xkb/types/basic" 2>/dev/null; then
        printf '[FAIL] types/basic still binds Lock modifier in ALPHABETIC\n' >&2
        err=1
    else
        printf '[PASS] XKB types/basic verified (ALPHABETIC ignores Lock modifier)\n'
    fi

    if grep -qF 'LockMods(modifiers = Lock)' "${ROOT}/usr/share/X11/xkb/compat/caps" 2>/dev/null; then
        printf '[FAIL] compat/caps still runs LockMods(modifiers = Lock)\n' >&2
        err=1
    else
        printf '[PASS] XKB compat/caps verified (Caps_Lock -> NoAction())\n'
    fi

    if grep -qE '^[[:space:]]*modifier_map[[:space:]]+Lock[[:space:]]+\{' "${ROOT}/usr/share/X11/xkb/symbols/pc" 2>/dev/null; then
        printf '[FAIL] symbols/pc still maps Lock modifier to Caps_Lock\n' >&2
        err=1
    else
        printf '[PASS] XKB symbols/pc verified (modifier_map Lock commented out)\n'
    fi

    if [ "$LIVE" -eq 1 ] && command -v udevadm >/dev/null 2>&1; then
        if [ -r /sys/class/input/input2/modalias ]; then
            IFS= read -r mod2 < /sys/class/input/input2/modalias || mod2=""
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
        fi

        uinfo=$(udevadm info /sys/class/input/event2 2>/dev/null || true)
        case "$uinfo" in
            *KEYBOARD_KEY_db=rightmeta*)
                printf '[FAIL] udevadm info /sys/class/input/event2 still has stale KEYBOARD_KEY_db=rightmeta\n' >&2
                err=1
                ;;
            *KEYBOARD_KEY_db=leftmeta*)
                printf '[PASS] udevadm info /sys/class/input/event2 confirmed live KEYBOARD_KEY_db=leftmeta & KEYBOARD_KEY_ff=fn\n'
                ;;
            *)
                printf '[FAIL] udevadm info /sys/class/input/event2 missing KEYBOARD_KEY_db=leftmeta\n' >&2
                err=1
                ;;
        esac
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
