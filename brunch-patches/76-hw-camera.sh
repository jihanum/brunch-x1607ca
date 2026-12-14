#!/bin/sh

[ -e /proc/self/fd/0 ] || exec </dev/null
[ -e /proc/self/fd/1 ] || exec >/dev/null
if [ ! -e /proc/self/fd/2 ]; then
    if [ -w /dev/kmsg ]; then exec 2>/dev/kmsg; else exec 2>/dev/null; fi
fi

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
if [ -d /rootc/patches ]; then ROOTC=/rootc; else ROOTC=/mnt/a; fi
for trusted in "$ROOTC" "$ROOTC/patches" "$ROOTC/patches/lib" "$ROOTC/patches/lib/common.inc"; do
    [ ! -L "$trusted" ] && case "$(stat -c '%u:%g:%a' "$trusted")" in 0:0:755|0:0:700|0:0:644) true ;; *) false ;; esac ||
        { echo "Untrusted patch path $trusted" >&2; exit 1; }
done
. "$ROOTC/patches/lib/common.inc" || exit 1

is_asus_x1607ca || exit 0
patch_include lib/camera-compat.inc || exit 1
patch_include lib/camera-hal.inc || exit 1
patch_include lib/npu.inc || exit 1
patch_include lib/camera-controls.inc || exit 1
DONOR_CACHE="${ROOTC}/packages/cbplus-donor"

ACTION="apply"
while [ $# -gt 0 ]; do
    case "$1" in
        --test) ACTION="test" ;;
        *) ;;
    esac
    shift
done

ret=0
mark_err() { ret=$((ret | $1)); }

WORK_DIR=""
STAGING_TMP=""
EXEC_PROBE_DIR=""
LOOP_LIBFS=""
MNT_LIBFS=""
REMOUNTED_RO=0
NEED_CAM_RESTART=0

unmount_if_mounted() {
    target_m="${1:-}"
    [ -n "$target_m" ] || return 0
    if awk -v m="$target_m" '$2 == m { f=1; exit } END { exit !f }' /proc/mounts 2>/dev/null; then
        umount "$target_m" 2>/dev/null || run_priv umount "$target_m" 2>/dev/null || return 1
    fi
    return 0
}

cleanup() {
    if [ -n "${STAGING_TMP:-}" ] && [ -e "$STAGING_TMP" ]; then
        run_priv rm -f -- "$STAGING_TMP" 2>/dev/null || true
    fi
    unmounted=1
    unmount_if_mounted "$MNT_LIBFS" || unmounted=0
    [ -n "$LOOP_LIBFS" ] && { losetup -d "$LOOP_LIBFS" 2>/dev/null || run_priv losetup -d "$LOOP_LIBFS" 2>/dev/null || true; }
    if [ "$unmounted" -eq 1 ] && [ -n "${EXEC_PROBE_DIR:-}" ] && [ -d "$EXEC_PROBE_DIR" ]; then
        run_priv rm -rf -- "$EXEC_PROBE_DIR" 2>/dev/null || true
    fi
    if [ "$unmounted" -eq 1 ] && [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR" 2>/dev/null || run_priv rm -rf -- "$WORK_DIR" 2>/dev/null || true
    fi
    if [ "${REMOUNTED_RO:-0}" -eq 1 ]; then
        run_priv sync 2>/dev/null || true
        run_priv mount -o remount,ro / 2>/dev/null || true
    fi
}
trap 'patch_result "$?"; cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

ensure_workdir() {
    if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
        [ -d /tmp ] || run_priv mkdir -p -m 1777 -- /tmp
        WORK_DIR=$(mktemp -d /tmp/patch76-camera.XXXXXX)
        chmod 0700 "$WORK_DIR"
    fi
}

check_elf_abi_relocations() {
    lib_search="$1"; target_bin="$2"
    [ -f "$target_bin" ] || return 0
    ld_so=$(find_ld_linux || true)
    if [ -n "$ld_so" ]; then
        if ! out=$(LD_TRACE_LOADED_OBJECTS=1 LD_BIND_NOW=1 LD_WARN=1 "$ld_so" --library-path "$lib_search" "$target_bin" 2>&1); then
            printf '%s\n' "${out:-ld.so failed to inspect ${target_bin}}"
            return 0
        fi
        [ -n "$out" ] || { printf 'Empty ld.so output for %s\n' "$target_bin"; return 0; }
        printf '%s\n' "$out" | grep -E 'not found|undefined symbol|cannot open|error' || true
    elif [ "$LIVE" -eq 1 ] && command -v ldd >/dev/null 2>&1; then
        out=$(LD_LIBRARY_PATH="$lib_search" ldd -r "$target_bin" 2>&1) || {
            printf '%s\n' "${out:-ldd failed to inspect ${target_bin}}"
            return 0
        }
        printf '%s\n' "$out" | grep -E 'not found|undefined symbol|cannot open|error' || true
    else
        printf '%s\n' 'No target dynamic loader for relocation checks'
    fi
}

mount_ro_exec_squashfs() {
    _sq="$1"; _md="$2"
    if run_priv mount -o ro,loop,nosuid,nodev "$_sq" "$_md" 2>/dev/null; then
        return 0
    fi
    if command -v losetup >/dev/null 2>&1; then
        LOOP_LIBFS=$(run_priv losetup -r -f --show -- "$_sq" 2>/dev/null || printf '')
        if [ -n "$LOOP_LIBFS" ] && run_priv mount -o ro,nosuid,nodev "$LOOP_LIBFS" "$_md" 2>/dev/null; then
            return 0
        fi
    fi
    return 1
}

configure_camera_feature_profile() {
    ensure_workdir
    cam_dir="${ROOT}/etc/camera"
    ensure_dir_ctx "$cam_dir" "u:object_r:cros_conf_file:s0"
    fp_dst="${cam_dir}/feature_profile.json"
    fp_tmp="${WORK_DIR}/feature_profile.json"
    cat > "$fp_tmp" <<'FPEOF'
{
  "brunch": {
    "feature_set": [
      {
        "type": "face_detection",
        "config_file_path": "/etc/camera/face_detection_config.json"
      },
      {
        "type": "auto_framing",
        "config_file_path": "/etc/camera/auto_framing_config.json"
      },
      {
        "type": "effects",
        "config_file_path": "/etc/camera/effects_config.json"
      }
    ]
  },
  "volteer": {
    "feature_set": [
      {
        "type": "face_detection",
        "config_file_path": "/etc/camera/face_detection_config.json"
      },
      {
        "type": "auto_framing",
        "config_file_path": "/etc/camera/auto_framing_config.json"
      },
      {
        "type": "effects",
        "config_file_path": "/etc/camera/effects_config.json"
      }
    ]
  }
}
FPEOF
    atomic_install_file "$fp_tmp" "$fp_dst" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

    eff_dst="${cam_dir}/effects_config.json"
    eff_tmp="${WORK_DIR}/effects_config.json"
    cat > "$eff_tmp" <<'EFFEOF'
{
  "default_segmentation_delegate": "gpu",
  "default_relighting_delegate": "gpu",
  "default_retouch_delegate": "gpu",
  "gpu_api": "opengl",
  "relighting_gpu_api": "opengl"
}
EFFEOF
    dmi_root="${BRUNCH_SYSFS:-/sys}/class/dmi/id"
    if grep -qxF 'ASUSTeK COMPUTER INC.' "$dmi_root/sys_vendor" 2>/dev/null &&
       grep -qxF X1607CA "$dmi_root/board_name" 2>/dev/null &&
       grep -qxF CHROMEOS_RELEASE_CHROME_MILESTONE=158 "${ROOT}/etc/lsb-release"; then
        sed '/"default_segmentation_delegate"/s/"gpu"/"stable"/' "$eff_tmp" > "$WORK_DIR/effects_npu.json"
    else
        sed 's/"gpu"/"stable"/g' "$eff_tmp" > "$WORK_DIR/effects_npu.json"
    fi
    if [ "$LIVE" -eq 1 ] && [ "${NEED_CAM_RESTART:-0}" -eq 0 ] &&
       ! same_camera_file "$WORK_DIR/effects_npu.json" "$cam_dir/effects_npu.json" 2>/dev/null &&
       command -v initctl >/dev/null 2>&1; then
        case "$(run_priv initctl status cros-camera 2>/dev/null || true)" in
            *"start/running"*) NEED_CAM_RESTART=2 ;;
        esac
    fi
    atomic_install_file "$WORK_DIR/effects_npu.json" "$cam_dir/effects_npu.json" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
    _eff_changed=0
    if [ ! -f "$eff_dst" ]; then
        _eff_changed=1
    else
        _h_new=$(sha256sum < "$eff_tmp" 2>/dev/null || printf 'new')
        _h_old=$(sha256sum < "$eff_dst" 2>/dev/null || printf 'old')
        [ "$_h_new" = "$_h_old" ] || _eff_changed=1
    fi
    if [ "$LIVE" -eq 1 ] && [ "${NEED_CAM_RESTART:-0}" -eq 0 ] && [ "$_eff_changed" -eq 1 ] && \
       command -v initctl >/dev/null 2>&1; then
        case "$(run_priv initctl status cros-camera 2>/dev/null || true)" in
            *"start/running"*) NEED_CAM_RESTART=2 ;;
        esac
    fi
    atomic_install_file "$eff_tmp" "$eff_dst" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

    shook_dst="${cam_dir}/setup-hooks.sh"
    shook_tmp="${WORK_DIR}/setup-hooks.sh"
    cat > "$shook_tmp" <<'SHOOK_EOF'
#!/bin/sh
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
umask 022
# Copyright 2021 The Chromium OS Authors. All rights reserved.
# Use of this source code is governed by a BSD-style license that can be
# found in the LICENSE file.

set -eu
[ -d /run/camera ] && [ ! -L /run/camera ] || exit 1
stage=$(mktemp -d /run/.brunch-camera.XXXXXXXX)
trap 'rm -rf -- "$stage"' EXIT
trap 'exit 1' HUP INT TERM
ln -s /etc/camera/camera_config.json "$stage/camera_config.json"
: > "$stage/angle_disabled"
chmod 0644 "$stage/angle_disabled"
chown arc-camera:arc-camera "$stage/angle_disabled"
if [ -e /sys/fs/selinux/enforce ]; then
    chcon -h --reference=/run/camera "$stage/camera_config.json" "$stage/angle_disabled"
fi
mv -fT "$stage/camera_config.json" /run/camera/camera_config.json
mv -fT "$stage/angle_disabled" /run/camera/angle_disabled
SHOOK_EOF
    if [ "$LIVE" -eq 1 ] && [ "${NEED_CAM_RESTART:-0}" -eq 0 ] && [ ! -f /run/camera/angle_disabled ] && \
       command -v initctl >/dev/null 2>&1; then
        case "$(run_priv initctl status cros-camera 2>/dev/null || true)" in
            *"start/running"*) NEED_CAM_RESTART=2 ;;
        esac
    fi
    atomic_install_file "$shook_tmp" "$shook_dst" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
    if [ "$LIVE" -eq 1 ] && [ -d /run/camera ]; then
        run_priv sh "$shook_dst" || mark_err 1
    fi

    af_tmp="${WORK_DIR}/auto_framing_config.json"
    cat > "$af_tmp" <<'AFEOF'
{
  "max_video_width": 1920,
  "max_video_height": 1200
}
AFEOF
    atomic_install_file "$af_tmp" "${cam_dir}/auto_framing_config.json" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

    fd_tmp="${WORK_DIR}/face_detection_config.json"
    cat > "$fd_tmp" <<'FDEOF'
{
  "face_detection_enable": true,
  "fd_frame_interval": 10,
  "log_frame_metadata": false
}
FDEOF
    atomic_install_file "$fd_tmp" "${cam_dir}/face_detection_config.json" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

}

same_camera_file() (
    first=$(sha256sum < "$1") && second=$(sha256sum < "$2") && [ "$first" = "$second" ]
)

harden_cros_camera_sandbox() {
    ensure_workdir
    sec_policy="${ROOT}/usr/share/policy/cros-camera-seccomp.policy"
    if [ -f "$sec_policy" ] && [ ! -L "$sec_policy" ]; then
        tmp_pol="${WORK_DIR}/cros-camera-seccomp.policy"
        cp -f -- "$sec_policy" "$tmp_pol"
        sed -i -E '/^[[:space:]]*(futex_waitv|fchmodat2):/d' "$tmp_pol" 2>/dev/null || true
        for sc in \
            pwrite64 readv preadv pwritev preadv2 pwritev2 \
            fdatasync fsync mkdirat rename renameat renameat2 rmdir \
            chmod fchmod fchmodat close_range \
            getxattr lgetxattr fgetxattr flistxattr umask
        do
            if ! grep -Eq "^[[:space:]]*${sc}:" "$tmp_pol"; then
                printf '%s: 1\n' "$sc" >> "$tmp_pol"
            fi
        done
        if ! same_camera_file "$sec_policy" "$tmp_pol"; then
            atomic_install_file "$tmp_pol" "$sec_policy" 0644 "$sec_policy" "u:object_r:cros_usr_dirs:s0"
            if [ "$LIVE" -eq 1 ] && [ "${NEED_CAM_RESTART:-0}" -eq 0 ] && command -v initctl >/dev/null 2>&1; then
                case "$(run_priv initctl status cros-camera 2>/dev/null || true)" in
                    *"start/running"*) NEED_CAM_RESTART=1 ;;
                esac
            fi
        fi
    fi

    cam_conf="${ROOT}/etc/init/cros-camera.conf"
    if [ -f "$cam_conf" ] && [ ! -L "$cam_conf" ]; then
        tmp_cc="${WORK_DIR}/cros-camera.conf"
        awk '
            /# Brunch Intel NPU route/ { in_route=1; next }
            /# End Brunch Intel NPU/ { in_route=0; next }
            in_route { next }
            /^[[:space:]]*exec minijail0/ {
                print "  # Brunch Intel NPU route"
                print "  for node in /sys/class/accel/accel*; do"
                print "    [ -c /dev/accel/${node##*/} ] || continue"
                print "    [ \"$node/device/driver\" -ef /sys/bus/pci/drivers/intel_vpu ] || continue"
                print "    if [ -s /etc/ml_core/stable_delegate_settings.json ] && [ -s /etc/openvino/plugins.xml ] &&"
                print "       [ -s /usr/lib64/libtensorflowlite_intel_openvino_delegate.so ] && [ -s /usr/lib64/libnpu_driver_compiler.so ] &&"
                print "       [ -s /usr/lib64/libopenvino_intel_npu_plugin.so ] && [ -s /usr/lib64/libze_intel_vpu.so.1 ] && [ -s /usr/lib64/libze_loader.so.1 ]; then"
                print "      [ -s /etc/camera/effects_npu.json ] || continue"
                print "      if [ -d /var/lib/ml_core/stable_delegate_cache ]; then"
                print "        export MESA_SHADER_CACHE_DIR=/var/lib/ml_core/stable_delegate_cache"
                print "      fi"
                print "      NPU_ARGS=\"$NPU_ARGS -b /etc/camera/effects_npu.json,/etc/camera/effects_config.json\""
                print "      if [ -x /usr/bin/uclampset ] && grep -qxF X1607CA /sys/class/dmi/id/board_name; then"
                print "        /usr/bin/uclampset -m 768 -p \"$$\" || echo \"Camera CPU floor unavailable\" >&2"
                print "      fi"
                print "      break"
                print "    fi"
                print "  done"
                print "  # End Brunch Intel NPU"
            }
            /LIBGL_ALWAYS_SOFTWARE|MESA_LOADER_DRIVER_OVERRIDE|GALLIUM_DRIVER/ { next }
            /[[:space:]]-S[[:space:]]+"\$\{SECCOMP_POLICY_FILE\}"/ {
                if (has_s && /^[[:space:]]*-S[[:space:]]+/) next
                has_s=1
            }
            !/^[[:space:]]*#/ && /\/dev\/dri/ && !/\/dev\/accel/ {
                gsub(/-b \/dev\/dri/, "-b /dev/dri -b /dev/accel,,1")
            }
            /^[[:space:]]*--[[:space:]]+\/usr\/bin\/cros_camera_service/ && !has_s {
                print "      -S \"${SECCOMP_POLICY_FILE}\" \\"
                has_s = 1
            }
            { print }
        ' "$cam_conf" > "$tmp_cc"
        if [ -s "$tmp_cc" ] && ! same_camera_file "$cam_conf" "$tmp_cc"; then
            atomic_install_file "$tmp_cc" "$cam_conf" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
            if [ "$LIVE" -eq 1 ] && [ "${NEED_CAM_RESTART:-0}" -eq 0 ] && command -v initctl >/dev/null 2>&1; then
                case "$(run_priv initctl status cros-camera 2>/dev/null || true)" in
                    *"start/running"*) NEED_CAM_RESTART=1 ;;
                esac
            fi
        fi
    fi
}

install_ir_camera_udev() {
    ensure_workdir
    tmp_udev="${WORK_DIR}/99-x1607ca-hide-ir-camera.rules"
    cat > "$tmp_udev" <<'IREOF'
ACTION=="add|change", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_interface", ATTRS{idVendor}=="3277", ATTRS{idProduct}=="0018", ATTR{bInterfaceNumber}=="02", ATTR{interface}=="ASUS IR camera", ATTR{authorized}="0"
ACTION=="add|change", SUBSYSTEM=="usb", ENV{DEVTYPE}=="usb_interface", ATTRS{idVendor}=="3277", ATTRS{idProduct}=="0018", ATTR{bInterfaceNumber}=="03", ATTR{iad_bFirstInterface}=="02", ATTR{authorized}="0"
IREOF
    ref_udev="${ROOT}/etc/udev/rules.d/50-vgem.rules"
    [ -f "$ref_udev" ] && [ ! -L "$ref_udev" ] || ref_udev="${ROOT}/etc/init/cras.conf"
    [ -f "$ref_udev" ] && [ ! -L "$ref_udev" ] || ref_udev=""
    atomic_install_file "$tmp_udev" "${ROOT}/etc/udev/rules.d/99-x1607ca-hide-ir-camera.rules" 0644 "$ref_udev" "u:object_r:cros_conf_file:s0"
}

run_tests() {
    err=0
    [ -f "${ROOT}/etc/camera/feature_profile.json" ] || err=1
    [ -f "${ROOT}/etc/camera/effects_config.json" ] || err=1
    [ -f "${ROOT}/etc/udev/rules.d/99-x1607ca-hide-ir-camera.rules" ] || err=1
    [ ! -e "$ROOT/etc/init/cros-camera-ctrl.conf" ] || [ -x "$ROOT/usr/sbin/cros-camera-v4l2" ] || err=1
    [ -x "${ROOT}/usr/bin/cros-camera-ctrl" ] || err=1
    grep -q 'SECCOMP_POLICY_FILE' "${ROOT}/etc/init/cros-camera.conf" 2>/dev/null || err=1
    return "$err"
}

if [ "$ACTION" = "test" ]; then
    run_tests
    exit $?
fi

if [ "$LIVE" -eq 1 ]; then
    if awk '$5 == "/" && $6 ~ /(^|,)ro(,|$)/ { found=1 } END { exit !found }' /proc/self/mountinfo 2>/dev/null; then
        run_priv mount -o remount,rw /
        REMOUNTED_RO=1
    fi
fi

install_ir_camera_udev
platform=$(sed -n 's/^CHROMEOS_RELEASE_VERSION=//p' "$ROOT/etc/lsb-release")
patch_include packages/rex-assets.inc || exit 1
if rex_unprovisioned "$ROOTC" "$platform"; then
    install_camera_ctrl_tools
    patch_skip "Rex effects deferred. Keeping the stock camera until sudo update --rex-lib and reboot."
fi
DONOR_CACHE=$(rex_bundle "$ROOTC/packages" "$platform" camera) ||
    { echo "No verified camera donor for $platform" >&2; exit 2; }
check_camera_inputs || exit 2
verify_and_install_camera_stack
configure_camera_feature_profile
harden_cros_camera_sandbox
install_camera_ctrl_tools

ensure_workdir
install_npu_module

if [ "$LIVE" -eq 1 ]; then
    if command -v udevadm >/dev/null 2>&1; then
        run_priv udevadm control --reload-rules 2>/dev/null || true
        run_priv udevadm trigger --action=change --subsystem-match=usb --attr-match=idVendor=3277 --attr-match=idProduct=0018 2>/dev/null || true
    fi
    if command -v initctl >/dev/null 2>&1; then
        run_priv initctl reload-configuration 2>/dev/null || true
        if [ "$NEED_CAM_RESTART" -eq 1 ]; then
            run_priv initctl stop cros-camera >/dev/null 2>&1 || true
            run_priv initctl start cros-camera >/dev/null 2>&1 || true
        elif [ "$NEED_CAM_RESTART" -eq 2 ]; then
            run_priv initctl start cros-camera >/dev/null 2>&1 || run_priv initctl restart cros-camera >/dev/null 2>&1 || true
        fi
        run_priv initctl stop cros-camera-ctrl 2>/dev/null || true
        run_priv initctl start cros-camera-ctrl 2>/dev/null || true
    fi
    run_tests || mark_err 16
fi

exit "$ret"
