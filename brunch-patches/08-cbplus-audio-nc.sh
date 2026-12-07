#!/bin/sh
# 08-cbplus-audio-nc.sh
# Patch 8: Enable Microphone Noise Cancellation & Voice Isolation UI on volteer/Brunch
# - Patches libsegmentation.so::IsFeatureEnabled (in addition to Get*FeatureLevel/GetScopeLevel)
# - Provisions /etc/cras/board.ini so CRAS initializes cleanly without OS error 2
# - Adds CrOSLateBootAudioAPNoiseCancellation & VcDlcUi flags to /etc/chrome_dev.conf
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
        WORK_DIR=$(mktemp -d /tmp/patch08-audio-nc.XXXXXX)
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
    run_priv mkdir -p -- "$d_dir"
    STAGING_TMP=$(run_priv mktemp "${d_dir}/.${d_base}.XXXXXX")
    run_priv cp -f -- "$src" "$STAGING_TMP"
    run_priv chown 0:0 -- "$STAGING_TMP"
    run_priv chmod "$mode" -- "$STAGING_TMP"
    restore_selinux "$STAGING_TMP" "$ref" "$ctx"
    run_priv mv -f -- "$STAGING_TMP" "$_ai_dst"
    STAGING_TMP=""
}

patch_libsegmentation_all() {
    seg="${ROOT}/usr/lib64/libsegmentation.so"
    [ -f "$seg" ] && [ ! -L "$seg" ] || return 0

    plan=$(od -v -An -tu1 "$seg" | awk '
        { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
        function u16(o) { return b[o] + b[o+1]*256 }
        function u32(o) { return b[o] + b[o+1]*256 + b[o+2]*65536 + b[o+3]*16777216 }
        function u64(o) { return u32(o) + u32(o+4)*4294967296 }
        END {
            if (n < 64 || b[0]!=127 || b[1]!=69 || b[2]!=76 || b[3]!=70 || b[4]!=2 || b[5]!=1 || u16(18)!=62) exit 1
            e_phoff=u64(32); e_shoff=u64(40); e_phentsize=u16(54); e_phnum=u16(56); e_shentsize=u16(58); e_shnum=u16(60)
            if (e_phentsize < 56 || e_shentsize < 64) exit 1
            np=0
            for (i=0; i<e_phnum; i++) {
                o=e_phoff + i*e_phentsize
                if (o + e_phentsize > n) exit 1
                if (u32(o)==1) { po[np]=u64(o+8); pv[np]=u64(o+16); pf[np]=u64(o+32); np++ }
            }
            for (i=0; i<e_shnum; i++) {
                o=e_shoff + i*e_shentsize
                if (o + e_shentsize > n) exit 1
                st[i]=u32(o+4); sf[i]=u64(o+8); sa[i]=u64(o+16)
                so[i]=u64(o+24); ss[i]=u64(o+32); sl[i]=u32(o+40); se[i]=u64(o+56)
            }
            matched=0
            for (i=0; i<e_shnum; i++) {
                if ((st[i]==2 || st[i]==11) && se[i]>=24 && sl[i]<e_shnum) {
                    str_off=so[sl[i]]; cnt=int(ss[i]/se[i])
                    for (j=0; j<cnt; j++) {
                        ym=so[i]+j*se[i]
                        if (ym + se[i] > n) exit 1
                        st_name=u32(ym); st_shndx=u16(ym+6); st_val=u64(ym+8); st_sz=u64(ym+16)
                        if (st_shndx==0 || st_val==0 || (st_sz>0 && st_sz<4)) continue
                        nm=""; k=str_off+st_name
                        while (k<n && b[k]!=0) { nm=nm sprintf("%c", b[k]); k++ }
                        if (nm ~ /(GetFeatureLevelEv|GetMaxFeatureLevelEv|GetScopeLevelEv|IsFeatureEnabledERK)/) {
                            foff=-1
                            for (p=0; p<np; p++) {
                                if (st_val>=pv[p] && st_val<pv[p]+pf[p]) {
                                    foff=po[p]+(st_val-pv[p])
                                    break
                                }
                            }
                            if (foff < 0) {
                                for (s=0; s<e_shnum; s++) {
                                    if (int(sf[s]/2)%2==1 && st_val>=sa[s] && st_val<sa[s]+ss[s]) {
                                        foff=so[s]+(st_val-sa[s])
                                        break
                                    }
                                }
                            }
                            if (foff >= 0 && foff + 4 <= n) {
                                if (seen[foff]++) continue
                                matched++
                                if (b[foff]!=106 || b[foff+1]!=1 || b[foff+2]!=88 || b[foff+3]!=195) {
                                    printf "PATCH %.0f %s\n", foff, nm
                                } else {
                                    printf "OK %.0f %s\n", foff, nm
                                }
                            }
                        }
                    }
                }
            }
            if (matched == 0) exit 2
        }
    ') || {
        printf 'WARNING: %s failed ELF inspection\n' "$seg" >&2
        return 1
    }

    case "$plan" in
        *PATCH\ *)
            ensure_workdir
            tmp_seg="${WORK_DIR}/libsegmentation.so"
            cp -f -- "$seg" "$tmp_seg"
            printf '%s\n' "$plan" | while IFS=' ' read -r op off _sym; do
                [ "$op" = "PATCH" ] || continue
                case "$off" in
                    ''|*[!0-9]*) printf 'ERROR: Invalid patch offset %s\n' "$off" >&2; exit 1 ;;
                esac
                printf '\152\001\130\303' | dd of="$tmp_seg" bs=1 seek="$off" count=4 conv=notrunc status=none
            done
            atomic_install_file "$tmp_seg" "$seg" 0755 "${ROOT}/lib64/libc.so.6" "u:object_r:cros_system_file:s0"
            ;;
    esac
}

install_cras_board_ini() {
    ensure_workdir
    cras_dir="${ROOT}/etc/cras"
    board_ini="${cras_dir}/board.ini"
    ref_ini="${cras_dir}/delbin/board.ini"
    [ -e "$ref_ini" ] || ref_ini="${cras_dir}/processor_override.txtpb"

    tmp_ini="${WORK_DIR}/board.ini"
    cat > "$tmp_ini" <<'INIEOF'
[hotword]
pause_at_suspend=1
[processing]
hw_echo_ref_disabled=1
INIEOF
    atomic_install_file "$tmp_ini" "$board_ini" 0644 "$ref_ini" "u:object_r:cros_conf_file:s0"
}

sync_ui_conf_from_chrome_dev() {
    conf="$1"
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
}

configure_chrome_dev_audio_nc() {
    ensure_workdir
    conf="${ROOT}/etc/chrome_dev.conf"
    if [ -L "$conf" ]; then
        printf 'ERROR: Refusing symlink %s\n' "$conf" >&2
        exit 1
    fi

    tmp_conf="${WORK_DIR}/chrome_dev.conf"
    if [ -f "$conf" ]; then
        awk '
            /^# --- PATCH08_AUDIO_NC_START ---$/ { skip = 1; next }
            /^# --- PATCH08_AUDIO_NC_END ---$/ { skip = 0; next }
            !skip { print }
        ' "$conf" > "$tmp_conf"
    else
        : > "$tmp_conf"
    fi

    cat >> "$tmp_conf" <<'NCEOF'
# --- PATCH08_AUDIO_NC_START ---
--enable-features=CrOSLateBootAudioAPNoiseCancellation,VcDlcUi
# --- PATCH08_AUDIO_NC_END ---
NCEOF
    atomic_install_file "$tmp_conf" "$conf" 0644 "${ROOT}/etc/init/cras.conf" "u:object_r:cros_conf_file:s0"
    sync_ui_conf_from_chrome_dev "$conf"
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
    printf '=== [08-cbplus-audio-nc] Verification ===\n'
    err=0
    if [ -f "${ROOT}/etc/cras/board.ini" ] && [ ! -L "${ROOT}/etc/cras/board.ini" ] && \
       [ "$(stat -c '%u:%g:%a' "${ROOT}/etc/cras/board.ini")" = "0:0:644" ]; then
        printf '[PASS] %s/etc/cras/board.ini present (0:0:644)\n' "$ROOT"
    else
        printf '[FAIL] %s/etc/cras/board.ini missing or invalid permissions\n' "$ROOT" >&2
        err=1
    fi

    if [ -f "${ROOT}/etc/chrome_dev.conf" ] && [ ! -L "${ROOT}/etc/chrome_dev.conf" ] && \
       check_feature_token "${ROOT}/etc/chrome_dev.conf" 'CrOSLateBootAudioAPNoiseCancellation' && \
       check_feature_token "${ROOT}/etc/chrome_dev.conf" 'VcDlcUi'; then
        printf '[PASS] CrOSLateBootAudioAPNoiseCancellation and VcDlcUi enabled in %s/etc/chrome_dev.conf\n' "$ROOT"
    else
        printf '[FAIL] Missing audio NC flags in %s/etc/chrome_dev.conf\n' "$ROOT" >&2
        err=1
    fi

    seg="${ROOT}/usr/lib64/libsegmentation.so"
    if [ -f "$seg" ] && [ ! -L "$seg" ]; then
        seg_out=$(od -v -An -tu1 "$seg" | awk '
            { for (i = 1; i <= NF; i++) b[n++] = $i + 0 }
            function u16(o) { return b[o] + b[o+1]*256 }
            function u32(o) { return b[o] + b[o+1]*256 + b[o+2]*65536 + b[o+3]*16777216 }
            function u64(o) { return u32(o) + u32(o+4)*4294967296 }
            END {
                if (n < 64 || b[0]!=127 || b[1]!=69 || b[2]!=76 || b[3]!=70 || b[4]!=2 || b[5]!=1 || u16(18)!=62) exit 1
                e_phoff=u64(32); e_shoff=u64(40); e_phentsize=u16(54); e_phnum=u16(56); e_shentsize=u16(58); e_shnum=u16(60)
                np=0; for (i=0; i<e_phnum; i++) { o=e_phoff+i*e_phentsize; if (o+e_phentsize>n) exit 1; if (u32(o)==1) { po[np]=u64(o+8); pv[np]=u64(o+16); pf[np]=u64(o+32); np++ } }
                for (i=0; i<e_shnum; i++) { o=e_shoff+i*e_shentsize; if (o+e_shentsize>n) exit 1; st[i]=u32(o+4); so[i]=u64(o+24); ss[i]=u64(o+32); sl[i]=u32(o+40); se[i]=u64(o+56) }
                bad=0; hit=0
                for (i=0; i<e_shnum; i++) {
                    if ((st[i]==2 || st[i]==11) && se[i]>=24 && sl[i]<e_shnum) {
                        str_off=so[sl[i]]; cnt=int(ss[i]/se[i])
                        for (j=0; j<cnt; j++) {
                            ym=so[i]+j*se[i]; if (ym+se[i]>n) exit 1
                            st_name=u32(ym); st_shndx=u16(ym+6); st_val=u64(ym+8); st_sz=u64(ym+16)
                            if (st_shndx==0 || st_val==0 || (st_sz>0 && st_sz<4)) continue
                            nm=""; k=str_off+st_name; while (k<n && b[k]!=0) { nm=nm sprintf("%c", b[k]); k++ }
                            if (nm ~ /IsFeatureEnabledERK/) {
                                for (p=0; p<np; p++) {
                                    if (st_val>=pv[p] && st_val<pv[p]+pf[p]) {
                                        foff=po[p]+(st_val-pv[p]); hit++
                                        if (b[foff]!=106 || b[foff+1]!=1 || b[foff+2]!=88 || b[foff+3]!=195) bad=1
                                        break
                                    }
                                }
                            }
                        }
                    }
                }
                if (hit==0 || bad!=0) exit 1
            }
        ' && printf 'OK' || printf 'BAD')
        if [ "$seg_out" = "OK" ]; then
            printf '[PASS] libsegmentation.so IsFeatureEnabled patched (ret 1)\n'
        else
            printf '[FAIL] libsegmentation.so IsFeatureEnabled unpatched or invalid\n' >&2
            err=1
        fi
    fi

    if [ "$LIVE" -eq 1 ] && [ -x /usr/sbin/feature_check ]; then
        fc_val=$(/usr/sbin/feature_check --feature_name=FeatureManagementAPNoiseCancellation 2>/dev/null || printf '0')
        if [ "$fc_val" = "1" ]; then
            printf '[PASS] feature_check FeatureManagementAPNoiseCancellation -> 1\n'
        else
            printf '[FAIL] feature_check FeatureManagementAPNoiseCancellation -> %s\n' "$fc_val" >&2
            err=1
        fi
    fi

    if [ "$LIVE" -eq 1 ] && [ -S /run/dbus/system_bus_socket ] && command -v dbus-send >/dev/null 2>&1; then
        s2_json=$(dbus-send --system --print-reply --dest=org.chromium.cras /org/chromium/cras org.chromium.cras.Control.DumpS2AsJSON 2>/dev/null || printf '')
        case "$s2_json" in
            *'"ap_nc_segmentation_allowed": true'*)
                printf '[PASS] CRAS S2 ap_nc_segmentation_allowed: true\n'
                ;;
            *)
                printf '[WARN] CRAS S2 ap_nc_segmentation_allowed is false (cras restart may be needed)\n'
                ;;
        esac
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

patch_libsegmentation_all
install_cras_board_ini
configure_chrome_dev_audio_nc

if [ "$LIVE" -eq 1 ]; then
    run_tests
fi
