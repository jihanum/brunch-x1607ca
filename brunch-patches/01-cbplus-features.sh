#!/bin/sh
# /mnt/sdz7/patches/01-cbplus-features.sh
# Patch 1: Enable Chromebook Plus Features & Provision Missing Libraries/DLCs on volteer
# Pure POSIX /bin/sh - Zero Python - Zero External Dependencies

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin:/usr/local/sbin:/usr/local/bin"

SCRIPT_DIR=$(CDPATH= cd -- "$(dirname -- "$0")" && pwd -P)
SDZ7_ROOT=$(CDPATH= cd -- "${SCRIPT_DIR}/.." && pwd -P)
DONOR_CACHE="${SDZ7_ROOT}/packages/cbplus-donor"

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
DONOR_BIN=""

while [ $# -gt 0 ]; do
    case "$1" in
        --inspect)
            ACTION="inspect"
            ;;
        --test)
            ACTION="test"
            ;;
        --donor)
            shift
            if [ $# -eq 0 ] || [ -z "$1" ]; then
                printf 'ERROR: --donor requires a path to a brya/rex recovery .bin image.\n' >&2
                exit 1
            fi
            DONOR_BIN="$1"
            ;;
        --donor=*)
            DONOR_BIN="${1#--donor=}"
            ;;
        *)
            # Ignore Brunch initramfs options string (e.g. "enable_crosh_sudo")
            ;;
    esac
    shift
done

WORK_DIR=""
LOOP_ROOTA=""
LOOP_STATE=""
MNT_ROOTA=""
MNT_STATE=""

cleanup() {
    if [ -n "$MNT_STATE" ] && awk -v m="$MNT_STATE" '$2 == m { f=1; exit } END { exit !f }' /proc/mounts 2>/dev/null; then
        umount "$MNT_STATE" 2>/dev/null || sudo umount "$MNT_STATE" 2>/dev/null || true
    fi
    if [ -n "$MNT_ROOTA" ] && awk -v m="$MNT_ROOTA" '$2 == m { f=1; exit } END { exit !f }' /proc/mounts 2>/dev/null; then
        umount "$MNT_ROOTA" 2>/dev/null || sudo umount "$MNT_ROOTA" 2>/dev/null || true
    fi
    if [ -n "$LOOP_STATE" ]; then
        losetup -d "$LOOP_STATE" 2>/dev/null || sudo losetup -d "$LOOP_STATE" 2>/dev/null || true
    fi
    if [ -n "$LOOP_ROOTA" ]; then
        losetup -d "$LOOP_ROOTA" 2>/dev/null || sudo losetup -d "$LOOP_ROOTA" 2>/dev/null || true
    fi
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

inspect_missing_deps() {
    printf '=== [01-cbplus-features] Runtime Dependency & DLC Audit ===\n'
    if command -v dlcservice_util >/dev/null 2>&1 && [ -S /run/dbus/system_bus_socket ]; then
        printf '[1] Active Installed DLCs (dlcservice_util --list):\n'
        dlcservice_util --list 2>&1 | sed 's/^/    /' || true
    fi

    if command -v dlc_metadata_util >/dev/null 2>&1; then
        printf '[2] Registered Rootfs DLC Metadata Check (/opt/google/dlc):\n'
        all_dlcs=$(dlc_metadata_util --list 2>/dev/null || printf '')
        for req_dlc in \
            ml-core-dlc \
            timeofday-dlc \
            cros-camera-blur-detector-dlc \
            libsoda \
            libsoda-model-en-us-cnch24d3 \
            libsoda-model-en-us-df24d2 \
            screen-ai
        do
            case "$all_dlcs" in
                *"\"${req_dlc}\""*)
                    printf '    [PRESENT] %s\n' "$req_dlc"
                    ;;
                *)
                    printf '    [MISSING] %s (requires brya/rex donor extraction)\n' "$req_dlc"
                    ;;
            esac
        done
    fi

    printf '[3] Camera Effects & DLC Log Diagnostics (/var/log/messages & /var/log/ui/ui.LATEST):\n'
    for lf in /var/log/ui/ui.LATEST /var/log/chrome/chrome /var/log/messages; do
        [ -r "$lf" ] || continue
        grep -E "Service built without effects support|INVALID_DLC|Cannot find feature profile|dlopen|libcros_ml_core" "$lf" 2>/dev/null | tail -n 8 | sed "s|^|    (${lf}) |" || true
    done

    printf '[4] Shared Library Dependency Check (ldd):\n'
    for so_file in \
        "${ROOT}/usr/lib64/libsegmentation.so" \
        "${ROOT}/usr/lib64/libcros_camera.so" \
        "${ROOT}/usr/share/cros-camera/libfs/libfacessd_cros.so" \
        "${ROOT}/usr/share/cros-camera/libfs/libdocumentscanner.so"
    do
        [ -f "$so_file" ] || continue
        missing_so=$(ldd "$so_file" 2>&1 | grep 'not found' || true)
        if [ -n "$missing_so" ]; then
            printf '    [FAIL] %s missing deps:\n%s\n' "$so_file" "$missing_so"
        else
            printf '    [OK]   %s (0 missing .so dependencies)\n' "$so_file"
        fi
    done
}

# Read GPT partition start & sector count (512-byte sectors) via cgpt or od+awk fallback
get_gpt_part_geometry() {
    img="$1"
    part_num="$2"
    if command -v cgpt >/dev/null 2>&1; then
        p_start=$(cgpt show -i "$part_num" -b "$img" 2>/dev/null | tr -d ' \t\r\n' || true)
        p_size=$(cgpt show -i "$part_num" -s "$img" 2>/dev/null | tr -d ' \t\r\n' || true)
        case "${p_start}:${p_size}" in
            *[!0-9:]*) ;;
            ?*:?*)
                if [ "$p_start" -gt 0 ] && [ "$p_size" -gt 0 ]; then
                    printf '%s %s\n' "$p_start" "$p_size"
                    return 0
                fi
                ;;
        esac
    fi
    # Pure POSIX od + awk GPT header parser (LBA 1 + Partition Entry Array)
    dd if="$img" bs=512 skip=1 count=33 2>/dev/null | od -v -An -tu1 -w16 | awk -v idx="$part_num" '
        { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
        function u32(o) { return b[o] + b[o+1]*256 + b[o+2]*65536 + b[o+3]*16777216 }
        function u64(o) { return u32(o) + u32(o+4)*4294967296 }
        END {
            # "EFI PART" signature at LBA 1 offset 0
            if (n < 512 || b[0]!=69 || b[1]!=70 || b[2]!=73 || b[3]!=32) exit 1
            num_ents = u32(80); ent_sz = u32(84)
            if (idx < 1 || idx > num_ents) exit 1
            off = 512 + (idx - 1) * ent_sz
            if (off + 48 > n) exit 1
            first_lba = u64(off + 32); last_lba = u64(off + 40)
            if (first_lba > 0 && last_lba >= first_lba) {
                printf "%.0f %.0f\n", first_lba, (last_lba - first_lba + 1)
                exit 0
            }
            exit 1
        }
    '
}

extract_from_donor_bin() {
    donor="$1"
    if [ ! -f "$donor" ] || [ -L "$donor" ]; then
        printf 'ERROR: Donor image %s does not exist or is a symlink.\n' "$donor" >&2
        exit 1
    fi

    WORK_DIR=$(mktemp -d /tmp/cbplus-donor.XXXXXX)
    chmod 0700 "$WORK_DIR"
    MNT_ROOTA="${WORK_DIR}/roota"
    MNT_STATE="${WORK_DIR}/state"
    mkdir -p -- "$MNT_ROOTA" "$MNT_STATE"

    geom_roota=$(get_gpt_part_geometry "$donor" 3) || {
        printf 'ERROR: Could not parse ROOT-A (partition 3) in %s\n' "$donor" >&2
        exit 1
    }
    r_start=${geom_roota%% *}
    r_size=${geom_roota#* }
    r_off=$((r_start * 512))
    r_lim=$((r_size * 512))

    LOOP_ROOTA=$(run_priv losetup -r -f --show -o "$r_off" --sizelimit "$r_lim" "$donor")
    run_priv mount -o ro "$LOOP_ROOTA" "$MNT_ROOTA"

    # Optionally mount donor STATE (partition 1) for factory-cached dlc-images
    if geom_state=$(get_gpt_part_geometry "$donor" 1 2>/dev/null); then
        s_start=${geom_state%% *}
        s_size=${geom_state#* }
        s_off=$((s_start * 512))
        s_lim=$((s_size * 512))
        LOOP_STATE=$(run_priv losetup -r -f --show -o "$s_off" --sizelimit "$s_lim" "$donor" 2>/dev/null || printf '')
        if [ -n "$LOOP_STATE" ]; then
            run_priv mount -o ro "$LOOP_STATE" "$MNT_STATE" 2>/dev/null || true
        fi
    fi

    run_priv mkdir -p -- "${DONOR_CACHE}/dlc_meta" "${DONOR_CACHE}/dlc_images" "${DONOR_CACHE}/camera"

    # 1. Extract Chromebook Plus DLC metadata (_metadata_ml-core-dlc, _metadata_timeofday-dlc, etc.)
    for dlc_meta in \
        "${MNT_ROOTA}/opt/google/dlc/_metadata_ml-core-dlc" \
        "${MNT_ROOTA}/opt/google/dlc/_metadata_timeofday-dlc" \
        "${MNT_ROOTA}/opt/google/dlc/_metadata_growth-campaigns" \
        "${MNT_ROOTA}/opt/google/dlc/_metadata_odml"*
    do
        [ -f "$dlc_meta" ] && [ ! -L "$dlc_meta" ] || continue
        mbase=$(basename -- "$dlc_meta")
        run_priv cp -f -- "$dlc_meta" "${DONOR_CACHE}/dlc_meta/${mbase}"
        run_priv chmod 0644 "${DONOR_CACHE}/dlc_meta/${mbase}"
    done

    # 2. Extract preloaded dlc.img payloads if present in donor STATE partition
    for dlc_id in ml-core-dlc timeofday-dlc growth-campaigns libsoda libsoda-model-en-us-cnch24d3; do
        for cand_img in \
            "${MNT_STATE}/var_overlay/cache/dlc-images/${dlc_id}/package/dlc.img" \
            "${MNT_ROOTA}/var/cache/dlc-images/${dlc_id}/package/dlc.img"
        do
            [ -f "$cand_img" ] && [ ! -L "$cand_img" ] || continue
            run_priv mkdir -p -- "${DONOR_CACHE}/dlc_images/${dlc_id}/package"
            run_priv cp -f -- "$cand_img" "${DONOR_CACHE}/dlc_images/${dlc_id}/package/dlc.img"
            run_priv chmod 0644 "${DONOR_CACHE}/dlc_images/${dlc_id}/package/dlc.img"
            break
        done
    done

    # 3. Extract camera_feature_effects-enabled cros-camera binaries/libraries if ABI-compatible
    donor_cam_so="${MNT_ROOTA}/usr/lib64/libcros_camera.so"
    if [ -f "$donor_cam_so" ] && ! LC_ALL=C grep -aq "Service built without effects" "$donor_cam_so" 2>/dev/null; then
        for cfile in \
            usr/bin/cros_camera_service \
            usr/lib64/libcros_camera.so \
            usr/lib64/libcros_camera_device_config.so \
            usr/lib64/libcros_camera_android_deps.so
        do
            if [ -f "${MNT_ROOTA}/${cfile}" ] && [ ! -L "${MNT_ROOTA}/${cfile}" ]; then
                cdir=$(dirname -- "${DONOR_CACHE}/camera/${cfile}")
                run_priv mkdir -p -- "$cdir"
                run_priv cp -f -- "${MNT_ROOTA}/${cfile}" "${DONOR_CACHE}/camera/${cfile}"
                run_priv chmod 0755 "${DONOR_CACHE}/camera/${cfile}"
            fi
        done
        for extra_so in "${MNT_ROOTA}/usr/lib64/libcros_ml_core"*.so* "${MNT_ROOTA}/usr/lib64/libcros_camera_effects"*.so*; do
            [ -f "$extra_so" ] && [ ! -L "$extra_so" ] || continue
            ebase=$(basename -- "$extra_so")
            run_priv mkdir -p -- "${DONOR_CACHE}/camera/usr/lib64"
            run_priv cp -f -- "$extra_so" "${DONOR_CACHE}/camera/usr/lib64/${ebase}"
            run_priv chmod 0755 "${DONOR_CACHE}/camera/usr/lib64/${ebase}"
        done
    fi

    printf 'Donor extraction completed and cached in %s\n' "$DONOR_CACHE"
}

install_cached_donor_assets() {
    [ -d "$DONOR_CACHE" ] || return 0

    if [ -d "${DONOR_CACHE}/dlc_meta" ]; then
        run_priv mkdir -p -- "${ROOT}/opt/google/dlc"
        for mfile in "${DONOR_CACHE}/dlc_meta/_metadata_"*; do
            [ -f "$mfile" ] && [ ! -L "$mfile" ] || continue
            mbase=$(basename -- "$mfile")
            run_priv cp -f -- "$mfile" "${ROOT}/opt/google/dlc/${mbase}"
            run_priv chown 0:0 "${ROOT}/opt/google/dlc/${mbase}"
            run_priv chmod 0644 "${ROOT}/opt/google/dlc/${mbase}"
            restore_selinux "${ROOT}/opt/google/dlc/${mbase}" "${ROOT}/opt/google/dlc/_powerwash_safe_" "u:object_r:cros_system_file:s0"
        done
    fi

    if [ -d "${DONOR_CACHE}/dlc_images" ]; then
        DLC_IMG_ROOT="${ROOT}/mnt/stateful_partition/var_overlay/cache/dlc-images"
        [ -d "${ROOT}/var/cache/dlc-images" ] && DLC_IMG_LIVE="${ROOT}/var/cache/dlc-images" || DLC_IMG_LIVE=""
        for dimg in "${DONOR_CACHE}/dlc_images/"*/package/dlc.img; do
            [ -f "$dimg" ] && [ ! -L "$dimg" ] || continue
            did=$(basename -- "$(dirname -- "$(dirname -- "$dimg")")")
            for base_dst in "$DLC_IMG_ROOT" "$DLC_IMG_LIVE"; do
                [ -n "$base_dst" ] || continue
                run_priv mkdir -p -- "${base_dst}/${did}/package"
                run_priv cp -f -- "$dimg" "${base_dst}/${did}/package/dlc.img"
                run_priv chown 0:0 "${base_dst}/${did}/package/dlc.img"
                run_priv chmod 0644 "${base_dst}/${did}/package/dlc.img"
            done
        done
    fi

    # Install donor camera stack ONLY if ldd verifies 0 missing shared library dependencies
    if [ -f "${DONOR_CACHE}/camera/usr/lib64/libcros_camera.so" ]; then
        missing_deps=$(LD_LIBRARY_PATH="${DONOR_CACHE}/camera/usr/lib64:${ROOT}/usr/lib64:${ROOT}/lib64:/usr/share/cros-camera/libfs" \
            ldd "${DONOR_CACHE}/camera/usr/lib64/libcros_camera.so" 2>&1 | grep 'not found' || true)
        if [ -z "$missing_deps" ]; then
            for rel_bin in \
                usr/bin/cros_camera_service \
                usr/lib64/libcros_camera.so \
                usr/lib64/libcros_camera_device_config.so \
                usr/lib64/libcros_camera_android_deps.so
            do
                src_b="${DONOR_CACHE}/camera/${rel_bin}"
                dst_b="${ROOT}/${rel_bin}"
                [ -f "$src_b" ] || continue
                tmp_b="${dst_b}.cbplus.tmp.$$"
                run_priv cp -f -- "$src_b" "$tmp_b"
                run_priv chown 0:0 "$tmp_b"
                run_priv chmod 0755 "$tmp_b"
                run_priv mv -f -- "$tmp_b" "$dst_b"
                restore_selinux "$dst_b" "${ROOT}/lib64/libc.so.6" "u:object_r:cros_system_file:s0"
            done
            for extra_b in "${DONOR_CACHE}/camera/usr/lib64/libcros_"*.so*; do
                [ -f "$extra_b" ] || continue
                eb=$(basename -- "$extra_b")
                dst_eb="${ROOT}/usr/lib64/${eb}"
                [ -f "$dst_eb" ] && continue
                run_priv cp -f -- "$extra_b" "$dst_eb"
                run_priv chown 0:0 "$dst_eb"
                run_priv chmod 0755 "$dst_eb"
                restore_selinux "$dst_eb" "${ROOT}/lib64/libc.so.6" "u:object_r:cros_system_file:s0"
            done
        else
            printf 'WARN: Skipping donor libcros_camera.so import due to ABI mismatch:\n%s\n' "$missing_deps" >&2
        fi
    fi
}

# Patch libsegmentation.so GetFeatureLevel / GetMaxFeatureLevel / GetScopeLevel -> 1 (6a 01 58 c3)
patch_libsegmentation_cbplus() {
    seg="${ROOT}/usr/lib64/libsegmentation.so"
    [ -f "$seg" ] && [ ! -L "$seg" ] || return 0

    plan=$(od -v -An -tu1 -w16 "$seg" | awk '
        { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
        function u16(o) { return b[o] + b[o+1]*256 }
        function u32(o) { return b[o] + b[o+1]*256 + b[o+2]*65536 + b[o+3]*16777216 }
        function u64(o) { return u32(o) + u32(o+4)*4294967296 }
        END {
            if (n < 64 || b[0]!=127 || b[1]!=69 || b[2]!=76 || b[3]!=70 || b[4]!=2) exit 1
            e_phoff=u64(32); e_shoff=u64(40); e_phentsize=u16(54); e_phnum=u16(56); e_shentsize=u16(58); e_shnum=u16(60)
            np=0
            for (i=0; i<e_phnum; i++) {
                o=e_phoff + i*e_phentsize
                if (u32(o)==1) { po[np]=u64(o+8); pv[np]=u64(o+16); pf[np]=u64(o+32); np++ }
            }
            for (i=0; i<e_shnum; i++) {
                o=e_shoff + i*e_shentsize
                st[i]=u32(o+4); so[i]=u64(o+24); ss[i]=u64(o+32); sl[i]=u32(o+40); se[i]=u64(o+56)
            }
            for (i=0; i<e_shnum; i++) {
                if ((st[i]==2 || st[i]==11) && se[i]>=24) {
                    str_off=so[sl[i]]; cnt=int(ss[i]/se[i])
                    for (j=0; j<cnt; j++) {
                        ym=so[i]+j*se[i]; st_name=u32(ym); st_shndx=u16(ym+6); st_val=u64(ym+8); st_sz=u64(ym+16)
                        if (st_shndx==0 || st_val==0 || (st_sz>0 && st_sz<4)) continue
                        nm=""; k=str_off+st_name
                        while (k<n && b[k]!=0) { nm=nm sprintf("%c", b[k]); k++ }
                        if (nm ~ /(GetFeatureLevelEv|GetMaxFeatureLevelEv|GetScopeLevelEv)/) {
                            for (p=0; p<np; p++) {
                                if (st_val>=pv[p] && st_val<pv[p]+pf[p]) {
                                    foff=po[p]+(st_val-pv[p])
                                    if (b[foff]!=106 || b[foff+1]!=1 || b[foff+2]!=88 || b[foff+3]!=195) printf "PATCH %.0f\n", foff
                                    else printf "OK %.0f\n", foff
                                    break
                                }
                            }
                        }
                    }
                }
            }
        }
    ') || return 0

    if printf '%s\n' "$plan" | grep -q '^PATCH '; then
        WORK_DIR=${WORK_DIR:-$(mktemp -d /tmp/cbplus-seg.XXXXXX)}
        chmod 0700 "$WORK_DIR"
        tmp_seg="${WORK_DIR}/libsegmentation.so"
        cp -f -- "$seg" "$tmp_seg"
        printf '%s\n' "$plan" | while read -r op off; do
            [ "$op" = "PATCH" ] || continue
            printf '\152\001\130\303' | dd of="$tmp_seg" bs=1 seek="$off" count=4 conv=notrunc status=none
        done
        chmod 0755 "$tmp_seg"
        dst_tmp="${ROOT}/usr/lib64/.libsegmentation.so.cbplus.$$"
        run_priv cp -f -- "$tmp_seg" "$dst_tmp"
        run_priv chown 0:0 "$dst_tmp"
        run_priv chmod 0755 "$dst_tmp"
        run_priv mv -f -- "$dst_tmp" "$seg"
        restore_selinux "$seg" "${ROOT}/lib64/libc.so.6" "u:object_r:cros_system_file:s0"
    fi
}

# Provision /etc/camera/feature_profile.json for device model "brunch" / "volteer" (dict schema)
configure_camera_feature_profile() {
    [ -d /tmp ] || run_priv mkdir -p -- /tmp
    cam_dir="${ROOT}/etc/camera"
    [ -d "$cam_dir" ] || run_priv mkdir -p -- "$cam_dir"
    fp_dst="${cam_dir}/feature_profile.json"
    [ -L "$fp_dst" ] && { printf 'ERROR: Refusing symlink %s\n' "$fp_dst" >&2; exit 1; }

    WORK_DIR=${WORK_DIR:-$(mktemp -d /tmp/cbplus-cam.XXXXXX)}
    chmod 0700 "$WORK_DIR"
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
        "type": "framing",
        "config_file_path": "/etc/camera/framing_config.json"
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
        "type": "framing",
        "config_file_path": "/etc/camera/framing_config.json"
      },
      {
        "type": "effects",
        "config_file_path": "/etc/camera/effects_config.json"
      }
    ]
  }
}
FPEOF
    chmod 0644 "$fp_tmp"
    run_priv cp -f -- "$fp_tmp" "${cam_dir}/.feature_profile.json.tmp.$$"
    run_priv chown 0:0 "${cam_dir}/.feature_profile.json.tmp.$$"
    run_priv chmod 0644 "${cam_dir}/.feature_profile.json.tmp.$$"
    run_priv mv -f -- "${cam_dir}/.feature_profile.json.tmp.$$" "$fp_dst"
    restore_selinux "$fp_dst" "${ROOT}/etc/hosts" "u:object_r:cros_system_file:s0"

    for sub_cfg in face_detection_config.json framing_config.json effects_config.json; do
        sc_dst="${cam_dir}/${sub_cfg}"
        if [ ! -f "$sc_dst" ] && [ ! -L "$sc_dst" ]; then
            sc_tmp="${WORK_DIR}/${sub_cfg}"
            printf '{}\n' > "$sc_tmp"
            chmod 0644 "$sc_tmp"
            run_priv cp -f -- "$sc_tmp" "$sc_dst"
            run_priv chown 0:0 "$sc_dst"
            run_priv chmod 0644 "$sc_dst"
            restore_selinux "$sc_dst" "${ROOT}/etc/hosts" "u:object_r:cros_system_file:s0"
        fi
    done
}

# Fix ARCVM /media tmpfs directories, SELinux labels on virgl_render_server & system.raw.img, and AI policies
configure_arcvm_and_media_fixes() {
    [ -d /tmp ] || run_priv mkdir -p -- /tmp
    WORK_DIR=${WORK_DIR:-$(mktemp -d /tmp/cbplus-arc.XXXXXX)}
    chmod 0700 "$WORK_DIR"

    # 1. Ensure /media/{removable,archive,fuse} exist via tmpfiles.d (fixes arcvm-media-sharing-services & cros-disks)
    tmpf_dir="${ROOT}/usr/lib/tmpfiles.d"
    run_priv mkdir -p -- "$tmpf_dir"
    media_tmpf="${tmpf_dir}/99-cros-media-dirs.conf"
    [ -L "$media_tmpf" ] && { printf 'ERROR: Refusing symlink %s\n' "$media_tmpf" >&2; exit 1; }
    media_stage="${WORK_DIR}/99-cros-media-dirs.conf"
    cat > "$media_stage" <<'MEDIAEOF'
d /media/removable 0755 root root -
d /media/archive 0755 cros-disks cros-disks -
d /media/fuse 0755 root root -
MEDIAEOF
    chmod 0644 "$media_stage"
    run_priv cp -f -- "$media_stage" "${tmpf_dir}/.99-cros-media-dirs.conf.$$"
    run_priv chown 0:0 "${tmpf_dir}/.99-cros-media-dirs.conf.$$"
    run_priv chmod 0644 "${tmpf_dir}/.99-cros-media-dirs.conf.$$"
    run_priv mv -f -- "${tmpf_dir}/.99-cros-media-dirs.conf.$$" "$media_tmpf"
    restore_selinux "$media_tmpf" "${ROOT}/usr/lib/tmpfiles.d/chromeos.conf" "u:object_r:cros_conf_file:s0"

    if [ "$LIVE" -eq 1 ] && [ -d /media ] && [ ! -L /media ]; then
        run_priv mkdir -p -- /media/removable /media/archive /media/fuse
        run_priv chown 0:0 /media/removable /media/fuse
        run_priv chmod 0755 /media/removable /media/archive /media/fuse
        if id cros-disks >/dev/null 2>&1; then
            run_priv chown cros-disks:cros-disks /media/archive
        else
            run_priv chown 0:0 /media/archive
        fi
    fi

    # 2. Restore SELinux contexts on ARCVM binaries/images that lost labels during rootfs rebuild
    for arc_obj in \
        "${ROOT}/usr/libexec/virgl_render_server" \
        "${ROOT}/opt/google/vms/android/system.raw.img"
    do
        if [ -f "$arc_obj" ] && [ ! -L "$arc_obj" ]; then
            restore_selinux "$arc_obj" "${ROOT}/opt/google/vms/android/vendor.raw.img" "u:object_r:cros_system_file:s0"
        fi
    done

    # 3. Install recommended ChromeOS AI policy for Orca ("Help me write"), Help me read, Live Translate, and VC/Wallpaper GenAI
    pol_dir="${ROOT}/etc/opt/chrome/policies/recommended"
    run_priv mkdir -p -- "$pol_dir"
    pol_dst="${pol_dir}/cbplus_ai_features.json"
    [ -L "$pol_dst" ] && { printf 'ERROR: Refusing symlink %s\n' "$pol_dst" >&2; exit 1; }
    pol_stage="${WORK_DIR}/cbplus_ai_features.json"
    cat > "$pol_stage" <<'POLEOF'
{
  "OrcaEnabled": true,
  "HelpMeWriteSettings": 0,
  "HelpMeReadSettings": 0,
  "LiveTranslateEnabled": true,
  "GenAIVcBackgroundSettings": 0,
  "GenAIWallpaperSettings": 0,
  "GenAILocalFoundationalModelSettings": 0
}
POLEOF
    chmod 0644 "$pol_stage"
    run_priv cp -f -- "$pol_stage" "${pol_dir}/.cbplus_ai_features.json.$$"
    run_priv chown 0:0 "${pol_dir}/.cbplus_ai_features.json.$$"
    run_priv chmod 0644 "${pol_dir}/.cbplus_ai_features.json.$$"
    run_priv mv -f -- "${pol_dir}/.cbplus_ai_features.json.$$" "$pol_dst"
    restore_selinux "$pol_dst" "${ROOT}/etc/hosts" "u:object_r:cros_conf_file:s0"
}

# Configure /etc/chrome_dev.conf with full Chromebook Plus, Recorder (Conch), TimeOfDay, Help Me Write (Orca/Mahi), LiveTranslate & ARCVM KeyMint bypass flags
configure_chrome_dev_cbplus() {
    [ -d /tmp ] || run_priv mkdir -p -- /tmp
    conf="${ROOT}/etc/chrome_dev.conf"
    if [ -L "$conf" ]; then
        printf 'ERROR: Refusing symlink %s\n' "$conf" >&2
        exit 1
    fi

    WORK_DIR=${WORK_DIR:-$(mktemp -d /tmp/cbplus-conf.XXXXXX)}
    chmod 0700 "$WORK_DIR"
    tmp_conf="${WORK_DIR}/chrome_dev.conf"

    if [ -f "$conf" ]; then
        awk '
            /^# --- PATCH01_CBPLUS_START ---$/ { skip = 1; next }
            /^# --- PATCH01_CBPLUS_END ---$/ { skip = 0; next }
            # Strip invalid quotes around overlay strategies that break overlay_strategy.cc
            /^--enable-hardware-overlays="/ {
                gsub(/"/, "", $0)
                print
                next
            }
            !skip { print }
        ' "$conf" > "$tmp_conf"
    else
        : > "$tmp_conf"
    fi

    cat >> "$tmp_conf" <<'CBPLUS_FLAGS'
# --- PATCH01_CBPLUS_START ---
--feature-management-level=1
--feature-management-max-level=1
--feature-management-scope=1
--mahi-restrictions-override
--arc-block-keymint
--enable-features=CameraEffectsSupportedByHardware,FeatureManagementVideoConference,ICASupportedByHardware,OnDeviceSpeechRecognition,Conch,ConchGenAi,ConchExpandTranscriptionLanguage,ConchLargeModel,FeatureManagementConchGenAi,FeatureManagementCrosSodaConchLanguages,TimeOfDayWallpaper,TimeOfDayScreenSaver,FeatureManagementTimeOfDayWallpaper,FeatureManagementTimeOfDayScreenSaver,SeaPen,FeatureManagementSeaPen,Orca,OrcaUseProdServer,OrcaOnWorkspace,OrcaAndHmr,OrcaInternationalizeElaborate,OrcaInternationalizeEmojify,OrcaInternationalizeFormalize,OrcaInternationalizeProofread,OrcaInternationalizeRephrase,OrcaInternationalizeShorten,Mahi,MahiUseProdServer,FeatureManagementOrca,FeatureManagementMahi,Lobster,FeatureManagementLobster,FeatureManagement16Desks,FeatureManagementDriveFsBulkPinning,FeatureManagementGameDashboardRecordGame,WebMachineLearningNeuralNetwork,LiveTranslate,FeatureManagementLiveTranslateCrOS
--disable-features=FeatureManagementDisableChromeCompose,OrcaUseAccountCapabilities
# --- PATCH01_CBPLUS_END ---
CBPLUS_FLAGS

    chmod 0644 "$tmp_conf"
    dst_tmp="${ROOT}/etc/.chrome_dev.conf.patch01.$$"
    run_priv cp -f -- "$tmp_conf" "$dst_tmp"
    run_priv chown 0:0 "$dst_tmp"
    run_priv chmod 0644 "$dst_tmp"
    run_priv mv -f -- "$dst_tmp" "$conf"
    restore_selinux "$conf" "${ROOT}/etc/hosts" "u:object_r:cros_system_file:s0"

    # Ensure wallpaper assets have clean 0644 permissions
    if [ -d "${ROOT}/usr/share/chromeos-assets/wallpaper" ]; then
        for wp in "${ROOT}/usr/share/chromeos-assets/wallpaper/"*.jpg "${ROOT}/usr/share/chromeos-assets/wallpaper/"*.png; do
            [ -f "$wp" ] && [ ! -L "$wp" ] || continue
            run_priv chown 0:0 "$wp"
            run_priv chmod 0644 "$wp"
        done
    fi
}

provision_live_soda_dlcs() {
    [ "$LIVE" -eq 1 ] || return 0
    [ -S /run/dbus/system_bus_socket ] || return 0
    command -v dlcservice_util >/dev/null 2>&1 || return 0

    all_meta=$(dlc_metadata_util --list 2>/dev/null || printf '')
    for dlc_id in \
        libsoda \
        libsoda-model-en-us-cnch24d3 \
        libsoda-model-en-us-df24d2 \
        cros-camera-blur-detector-dlc \
        ml-core-dlc \
        timeofday-dlc
    do
        case "$all_meta" in
            *"\"${dlc_id}\""*)
                dlcservice_util --install --id="$dlc_id" >/dev/null 2>&1 || true
                ;;
        esac
    done
}

run_live_tests() {
    printf '=== [01-cbplus-features] Non-Disruptive Live Verification ===\n'
    err=0

    # 1. Verify /etc/chrome_dev.conf syntax (no shell quotes, no spaces inside flags, valid UTF-8/ASCII)
    conf="${ROOT}/etc/chrome_dev.conf"
    if [ ! -f "$conf" ]; then
        printf '[FAIL] %s missing\n' "$conf" >&2
        err=1
    else
        bad_lines=$(awk '
            /^[[:space:]]*(#|$)/ { next }
            !/^--[A-Za-z0-9_.-]+(=[^[:space:]"]+)?$/ { print NR ":" $0 }
        ' "$conf")
        if [ -n "$bad_lines" ]; then
            printf '[FAIL] Malformed chrome_dev.conf lines:\n%s\n' "$bad_lines" >&2
            err=1
        else
            printf '[PASS] %s syntax check passed (0 malformed/quoted flags)\n' "$conf"
        fi
    fi

    # 2. Verify required Chromebook Plus feature flags are present
    for req_flag in \
        "CameraEffectsSupportedByHardware" \
        "FeatureManagementConchGenAi" \
        "TimeOfDayWallpaper" \
        "FeatureManagementOrca" \
        "OrcaUseAccountCapabilities" \
        "FeatureManagementLiveTranslateCrOS" \
        "--arc-block-keymint" \
        "--mahi-restrictions-override"
    do
        if grep -qF -- "$req_flag" "$conf"; then
            printf '[PASS] Flag verified in chrome_dev.conf: %s\n' "$req_flag"
        else
            printf '[FAIL] Missing flag in chrome_dev.conf: %s\n' "$req_flag" >&2
            err=1
        fi
    done

    # 2b. Verify AI policy, camera dict schema, and ARCVM /media tmpfiles config
    for req_cfg in \
        "${ROOT}/etc/opt/chrome/policies/recommended/cbplus_ai_features.json" \
        "${ROOT}/usr/lib/tmpfiles.d/99-cros-media-dirs.conf"
    do
        if [ -f "$req_cfg" ] && [ "$(stat -c '%u:%g:%a' "$req_cfg")" = "0:0:644" ]; then
            printf '[PASS] Verified %s (root:root 0644)\n' "$req_cfg"
        else
            printf '[FAIL] Missing or bad permissions on %s\n' "$req_cfg" >&2
            err=1
        fi
    done

    if grep -qF '"feature_set"' "${ROOT}/etc/camera/feature_profile.json" 2>/dev/null; then
        printf '[PASS] Verified dict schema in %s/etc/camera/feature_profile.json\n' "$ROOT"
    else
        printf '[FAIL] %s/etc/camera/feature_profile.json missing feature_set dict schema\n' "$ROOT" >&2
        err=1
    fi

    if [ "$LIVE" -eq 1 ]; then
        for mdir in /media/removable /media/archive /media/fuse; do
            if [ -d "$mdir" ]; then
                printf '[PASS] Verified live directory %s\n' "$mdir"
            else
                printf '[FAIL] Missing live directory %s\n' "$mdir" >&2
                err=1
            fi
        done
    fi

    # 3. Verify ldd shared library resolution across camera & segmentation .so files
    for so_target in \
        "${ROOT}/usr/lib64/libsegmentation.so" \
        "${ROOT}/usr/lib64/libcros_camera.so" \
        "${ROOT}/usr/lib64/libcros_camera_device_config.so" \
        "${ROOT}/usr/share/cros-camera/libfs/libfacessd_cros.so" \
        "${ROOT}/usr/share/cros-camera/libfs/libdocumentscanner.so"
    do
        [ -f "$so_target" ] || continue
        unres=$(ldd "$so_target" 2>&1 | grep 'not found' || true)
        if [ -n "$unres" ]; then
            printf '[FAIL] Unresolved shared libraries in %s:\n%s\n' "$so_target" "$unres" >&2
            err=1
        else
            printf '[PASS] ldd verified 0 missing libraries: %s\n' "$so_target"
        fi
    done

    # 4. Verify DLC metadata ownership (0:0) and permissions (0644)
    bad_dlc_perms=$(find "${ROOT}/opt/google/dlc" -maxdepth 1 -type f -name "_metadata_*" \( ! -user 0 -o ! -perm 0644 \) 2>/dev/null || true)
    if [ -n "$bad_dlc_perms" ]; then
        printf '[FAIL] Insecure DLC metadata permissions:\n%s\n' "$bad_dlc_perms" >&2
        err=1
    else
        meta_cnt=$(find "${ROOT}/opt/google/dlc" -maxdepth 1 -type f -name "_metadata_*" | wc -l | tr -d ' ')
        printf '[PASS] DLC metadata verified (%s files in /opt/google/dlc, all root:root 0644)\n' "$meta_cnt"
    fi

    return "$err"
}

if [ "$ACTION" = "inspect" ]; then
    inspect_missing_deps
    exit 0
fi

if [ "$ACTION" = "test" ]; then
    run_live_tests
    exit $?
fi

if [ -n "$DONOR_BIN" ]; then
    extract_from_donor_bin "$DONOR_BIN"
fi

install_cached_donor_assets
patch_libsegmentation_cbplus
configure_camera_feature_profile
configure_arcvm_and_media_fixes
configure_chrome_dev_cbplus
provision_live_soda_dlcs

if [ "$LIVE" -eq 1 ]; then
    run_live_tests
fi
