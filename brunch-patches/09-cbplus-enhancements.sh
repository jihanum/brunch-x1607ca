#!/bin/sh
# 09-cbplus-enhancements.sh
# Patch 9: Enable verified Chromebook Plus AI/UI enhancements on volteer/Brunch
# - Mahi, Sunfish Scanner & SeaPen Text-to-Image / Wallpaper UI flags
# - Removes unimplemented stub FeatureManagementLocalImageSearch
# - Installs GenAiChromeOsSmartActionsSettings recommended policy (separate file, no clobber)
# Pure POSIX /bin/sh - Zero Python - Zero External Dependencies

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
    [ -z "$ROOT" ] && LIVE=1 || LIVE=0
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
STAGING_TMP=""
REMOUNTED_RO=0

run_priv() {
    if [ "$(id -u)" -eq 0 ]; then
        "$@"
    else
        sudo "$@"
    fi
}

cleanup() {
    if [ -n "${STAGING_TMP:-}" ] && [ -e "$STAGING_TMP" ]; then
        run_priv rm -f -- "$STAGING_TMP" 2>/dev/null || true
    fi
    if [ -n "${WORK_DIR:-}" ] && [ -d "$WORK_DIR" ]; then
        rm -rf -- "$WORK_DIR" 2>/dev/null || true
    fi
    if [ "${REMOUNTED_RO:-0}" -eq 1 ]; then
        run_priv sync 2>/dev/null || true
        run_priv mount -o remount,ro / 2>/dev/null || true
    fi
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

ensure_workdir() {
    if [ -z "$WORK_DIR" ] || [ ! -d "$WORK_DIR" ]; then
        [ -d /tmp ] || run_priv mkdir -p -m 1777 -- /tmp
        WORK_DIR=$(mktemp -d /tmp/patch09-cbplus-ext.XXXXXX)
        chmod 0700 "$WORK_DIR"
    fi
}

restore_selinux() {
    _rs_dst="$1"
    _rs_ref="$2"
    _rs_ctx="$3"
    if [ -n "$_rs_ref" ] && [ -e "$_rs_ref" ] && [ ! -L "$_rs_ref" ] && command -v chcon >/dev/null 2>&1; then
        run_priv chcon -h --reference="$_rs_ref" -- "$_rs_dst" 2>/dev/null && return 0
    fi
    if command -v chcon >/dev/null 2>&1; then
        run_priv chcon -h -- "$_rs_ctx" "$_rs_dst" 2>/dev/null && return 0
    fi
    if [ -n "$_rs_ref" ] && [ -e "$_rs_ref" ] && [ ! -L "$_rs_ref" ] && command -v getfattr >/dev/null 2>&1 && command -v setfattr >/dev/null 2>&1; then
        _rs_rctx=$(getfattr -h --only-values -n security.selinux -- "$_rs_ref" 2>/dev/null || true)
        if [ -n "$_rs_rctx" ]; then
            run_priv setfattr -h -n security.selinux -v "$_rs_rctx" -- "$_rs_dst" 2>/dev/null && return 0
        fi
    fi
    if command -v setfattr >/dev/null 2>&1; then
        run_priv setfattr -h -n security.selinux -v "$_rs_ctx" -- "$_rs_dst" 2>/dev/null || \
        run_priv setfattr -n security.selinux -v "$_rs_ctx" -- "$_rs_dst" 2>/dev/null || true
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
        run_priv mkdir -p -m 0755 -- "$dir_p"
        run_priv chown 0:0 -- "$dir_p"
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
    STAGING_TMP=$(run_priv mktemp "${d_dir}/.${d_base}.XXXXXX")
    run_priv cp -f -- "$src" "$STAGING_TMP"
    run_priv chown 0:0 -- "$STAGING_TMP"
    run_priv chmod "$mode" -- "$STAGING_TMP"
    restore_selinux "$STAGING_TMP" "$ref" "$ctx"
    run_priv mv -f -- "$STAGING_TMP" "$_ai_dst"
    STAGING_TMP=""
}

apply_cbplus_ext_flags() {
    ensure_workdir
    conf="${ROOT}/etc/chrome_dev.conf"
    if [ -L "$conf" ]; then
        printf 'ERROR: Refusing symlink %s\n' "$conf" >&2
        exit 1
    fi

    tmp_conf="${WORK_DIR}/chrome_dev.conf"
    if [ -f "$conf" ]; then
        awk '
            /^# --- PATCH09_CBPLUS_EXT_START ---$/ { skip = 1; next }
            /^# --- PATCH09_CBPLUS_EXT_END ---$/ { skip = 0; next }
            !skip {
                gsub(/,FeatureManagementLocalImageSearch/, "")
                gsub(/FeatureManagementLocalImageSearch,/, "")
                if ($0 ~ /^--enable-features=FeatureManagementLocalImageSearch$/) next
                print
            }
        ' "$conf" > "$tmp_conf"
    else
        : > "$tmp_conf"
    fi

    cat >> "$tmp_conf" <<'EXTEOF'
# --- PATCH09_CBPLUS_EXT_START ---
--enable-features=FeatureManagementMahi,Mahi,FeatureManagementScanner,Scanner,SeaPenTextInput,SeaPenTextInputTranslation,SeaPenWallpaperCustomization
# --- PATCH09_CBPLUS_EXT_END ---
EXTEOF
    atomic_install_file "$tmp_conf" "$conf" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

    ui_conf="${ROOT}/etc/init/ui.conf"
    if [ -f "$ui_conf" ] && [ ! -L "$ui_conf" ] && \
       grep -qE '^[[:space:]]*"?--chrome-command=/opt/google/chrome/chrome' "$ui_conf" 2>/dev/null; then
        ui_flags=$(awk '
            /^[[:space:]]*(#|$)/ { next }
            { gsub(/\r/, ""); sub(/^[[:space:]]+/, ""); sub(/[[:space:]]+$/, "") }
            !/^--[A-Za-z0-9_.,:=+@\/-]+$/ { next }
            /^--enable-features=/ { ef = (ef ? ef "," : "") substr($0, 19); next }
            /^--disable-features=/ { df = (df ? df "," : "") substr($0, 20); next }
            { out = (out ? out " " : "") $0 }
            END {
                if (ef != "") out = (out ? out " " : "") "--enable-features=" ef
                if (df != "") out = (out ? out " " : "") "--disable-features=" df
                printf "%s", out
            }
        ' "$conf")
        tmp_ui="${WORK_DIR}/ui.conf"
        UI_REPL="--chrome-command=/opt/google/chrome/chrome${ui_flags:+ ${ui_flags}}" \
            awk '
                /^[[:space:]]*"?--chrome-command=\/opt\/google\/chrome\/chrome/ {
                    has_bs = ($0 ~ /\\[[:space:]]*$/)
                    printf "  \"%s\"%s\n", ENVIRON["UI_REPL"], (has_bs ? " \\" : "")
                    next
                }
                { print }
            ' "$ui_conf" > "$tmp_ui"
        atomic_install_file "$tmp_ui" "$ui_conf" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
    fi

    pol_dst="${ROOT}/etc/opt/chrome/policies/recommended/cbplus_ai_smart_actions.json"
    tmp_pol="${WORK_DIR}/cbplus_ai_smart_actions.json"
    cat > "$tmp_pol" <<'POLEOF'
{
  "GenAiChromeOsSmartActionsSettings": 0
}
POLEOF
    atomic_install_file "$tmp_pol" "$pol_dst" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"

    # Clean up legacy key from cbplus_ai_features.json if it differs or leave compatible
    legacy_pol="${ROOT}/etc/opt/chrome/policies/recommended/cbplus_ai_features.json"
    if [ -f "$legacy_pol" ] && [ ! -L "$legacy_pol" ] && grep -qF '"GenAiChromeOsSmartActionsSettings"' "$legacy_pol"; then
        tmp_leg="${WORK_DIR}/cbplus_ai_features.json"
        awk '
            /"GenAiChromeOsSmartActionsSettings"/ { next }
            { lines[++n] = $0 }
            END {
                for (i = 1; i <= n; i++) {
                    if (i == n - 1 && lines[n] ~ /^[[:space:]]*\}[[:space:]]*$/) sub(/,[[:space:]]*$/, "", lines[i])
                    print lines[i]
                }
            }
        ' "$legacy_pol" > "$tmp_leg"
        atomic_install_file "$tmp_leg" "$legacy_pol" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
    fi
}

check_feature_token() {
    conf_file="$1"
    tok="$2"
    awk -v t="$tok" '
        /^--enable-features=/ {
            s = "," substr($0, 19) ","
            if (index(s, "," t ",") > 0) { found = 1; exit 0 }
        }
        END { exit (found ? 0 : 1) }
    ' "$conf_file"
}

run_tests() {
    printf '=== [09-cbplus-enhancements] Verification ===\n'
    err=0
    conf="${ROOT}/etc/chrome_dev.conf"
    if [ ! -f "$conf" ] || [ -L "$conf" ]; then
        printf '[FAIL] %s missing or symlink\n' "$conf" >&2
        err=1
    else
        for f in FeatureManagementMahi Mahi FeatureManagementScanner Scanner SeaPenTextInput; do
            if check_feature_token "$conf" "$f"; then
                printf '[PASS] %s enabled in %s\n' "$f" "$conf"
            else
                printf '[FAIL] %s missing in %s\n' "$f" "$conf" >&2
                err=1
            fi
        done

        if check_feature_token "$conf" 'FeatureManagementLocalImageSearch' || \
           grep -qE '^--.*FeatureManagementLocalImageSearch' "$conf" 2>/dev/null; then
            printf '[FAIL] Dead stub FeatureManagementLocalImageSearch still present\n' >&2
            err=1
        else
            printf '[PASS] Dead stub FeatureManagementLocalImageSearch absent\n'
        fi
    fi

    pol_dst="${ROOT}/etc/opt/chrome/policies/recommended/cbplus_ai_smart_actions.json"
    if [ -f "$pol_dst" ] && [ ! -L "$pol_dst" ] && grep -qF '"GenAiChromeOsSmartActionsSettings": 0' "$pol_dst" 2>/dev/null; then
        printf '[PASS] GenAiChromeOsSmartActionsSettings policy present in %s\n' "$pol_dst"
    else
        printf '[FAIL] GenAiChromeOsSmartActionsSettings missing in %s\n' "$pol_dst" >&2
        err=1
    fi

    return "$err"
}

if [ "$ACTION" = "test" ]; then
    run_tests
    exit $?
fi

if [ "$LIVE" -eq 1 ]; then
    if awk '$5 == "/" && ($4 ~ /^ro(,|$)/ || $6 ~ /(^|,)ro(,|$)/) { exit 0 } END { exit 1 }' /proc/self/mountinfo 2>/dev/null; then
        run_priv mount -o remount,rw /
        REMOUNTED_RO=1
    fi
fi

apply_cbplus_ext_flags

if [ "$LIVE" -eq 1 ]; then
    run_tests
fi
