#!/bin/sh

[ -e /proc/self/fd/0 ] || exec </dev/null
[ -e /proc/self/fd/1 ] || exec >/dev/null
if [ ! -e /proc/self/fd/2 ]; then
    if [ -w /dev/kmsg ]; then exec 2>/dev/kmsg; else exec 2>/dev/null; fi
fi

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
# Resolve the executing patch, including when invoked by a relative path.
[ ! -L "$0" ] || exit 1
_patch_file=$(readlink -f "$0") || exit 1
case "$_patch_file" in */patches/*.sh) ;; *) echo "Invalid patch path: $0" >&2; exit 1 ;; esac
_patch_dir=${_patch_file%/*}
ROOTC=${_patch_dir%/patches}
[ -n "$ROOTC" ] && [ "$_patch_dir" = "$ROOTC/patches" ] || exit 1
for trusted in "$_patch_file" "$ROOTC" "$ROOTC/patches" "$ROOTC/patches/lib" "$ROOTC/patches/lib/common.inc"; do
    [ ! -L "$trusted" ] && case "$(stat -c '%u:%g:%a' "$trusted")" in 0:0:755|0:0:700|0:0:644) true ;; *) false ;; esac ||
        { echo "Untrusted patch path $trusted" >&2; exit 1; }
done
. "$ROOTC/patches/lib/common.inc" || exit 1

patch_include packages/rex-assets.inc || exit 1
DONOR_CACHE="${ROOTC}/packages/cbplus-donor"
SPLASH_CACHE="${ROOTC}/packages/cbplus-bootsplash"
if [ ! -d "$SPLASH_CACHE" ] && [ -d "${ROOTC}/packages/cbplus-splash" ]; then
    SPLASH_CACHE="${ROOTC}/packages/cbplus-splash"
fi

ACTION="apply"
OPTIONS=""
DONOR_BIN=""
INSTALL_LIVE_DLCS=0
FETCH_DLCS=0
EXPERIMENTAL_COMP=0
MODE_ARG="${CBX_MODE:-}"

while [ $# -gt 0 ]; do
    case "$1" in
        --test) ACTION="test" ;;
        --install-dlcs) INSTALL_LIVE_DLCS=1 ;;
        --fetch-dlcs) FETCH_DLCS=1 ;;
        --experimental-comp) EXPERIMENTAL_COMP=1 ;;
        --donor)
            shift
            [ $# -gt 0 ] && [ -n "$1" ] || { printf 'ERROR: --donor requires a path\n' >&2; exit 1; }
            DONOR_BIN="$1"
            ;;
        --donor=*) DONOR_BIN="${1#--donor=}" ;;
        all|seg_only|chrome_only|webnn_only) MODE_ARG="$1" ;;
        --*) ;;
        *) [ -z "$OPTIONS" ] && OPTIONS="$1" ;;
    esac
    shift
done

case "$MODE_ARG" in
    ""|seg_only) ;;
    all) MODE_ARG=seg_only ;;
    *) echo "Unsupported CBX mode. Chrome warning tables must remain intact." >&2; exit 1 ;;
esac

ret=0
mark_err() { ret=$((ret | $1)); }

WORK_DIR=""
STAGING_TMP=""
REMOUNTED_RO=0

cleanup() {
    if [ -n "$WORK_DIR" ] && [ -d "$WORK_DIR" ]; then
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
        WORK_DIR=$(mktemp -d /tmp/patch80-cbplus.XXXXXX)
        chmod 0700 "$WORK_DIR"
    fi
}

patch_include lib/plus-assets.inc || exit 1
apply_splash_and_policies() {
    assets="${ROOT}/usr/share/chromeos-assets"
    ref_sys="${ROOT}/lib64/libc.so.6"
    anim_root="${assets}/animated_splash_screen"
    anim_100="${anim_root}/splash_100_percent"
    anim_200="${anim_root}/splash_200_percent"
    img_100="${assets}/images_100_percent"
    img_200="${assets}/images_200_percent"

    for d in "$anim_root" "$anim_100" "$anim_200" "$img_100" "$img_200"; do
        [ ! -L "$d" ] || { printf 'ERROR: Refusing symlink asset dir %s\n' "$d" >&2; exit 1; }
        run_priv mkdir -p -m 0755 -- "$d"
        run_priv chown 0:0 -- "$d"
        run_priv chmod 0755 -- "$d"
        restore_selinux "$d" "" "u:object_r:cros_usr_dirs:s0"
    done

    use_cache=0
    if [ -d "${SPLASH_CACHE}/images_100_percent" ] && [ -d "${SPLASH_CACHE}/images_200_percent" ] && \
       [ -f "${SPLASH_CACHE}/images_100_percent/boot_splash_frame01.png" ] && [ ! -L "${SPLASH_CACHE}/images_100_percent/boot_splash_frame01.png" ] && \
       [ -f "${SPLASH_CACHE}/images_200_percent/boot_splash_frame01.png" ] && [ ! -L "${SPLASH_CACHE}/images_200_percent/boot_splash_frame01.png" ]; then
        use_cache=1
        src_100="${SPLASH_CACHE}/images_100_percent"
        src_200="${SPLASH_CACHE}/images_200_percent"
    else
        src_100="$img_100"
        src_200="$img_200"
    fi

    for p100 in "${src_100}/boot_splash_frame"*.png; do
        [ -f "$p100" ] && [ ! -L "$p100" ] || continue
        base=$(basename -- "$p100")
        for dst_dir in "$img_100" "$anim_100"; do
            dst_f="${dst_dir}/${base}"
            if [ "$p100" != "$dst_f" ]; then
                atomic_install_file "$p100" "$dst_f" 0644 "$ref_sys" "u:object_r:cros_system_file:s0"
            else
                run_priv chown 0:0 -- "$dst_f"; run_priv chmod 0644 -- "$dst_f"
                restore_selinux "$dst_f" "$ref_sys" "u:object_r:cros_system_file:s0"
            fi
        done
    done

    for p200 in "${src_200}/boot_splash_frame"*.png; do
        [ -f "$p200" ] && [ ! -L "$p200" ] || continue
        base=$(basename -- "$p200")
        for dst_dir in "$img_200" "$anim_200"; do
            dst_f="${dst_dir}/${base}"
            if [ "$p200" != "$dst_f" ]; then
                atomic_install_file "$p200" "$dst_f" 0644 "$ref_sys" "u:object_r:cros_system_file:s0"
            else
                run_priv chown 0:0 -- "$dst_f"; run_priv chmod 0644 -- "$dst_f"
                restore_selinux "$dst_f" "$ref_sys" "u:object_r:cros_system_file:s0"
            fi
        done
    done

    if [ "$use_cache" -eq 1 ]; then
        for d in "$img_100" "$anim_100"; do
            for oldf in "${d}/boot_splash_frame"*.png; do
                [ -e "$oldf" ] || [ -L "$oldf" ] || continue
                [ -f "${src_100}/$(basename -- "$oldf")" ] || run_priv rm -f -- "$oldf"
            done
        done
        for d in "$img_200" "$anim_200"; do
            for oldf in "${d}/boot_splash_frame"*.png; do
                [ -e "$oldf" ] || [ -L "$oldf" ] || continue
                [ -f "${src_200}/$(basename -- "$oldf")" ] || run_priv rm -f -- "$oldf"
            done
        done
    fi

    if [ -f "${SPLASH_CACHE}/splash_background" ] && [ ! -L "${SPLASH_CACHE}/splash_background" ]; then
        atomic_install_file "${SPLASH_CACHE}/splash_background" "${assets}/splash_background" 0644 "$ref_sys" "u:object_r:cros_system_file:s0"
    elif [ -f "${assets}/splash_background" ] && [ ! -L "${assets}/splash_background" ]; then
        run_priv chown 0:0 -- "${assets}/splash_background"
        run_priv chmod 0644 -- "${assets}/splash_background"
        restore_selinux "${assets}/splash_background" "$ref_sys" "u:object_r:cros_system_file:s0"
    fi

    for anim_file in splash_animation.json booting_animation.json oobe_wallpaper.jpg; do
        if [ -f "${SPLASH_CACHE}/${anim_file}" ] && [ ! -L "${SPLASH_CACHE}/${anim_file}" ]; then
            atomic_install_file "${SPLASH_CACHE}/${anim_file}" "${anim_root}/${anim_file}" 0644 "$ref_sys" "u:object_r:cros_system_file:s0"
        fi
    done

    if [ -d "${assets}/wallpaper" ]; then
        for wp in "${assets}/wallpaper/"*.jpg "${assets}/wallpaper/"*.png; do
            [ -f "$wp" ] && [ ! -L "$wp" ] || continue
            run_priv chown 0:0 -- "$wp"
            run_priv chmod 0644 -- "$wp"
        done
    fi

    ensure_workdir
    pol_dir="${ROOT}/etc/opt/chrome/policies/recommended"
    ensure_dir_ctx "$pol_dir" "u:object_r:cros_conf_file:s0"

    pol_ai="${WORK_DIR}/cbplus_ai_features.json"
    cat > "$pol_ai" <<'POLEOF'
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
    atomic_install_file "$pol_ai" "${pol_dir}/cbplus_ai_features.json" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

    pol_act="${WORK_DIR}/cbplus_ai_smart_actions.json"
    cat > "$pol_act" <<'ACTEOF'
{
  "GenAiChromeOsSmartActionsSettings": 0
}
ACTEOF
    atomic_install_file "$pol_act" "${pol_dir}/cbplus_ai_smart_actions.json" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
}

patch_include lib/studio-mic.inc || exit 1
configure_base_chrome_dev() {
    ensure_workdir
    acpi_power_button=0
    acpi_power_button_sleep=0
    force_tablet_mode=0
    if has_opt "acpi_power_button"; then acpi_power_button=1; fi
    if has_opt "acpi_power_button_sleep"; then acpi_power_button_sleep=1; fi
    if has_opt "force_tablet_mode"; then force_tablet_mode=1; fi

    lnl_mesa=0
    for dev in "${SYSFS_ROOT}/bus/pci/devices/"*; do
        [ -r "${dev}/vendor" ] && [ -r "${dev}/device" ] || continue
        IFS= read -r vendor < "${dev}/vendor" 2>/dev/null || vendor=""
        [ "$vendor" = "0x8086" ] || continue
        if [ -r "${dev}/class" ]; then
            IFS= read -r pclass < "${dev}/class" 2>/dev/null || pclass=""
            case "$pclass" in 0x03*) ;; *) continue ;; esac
        fi
        IFS= read -r device < "${dev}/device" 2>/dev/null || device=""
        case "$device" in
            0x6420|0x64a0|0x64b0|0x6480|0x7dd1|0x7d51|0x7d41|0x7d67) lnl_mesa=1 ;;
        esac
    done
    has_opt "lnl_mesa" && lnl_mesa=1
    has_opt "no_lnl_mesa" && lnl_mesa=0

    legacy_power_button=0
    board_name=$(cat "${SYSFS_ROOT}/class/dmi/id/board_name" 2>/dev/null || true)
    if [ "$acpi_power_button" -eq 1 ] || [ "$acpi_power_button_sleep" -eq 1 ] ||
       { [ "$board_name" = X1607CA ] && [ "$force_tablet_mode" -eq 0 ]; }; then
        legacy_power_button=1
    fi
    if [ "$legacy_power_button" -eq 1 ]; then
        PM_BASE="${ROOT}/usr/share/power_manager"
        PM_DIR="${PM_BASE}/board_specific"
        if [ ! -L "$PM_BASE" ] && [ ! -L "$PM_DIR" ]; then
            tmp_lpb="${WORK_DIR}/legacy_power_button"
            printf '1\n' > "$tmp_lpb"
            atomic_install_file "$tmp_lpb" "${PM_DIR}/legacy_power_button" 0644 "$PM_DIR" "u:object_r:cros_usr_dirs:s0"
        fi
    fi

    CHROME_DEV="${ROOT}/etc/chrome_dev.conf"
    if [ -L "$CHROME_DEV" ]; then
        printf 'ERROR: Refusing symlink %s\n' "$CHROME_DEV" >&2
        mark_err 8
        return 1
    fi

    custom_lines=""
    if [ -f "$CHROME_DEV" ]; then
        custom_lines=$(awk '
            /^# --- (PATCH[0-9][0-9]_[A-Z0-9_]+|MESA_LNL|CBX_PATCH|BRUNCH_CONSOLIDATED)_(START|END) ---$/ {
                skip = ($0 ~ /_START ---$/) ? 1 : 0
                next
            }
            skip { next }
            /^[[:space:]]*(#|$)/ { next }
            /^--ash-debug-shortcuts$/ { next }
            /^--gpu-sandbox-failures-fatal=no$/ { next }
            /^--enable-hardware-overlays=/ { next }
            /^--aura-legacy-power-button$/ { next }
            /^--force-tablet-power-button$/ { next }
            /^--arc-block-keymint$/ { next }
            /^--feature-management-(level|max-level|scope)=/ { next }
            /^--mahi-restrictions-override$/ { next }
            /^--ignore-gpu-blocklist$/ { next }
            /^--enable-gpu-rasterization$/ { next }
            /^--enable-zero-copy$/ { next }
            /^--enable-native-gpu-memory-buffers$/ { next }
            /^--use-vulkan=/ { next }
            /^--gr-context-type=/ { next }
            /^--disable-vulkan-surface$/ { next }
            /^--enable-skia-graphite$/ { next }
            /^--use-angle=gl$/ { next }
            /^--use-cmd-decoder=passthrough$/ { next }
            /^--disable-gpu-sandbox$/ { next }
            /^--enable-features=/ { next }
            /^--disable-features=/ { next }
            { print }
        ' "$CHROME_DEV")
    fi

    tmp_conf="${WORK_DIR}/chrome_dev.conf"
    {
        printf '# --- BRUNCH_CONSOLIDATED_START ---\n'
        printf '%s\n' '--ash-debug-shortcuts'
        if [ "$legacy_power_button" -eq 1 ]; then
            printf '%s\n' '--aura-legacy-power-button'
        fi
        if ! is_asus_x1607ca 2>/dev/null; then
            printf '%s\n' '--gpu-sandbox-failures-fatal=no'
            if has_opt "disable_gpu_sandbox"; then
                printf '%s\n' '--disable-gpu-sandbox'
            fi
        fi
        if [ "$lnl_mesa" -eq 1 ] && [ "$EXPERIMENTAL_COMP" -eq 0 ]; then
            printf '%s\n' '--enable-features=Vulkan,DefaultANGLEVulkan,VulkanFromANGLE'
        else
            printf '%s\n' '--enable-hardware-overlays=single-fullscreen,single-on-top'
            printf '%s\n' '--enable-gpu-rasterization' '--enable-zero-copy'
            printf '%s\n' '--enable-native-gpu-memory-buffers'
            printf '%s\n' '--gr-context-type=gl' '--disable-vulkan-surface'
            if [ "$lnl_mesa" -eq 1 ]; then
                printf '%s\n' '--use-angle=gl' '--use-cmd-decoder=passthrough'
            fi
            printf '%s\n' '--disable-features=VulkanFromANGLE,DefaultANGLEVulkan,RawDraw,SkiaGraphite,TreesInViz'
        fi
        printf '# --- BRUNCH_CONSOLIDATED_END ---\n'
        if [ -n "$custom_lines" ]; then
            printf '%s\n' "$custom_lines"
        fi
    } > "$tmp_conf"

    REF_INIT="${ROOT}/etc/init/cras.conf"
    [ -f "$REF_INIT" ] || REF_INIT="${ROOT}/etc/init/ui.conf"
    [ -f "$REF_INIT" ] || REF_INIT=""
    atomic_install_file "$tmp_conf" "$CHROME_DEV" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0"
}

configure_chrome_dev_and_ui() {
    ensure_workdir
    acpi_power_button=0
    acpi_power_button_sleep=0
    force_tablet_mode=0
    if has_opt "acpi_power_button"; then acpi_power_button=1; fi
    if has_opt "acpi_power_button_sleep"; then acpi_power_button_sleep=1; fi
    if has_opt "force_tablet_mode"; then force_tablet_mode=1; fi

    lnl_mesa=0
    for dev in "${SYSFS_ROOT}/bus/pci/devices/"*; do
        [ -r "${dev}/vendor" ] && [ -r "${dev}/device" ] || continue
        IFS= read -r vendor < "${dev}/vendor" 2>/dev/null || vendor=""
        [ "$vendor" = "0x8086" ] || continue
        if [ -r "${dev}/class" ]; then
            IFS= read -r pclass < "${dev}/class" 2>/dev/null || pclass=""
            case "$pclass" in 0x03*) ;; *) continue ;; esac
        fi
        IFS= read -r device < "${dev}/device" 2>/dev/null || device=""
        case "$device" in
            0x6420|0x64a0|0x64b0|0x6480|0x7dd1|0x7d51|0x7d41|0x7d67) lnl_mesa=1 ;;
        esac
    done
    has_opt "lnl_mesa" && lnl_mesa=1
    has_opt "no_lnl_mesa" && lnl_mesa=0

    legacy_power_button=0
    board_name=$(cat "${SYSFS_ROOT}/class/dmi/id/board_name" 2>/dev/null || true)
    if [ "$acpi_power_button" -eq 1 ] || [ "$acpi_power_button_sleep" -eq 1 ] ||
       { [ "$board_name" = X1607CA ] && [ "$force_tablet_mode" -eq 0 ]; }; then
        legacy_power_button=1
    fi
    if [ "$legacy_power_button" -eq 1 ]; then
        PM_BASE="${ROOT}/usr/share/power_manager"
        PM_DIR="${PM_BASE}/board_specific"
        if [ ! -L "$PM_BASE" ] && [ ! -L "$PM_DIR" ]; then
            tmp_lpb="${WORK_DIR}/legacy_power_button"
            printf '1\n' > "$tmp_lpb"
            atomic_install_file "$tmp_lpb" "${PM_DIR}/legacy_power_button" 0644 "$PM_DIR" "u:object_r:cros_usr_dirs:s0"
        fi
    fi

    CHROME_DEV="${ROOT}/etc/chrome_dev.conf"
    if [ -L "$CHROME_DEV" ]; then
        printf 'ERROR: Refusing symlink %s\n' "$CHROME_DEV" >&2
        mark_err 8
        return 1
    fi

    custom_lines=""
    if [ -f "$CHROME_DEV" ]; then
        custom_lines=$(awk '
            /^# --- (PATCH[0-9][0-9]_[A-Z0-9_]+|MESA_LNL|CBX_PATCH|BRUNCH_CONSOLIDATED)_(START|END) ---$/ {
                skip = ($0 ~ /_START ---$/) ? 1 : 0
                next
            }
            skip { next }
            /^[[:space:]]*(#|$)/ { next }
            /^--ash-debug-shortcuts$/ { next }
            /^--gpu-sandbox-failures-fatal=no$/ { next }
            /^--enable-hardware-overlays=/ { next }
            /^--aura-legacy-power-button$/ { next }
            /^--force-tablet-power-button$/ { next }
            /^--arc-block-keymint$/ { next }
            /^--feature-management-(level|max-level|scope)=/ { next }
            /^--mahi-restrictions-override$/ { next }
            /^--ignore-gpu-blocklist$/ { next }
            /^--enable-gpu-rasterization$/ { next }
            /^--enable-zero-copy$/ { next }
            /^--enable-native-gpu-memory-buffers$/ { next }
            /^--use-vulkan=/ { next }
            /^--gr-context-type=/ { next }
            /^--disable-vulkan-surface$/ { next }
            /^--enable-skia-graphite$/ { next }
            /^--use-angle=gl$/ { next }
            /^--use-cmd-decoder=passthrough$/ { next }
            /^--disable-gpu-sandbox$/ { next }
            /^--enable-features=/ { next }
            /^--disable-features=/ { next }
            { print }
        ' "$CHROME_DEV")
    fi

    tmp_conf="${WORK_DIR}/chrome_dev.conf"
    {
        printf '# --- BRUNCH_CONSOLIDATED_START ---\n'
        printf '%s\n' '--ash-debug-shortcuts'
        if [ "$legacy_power_button" -eq 1 ]; then
            printf '%s\n' '--aura-legacy-power-button'
        fi
        printf '%s\n' '--feature-management-level=1'
        printf '%s\n' '--feature-management-max-level=1'
        printf '%s\n' '--feature-management-scope=1'
        printf '%s\n' '--mahi-restrictions-override'
        gpu_features=Vulkan,CanvasOopRasterization
        disabled_features=FeatureManagementDisableChromeCompose,OrcaUseAccountCapabilities
        if [ "$lnl_mesa" -eq 1 ] && [ "$EXPERIMENTAL_COMP" -eq 0 ]; then
            gpu_features=Vulkan,DefaultANGLEVulkan,VulkanFromANGLE
        else
            disabled_features="$disabled_features,VulkanFromANGLE,DefaultANGLEVulkan"
            if [ "$EXPERIMENTAL_COMP" -eq 0 ]; then
                disabled_features="$disabled_features,RawDraw,SkiaGraphite,TreesInViz"
            fi
            printf '%s\n' '--enable-hardware-overlays=single-fullscreen,single-on-top'
            printf '%s\n' '--enable-gpu-rasterization' '--enable-zero-copy'
            printf '%s\n' '--enable-native-gpu-memory-buffers' '--use-vulkan=native'
            if [ "$EXPERIMENTAL_COMP" -eq 1 ]; then
                printf '%s\n' '--enable-skia-graphite'
            else
                printf '%s\n' '--gr-context-type=gl' '--disable-vulkan-surface'
            fi
            if [ "$lnl_mesa" -eq 1 ]; then
                printf '%s\n' '--use-angle=gl' '--use-cmd-decoder=passthrough'
            fi
        fi
        extra_features=""
        if [ "$EXPERIMENTAL_COMP" -eq 1 ]; then
            extra_features=",EnableDrDc,RawDraw,SkiaGraphite,TreesInViz"
        fi
        printf -- '--enable-features=%s\n' "CameraEffectsSupportedByHardware,FeatureManagementVideoConference,VcBackgroundReplace,ICASupportedByHardware,OnDeviceSpeechRecognition,Conch,ConchGenAi,ConchExpandTranscriptionLanguage,ConchLargeModel,FeatureManagementConchGenAi,FeatureManagementCrosSodaConchLanguages,TimeOfDayWallpaper,TimeOfDayScreenSaver,FeatureManagementTimeOfDayWallpaper,FeatureManagementTimeOfDayScreenSaver,SeaPen,FeatureManagementSeaPen,Orca,OrcaUseProdServer,OrcaOnWorkspace,OrcaAndHmr,OrcaInternationalizeElaborate,OrcaInternationalizeEmojify,OrcaInternationalizeFormalize,OrcaInternationalizeProofread,OrcaInternationalizeRephrase,OrcaInternationalizeShorten,Mahi,MahiUseProdServer,FeatureManagementOrca,FeatureManagementMahi,Lobster,FeatureManagementLobster,FeatureManagement16Desks,FeatureManagementDriveFsBulkPinning,FeatureManagementGameDashboardRecordGame,LiveTranslate,FeatureManagementLiveTranslateCrOS,${gpu_features},FeatureManagementShowoff,FeatureManagementGrowthFramework,CrOSLateBootAudioAPNoiseCancellation,CrOSLateBootAudioStyleTransfer,VcDlcUi,FeatureManagementScanner,Scanner,SeaPenTextInput,SeaPenTextInputTranslation,SeaPenWallpaperCustomization,FeatureManagementBorealis${extra_features}"
        printf -- '--disable-features=%s\n' "$disabled_features"
        printf '# --- BRUNCH_CONSOLIDATED_END ---\n'
        if [ -n "$custom_lines" ]; then
            printf '%s\n' "$custom_lines"
        fi
    } > "$tmp_conf"

    REF_INIT="${ROOT}/etc/init/cras.conf"
    [ -f "$REF_INIT" ] || REF_INIT="${ROOT}/etc/init/ui.conf"
    [ -f "$REF_INIT" ] || REF_INIT=""
    atomic_install_file "$tmp_conf" "$CHROME_DEV" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0"

}

provision_live_soda_dlcs() {
    [ "$LIVE" -eq 1 ] || return 0
    [ -S /run/dbus/system_bus_socket ] || return 0
    command -v dlcservice_util >/dev/null 2>&1 || return 0
    all_meta=$(run_dlc_metadata_util --metadata_dir="/opt/google/dlc" --list 2>/dev/null || printf '')
    for dlc_id in libsoda libsoda-model-en-us-cnch24d3 libsoda-model-en-us-df24d2 cros-camera-blur-detector-dlc ml-core-dlc timeofday-dlc; do
        case "$all_meta" in
            *"\"${dlc_id}\""*)
                printf 'Installing DLC: %s...\n' "$dlc_id"
                if command -v timeout >/dev/null 2>&1; then
                    timeout 30 dlcservice_util --install --id="$dlc_id" >/dev/null 2>&1 || true
                else
                    dlcservice_util --install --id="$dlc_id" >/dev/null 2>&1 || true
                fi
                ;;
        esac
    done
}

run_tests() {
    err=0
    conf="${ROOT}/etc/chrome_dev.conf"
    [ -f "$conf" ] && [ ! -L "$conf" ] || err=1
    bad_lines=$(awk '/^[[:space:]]*(#|$)/ { next } !/^--[A-Za-z0-9_.-]+(=[^[:space:]"]+)?$/ { print NR ":" $0 }' "$conf" 2>/dev/null || true)
    [ -z "$bad_lines" ] || err=1
    dup_chk=$(awk -F= '/^--enable-features=/ { n=split($2, a, ","); for(i=1;i<=n;i++) if(seen[a[i]]++) print a[i] }' "$conf" 2>/dev/null || true)
    [ -z "$dup_chk" ] || err=1
    if [ -n "$MODE_ARG" ]; then
        [ -x "${ROOT}/usr/sbin/brunch-cbx-patch" ] || err=1
    fi
    [ ! -e "${ROOT}/etc/init/brunch-pre-ui.conf" ] || err=1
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

if ! is_asus_x1607ca 2>/dev/null; then
    PATCH_STEP="base Chrome UI/GPU flags"
    configure_base_chrome_dev
    if [ "$LIVE" -eq 1 ]; then
        run_tests || mark_err 16
    fi
    if [ "$ret" -eq 0 ]; then
        patch_skip "not X1607CA (applied base Chrome UI/GPU flags)"
    fi
    exit "$ret"
fi

if [ -n "$DONOR_BIN" ] || [ "$FETCH_DLCS" -eq 1 ]; then
    [ "$LIVE" = 1 ] || exit 1
    if [ -n "$DONOR_BIN" ]; then
        run_priv /usr/sbin/update --rex-libs --donor="$DONOR_BIN"
    else
        run_priv /usr/sbin/update --rex-libs
    fi
fi
platform=$(sed -n 's/^CHROMEOS_RELEASE_VERSION=//p' "$ROOT/etc/lsb-release")
if rex_unprovisioned "$ROOTC" "$platform"; then
    PATCH_STEP="base Chrome UI/GPU flags"
    configure_base_chrome_dev
    [ "$ret" -eq 0 ] || exit "$ret"
    patch_skip "Plus features deferred. Run sudo update --rex-lib and reboot."
fi
DONOR_CACHE=$(rex_bundle "$ROOTC/packages" "$platform" plus) ||
    { echo "No compatible Plus assets for $platform" >&2; exit 1; }
if [ -d "$DONOR_CACHE/splash" ]; then SPLASH_CACHE=$DONOR_CACHE/splash; fi

patch_include lib/preview.inc || exit 1
PATCH_STEP="verify Time of Day resources"
ensure_workdir
pak=$ROOT/opt/google/chrome/resources.pak
prepare_preview "$pak" "$SCRIPT_DIR/packages/timeofday.gz" "$WORK_DIR" ||
    { echo "80: cannot safely install preview resources" >&2; exit 32; }

PATCH_STEP="Plus policies, DLC and splash"
configure_chrome_dev_and_ui
install_cached_dlc_assets
apply_splash_and_policies
install_optional_cbx_patcher

if [ "$INSTALL_LIVE_DLCS" -eq 1 ]; then
    provision_live_soda_dlcs
fi

if [ "$LIVE" -eq 1 ]; then
    run_priv initctl reload-configuration 2>/dev/null || true
    run_tests || mark_err 16
fi

if [ -s "$WORK_DIR/personalization.pak" ]; then
    PATCH_STEP="install verified Time of Day pack"
    atomic_install_file "$WORK_DIR/personalization.pak" "$pak" 0644 "$pak" u:object_r:cros_system_file:s0 || exit 32
fi
exit "$ret"
