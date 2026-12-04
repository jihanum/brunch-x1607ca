#!/bin/sh
# Clean Chromebook-specific configs/firmwares and install generic equivalents.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd)
if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="${TARGET_ROOT%/}"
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
    rm -rf -- "${ROOT}"/lib/firmware/iwlwifi* "${ROOT}/lib/firmware/intel/iwlwifi" || mark_err 1
    FW_TMP=$(mktemp -d "${ROOT}/lib/firmware/.iwlwifi_extract.XXXXXX")
    if [ -f "$FW_PKG" ] && tar --no-same-owner -zxf "$FW_PKG" -C "$FW_TMP"; then
        copied=0
        for item in "$FW_TMP"/iwlwifi*; do
            [ -e "$item" ] || continue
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
        if [ "$copied" -ne 1 ]; then mark_err 4; fi
    else
        mark_err 2
    fi
    find "${ROOT}/lib/firmware" -exec setfattr -h -n security.selinux -v "u:object_r:cros_system_file:s0" {} + 2>/dev/null || \
        chcon -hR u:object_r:cros_system_file:s0 "${ROOT}/lib/firmware" 2>/dev/null || true
    rm -rf -- "$FW_TMP"
    FW_TMP=""
    exit "$ret"
fi

mkdir -p "${ROOT}/lib/firmware" "${ROOT}/usr/share/alsa" "${ROOT}/etc/init"

if ! find "${ROOT}/lib/firmware" -mindepth 1 -maxdepth 1 -exec rm -rf -- {} +; then
    mark_err 1
fi
if [ ! -f "$FW_PKG" ] || ! tar --no-same-owner -zxf "$FW_PKG" -C "${ROOT}/lib/firmware"; then
    mark_err 2
else
    find "${ROOT}/lib/firmware" -exec setfattr -h -n security.selinux -v "u:object_r:cros_system_file:s0" {} + 2>/dev/null || \
        chcon -hR u:object_r:cros_system_file:s0 "${ROOT}/lib/firmware" 2>/dev/null || true
fi
if [ ! -f "$ALSA_PKG" ] || ! tar --no-same-owner -zxf "$ALSA_PKG" -C "${ROOT}/usr/share/alsa"; then
    mark_err 4
else
    for u_dir in "${ROOT}/usr/share/alsa/ucm" "${ROOT}/usr/share/alsa/ucm2"; do
        [ -d "$u_dir" ] || continue
        find "$u_dir" -exec setfattr -h -n security.selinux -v "u:object_r:cros_system_file:s0" {} + 2>/dev/null || \
            chcon -hR u:object_r:cros_system_file:s0 "$u_dir" 2>/dev/null || true
    done
fi

REF_INIT="${ROOT}/etc/init/cras.conf"
[ -f "$REF_INIT" ] || REF_INIT="${ROOT}/etc/init/ui.conf"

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
    rm -f -- /etc/camera/camera_characteristics.conf "${UDEV_DIR}/50-camera.rules"
    tmp_rules=$(mktemp "${UDEV_DIR}/.50-camera.rules.tmp.XXXXXX")
    cam_cleanup() { [ -n "${tmp_rules:-}" ] && rm -f -- "$tmp_rules" || true; }
    trap 'cam_cleanup' EXIT
    trap 'trap - EXIT INT TERM; cam_cleanup; exit 130' INT
    trap 'trap - EXIT INT TERM; cam_cleanup; exit 143' TERM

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
                if (match($0, /\([0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]\)/)) {
                    print tolower(substr($0, RSTART + 1, RLENGTH - 2))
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
    if [ -s "$tmp_rules" ]; then
        chmod 0644 "$tmp_rules"
        mv -f "$tmp_rules" "${UDEV_DIR}/50-camera.rules"
        tmp_rules=""
        chcon u:object_r:cros_udev_rules_file:s0 "${UDEV_DIR}/50-camera.rules" 2>/dev/null || true
        udevadm control --reload-rules 2>/dev/null || true
        rm -f -- /dev/camera-internal* 2>/dev/null || true
        udevadm trigger --subsystem-match=video4linux 2>/dev/null || true
    else
        rm -f -- "$tmp_rules"
        tmp_rules=""
    fi
end script
CAMERASCRIPT
else
    cat > "$CAM_TMP" <<CAMERASCRIPT
start on stopped udev-trigger

task

script
    umask 022
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    UDEV_DIR="/lib/udev/rules.d"
    [ -d "\$UDEV_DIR" ] || [ ! -d /usr/lib/udev/rules.d ] || UDEV_DIR="/usr/lib/udev/rules.d"
    for chk in /etc/camera /etc/camera/camera_characteristics.conf "\$UDEV_DIR" "\${UDEV_DIR}/50-camera.rules"; do
        [ ! -L "\$chk" ] || exit 0
    done
    mkdir -p /etc/camera "\$UDEV_DIR"
    rm -f -- /etc/camera/camera_characteristics.conf "\${UDEV_DIR}/50-camera.rules"
    tmp_rules=\$(mktemp "\${UDEV_DIR}/.50-camera.rules.tmp.XXXXXX")
    tmp_chars=\$(mktemp /etc/camera/.camera_characteristics.conf.tmp.XXXXXX)
    cam_cleanup() {
        [ -n "\${tmp_rules:-}" ] && rm -f -- "\$tmp_rules" || true
        [ -n "\${tmp_chars:-}" ] && rm -f -- "\$tmp_chars" || true
    }
    trap 'cam_cleanup' EXIT
    trap 'trap - EXIT INT TERM; cam_cleanup; exit 130' INT
    trap 'trap - EXIT INT TERM; cam_cleanup; exit 143' TERM

    _CR=\$(printf '\r')
    vp_raw=\$({
        for sys_v in /sys/class/video4linux/video*; do
            [ -e "\$sys_v" ] || continue
            idx=""
            [ -r "\${sys_v}/index" ] && IFS= read -r idx < "\${sys_v}/index" 2>/dev/null || true
            idx=\${idx%"\$_CR"}
            [ -z "\$idx" ] || [ "\$idx" = "0" ] || continue
            cur=\$(readlink -f "\${sys_v}/device" 2>/dev/null || true)
            i=0
            while [ "\$i" -lt 6 ] && [ -n "\$cur" ] && [ "\$cur" != "/" ]; do
                if [ -r "\${cur}/idVendor" ] && [ -r "\${cur}/idProduct" ]; then
                    IFS= read -r v < "\${cur}/idVendor" 2>/dev/null || v=""
                    IFS= read -r p < "\${cur}/idProduct" 2>/dev/null || p=""
                    v=\$(printf '%s' "\${v%"\$_CR"}" | tr -d ' \t' | tr '[:upper:]' '[:lower:]')
                    p=\$(printf '%s' "\${p%"\$_CR"}" | tr -d ' \t' | tr '[:upper:]' '[:lower:]')
                    [ -n "\$v" ] && [ -n "\$p" ] && printf '%s:%s\n' "\$v" "\$p"
                    break
                fi
                case "\$cur" in
                    */*) cur=\${cur%/*}; [ -n "\$cur" ] || cur="/" ;;
                    *) break ;;
                esac
                i=\$((i + 1))
            done
        done
        dmesg 2>/dev/null | awk '
            /Found UVC/ {
                if (match(\$0, /\([0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]\)/)) {
                    print tolower(substr(\$0, RSTART + 1, RLENGTH - 2))
                }
            }
        ' || true
    } | awk 'NF && !seen[\$0]++')

    nr=0
    printf '%s\n' "\$vp_raw" | awk -v rev="${invert_camera_order}" '
        NF { list[++n] = \$0 }
        END {
            if (rev == 1) {
                for (i = n; i >= 1; i--) print list[i]
            } else {
                for (i = 1; i <= n; i++) print list[i]
            }
        }
    ' | while IFS=: read -r vendor product; do
        case "\${vendor}:\${product}" in
            [0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F]:[0-9a-fA-F][0-9a-fA-F][0-9a-fA-F][0-9a-fA-F])
                printf 'SUBSYSTEM=="video4linux", ATTR{index}=="0", ATTR{name}!="*[Ii][Rr]*", ATTRS{idVendor}=="%s", ATTRS{idProduct}=="%s", SYMLINK+="camera-internal%s"\n' \
                    "\$vendor" "\$product" "\$nr" >> "\$tmp_rules"
                cat >> "\$tmp_chars" <<CAMERA
camera\${nr}.lens_facing=0
camera\${nr}.sensor_orientation=0
camera\${nr}.module0.usb_vid_pid=\${vendor}:\${product}
camera\${nr}.module0.constant_framerate_unsupported=true
camera\${nr}.module0.horizontal_view_angle_16_9=66.2
camera\${nr}.module0.horizontal_view_angle_4_3=56.7
camera\${nr}.module0.lens_info_available_apertures=2.0
camera\${nr}.module0.lens_info_available_focal_lengths=1.32
camera\${nr}.module0.lens_info_minimum_focus_distance=0.18
camera\${nr}.module0.lens_info_optimal_focus_distance=0.45
camera\${nr}.module0.resolution_1280x960_unsupported=true
camera\${nr}.module0.sensor_info_physical_size=3.285x2.549
camera\${nr}.module0.sensor_info_pixel_array_size=1280x720
camera\${nr}.module0.vertical_view_angle_16_9=41.1
camera\${nr}.module0.vertical_view_angle_4_3=41.1
CAMERA
                nr=\$((nr + 1))
                ;;
        esac
    done
    if [ -s "\$tmp_rules" ]; then
        chmod 0644 "\$tmp_rules"
        mv -f "\$tmp_rules" "\${UDEV_DIR}/50-camera.rules"
        tmp_rules=""
        chcon u:object_r:cros_udev_rules_file:s0 "\${UDEV_DIR}/50-camera.rules" 2>/dev/null || true
    else
        rm -f -- "\$tmp_rules"
        tmp_rules=""
    fi
    if [ -s "\$tmp_chars" ]; then
        chmod 0644 "\$tmp_chars"
        mv -f "\$tmp_chars" /etc/camera/camera_characteristics.conf
        tmp_chars=""
        chcon u:object_r:cros_system_file:s0 /etc/camera/camera_characteristics.conf 2>/dev/null || true
    else
        rm -f -- "\$tmp_chars"
        tmp_chars=""
    fi
    udevadm control --reload-rules 2>/dev/null || true
    rm -f -- /dev/camera-internal* 2>/dev/null || true
    udevadm trigger --subsystem-match=video4linux 2>/dev/null || true
end script
CAMERASCRIPT
fi

if chmod 0644 "$CAM_TMP" && mv -f "$CAM_TMP" "${ROOT}/etc/init/camera.conf"; then
    CAM_TMP=""
    set_selinux_ctx "${ROOT}/etc/init/camera.conf" "$REF_INIT" "u:object_r:cros_conf_file:s0"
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
