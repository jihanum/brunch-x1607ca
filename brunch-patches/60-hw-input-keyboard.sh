#!/bin/sh
# 60-hw-input-keyboard.sh
# Configure Fn-Lock (F1-F12 default), disable Alt+Search Caps Lock via udev hwdb & XKB,
# strip --force-tablet-power-button, and configure i8042 power key force_release (0xde / 222).

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
    [ -z "$ROOT" ] && LIVE="${BRUNCH_LIVE:-1}" || LIVE="${BRUNCH_LIVE:-0}"
elif [ -d /roota/etc ]; then
    ROOT="/roota"
    LIVE="${BRUNCH_LIVE:-0}"
else
    ROOT=""
    LIVE="${BRUNCH_LIVE:-1}"
fi

WORK_DIR=""
STAGING_TMP=""
cleanup() {
    if [ -n "${STAGING_TMP:-}" ] && [ -e "$STAGING_TMP" ]; then
        rm -f -- "$STAGING_TMP" 2>/dev/null || true
    fi
    if [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR" 2>/dev/null || true
    fi
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

ensure_workdir() {
    if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
        [ -d /tmp ] || mkdir -p -m 1777 -- /tmp
        WORK_DIR=$(mktemp -d /tmp/patch60-kbd.XXXXXX)
        chmod 0700 "$WORK_DIR"
    fi
}

restore_selinux() {
    _rs_dst="$1"
    _rs_ref="$2"
    _rs_ctx="$3"
    if [ -n "$_rs_ref" ] && [ -e "$_rs_ref" ] && [ ! -L "$_rs_ref" ] && command -v chcon >/dev/null 2>&1; then
        chcon -h --reference="$_rs_ref" -- "$_rs_dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        chcon -h -- "$_rs_ctx" "$_rs_dst" 2>/dev/null && return 0
    fi
    if [ -n "$_rs_ref" ] && [ -e "$_rs_ref" ] && [ ! -L "$_rs_ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        _rs_rctx=$(getfattr -h --only-values -n security.selinux -- "$_rs_ref" 2>/dev/null || true)
        if [ -n "$_rs_rctx" ]; then
            setfattr -h -n security.selinux -v "$_rs_rctx" -- "$_rs_dst" 2>/dev/null && return 0
        fi
    fi
    if command -v setfattr >/dev/null 2>&1; then
        setfattr -h -n security.selinux -v "$_rs_ctx" -- "$_rs_dst" 2>/dev/null || \
        setfattr -n security.selinux -v "$_rs_ctx" -- "$_rs_dst" 2>/dev/null || true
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
        mkdir -p -m 0755 -- "$dir_p"
        chown 0:0 -- "$dir_p"
        restore_selinux "$dir_p" "$ref_p" "$ctx_p"
    fi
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
    ensure_dir_ctx "$d_dir" "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
    STAGING_TMP=$(mktemp "${d_dir}/.${d_base}.XXXXXX")
    cp -f -- "$src" "$STAGING_TMP"
    chown 0:0 -- "$STAGING_TMP"
    chmod "$mode" -- "$STAGING_TMP"
    restore_selinux "$STAGING_TMP" "$ref" "$ctx"
    mv -f -- "$STAGING_TMP" "$_ai_dst"
    STAGING_TMP=""
}

update_hwdb_database() {
    if command -v systemd-hwdb >/dev/null 2>&1; then
        if [ -n "$ROOT" ]; then
            systemd-hwdb --root="$ROOT" update
        else
            systemd-hwdb update
        fi
    elif command -v udevadm >/dev/null 2>&1; then
        if [ -n "$ROOT" ]; then
            udevadm hwdb --update --strict --root="$ROOT"
        else
            udevadm hwdb --update --strict
        fi
    elif [ -n "$ROOT" ] && [ -x "${ROOT}/lib64/ld-linux-x86-64.so.2" ] && [ -x "${ROOT}/bin/udevadm" ]; then
        "${ROOT}/lib64/ld-linux-x86-64.so.2" \
            --library-path "${ROOT}/lib64:${ROOT}/usr/lib64" \
            "${ROOT}/bin/udevadm" hwdb --update --strict --root="$ROOT"
    fi
}

strip_tablet_power_flag() {
    target_file="$1"
    file_mode="$2"
    ref_file="$3"
    se_ctx="$4"

    [ -f "$target_file" ] && [ ! -L "$target_file" ] || return 0
    grep -qF -- "--force-tablet-power-button" "$target_file" || return 0

    ensure_workdir
    tmp_clean="${WORK_DIR}/target.clean"
    awk '
        /^[[:space:]]*"?--force-tablet-power-button"?[[:space:]]*\\?[[:space:]]*$/ { next }
        {
            gsub(/[[:space:]]+--force-tablet-power-button([[:space:]]|$)/, " ")
            gsub(/(^|[[:space:]])--force-tablet-power-button[[:space:]]+/, " ")
            gsub(/--force-tablet-power-button/, "")
            print
        }
    ' "$target_file" > "$tmp_clean"
    atomic_install_file "$tmp_clean" "$target_file" "$file_mode" "$ref_file" "$se_ctx"
}

ensure_workdir

# 1. Fn-Lock (F1-F12 default) modprobe, Upstart, udev, and Chrome recommended policy
mod_stage="${WORK_DIR}/modprobe-fn-lock.conf"
cat > "$mod_stage" <<'MOD_EOF'
# Force hardware Fn-Lock (F1-F12 primary mode) at kernel module initialization
options asus_wmi fnlock_default=0
options hid_apple fnmode=2
MOD_EOF
atomic_install_file "$mod_stage" "${ROOT}/etc/modprobe.d/fn-lock.conf" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

upstart_stage="${WORK_DIR}/fn-lock.conf"
cat > "$upstart_stage" <<'UPSTART_EOF'
description "Force hardware Fn-Lock (F1-F12 function keys) active on boot"
author "chromium-os-systems-engineering"

start on started boot-services
oom score -100
task

script
    set -u
    umask 022
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

    write_sysfs_if_writable() {
        sys_p="$1"
        val="$2"
        if [ -f "$sys_p" ] && [ ! -L "$sys_p" ] && [ -w "$sys_p" ]; then
            printf '%s\n' "$val" > "$sys_p" 2>/dev/null || true
        fi
    }

    write_sysfs_if_writable "/sys/module/hid_apple/parameters/fnmode" "2"

    for fn_attr in \
        /sys/devices/platform/asus-nb-wmi/fn_lock \
        /sys/bus/platform/drivers/ideapad_acpi/*/fn_lock \
        /sys/devices/platform/thinkpad_acpi/fn_lock \
        /sys/devices/platform/msi-ec/fn_lock \
        /sys/devices/platform/lg-laptop/fn_lock \
        /sys/devices/platform/huawei-wmi/fn_lock_state
    do
        write_sysfs_if_writable "$fn_attr" "1"
    done
end script
UPSTART_EOF
atomic_install_file "$upstart_stage" "${ROOT}/etc/init/fn-lock.conf" 0644 "${ROOT}/etc/init/boot-services.conf" "u:object_r:cros_conf_file:s0"

udev_fn_stage="${WORK_DIR}/99-fn-lock.rules"
cat > "$udev_fn_stage" <<'UDEV_EOF'
# Keep Fn-Lock / F1-F12 mode active when keyboards attach or resume
ACTION=="add|change", SUBSYSTEM=="module", KERNEL=="hid_apple", ATTR{parameters/fnmode}="2"
ACTION=="add|change", SUBSYSTEM=="platform", KERNEL=="asus-nb-wmi", TEST=="fn_lock", ATTR{fn_lock}="1"
UDEV_EOF
atomic_install_file "$udev_fn_stage" "${ROOT}/etc/udev/rules.d/99-fn-lock.rules" 0644 "${ROOT}/etc/udev/udev.conf" "u:object_r:cros_conf_file:s0"

pol_stage="${WORK_DIR}/fn_lock_top_row.json"
cat > "$pol_stage" <<'POL_EOF'
{
  "KeyboardDefaultToFunctionKeys": true
}
POL_EOF
atomic_install_file "$pol_stage" "${ROOT}/etc/opt/chrome/policies/recommended/fn_lock_top_row.json" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

# 2. Disable Alt + Search Caps Lock shortcut via udev hwdb + XKB
hwdb_caps="${WORK_DIR}/90-disable-alt-search-caps.hwdb"
cat > "$hwdb_caps" <<'HWDB_EOF'
# Keep Search/Windows key as native leftmeta (Launcher) while XKB unbinds the Lock modifier globally
evdev:atkbd:dmi:*
evdev:input:b0011v0001p0001*
 KEYBOARD_KEY_db=leftmeta
 KEYBOARD_KEY_ff=fn
HWDB_EOF
atomic_install_file "$hwdb_caps" "${ROOT}/etc/udev/hwdb.d/90-disable-alt-search-caps.hwdb" 0644 "${ROOT}/etc/udev/udev.conf" "u:object_r:cros_conf_file:s0"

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

# 3. Strip --force-tablet-power-button if present and fix i8042 power key force_release (0xde / 222)
if [ -f "${ROOT}/sbin/session_manager_setup.sh" ] && [ ! -L "${ROOT}/sbin/session_manager_setup.sh" ]; then
    strip_tablet_power_flag "${ROOT}/sbin/session_manager_setup.sh" 0755 "${ROOT}/sbin/init" "u:object_r:cros_system_file:s0"
fi
strip_tablet_power_flag "${ROOT}/etc/init/ui.conf" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

hwdb_pwr="${WORK_DIR}/91-power-key-force-release.hwdb"
cat > "$hwdb_pwr" <<'PWR_HWDB'
# Synthesize key release for ASUS i8042 keyboard power key (scancode 0xde = 222) so PowerButtonController does not get stuck
evdev:atkbd:dmi:*
evdev:input:b0011v0001p0001*
 KEYBOARD_KEY_de=!power
PWR_HWDB
atomic_install_file "$hwdb_pwr" "${ROOT}/etc/udev/hwdb.d/91-power-key-force-release.hwdb" 0644 "${ROOT}/etc/udev/udev.conf" "u:object_r:cros_conf_file:s0"

atkbd_helper="${WORK_DIR}/brunch-atkbd-powerkey.sh"
cat > "$atkbd_helper" <<'ATKBD_HELPER'
#!/bin/sh
set -eu
dev_path="${1:-}"
[ -n "$dev_path" ] || exit 0
f="${dev_path%/}/force_release"
[ -f "$f" ] && [ ! -L "$f" ] || exit 0
cur=$(cat -- "$f" 2>/dev/null | tr -d '\r\n' || printf '')
case ",${cur}," in
    *,222,*) ;;
    *) printf '%s' "${cur:+${cur},}222" > "$f" ;;
esac
ATKBD_HELPER
atomic_install_file "$atkbd_helper" "${ROOT}/lib/udev/brunch-atkbd-powerkey.sh" 0755 "${ROOT}/lib/udev/chown-sysfs-backlight-dir.sh" "u:object_r:cros_system_file:s0"

udev_pwr="${WORK_DIR}/99-power-key-force-release.rules"
cat > "$udev_pwr" <<'PWR_UDEV'
# Ensure i8042 atkbd force_release includes scancode 222 (0xde KEY_POWER)
ACTION=="add|change", SUBSYSTEM=="serio", DRIVERS=="atkbd", TEST=="force_release", RUN+="/lib/udev/brunch-atkbd-powerkey.sh \"$sys$devpath\""
PWR_UDEV
atomic_install_file "$udev_pwr" "${ROOT}/etc/udev/rules.d/99-power-key-force-release.rules" 0644 "${ROOT}/etc/udev/udev.conf" "u:object_r:cros_conf_file:s0"

# Compile hwdb.bin once after all hwdb rules are installed
update_hwdb_database
if [ -f "${ROOT}/etc/udev/hwdb.bin" ]; then
    restore_selinux "${ROOT}/etc/udev/hwdb.bin" "${ROOT}/etc/udev/udev.conf" "u:object_r:cros_conf_file:s0"
fi

if [ "$LIVE" -eq 1 ]; then
    if command -v initctl >/dev/null 2>&1; then
        initctl reload-configuration 2>/dev/null || true
        initctl start fn-lock 2>/dev/null || true
    fi
    if command -v udevadm >/dev/null 2>&1; then
        udevadm control --reload-rules 2>/dev/null || true
        udevadm trigger --subsystem-match=input --action=change 2>/dev/null || true
        udevadm trigger --subsystem-match=serio --action=change 2>/dev/null || true
        udevadm settle --timeout=5 || true
    fi
    for fr_attr in /sys/bus/serio/drivers/atkbd/serio*/force_release; do
        [ -f "$fr_attr" ] && [ ! -L "$fr_attr" ] || continue
        cur_fr=$(cat -- "$fr_attr" 2>/dev/null | tr -d '\n' || printf '')
        case ",${cur_fr}," in
            *,222,*) ;;
            *) printf '%s' "${cur_fr:+${cur_fr},}222" > "$fr_attr" 2>/dev/null || true ;;
        esac
    done
fi

exit 0
