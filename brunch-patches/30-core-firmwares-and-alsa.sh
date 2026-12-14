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

OPTIONS="${1:-}"

ret=0
mark_err() { ret=$((ret | $1)); }

CAM_TMP=""
cleanup() {
    [ -n "${CAM_TMP:-}" ] && rm -f -- "$CAM_TMP" || true
}
trap 'patch_result "$?"; cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

is_x1607ca_host() {
    dmi_board=""
    dmi_prod=""
    [ -r "${SYSFS_ROOT}/class/dmi/id/board_name" ] && dmi_board=$(cat "${SYSFS_ROOT}/class/dmi/id/board_name" 2>/dev/null || printf '')
    [ -r "${SYSFS_ROOT}/class/dmi/id/product_name" ] && dmi_prod=$(cat "${SYSFS_ROOT}/class/dmi/id/product_name" 2>/dev/null || printf '')
    case "${dmi_board} ${dmi_prod}" in
        *X1607CA*) return 0 ;;
        *) return 1 ;;
    esac
}

PRUNE_FW_DIRS="nvidia brcm amdgpu amdnpu radeon mediatek ath10k ath11k ath12k cypress mrvl cirrus qca cxgb4 ti nxp LENOVO dell b43 libertas rtw89"

fw_dir_in_use_by_module() {
    dname="$1"
    mods_file="/proc/modules"
    [ -r "$mods_file" ] || return 1
    case "$dname" in
        nvidia) pat='^(nvidia|nouveau)' ;;
        brcm) pat='^(brcm|b43|bcma)' ;;
        amdgpu) pat='^amdgpu$' ;;
        amdnpu) pat='^(amdxdna|amdnpu)$' ;;
        radeon) pat='^radeon$' ;;
        mediatek) pat='^(mt7|mediatek)' ;;
        ath10k) pat='^ath10k' ;;
        ath11k) pat='^ath11k' ;;
        ath12k) pat='^ath12k' ;;
        cypress) pat='^(cypress|cyapa|brcmfmac)' ;;
        mrvl) pat='^(mwifiex|mrvl|libertas)' ;;
        cirrus) pat='^(snd_hda_scodec_cs|cs35l|cirrus)' ;;
        qca) pat='^(qca|ath1)' ;;
        cxgb4) pat='^cxgb4' ;;
        ti) pat='^(wlcore|wl1[28]|ti_)' ;;
        nxp) pat='^(nxp|btnxpuart)' ;;
        LENOVO) pat='^(thinkpad|lenovo)' ;;
        dell) pat='^dell_' ;;
        b43) pat='^b43' ;;
        libertas) pat='^libertas' ;;
        rtw89) pat='^rtw89' ;;
        *) return 0 ;;
    esac
    awk -v pattern="$pat" '$1 ~ pattern { found=1; exit } END { exit !found }' "$mods_file"
}

firmware_exclusions() {
    is_x1607ca_host || return 0
    [ -r /proc/modules ] || return 0
    keep_brcm=0
    for vendor in "$SYSFS_ROOT"/bus/pci/devices/*/vendor; do
        [ -r "$vendor" ] || { keep_brcm=1; break; }
        if grep -qi "^0x14e4$" "$vendor"; then keep_brcm=1; break; fi
    done
    for fw_d in $PRUNE_FW_DIRS; do
        case "$fw_d" in
            brcm|b43) [ "$keep_brcm" = 0 ] || continue ;;
            intel|i915|xe|rtl_nic|rtlwifi|rtw88|realtek) continue ;;
        esac
        fw_dir_in_use_by_module "$fw_d" && continue
        printf '%s\n' "$fw_d" || return 1
    done
}

native_chromebook_image=0
no_camera_config=0
invert_camera_order=0
if has_opt "native_chromebook_image"; then native_chromebook_image=1; fi
if has_opt "no_camera_config"; then no_camera_config=1; fi
if has_opt "invert_camera_order"; then invert_camera_order=1; fi

FW_PKG="${ROOTC}/packages/firmwares.tar.gz"
ALSA_PKG="${ROOTC}/packages/alsa-ucm-conf.tar.gz"

install_firmware() (
    [ -n "$ROOT" ] && [ "$(CDPATH= cd -P "$ROOT" && pwd)" = "$ROOT" ] || exit 1
    dest=$ROOT/lib/firmware
    previous=$ROOT/lib/.brunch-fw.previous
    [ -n "$ROOT" ] && [ "$ROOT" != / ] && [ -d "$ROOT/lib" ] &&
        [ ! -L "$ROOT/lib" ] && [ ! -L "$dest" ] && [ ! -L "$previous" ] || {
        echo "Firmware replacement needs an offline target with real directories" >&2
        exit 1
    }
    if [ -e "$previous" ]; then
        if [ ! -e "$dest" ] && [ -d "$previous" ]; then
            mv -T "$previous" "$dest" || exit 1
        else
            echo "Inspect retained firmware at $previous before retrying" >&2
            exit 1
        fi
    fi
    [ ! -e "$dest" ] || [ -d "$dest" ] || exit 1
    [ -s "$FW_PKG" ] && [ ! -L "$FW_PKG" ] || exit 1
    expected=0e8549f23ccdeea1594d65b54f46eb3357c775bbc71b9bc76745d533e1d99ce1
    stamp=$ROOTC/packages/brunch-firmware.sha256
    if [ -e "$stamp" ] || [ -L "$stamp" ]; then
        [ -f "$stamp" ] && [ ! -L "$stamp" ] && [ "$(stat -c '%u:%g:%a' "$stamp")" = 0:0:644 ] || exit 1
        expected=$(cat "$stamp") || exit 1
    fi
    [ "$(sha256sum < "$FW_PKG")" = "$expected  -" ] ||
        { echo "Unverified firmware package" >&2; exit 1; }
    stage=$(mktemp -d "$ROOT/lib/.brunch-fw.XXXXXXXX") || exit 1
    finish_fw() {
        rc=$?
        trap - EXIT HUP INT TERM
        if [ ! -e "$dest" ] && [ ! -L "$dest" ] && [ -d "$previous" ]; then
            mv -T "$previous" "$dest" || {
                echo "Retained previous firmware at $previous" >&2
                rc=1
            }
        fi
        rm -rf -- "$stage" || rc=1
        exit "$rc"
    }
    trap finish_fw EXIT
    trap 'exit 1' HUP INT TERM
    tree=$stage/new
    mkdir -m 0755 "$tree" || exit 1
    incoming=$tree
    excludes=$stage/exclude
    : > "$excludes" || exit 1
    need=620000
    if [ "$native_chromebook_image" -eq 1 ]; then
        if [ -d "$dest" ]; then
            size=$(du -sk "$dest") || exit 1
            need=$((need + ${size%%[!0-9]*}))
        fi
        incoming=$stage/incoming
        mkdir "$incoming" || exit 1
    else
        firmware_exclusions > "$excludes" || exit 1
        [ "$(wc -l < "$excludes")" -ne 21 ] || need=245760
    fi
    avail=$(df -Pk "$stage" | awk 'END{print $4}')
    [ "$avail" -ge "$need" ] || { echo "Insufficient firmware staging space" >&2; exit 1; }
    if [ "$native_chromebook_image" -eq 1 ]; then
        if [ -d "$dest" ]; then cp -a "$dest/." "$tree/" || exit 1; fi
        [ ! -L "$tree/intel" ] || exit 1
    fi
    tar --no-same-owner --no-same-permissions -X "$excludes" -zxf "$FW_PKG" -C "$incoming" || exit 1
    [ ! -L "$incoming/intel" ] && [ ! -L "$incoming/intel/iwlwifi" ] || exit 1
    have_wifi=0
    for obj in "$incoming"/iwlwifi*.ucode* "$incoming"/intel/iwlwifi/*.ucode*; do
        if [ -f "$obj" ] && [ ! -L "$obj" ] && [ -s "$obj" ]; then
            have_wifi=1
            break
        fi
    done
    [ "$have_wifi" = 1 ] || { echo "Missing Intel radio payload" >&2; exit 1; }
    if [ "$native_chromebook_image" -eq 1 ]; then
        rm -rf -- "$tree"/iwlwifi* "$tree/intel/iwlwifi" || exit 1
        for obj in "$incoming"/iwlwifi*; do
            [ -e "$obj" ] || [ -L "$obj" ] || continue
            mv -T "$obj" "$tree/${obj##*/}" || exit 1
        done
        if [ -d "$incoming/intel/iwlwifi" ]; then
            mkdir -p "$tree/intel" && mv -T "$incoming/intel/iwlwifi" "$tree/intel/iwlwifi" || exit 1
        fi
    else
        [ ! -L "$tree/i915" ] && [ -d "$tree/i915" ] &&
            [ -n "$(find "$tree/i915" -type f -size +0c -print -quit)" ] ||
            { echo "Missing graphics firmware" >&2; exit 1; }
        if is_x1607ca_host; then
            [ -n "$(find "$tree/intel" -name 'ibt-*.sfi*' -type f -size +0c -print -quit)" ] ||
                { echo "Missing Intel Bluetooth firmware" >&2; exit 1; }
        fi
    fi
    chmod 0755 "$tree" || exit 1
    find "$tree" -exec setfattr -h -n security.selinux -v u:object_r:cros_system_file:s0 -- {} + || exit 1
    if [ -d "$dest" ]; then mv -T "$dest" "$previous" || exit 1; fi
    mv -T "$tree" "$dest" || exit 1
    if [ -d "$previous" ]; then rm -rf -- "$previous" || exit 1; fi
    exit 0
)
fw_dest=$ROOT/lib/firmware
fw_prev=$ROOT/lib/.brunch-fw.previous
fw_id=
if [ -n "$ROOT" ] && [ "$ROOT" != / ] && [ ! -L "$ROOT/lib" ] &&
    [ -d "$fw_dest" ] && [ ! -L "$fw_dest" ]; then
    fw_id=$(stat -c '%d:%i' "$fw_dest") || exit 2
fi
if ! install_firmware; then
    if [ -n "$fw_id" ] && [ ! -e "$fw_dest" ] && [ ! -L "$fw_dest" ] &&
        [ ! -L "$ROOT/lib" ] && [ -d "$fw_prev" ] && [ ! -L "$fw_prev" ] &&
        [ "$(CDPATH= cd -P "$ROOT" && pwd)" = "$ROOT" ] &&
        [ "$(stat -c '%d:%i' "$fw_prev")" = "$fw_id" ]; then
        if ! mv -T "$fw_prev" "$fw_dest"; then
            echo "Brunch: could not restore firmware. Inspect $fw_prev before retrying." >&2
        fi
    fi
    echo "Brunch: firmware installation failed. Check the package, free space and retained tree." >&2
    exit 2
fi
[ "$native_chromebook_image" -ne 1 ] || exit 0
mkdir -p "${ROOT}/usr/share/alsa" "${ROOT}/etc/init"

if [ ! -f "$ALSA_PKG" ] || ! tar --no-same-owner --no-same-permissions -zxf "$ALSA_PKG" -C "${ROOT}/usr/share/alsa"; then
    mark_err 4
else
    for u_dir in "${ROOT}/usr/share/alsa/ucm" "${ROOT}/usr/share/alsa/ucm2"; do
        [ -d "$u_dir" ] || continue
        find "$u_dir" -exec setfattr -h -n security.selinux -v "u:object_r:cros_usr_dirs:s0" -- {} + || mark_err 4
    done
fi

CAM_TMP=$(mktemp "${ROOT}/etc/init/.camera.conf.tmp.XXXXXX")

if [ "$no_camera_config" -eq 1 ]; then
    cat > "$CAM_TMP" <<'CAMERASCRIPT'
start on stopped udev-trigger

task

script
    umask 022
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    UDEV_DIR="/lib/udev/rules.d"
    [ -d "$UDEV_DIR" ] || [ ! -d /usr/lib/udev/rules.d ] || UDEV_DIR="/usr/lib/udev/rules.d"
    if [ -L "$UDEV_DIR" ] || [ -L "${UDEV_DIR}/50-camera.rules" ]; then
        exit 0
    fi
    mkdir -p "$UDEV_DIR"
    tmp_rules=""
    cam_cleanup() { [ -n "${tmp_rules:-}" ] && rm -f -- "$tmp_rules" || true; }
    trap 'cam_cleanup' EXIT
    trap 'trap - EXIT INT TERM; cam_cleanup; exit 130' INT
    trap 'trap - EXIT INT TERM; cam_cleanup; exit 143' TERM
    tmp_rules=$(mktemp "${UDEV_DIR}/.50-camera.rules.tmp.XXXXXX")

    _CR=$(printf '\r')
    vp_sys=$({
        for sys_v in /sys/class/video4linux/video*; do
            [ -e "$sys_v" ] || continue
            idx=""
            [ -r "${sys_v}/index" ] && IFS= read -r idx < "${sys_v}/index" 2>/dev/null || true
            idx=${idx%"$_CR"}
            [ -z "$idx" ] || [ "$idx" = "0" ] || continue
            cur=$(readlink -f "${sys_v}/device" 2>/dev/null || true)
            i=0
            while [ "$i" -lt 6 ] && [ -n "$cur" ] && [ "$cur" != "/" ]; do
                if [ -r "${cur}/idVendor" ] && [ -r "${cur}/idProduct" ]; then
                    IFS= read -r v < "${cur}/idVendor" 2>/dev/null || v=""
                    IFS= read -r p < "${cur}/idProduct" 2>/dev/null || p=""
                    v=$(printf '%s' "${v%"$_CR"}" | tr -d ' \t' | tr '[:upper:]' '[:lower:]')
                    p=$(printf '%s' "${p%"$_CR"}" | tr -d ' \t' | tr '[:upper:]' '[:lower:]')
                    [ -n "$v" ] && [ -n "$p" ] && printf '%s:%s\n' "$v" "$p"
                    break
                fi
                case "$cur" in
                    */*) cur=${cur%/*}; [ -n "$cur" ] || cur="/" ;;
                    *) break ;;
                esac
                i=$((i + 1))
            done
        done
        dmesg 2>/dev/null | awk '
            /Found UVC/ {
                if (match($0, /\([0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]\)[[:space:]]*$/)) {
                    print tolower(substr($0, RSTART + 1, 9))
                }
            }
        ' || true
    } | awk 'NF && !seen[$0]++')

    nr=0
    printf '%s\n' "$vp_sys" | while IFS=: read -r vendor product; do
        case "${vendor}:${product}" in
            [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
                printf 'SUBSYSTEM=="video4linux", ATTR{index}=="0", ATTR{name}!="*[Ii][Rr]*", ATTRS{idVendor}=="%s", ATTRS{idProduct}=="%s", SYMLINK+="camera-internal%s"\n' \
                    "$vendor" "$product" "$nr" >> "$tmp_rules"
                nr=$((nr + 1))
                ;;
        esac
    done
    rm -f -- /etc/camera/camera_characteristics.conf
    if [ -s "$tmp_rules" ]; then
        chmod 0644 "$tmp_rules"
        setfattr -h -n security.selinux -v u:object_r:cros_system_file:s0 -- "$tmp_rules" || exit 1
        mv -f -- "$tmp_rules" "${UDEV_DIR}/50-camera.rules"
        tmp_rules=""
        udevadm control --reload-rules 2>/dev/null || true
        rm -f -- /dev/camera-internal* 2>/dev/null || true
        udevadm trigger --subsystem-match=video4linux 2>/dev/null || true
    else
        rm -f -- "$tmp_rules" "${UDEV_DIR}/50-camera.rules"
        tmp_rules=""
    fi
end script
CAMERASCRIPT
else
    printf 'start on stopped udev-trigger\n\ntask\n\nscript\n    invert_camera_order="%s"\n' "$invert_camera_order" > "$CAM_TMP"
    cat >> "$CAM_TMP" <<'CAMERASCRIPT'
    umask 022
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    UDEV_DIR="/lib/udev/rules.d"
    [ -d "$UDEV_DIR" ] || [ ! -d /usr/lib/udev/rules.d ] || UDEV_DIR="/usr/lib/udev/rules.d"
    for chk in /etc/camera /etc/camera/camera_characteristics.conf "$UDEV_DIR" "${UDEV_DIR}/50-camera.rules"; do
        [ ! -L "$chk" ] || exit 0
    done
    mkdir -p /etc/camera "$UDEV_DIR"
    tmp_rules=""
    tmp_chars=""
    cam_cleanup() {
        [ -n "${tmp_rules:-}" ] && rm -f -- "$tmp_rules" || true
        [ -n "${tmp_chars:-}" ] && rm -f -- "$tmp_chars" || true
    }
    trap 'cam_cleanup' EXIT
    trap 'trap - EXIT INT TERM; cam_cleanup; exit 130' INT
    trap 'trap - EXIT INT TERM; cam_cleanup; exit 143' TERM
    tmp_rules=$(mktemp "${UDEV_DIR}/.50-camera.rules.tmp.XXXXXX")
    tmp_chars=$(mktemp /etc/camera/.camera_characteristics.conf.tmp.XXXXXX)

    _CR=$(printf '\r')
    vp_raw=$({
        for sys_v in /sys/class/video4linux/video*; do
            [ -e "$sys_v" ] || continue
            idx=""
            [ -r "${sys_v}/index" ] && IFS= read -r idx < "${sys_v}/index" 2>/dev/null || true
            idx=${idx%"$_CR"}
            [ -z "$idx" ] || [ "$idx" = "0" ] || continue
            cur=$(readlink -f "${sys_v}/device" 2>/dev/null || true)
            i=0
            while [ "$i" -lt 6 ] && [ -n "$cur" ] && [ "$cur" != "/" ]; do
                if [ -r "${cur}/idVendor" ] && [ -r "${cur}/idProduct" ]; then
                    IFS= read -r v < "${cur}/idVendor" 2>/dev/null || v=""
                    IFS= read -r p < "${cur}/idProduct" 2>/dev/null || p=""
                    v=$(printf '%s' "${v%"$_CR"}" | tr -d ' \t' | tr '[:upper:]' '[:lower:]')
                    p=$(printf '%s' "${p%"$_CR"}" | tr -d ' \t' | tr '[:upper:]' '[:lower:]')
                    [ -n "$v" ] && [ -n "$p" ] && printf '%s:%s\n' "$v" "$p"
                    break
                fi
                case "$cur" in
                    */*) cur=${cur%/*}; [ -n "$cur" ] || cur="/" ;;
                    *) break ;;
                esac
                i=$((i + 1))
            done
        done
        dmesg 2>/dev/null | awk '
            /Found UVC/ {
                if (match($0, /\([0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]\)[[:space:]]*$/)) {
                    print tolower(substr($0, RSTART + 1, 9))
                }
            }
        ' || true
    } | awk 'NF && !seen[$0]++')

    nr=0
    printf '%s\n' "$vp_raw" | awk -v rev="${invert_camera_order}" '
        NF { list[++n] = $0 }
        END {
            if (rev == 1) {
                for (i = n; i >= 1; i--) print list[i]
            } else {
                for (i = 1; i <= n; i++) print list[i]
            }
        }
    ' | while IFS=: read -r vendor product; do
        case "${vendor}:${product}" in
            [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
                printf 'SUBSYSTEM=="video4linux", ATTR{index}=="0", ATTR{name}!="*[Ii][Rr]*", ATTRS{idVendor}=="%s", ATTRS{idProduct}=="%s", SYMLINK+="camera-internal%s"\n' \
                    "$vendor" "$product" "$nr" >> "$tmp_rules"
                pixels=1280x720
                [ "$vendor:$product" != 3277:0018 ] || pixels=1920x1080
                cat >> "$tmp_chars" <<CAMERA
camera${nr}.lens_facing=0
camera${nr}.sensor_orientation=0
camera${nr}.module0.usb_vid_pid=${vendor}:${product}
camera${nr}.module0.constant_framerate_unsupported=true
camera${nr}.module0.horizontal_view_angle_16_9=66.2
camera${nr}.module0.horizontal_view_angle_4_3=56.7
camera${nr}.module0.lens_info_available_apertures=2.0
camera${nr}.module0.lens_info_available_focal_lengths=1.32
camera${nr}.module0.lens_info_minimum_focus_distance=0.18
camera${nr}.module0.lens_info_optimal_focus_distance=0.45
camera${nr}.module0.resolution_1280x960_unsupported=true
camera${nr}.module0.sensor_info_physical_size=3.285x2.549
camera${nr}.module0.sensor_info_pixel_array_size=${pixels}
camera${nr}.module0.vertical_view_angle_16_9=41.1
camera${nr}.module0.vertical_view_angle_4_3=41.1
CAMERA
                nr=$((nr + 1))
                ;;
        esac
    done
    if [ -s "$tmp_rules" ]; then
        chmod 0644 "$tmp_rules"
        setfattr -h -n security.selinux -v u:object_r:cros_system_file:s0 -- "$tmp_rules" || exit 1
        mv -f -- "$tmp_rules" "${UDEV_DIR}/50-camera.rules"
        tmp_rules=""
    else
        rm -f -- "$tmp_rules" "${UDEV_DIR}/50-camera.rules"
        tmp_rules=""
    fi
    if [ -s "$tmp_chars" ]; then
        chmod 0644 "$tmp_chars"
        setfattr -h -n security.selinux -v u:object_r:cros_conf_file:s0 -- "$tmp_chars" || exit 1
        mv -f -- "$tmp_chars" /etc/camera/camera_characteristics.conf
        tmp_chars=""
    else
        rm -f -- "$tmp_chars" /etc/camera/camera_characteristics.conf
        tmp_chars=""
    fi
    udevadm control --reload-rules 2>/dev/null || true
    rm -f -- /dev/camera-internal* 2>/dev/null || true
    udevadm trigger --subsystem-match=video4linux 2>/dev/null || true
end script
CAMERASCRIPT
fi

if chmod 0644 "$CAM_TMP"; then
    set_selinux_ctx "$CAM_TMP" "" "u:object_r:cros_conf_file:s0"
    if mv -f -- "$CAM_TMP" "${ROOT}/etc/init/camera.conf"; then
        CAM_TMP=""
    else
        rm -f -- "$CAM_TMP"
        CAM_TMP=""
        mark_err 8
    fi
else
    rm -f -- "$CAM_TMP"
    CAM_TMP=""
    mark_err 8
fi

exit "$ret"
