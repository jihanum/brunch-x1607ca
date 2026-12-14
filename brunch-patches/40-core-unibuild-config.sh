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

KMSG_DEV="${BRUNCH_KMSG:-/dev/kmsg}"
OPTIONS="${1:-}"

log_kmsg() {
    if [ -w "$KMSG_DEV" ]; then
        printf '%s\n' "$1" > "$KMSG_DEV" 2>/dev/null || true
    fi
    return 0
}

ret=0
mark_err() { ret=$((ret | $1)); }

CFG_TMP=""
FILE_TMP=""
cleanup() {
    [ -n "${CFG_TMP:-}" ] && rm -rf -- "$CFG_TMP" || true
    [ -n "${FILE_TMP:-}" ] && rm -f -- "$FILE_TMP" || true
}
trap 'patch_result "$?"; cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

enable_updates=0
native_chromebook_image=0
if has_opt "enable_updates"; then enable_updates=1; fi
if has_opt "native_chromebook_image"; then native_chromebook_image=1; fi

raw_board=$(awk -F= '
    /^CHROMEOS_RELEASE_BOARD=/ {
        val = $2; gsub(/[\"\047\r]/, "", val); sub(/-.*/, "", val)
        if (val != "") b = val
    }
    /^CHROMEOS_RELEASE_BUILDER_PATH=/ {
        val = $2; gsub(/[\"\047\r]/, "", val); sub(/-release\/.*$/, "", val)
        if (val != "") bp = val
    }
    /^CHROMEOS_RELEASE_DESCRIPTION=/ {
        split($2, a, /[[:space:]]+/)
        if (a[5] != "") d = a[5]
    }
    END {
        if (b != "") print b
        else if (bp != "") print bp
        else if (d != "") print d
    }
' "${ROOT}/etc/lsb-release" 2>/dev/null || true)
board=$(printf '%s' "$raw_board" | sed 's/[^A-Za-z0-9_-]//g')
[ -n "$board" ] || board="brunch"

case "$board" in
    brya) hwid="OMNIGUL-FUQB" ;;
    coral) hwid="ASTRONAUT" ;;
    guybrush) hwid="NIPPERKIN" ;;
    hatch) hwid="JINLON-YTGY" ;;
    nami) hwid="AKALI" ;;
    octopus) hwid="BOBBA" ;;
    rammus) hwid="SHYVANA" ;;
    rex) hwid="KANIX-USMZ" ;;
    skyrim) hwid="MARKARTH-VVBN" ;;
    volteer) hwid="VOXEL-GFMQ" ;;
    zork) hwid="GUMBOZ-JPUQ" ;;
    *) hwid=$(printf '%s' "$board" | tr '[:lower:]' '[:upper:]') ;;
esac

if [ "$enable_updates" -eq 1 ]; then
    log_kmsg "brunch: $0 updates enabled"
    PATCH_STEP="validate chroot implementation"
    original=$ROOT/bin/chroot.orig
    bin=$ROOT/bin/chroot
    [ -x "$bin" ] && [ -f "$bin" ] && [ ! -L "$bin" ] && [ ! -L "$original" ] || exit 1
    probe=$bin
    if [ -e "$original" ]; then
        [ -x "$original" ] && [ -f "$original" ] && grep -Fqx '    exec /bin/chroot.orig "$@"' "$bin" || exit 1
        probe=$original
    fi
    if [ "$(od -An -tx1 -N4 "$probe" | tr -d '[:space:]')" != 7f454c46 ]; then
        [ "$(wc -l < "$probe")" -eq 1 ] &&
            [ "$(cat "$probe")" = '#!/usr/bin/coreutils --coreutils-prog-shebang=chroot' ] &&
            [ -x "$ROOT/usr/bin/coreutils" ] &&
            target_tool /usr/bin/coreutils --coreutils-prog=chroot --version >/dev/null ||
            { echo "40: unsupported chroot or missing coreutils chroot" >&2; exit 1; }
    fi
    PATCH_STEP="stage chroot wrapper"
    if [ "$probe" = "$bin" ]; then
        atomic_install_file "$bin" "$original" 0755 "$bin" u:object_r:cros_coreutils_exec:s0 || exit 1
    fi
    if [ -x "$original" ]; then
        if ! FILE_TMP=$(mktemp "${ROOT}/bin/.chroot.tmp.XXXXXX"); then
            FILE_TMP=""
            mark_err 2
        elif cat > "$FILE_TMP" <<'CHROOT' && chmod 0755 "$FILE_TMP"
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022
set -eu
if [ "$(id -u)" -eq 0 ] && [ "${1:-}" = "." ]; then
    case "${2:-}" in
        */cros_installer|cros_installer)
            rm -rf -- /var/lib/ureadahead
            [ ! -L /mnt/stateful_partition/.install_completed ] && touch /mnt/stateful_partition/.install_completed
            exit 0
            ;;
    esac
fi
if [ -x /bin/chroot.orig ]; then
    exec /bin/chroot.orig "$@"
fi
exit 127
CHROOT
        then
            set_selinux_ctx "$FILE_TMP" "" "u:object_r:cros_coreutils_exec:s0"
            if mv -f -- "$FILE_TMP" "${ROOT}/bin/chroot"; then
                FILE_TMP=""
            else
                rm -f -- "$FILE_TMP"
                FILE_TMP=""
                mark_err 2
            fi
        else
            rm -f -- "$FILE_TMP"
            FILE_TMP=""
            mark_err 2
        fi
    else
        mark_err 2
    fi
    [ "$ret" = 0 ] || exit "$ret"
    if [ ! -L "${ROOT}/.nodelta" ]; then
        : > "${ROOT}/.nodelta" && chmod 0644 "${ROOT}/.nodelta" && set_selinux_ctx "${ROOT}/.nodelta" "" "u:object_r:cros_system_file:s0" || mark_err 4
    else
        mark_err 4
    fi
else
    log_kmsg "brunch: $0 updates disabled"
    hwid="NOUPDATES"
fi

mkdir -p "${ROOT}/etc/init"
if ! FILE_TMP=$(mktemp "${ROOT}/etc/init/.hwid.conf.tmp.XXXXXX"); then
    FILE_TMP=""
    mark_err 8
elif sed "s/@HWID@/${hwid}/g" <<'HWID' > "$FILE_TMP" && chmod 0644 "$FILE_TMP"
start on starting boot-services

script
    if [ -w /sys/devices/platform/chromeos_acpi/HWID ]; then
        printf '%s\n' '@HWID@' > /sys/devices/platform/chromeos_acpi/HWID
    fi
end script
HWID
then
    set_selinux_ctx "$FILE_TMP" "" "u:object_r:cros_conf_file:s0"
    if mv -f -- "$FILE_TMP" "${ROOT}/etc/init/hwid.conf"; then
        FILE_TMP=""
    else
        rm -f -- "$FILE_TMP"
        FILE_TMP=""
        mark_err 8
    fi
else
    rm -f -- "$FILE_TMP"
    FILE_TMP=""
    mark_err 8
fi

install_ucm_dir() {
    ucm_base="$1"
    ucm_dir="$2"
    ucm_name=${ucm_dir%/}
    ucm_name=${ucm_name##*/}
    sndcard=${ucm_name%%.*}
    device=${ucm_name#*.}
    if [ -n "$sndcard" ] && [ -n "$device" ] && [ "$sndcard" != "$ucm_name" ] && \
       [ -f "${ucm_base}/${sndcard}.${device}/${sndcard}.${device}.conf" ]; then
        rm -rf -- "${ucm_base}/${sndcard}"
        cp -r -- "${ucm_base}/${sndcard}.${device}" "${ucm_base}/${sndcard}"
        mv -f -- "${ucm_base}/${sndcard}/${sndcard}.${device}.conf" \
              "${ucm_base}/${sndcard}/${sndcard}.conf"
        find "${ucm_base}/${sndcard}" -exec setfattr -h -n security.selinux -v "u:object_r:cros_usr_dirs:s0" -- {} + || mark_err 32
        return 0
    fi
    return 1
}

if [ "$native_chromebook_image" -eq 1 ]; then
    dmi_board=""
    if [ -r "${SYSFS_ROOT}/class/dmi/id/board_name" ]; then
        IFS= read -r raw_dmi < "${SYSFS_ROOT}/class/dmi/id/board_name" 2>/dev/null || raw_dmi=""
        dmi_board=$(printf '%s\n' "$raw_dmi" | awk '{ s = tolower($0); gsub(/[^a-z0-9_-]/, "", s); print s }')
    fi
    for ucm_root in "${ROOT}/usr/share/alsa/ucm" "${ROOT}/usr/share/alsa/ucm2"; do
        [ -d "$ucm_root" ] || continue
        found_ucm=0
        if [ -n "$dmi_board" ]; then
            for ucm_path in "${ucm_root}/"*."${dmi_board}"; do
                [ -d "$ucm_path" ] && [ ! -L "$ucm_path" ] || continue
                if install_ucm_dir "$ucm_root" "$ucm_path"; then
                    found_ucm=1
                fi
            done
        fi
        if [ "$found_ucm" -eq 0 ]; then
            for ucm_path in "${ucm_root}/"*.base; do
                [ -d "$ucm_path" ] && [ ! -L "$ucm_path" ] || continue
                install_ucm_dir "$ucm_root" "$ucm_path" || true
            done
        fi
    done
fi

is_x1607ca=0
for dmi_f in board_name product_name bios_version; do
    [ -r "${SYSFS_ROOT}/class/dmi/id/${dmi_f}" ] || continue
    IFS= read -r dmi_val < "${SYSFS_ROOT}/class/dmi/id/${dmi_f}" 2>/dev/null || dmi_val=""
    case "$dmi_val" in
        *[Xx]1607[Cc][Aa]*) is_x1607ca=1; break ;;
    esac
done
hw_prop_bool="true"
[ "$is_x1607ca" -eq 1 ] && hw_prop_bool="false"

CFG_DIR="${ROOT}/usr/share/chromeos-config"
if [ -f "${CFG_DIR}/config.json" ] && [ ! -L "${CFG_DIR}/config.json" ]; then
    if ! FILE_TMP=$(mktemp "${CFG_DIR}/.config.json.tmp.XXXXXX"); then
        FILE_TMP=""
        mark_err 16
    elif cat > "$FILE_TMP" <<CONFIG && chmod 0644 "$FILE_TMP"
{
  "chromeos": {
    "configs": [
      {
        "arc": {
          "build-properties": {
            "device": "${board}_cheets",
            "metrics-tag": "brunch",
            "product": "${board}"
          }
        },
        "brand-code": "TBD",
        "camera": {
          "count": 2
        },
        "hardware-properties": {
          "has-base-accelerometer": ${hw_prop_bool},
          "has-base-gyroscope": ${hw_prop_bool},
          "has-base-light-sensor": ${hw_prop_bool},
          "has-base-magnetometer": ${hw_prop_bool},
          "has-lid-accelerometer": ${hw_prop_bool},
          "has-lid-gyroscope": ${hw_prop_bool},
          "has-lid-light-sensor": ${hw_prop_bool},
          "has-lid-magnetometer": ${hw_prop_bool},
          "has-touchscreen": ${hw_prop_bool},
          "is-lid-convertible": ${hw_prop_bool},
          "stylus-category": "external"
        },
        "identity": {
          "platform-name": "${board}",
          "smbios-name-match": "Brunch",
          "sku-id": "0"
        },
        "name": "brunch",
        "test-label": "brunch"
      }
    ]
  }
}
CONFIG
    then
        set_selinux_ctx "$FILE_TMP" "" "u:object_r:cros_usr_dirs:s0"
        if mv -f -- "$FILE_TMP" "${CFG_DIR}/config.json"; then
            FILE_TMP=""
        else
            rm -f -- "$FILE_TMP"
            FILE_TMP=""
            mark_err 16
        fi
    else
        rm -f -- "$FILE_TMP"
        FILE_TMP=""
        mark_err 16
    fi
elif [ -f "${CFG_DIR}/configfs.img" ]; then
    id_ver=0
    if [ -f "${CFG_DIR}/identity.bin" ]; then
        raw_ver=$(dd if="${CFG_DIR}/identity.bin" bs=1 count=1 2>/dev/null | od -An -tu1 | tr -d ' \t\r\n' || true)
        case "$raw_ver" in
            ''|*[!0-9]*) id_ver=0 ;;
            *) id_ver="$raw_ver" ;;
        esac
    fi
    if ! FILE_TMP=$(mktemp "${CFG_DIR}/.identity.bin.tmp.XXXXXX"); then
        FILE_TMP=""
        mark_err 32
    else
        if [ "$id_ver" -le 1 ]; then
            printf '\000\000\000\000\000\000\000\000\001\000\000\000\000\000\000\000\021\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000brunch\000' > "$FILE_TMP"
        elif [ "$id_ver" -eq 2 ]; then
            printf '\002\000\000\000\001\000\000\000\021\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000\000brunch\000' > "$FILE_TMP"
        else
            [ "$id_ver" -le 255 ] || id_ver=4
            if [ "$id_ver" -gt 4 ]; then
                log_kmsg "New identity format detected, trying latest format..."
            fi
            oct_ver=$(printf '%03o' "$id_ver")
            printf "\\${oct_ver}\\000\\000\\000\\001\\000\\000\\000\\021\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000\\000brunch\\000" > "$FILE_TMP"
        fi
        chmod 0644 "$FILE_TMP"
        set_selinux_ctx "$FILE_TMP" "" "u:object_r:cros_usr_dirs:s0"
        if mv -f -- "$FILE_TMP" "${CFG_DIR}/identity.bin"; then
            FILE_TMP=""
        else
            rm -f -- "$FILE_TMP"
            FILE_TMP=""
            mark_err 32
        fi
    fi

    if ! CFG_TMP=$(mktemp -d "${TMPDIR:-/tmp}/brunch-configfs.XXXXXX"); then
        CFG_TMP=""
        mark_err 64
    else
        chmod 0700 "$CFG_TMP"
        CFS="${CFG_TMP}/configfs"
        if mkdir -p \
            "${CFS}/v1/chromeos/configs/0/arc/build-properties" \
            "${CFS}/v1/chromeos/configs/0/camera" \
            "${CFS}/v1/chromeos/configs/0/firmware" \
            "${CFS}/v1/chromeos/configs/0/hardware-properties" \
            "${CFS}/v1/chromeos/configs/0/power" \
            "${CFS}/v1/chromeos/configs/0/resource/ac/default-power-preferences/epp/performance" \
            "${CFS}/v1/chromeos/configs/0/resource/ac/default-power-preferences/governor/powersave" \
            "${CFS}/v1/chromeos/configs/0/resource/ac/arcvm-gaming-power-preferences/epp/performance" \
            "${CFS}/v1/chromeos/configs/0/resource/ac/arcvm-gaming-power-preferences/governor/powersave" \
            "${CFS}/v1/chromeos/configs/0/resource/ac/borealis-gaming-power-preferences/epp/performance" \
            "${CFS}/v1/chromeos/configs/0/resource/ac/borealis-gaming-power-preferences/governor/powersave" \
            "${CFS}/v1/chromeos/configs/0/resource/ac/battery-saver-power-preferences/epp/balance-power" \
            "${CFS}/v1/chromeos/configs/0/resource/ac/battery-saver-power-preferences/governor/powersave" \
            "${CFS}/v1/chromeos/configs/0/resource/dc/default-power-preferences/epp/balance-power" \
            "${CFS}/v1/chromeos/configs/0/resource/dc/default-power-preferences/governor/powersave" \
            "${CFS}/v1/chromeos/configs/0/resource/dc/arcvm-gaming-power-preferences/epp/balance-performance" \
            "${CFS}/v1/chromeos/configs/0/resource/dc/arcvm-gaming-power-preferences/governor/powersave" \
            "${CFS}/v1/chromeos/configs/0/resource/dc/borealis-gaming-power-preferences/epp/balance-performance" \
            "${CFS}/v1/chromeos/configs/0/resource/dc/borealis-gaming-power-preferences/governor/powersave" \
            "${CFS}/v1/chromeos/configs/0/resource/dc/battery-saver-power-preferences/epp/power" \
            "${CFS}/v1/chromeos/configs/0/resource/dc/battery-saver-power-preferences/governor/powersave" \
            "${CFS}/v1/chromeos/configs/0/identity"
        then
            printf '%s_cheets' "$board" > "${CFS}/v1/chromeos/configs/0/arc/build-properties/device"
            printf 'brunch' > "${CFS}/v1/chromeos/configs/0/arc/build-properties/metrics-tag"
            printf '%s' "$board" > "${CFS}/v1/chromeos/configs/0/arc/build-properties/product"
            printf '2' > "${CFS}/v1/chromeos/configs/0/camera/count"
            printf 'false' > "${CFS}/v1/chromeos/configs/0/firmware/has-splash-screen"
            for prop in \
                has-base-accelerometer has-base-gyroscope has-base-light-sensor has-base-magnetometer \
                has-lid-accelerometer has-lid-gyroscope has-lid-light-sensor has-lid-magnetometer \
                has-touchscreen is-lid-convertible
            do
                printf '%s' "$hw_prop_bool" > "${CFS}/v1/chromeos/configs/0/hardware-properties/${prop}"
            done
            printf 'external' > "${CFS}/v1/chromeos/configs/0/hardware-properties/stylus-category"
            printf '1' > "${CFS}/v1/chromeos/configs/0/power/has-barreljack"
            printf '1' > "${CFS}/v1/chromeos/configs/0/power/suspend-to-idle"
            printf '1' > "${CFS}/v1/chromeos/configs/0/power/disable-dark-resume"
            printf '%s' "$board" > "${CFS}/v1/chromeos/configs/0/identity/platform-name"
            printf 'Brunch' > "${CFS}/v1/chromeos/configs/0/identity/smbios-name-match"
            printf '0' > "${CFS}/v1/chromeos/configs/0/identity/sku-id"
            printf 'TBD' > "${CFS}/v1/chromeos/configs/0/brand-code"
            printf 'brunch' > "${CFS}/v1/chromeos/configs/0/name"
            printf 'brunch' > "${CFS}/v1/chromeos/configs/0/test-label"
            printf '{"chromeos": {"configs": [{"identity": {"platform-name": "%s", "smbios-name-match": "Brunch"}}]}}\n' \
                "$board" > "${CFS}/v1/identity.json"
            if ! FILE_TMP=$(mktemp "${CFG_DIR}/.configfs.img.tmp.XXXXXX"); then
                FILE_TMP=""
                mark_err 128
            elif mksquashfs "$CFS" "$FILE_TMP" -noappend -all-root >/dev/null && chmod 0644 "$FILE_TMP"; then
                set_selinux_ctx "$FILE_TMP" "" "u:object_r:cros_usr_dirs:s0"
                if mv -f -- "$FILE_TMP" "${CFG_DIR}/configfs.img"; then
                    FILE_TMP=""
                else
                    rm -f -- "$FILE_TMP"
                    FILE_TMP=""
                    mark_err 128
                fi
            else
                rm -f -- "$FILE_TMP"
                FILE_TMP=""
                mark_err 128
            fi
        else
            mark_err 64
        fi
    fi
fi

exit "$ret"
