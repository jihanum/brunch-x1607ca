#!/bin/sh
# 30-core-firmwares-and-alsa.sh
# Clean Chromebook-specific configs/firmwares, install generic firmwares & ALSA UCM,
# prune unused non-X1607CA vendor firmware dirs prior to SELinux labeling, and setup camera.conf.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
elif [ -d /roota/etc ]; then
    ROOT="/roota"
else
    ROOT=""
fi
ROOT_DIR="${ROOT:-/}"

if [ -n "${BRUNCH_ROOTC:-}" ]; then
    ROOTC="${BRUNCH_ROOTC%/}"
elif [ -d /rootc/packages ]; then
    ROOTC="/rootc"
else
    ROOTC=$(CDPATH= cd -- "$SCRIPT_DIR/.." && pwd)
fi
SYSFS_ROOT="${BRUNCH_SYSFS:-/sys}"

OPTIONS="${1:-}"
has_opt() {
    case ",${OPTIONS}," in
        *,"$1",*) return 0 ;;
        *) return 1 ;;
    esac
}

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

ret=0
mark_err() { ret=$((ret | $1)); }

FW_TMP=""
CAM_TMP=""
cleanup() {
    [ -n "${FW_TMP:-}" ] && rm -rf -- "$FW_TMP" || true
    [ -n "${CAM_TMP:-}" ] && rm -f -- "$CAM_TMP" || true
}
trap 'cleanup' EXIT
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
    if awk '{ print $1 }' "$mods_file" 2>/dev/null | grep -Eq "$pat"; then
        return 0
    fi
    return 1
}

prune_unused_x1607ca_firmware() {
    fw_root="${ROOT}/lib/firmware"
    [ -d "$fw_root" ] && [ ! -L "$fw_root" ] || return 0
    is_x1607ca_host || return 0
    for fw_d in $PRUNE_FW_DIRS; do
        case "$fw_d" in
            intel|i915|xe|rtl_nic|rtlwifi|rtw88|realtek) continue ;;
        esac
        target_d="${fw_root}/${fw_d}"
        [ -d "$target_d" ] && [ ! -L "$target_d" ] || continue
        if fw_dir_in_use_by_module "$fw_d"; then
            continue
        fi
        rm -rf -- "$target_d"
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

if [ "$native_chromebook_image" -eq 1 ]; then
    mkdir -p "${ROOT}/lib/firmware"
    if [ ! -f "$FW_PKG" ]; then
        mark_err 2
    else
        if ! FW_TMP=$(mktemp -d "${TMPDIR:-/tmp}/.iwlwifi_extract.XXXXXX"); then
            FW_TMP=""
            mark_err 2
        elif tar --no-same-owner --no-same-permissions -zxf "$FW_PKG" -C "$FW_TMP"; then
            rm -rf -- "${ROOT}"/lib/firmware/iwlwifi* "${ROOT}/lib/firmware/intel/iwlwifi" || mark_err 1
            copied=0
            for item in "$FW_TMP"/iwlwifi*; do
                [ -e "$item" ] || [ -L "$item" ] || continue
                if cp -a -- "$item" "${ROOT}/lib/firmware/"; then
                    copied=1
                else
                    mark_err 4
                fi
            done
            if [ -d "${FW_TMP}/intel/iwlwifi" ]; then
                mkdir -p "${ROOT}/lib/firmware/intel"
                if cp -a -- "${FW_TMP}/intel/iwlwifi" "${ROOT}/lib/firmware/intel/"; then
                    copied=1
                else
                    mark_err 4
                fi
            fi
            [ "$copied" -eq 1 ] || mark_err 4
            rm -rf -- "$FW_TMP"
            FW_TMP=""
            find "${ROOT}/lib/firmware" -exec setfattr -h -n security.selinux -v "u:object_r:cros_system_file:s0" -- {} + 2>/dev/null || \
                chcon -hR -- u:object_r:cros_system_file:s0 "${ROOT}/lib/firmware" 2>/dev/null || true
        else
            rm -rf -- "$FW_TMP"
            FW_TMP=""
            mark_err 2
        fi
    fi
    exit "$ret"
fi

mkdir -p "${ROOT}/lib/firmware" "${ROOT}/usr/share/alsa" "${ROOT}/etc/init"

if [ ! -f "$FW_PKG" ]; then
    mark_err 2
else
    if ! find "${ROOT}/lib/firmware" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +; then
        mark_err 1
    fi
    if ! tar --no-same-owner --no-same-permissions -zxf "$FW_PKG" -C "${ROOT}/lib/firmware"; then
        mark_err 2
    else
        prune_unused_x1607ca_firmware
        find "${ROOT}/lib/firmware" -exec setfattr -h -n security.selinux -v "u:object_r:cros_system_file:s0" -- {} + 2>/dev/null || \
            chcon -hR -- u:object_r:cros_system_file:s0 "${ROOT}/lib/firmware" 2>/dev/null || true
    fi
fi

if [ ! -f "$ALSA_PKG" ] || ! tar --no-same-owner --no-same-permissions -zxf "$ALSA_PKG" -C "${ROOT}/usr/share/alsa"; then
    mark_err 4
else
    for u_dir in "${ROOT}/usr/share/alsa/ucm" "${ROOT}/usr/share/alsa/ucm2"; do
        [ -d "$u_dir" ] || continue
        find "$u_dir" -exec setfattr -h -n security.selinux -v "u:object_r:cros_usr_dirs:s0" -- {} + 2>/dev/null || \
            chcon -hR -- u:object_r:cros_usr_dirs:s0 "$u_dir" 2>/dev/null || true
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
        chcon -h -- u:object_r:cros_system_file:s0 "$tmp_rules" 2>/dev/null || true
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
camera${nr}.module0.sensor_info_pixel_array_size=1280x720
camera${nr}.module0.vertical_view_angle_16_9=41.1
camera${nr}.module0.vertical_view_angle_4_3=41.1
CAMERA
                nr=$((nr + 1))
                ;;
        esac
    done
    if [ -s "$tmp_rules" ]; then
        chmod 0644 "$tmp_rules"
        chcon -h -- u:object_r:cros_system_file:s0 "$tmp_rules" 2>/dev/null || true
        mv -f -- "$tmp_rules" "${UDEV_DIR}/50-camera.rules"
        tmp_rules=""
    else
        rm -f -- "$tmp_rules" "${UDEV_DIR}/50-camera.rules"
        tmp_rules=""
    fi
    if [ -s "$tmp_chars" ]; then
        chmod 0644 "$tmp_chars"
        chcon -h -- u:object_r:cros_conf_file:s0 "$tmp_chars" 2>/dev/null || true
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

if [ -d "${ROOT}/etc/dptf" ]; then
    if ! find "${ROOT}/etc/dptf" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +; then
        mark_err 16
    fi
fi

exit "$ret"
