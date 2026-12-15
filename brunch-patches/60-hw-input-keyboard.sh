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
trap 'patch_result "$?"; cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

ensure_workdir() {
    if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
        [ -d /tmp ] || mkdir -p -m 1777 -- /tmp
        WORK_DIR=$(mktemp -d /tmp/patch60-kbd.XXXXXX)
        chmod 0700 "$WORK_DIR"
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

# Ash 158.0.8127.123, AcceleratorData[16]. Only the three locked
# Alt/Launcher key-up bindings are changed. CanHandleToggleCapsLock
# rejects CAPITAL accelerators, leaving the physical key to event rewriters.
# Never edit a running browser or an unknown build.
disable_alt_launcher() (
    chrome=$ROOT/opt/google/chrome/chrome
    [ "$LIVE" = 0 ] && is_asus_x1607ca || exit 0
    [ -f "$chrome" ] && [ ! -L "$chrome" ] && [ -x "$chrome" ] || exit 1
    after=603e04b2877e0d4f1678329bb750737edb396fb0cf668601a0512e0c730baf54
    case "$(sha256sum < "$chrome")" in
        "$after  -") exit 0 ;;
        'ec41771e250440b2b61e5ce57effd797346c17d652c149e2c0541007d0228701  -') ;;
        *) echo "60: unreviewed Ash build. Retaining default Caps Lock shortcut." >&2; exit 0 ;;
    esac
    copy=$(mktemp "$chrome.XXXXXXXX") || exit 1
    trap 'rm -f "$copy"' EXIT
    cp -p "$chrome" "$copy" || exit 1
    for key in 26435878 26435894 26435910; do
        printf '\024' | dd of="$copy" bs=1 seek="$key" conv=notrunc status=none || exit 1
    done
    # Keep the three unused release records distinct (Alt, Alt+Meta, Meta).
    printf '\030' | dd of="$copy" bs=1 seek=26435896 conv=notrunc status=none || exit 1
    [ "$(sha256sum < "$copy")" = "$after  -" ] &&
        set_selinux_ctx "$copy" u:object_r:chrome_browser_exec:s0 &&
        mv -fT "$copy" "$chrome" || exit 1
)

PATCH_STEP="Alt+Launcher shortcut"
disable_alt_launcher || exit 1
PATCH_STEP="keyboard configuration"
ensure_workdir

# ASUS Fn+Esc toggles the firmware layer independently of Ash. Start with
# the printed hotkeys and leave the manual toggle usable for this session.
if is_asus_x1607ca; then
    PATCH_STEP="ASUS top-row default"
    asus_module="$ROOT/lib/modules/$(uname -r)/kernel/drivers/platform/x86/asus-wmi.ko"
    fn_conf="$ROOT/etc/modprobe.d/99-x1607ca-fn.conf"
    # Read the target module's own metadata. Early modinfo needs a host modules.dep.
    if [ -f "$asus_module" ] && [ ! -L "$asus_module" ] &&
       tr '\000' '\n' < "$asus_module" | grep -Fx 'parmtype=fnlock_default:bool' >/dev/null; then
        printf '%s\n' 'options asus_wmi fnlock_default=N' > "$WORK_DIR/asus-fn.conf"
        if [ ! -e "$fn_conf" ] && [ ! -L "$fn_conf" ]; then
            atomic_install_file "$WORK_DIR/asus-fn.conf" "$fn_conf" 0644 "" u:object_r:cros_conf_file:s0
        elif [ -L "$fn_conf" ] || [ ! -f "$fn_conf" ] || ! cmp -s "$WORK_DIR/asus-fn.conf" "$fn_conf"; then
            echo "60 skipped: preserving existing $fn_conf" >&2
        fi
    else
        echo "60 skipped: no supported asus_wmi fnlock_default parameter" >&2
    fi
    PATCH_STEP="keyboard configuration"
fi

pol_stage="${WORK_DIR}/fn_lock_top_row.json"
cat > "$pol_stage" <<'POL_EOF'
{
  "KeyboardDefaultToFunctionKeys": true
}
POL_EOF
atomic_install_file "$pol_stage" "${ROOT}/etc/opt/chrome/policies/recommended/fn_lock_top_row.json" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

if [ -f "${ROOT}/sbin/session_manager_setup.sh" ] && [ ! -L "${ROOT}/sbin/session_manager_setup.sh" ]; then
    strip_tablet_power_flag "${ROOT}/sbin/session_manager_setup.sh" 0755 "${ROOT}/sbin/init" "u:object_r:cros_system_file:s0"
fi
strip_tablet_power_flag "${ROOT}/etc/init/ui.conf" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

atkbd_helper="${WORK_DIR}/brunch-atkbd-powerkey.sh"
cat > "$atkbd_helper" <<'ATKBD_HELPER'
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022
set -eu
dev_path=${1:-}
case "$dev_path" in /sys/devices/*/serio[0-9]*) ;; *) exit 1 ;; esac
[ "$(readlink -f "$dev_path")" = "$dev_path" ] || exit 1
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
ACTION=="add|change", SUBSYSTEM=="serio", DRIVERS=="atkbd", TEST=="force_release", RUN+="/lib/udev/brunch-atkbd-powerkey.sh \"$sys$devpath\""
PWR_UDEV
if is_asus_x1607ca; then
    # Shift clears Caps Lock in Ash but not in the virtual console.
    # Leave the built-in LED to Ash's direct input events.
    printf '%s\n' 'ACTION=="add", SUBSYSTEM=="leds", KERNEL=="input*::capslock", DRIVERS=="atkbd", ATTR{trigger}=="*[[]kbd-capslock]*", ATTR{trigger}="none"' >> "$udev_pwr"
fi
atomic_install_file "$udev_pwr" "${ROOT}/etc/udev/rules.d/99-power-key-force-release.rules" 0644 "${ROOT}/etc/udev/udev.conf" "u:object_r:cros_conf_file:s0"

if [ "$LIVE" -eq 1 ]; then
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
