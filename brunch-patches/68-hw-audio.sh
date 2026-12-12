#!/bin/sh
# 68-hw-audio.sh
# Consolidated CRAS audio configuration for ASUS X1607CA:
#   - /etc/cras/board.ini (hotword suspend + sw echo ref)
#   - UCM Speaker DspName "speaker_eq" + CRAS EQ2+3-Band DRC dsp.ini (or V-Scoop via speaker_eq_vscoop)
#   - sof-hda-dsp speaker volume curves across /etc/cras & unibuild subdirs
#   - /usr/sbin/lnl-mic-daemon & Upstart job with respawn limit

# The Brunch kernel can start init without a console (console=).
# Keep pipelines and diagnostics usable when PID 1 inherited closed descriptors.
[ -e /proc/self/fd/0 ] || exec </dev/null
[ -e /proc/self/fd/1 ] || exec >/dev/null
if [ ! -e /proc/self/fd/2 ]; then
    if [ -w /dev/kmsg ]; then exec 2>/dev/kmsg; else exec 2>/dev/null; fi
fi

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

OPTIONS="${1:-}"

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
    if [ -z "$ROOT" ] || [ "$TARGET_ROOT" = "/" ]; then
        LIVE="${BRUNCH_LIVE:-1}"
    else
        LIVE="${BRUNCH_LIVE:-0}"
    fi
elif [ -d /roota/etc ]; then
    ROOT="/roota"
    LIVE="${BRUNCH_LIVE:-0}"
else
    ROOT=""
    LIVE="${BRUNCH_LIVE:-1}"
fi

# Scope the laptop-specific overrides to the firmware that needs them.
dmi_root="${BRUNCH_SYSFS:-/sys}/class/dmi/id"
if ! grep -qxF 'ASUSTeK COMPUTER INC.' "$dmi_root/sys_vendor" 2>/dev/null ||
   ! grep -qxF X1607CA "$dmi_root/board_name" 2>/dev/null; then
    exit 0
fi

ret=0
mark_err() { ret=$((ret | $1)); }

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
        WORK_DIR=$(mktemp -d /tmp/patch68-audio.XXXXXX)
        chmod 0700 -- "$WORK_DIR"
    fi
}

restore_selinux() {
    _rs_dst="$1"; _rs_ref="$2"; _rs_ctx="$3"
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
    dir_p="$1"; ref_p="$2"; ctx_p="$3"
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

install_from_file() {
    _iff_src="$1"; _iff_dst="$2"; _iff_mode="$3"; _iff_ref="$4"; _iff_ctx="$5"
    _iff_dref="${6:-$_iff_ref}"; _iff_dctx="${7:-$_iff_ctx}"
    if [ -L "$_iff_dst" ] && [ -d "$_iff_dst" ]; then
        run_priv rm -f -- "$_iff_dst"
    elif [ -L "$_iff_dst" ] || [ -d "$_iff_dst" ]; then
        printf 'ERROR: Refusing symlink/directory target %s\n' "$_iff_dst" >&2
        return 1
    fi
    d_dir=$(dirname -- "$_iff_dst")
    d_base=$(basename -- "$_iff_dst")
    ensure_dir_ctx "$d_dir" "$_iff_dref" "$_iff_dctx"
    STAGING_TMP=$(run_priv mktemp "${d_dir}/.${d_base}.XXXXXX")
    run_priv cp -f -- "$_iff_src" "$STAGING_TMP"
    run_priv chown 0:0 -- "$STAGING_TMP"
    run_priv chmod "$_iff_mode" -- "$STAGING_TMP"
    restore_selinux "$STAGING_TMP" "$_iff_ref" "$_iff_ctx"
    run_priv mv -f -- "$STAGING_TMP" "$_iff_dst"
    STAGING_TMP=""
}

REF_CONF="${ROOT}/etc/cras/delbin/board.ini"
[ -e "$REF_CONF" ] || REF_CONF="${ROOT}/etc/cras/processor_override.txtpb"
[ -e "$REF_CONF" ] || REF_CONF="${ROOT}/etc/init/cras.conf"
[ -e "$REF_CONF" ] || REF_CONF=""
REF_INIT="${ROOT}/etc/init/cras.conf"
[ -f "$REF_INIT" ] || REF_INIT="${ROOT}/etc/init/ui.conf"
[ -f "$REF_INIT" ] || REF_INIT=""
REF_BIN="${ROOT}/usr/sbin/alsactl"
[ -e "$REF_BIN" ] || REF_BIN="${ROOT}/usr/bin/amixer"
[ -e "$REF_BIN" ] || REF_BIN=""

if [ "$LIVE" -eq 1 ]; then
    if awk '$5 == "/" && $6 ~ /(^|,)ro(,|$)/ { found=1 } END { exit !found }' /proc/self/mountinfo 2>/dev/null; then
        run_priv mount -o remount,rw /
        REMOUNTED_RO=1
    fi
fi

ensure_workdir

# 1. Install /etc/cras/board.ini
tmp_ini="${WORK_DIR}/board.ini"
cat > "$tmp_ini" <<'INIEOF'
[hotword]
pause_at_suspend=1
[processing]
hw_echo_ref_disabled=1
INIEOF
install_from_file "$tmp_ini" "${ROOT}/etc/cras/board.ini" 0644 "$REF_CONF" "u:object_r:cros_conf_file:s0" || mark_err 1

# 2. Patch ALSA UCM2 Speaker DspName and write /etc/cras/dsp.ini
for UCM in \
    "${ROOT}/usr/share/alsa/ucm2/conf.d/sof-hda-dsp/HiFi.conf" \
    "${ROOT}/usr/share/alsa/ucm2/Intel/sof-hda-dsp/HiFi.conf" \
    "${ROOT}/usr/share/alsa/ucm2/HDA/HiFi-analog.conf"
do
    if [ -f "$UCM" ] && [ ! -L "$UCM" ] && ! grep -Eq '^[[:space:]]*DspName[[:space:]]+"speaker_eq"' "$UCM"; then
        tmp_ucm="${WORK_DIR}/ucm_hifi.conf"
        if awk '
            /(^|[. \t])SectionDevice\./ {
                if (/(^|[. \t])SectionDevice\."Speaker"/) {
                    s = 1; blk = 0
                } else {
                    s = 0; blk = 0
                }
            }
            s {
                if (!d && /^[ \t]*Value[ \t]*\{/) {
                    print
                    print "\t\tDspName \"speaker_eq\""
                    d = 1; s = 0; blk = 0
                    next
                }
                line = $0
                n_open = gsub(/\{/, "{", line)
                n_close = gsub(/\}/, "}", line)
                blk += n_open - n_close
                if (blk <= 0) { s = 0; blk = 0 }
            }
            { print }
        ' "$UCM" > "$tmp_ucm" && [ -s "$tmp_ucm" ]; then
            install_from_file "$tmp_ucm" "$UCM" 0644 "" "u:object_r:cros_usr_dirs:s0" || mark_err 2
        fi
    fi
done

HDA_UCM_DIR="${ROOT}/usr/share/alsa/ucm2/conf.d/sof-hda-dsp"
if [ -d "$HDA_UCM_DIR" ] && [ ! -L "$HDA_UCM_DIR" ] && [ -f "${HDA_UCM_DIR}/HiFi.conf" ]; then
    for UCM_MASTER in \
        "${HDA_UCM_DIR}/sof-hda-dsp.conf" \
        "${HDA_UCM_DIR}/sof-skl_hda_card.conf"
    do
        [ -d "$UCM_MASTER" ] && [ ! -L "$UCM_MASTER" ] && continue
        [ -L "$UCM_MASTER" ] && run_priv rm -f -- "$UCM_MASTER"
        tmp_um="${WORK_DIR}/ucm_master.conf"
        {
            cat << 'UCMCONF'
Syntax 4

Comment "SOF HDA DSP internal card"

SectionUseCase."HiFi" {
	File "HiFi.conf"
	Comment "Default"
}
UCMCONF
            if [ -f "${HDA_UCM_DIR}/Hdmi.conf" ]; then
                printf '\nSectionUseCase."HDMI1" {\n\tFile "Hdmi.conf"\n\tComment "HDMI/DisplayPort"\n}\n'
            fi
        } > "$tmp_um"
        install_from_file "$tmp_um" "$UCM_MASTER" 0644 "" "u:object_r:cros_usr_dirs:s0" || mark_err 2
    done
fi

tmp_dsp="${WORK_DIR}/dsp.ini"
use_vscoop=0
case ",${OPTIONS}," in
    *,speaker_eq_vscoop,*) use_vscoop=1 ;;
esac
if [ "$use_vscoop" -eq 1 ]; then
    printf 'brunch: 68-hw-audio: applying Deep V-Scoop speaker EQ profile\n'
    cat > "$tmp_dsp" <<'DSPEOF'
[output_source]
library=builtin
label=source
purpose=playback
disable=(not (equal? dsp_name "speaker_eq"))
output_0={src:0}
output_1={src:1}

[speaker_eq]
library=builtin
label=eq2
disable=(not (equal? dsp_name "speaker_eq"))
input_0={src:0}
input_1={src:1}
output_2={dst:0}
output_3={dst:1}
input_4=6
input_5=280
input_6=1.40
input_7=-4.8
input_8=6
input_9=280
input_10=1.40
input_11=-4.8
input_12=6
input_13=1350
input_14=1.10
input_15=-8.5
input_16=6
input_17=1350
input_18=1.10
input_19=-8.5
input_20=6
input_21=135
input_22=1.05
input_23=10.0
input_24=6
input_25=135
input_26=1.05
input_27=10.0
input_28=6
input_29=600
input_30=2.20
input_31=-8.0
input_32=6
input_33=600
input_34=2.20
input_35=-8.0
input_36=6
input_37=3200
input_38=1.60
input_39=-8.5
input_40=6
input_41=3200
input_42=1.60
input_43=-8.5
input_44=5
input_45=9000
input_46=0.707
input_47=8.0
input_48=5
input_49=9000
input_50=0.707
input_51=8.0

[output_sink]
library=builtin
label=sink
purpose=playback
input_0={dst:0}
input_1={dst:1}
DSPEOF
else
    printf 'brunch: 68-hw-audio: applying ASUS X1607CA EQ2 + 3-Band DRC speaker profile\n'
    cat > "$tmp_dsp" <<'DSPEOF'
# X1607CA_SPEAKER_EQ_DRC
[output_source]
library=builtin
label=source
purpose=playback
disable=(not (equal? dsp_name "speaker_eq"))
output_0={src:0}
output_1={src:1}

[speaker_eq]
library=builtin
label=eq2
disable=(not (equal? dsp_name "speaker_eq"))
input_0={src:0}
input_1={src:1}
output_2={eq_out:0}
output_3={eq_out:1}
input_4=2
input_5=70
input_6=0.707
input_7=0.0
input_8=2
input_9=70
input_10=0.707
input_11=0.0
input_12=6
input_13=115
input_14=1.15
input_15=6.0
input_16=6
input_17=115
input_18=1.15
input_19=6.0
input_20=6
input_21=190
input_22=1.40
input_23=2.5
input_24=6
input_25=190
input_26=1.40
input_27=2.5
input_28=6
input_29=380
input_30=2.40
input_31=-4.5
input_32=6
input_33=380
input_34=2.40
input_35=-4.5
input_36=6
input_37=580
input_38=3.00
input_39=-3.0
input_40=6
input_41=580
input_42=3.00
input_43=-3.0
input_44=6
input_45=1000
input_46=2.60
input_47=-4.2
input_48=6
input_49=1000
input_50=2.60
input_51=-4.2
input_52=6
input_53=2600
input_54=1.80
input_55=-1.5
input_56=6
input_57=2600
input_58=1.80
input_59=-1.5
input_60=5
input_61=10500
input_62=0.707
input_63=3.5
input_64=5
input_65=10500
input_66=0.707
input_67=3.5

[speaker_drc]
library=builtin
label=drc
disable=(not (equal? dsp_name "speaker_eq"))
input_0={eq_out:0}
input_1={eq_out:1}
output_2={dst:0}
output_3={dst:1}
input_4=1
input_5=0
input_6=1
input_7=-28.0
input_8=22.0
input_9=8.0
input_10=0.005
input_11=0.20
input_12=4.5
input_13=220
input_14=1
input_15=-22.0
input_16=20.0
input_17=4.0
input_18=0.003
input_19=0.20
input_20=1.0
input_21=2400
input_22=1
input_23=-25.0
input_24=24.0
input_25=5.0
input_26=0.002
input_27=0.15
input_28=2.0

[output_sink]
library=builtin
label=sink
purpose=playback
input_0={dst:0}
input_1={dst:1}
DSPEOF
fi
install_from_file "$tmp_dsp" "${ROOT}/etc/cras/dsp.ini" 0644 "${ROOT}/etc/cras/board.ini" "u:object_r:cros_conf_file:s0" || mark_err 4

# 3. Configure sof-hda-dsp speaker volume curves
write_speaker_curve() {
    cat << 'CURVEEOF'
volume_curve = explicit
db_at_0 = -5000
db_at_1 = -4594
db_at_2 = -3986
db_at_3 = -3628
db_at_4 = -3372
db_at_5 = -3172
db_at_6 = -3007
db_at_7 = -2868
db_at_8 = -2746
db_at_9 = -2638
db_at_10 = -2540
db_at_11 = -2451
db_at_12 = -2369
db_at_13 = -2294
db_at_14 = -2223
db_at_15 = -2158
db_at_16 = -2096
db_at_17 = -2037
db_at_18 = -1982
db_at_19 = -1929
db_at_20 = -1878
db_at_21 = -1830
db_at_22 = -1783
db_at_23 = -1739
db_at_24 = -1696
db_at_25 = -1654
db_at_26 = -1614
db_at_27 = -1575
db_at_28 = -1538
db_at_29 = -1501
db_at_30 = -1466
db_at_31 = -1431
db_at_32 = -1398
db_at_33 = -1365
db_at_34 = -1333
db_at_35 = -1302
db_at_36 = -1271
db_at_37 = -1242
db_at_38 = -1212
db_at_39 = -1184
db_at_40 = -1156
db_at_41 = -1128
db_at_42 = -1101
db_at_43 = -1075
db_at_44 = -1049
db_at_45 = -1024
db_at_46 = -999
db_at_47 = -974
db_at_48 = -950
db_at_49 = -926
db_at_50 = -902
db_at_51 = -879
db_at_52 = -856
db_at_53 = -833
db_at_54 = -811
db_at_55 = -790
db_at_56 = -768
db_at_57 = -746
db_at_58 = -725
db_at_59 = -705
db_at_60 = -684
db_at_61 = -664
db_at_62 = -644
db_at_63 = -624
db_at_64 = -604
db_at_65 = -584
db_at_66 = -565
db_at_67 = -546
db_at_68 = -527
db_at_69 = -509
db_at_70 = -490
db_at_71 = -472
db_at_72 = -453
db_at_73 = -435
db_at_74 = -418
db_at_75 = -400
db_at_76 = -382
db_at_77 = -365
db_at_78 = -348
db_at_79 = -331
db_at_80 = -314
db_at_81 = -297
db_at_82 = -280
db_at_83 = -264
db_at_84 = -248
db_at_85 = -231
db_at_86 = -215
db_at_87 = -199
db_at_88 = -183
db_at_89 = -168
db_at_90 = -152
db_at_91 = -136
db_at_92 = -121
db_at_93 = -105
db_at_94 = -90
db_at_95 = -75
db_at_96 = -59
db_at_97 = -44
db_at_98 = -29
db_at_99 = -15
db_at_100 = 0
CURVEEOF
}

write_default_curve() {
    cat << 'DEFCURVEEOF'
volume_curve = simple_step
volume_step = 50
max_volume = 0
DEFCURVEEOF
}

HAS_SPEAKER_CTL=0
for _ucm in \
    "${ROOT}/usr/share/alsa/ucm2/conf.d/sof-hda-dsp/HiFi.conf" \
    "${ROOT}/usr/share/alsa/ucm2/Intel/sof-hda-dsp/HiFi.conf" \
    "${ROOT}/usr/share/alsa/ucm2/HDA/HiFi-analog.conf"
do
    [ -f "$_ucm" ] || continue
    if grep -Eq '^[[:space:]]*PlaybackMixerElem[[:space:]]+"Speaker"' "$_ucm" 2>/dev/null; then
        HAS_SPEAKER_CTL=1
        break
    fi
done
if [ "$HAS_SPEAKER_CTL" -eq 0 ] && [ "${LIVE}" -eq 1 ] && command -v amixer >/dev/null 2>&1; then
    sof_idx=$(awk '/sof-hda-dsp|sofhdadsp/ && $1 ~ /^[0-9]+$/ { print $1; exit }' /proc/asound/cards 2>/dev/null || true)
    if amixer -c "${sof_idx:-0}" scontrols 2>/dev/null | awk "/'Speaker'/{f=1} END{exit !f}"; then
        HAS_SPEAKER_CTL=1
    fi
fi

tmp_curve="${WORK_DIR}/sof-hda-dsp"
{
    for node in "Speaker" "Internal Speaker" "Speaker Playback Volume"; do
        printf '[%s]\n' "$node"
        write_speaker_curve
        printf '\n'
    done

    printf '[Master]\n'
    if [ "${HAS_SPEAKER_CTL}" -eq 1 ]; then
        write_default_curve
    else
        write_speaker_curve
    fi
    printf '\n'

    for ext_node in \
        "Headphone" "Headphones" "Headphone Jack" "Headphone Mic Jack" "Headset" \
        "Line Out" "External Mic" "HDMI" "HDMI/DP" "HDMI1" "HDMI2" "HDMI3" "HDMI4" \
        "HDMI / DisplayPort" "DisplayPort" "USB" "Bluetooth"
    do
        printf '[%s]\n' "$ext_node"
        write_default_curve
        printf '\n'
    done
} > "$tmp_curve"
install_from_file "$tmp_curve" "${ROOT}/etc/cras/sof-hda-dsp" 0644 "${ROOT}/etc/cras/board.ini" "u:object_r:cros_conf_file:s0" || mark_err 8

CRAS_DIR="${ROOT}/etc/cras"
install_curve_to_subdir() {
    sub="$1"
    case "$sub" in
        ""|/*|*/|*//*|.|..|*[!A-Za-z0-9._/-]*) return 0 ;;
    esac
    case "/${sub}/" in
        */../*|*/./*) return 0 ;;
    esac
    cur="$CRAS_DIR"
    old_ifs=$IFS
    IFS=/
    set -f
    for comp in $sub; do
        [ -n "$comp" ] || { IFS=$old_ifs; set +f; return 0; }
        cur="${cur}/${comp}"
        if [ -L "$cur" ]; then
            IFS=$old_ifs; set +f
            return 0
        fi
        if [ ! -d "$cur" ]; then
            run_priv mkdir -m 0755 -- "$cur" || { IFS=$old_ifs; set +f; return 0; }
            run_priv chown 0:0 -- "$cur" 2>/dev/null || true
            restore_selinux "$cur" "${ROOT}/etc/cras/board.ini" "u:object_r:cros_conf_file:s0"
        fi
    done
    IFS=$old_ifs
    set +f
    install_from_file "$tmp_curve" "${cur}/sof-hda-dsp" 0644 "${ROOT}/etc/cras/sof-hda-dsp" "u:object_r:cros_conf_file:s0" || mark_err 8
}

for dir in "${CRAS_DIR}"/*/; do
    [ -d "${dir%/}" ] && [ ! -L "${dir%/}" ] || continue
    sub_b=$(basename -- "${dir%/}")
    install_curve_to_subdir "$sub_b"
done

YAML_CFG="${ROOT}/usr/share/chromeos-config/yaml/config.yaml"
if [ -f "${YAML_CFG}" ]; then
    subdirs=$(awk '/^[ \t]*cras-config-dir:[ \t]*/ { sub(/#.*/, ""); sub(/^[ \t]*cras-config-dir:[ \t]*/, ""); gsub(/["'"'"'\r \t]/, ""); if ($0 != "" && !seen[$0]++) print $0 }' "${YAML_CFG}")
    while IFS= read -r subdir; do
        [ -n "${subdir}" ] || continue
        install_curve_to_subdir "$subdir"
    done <<SUBEOF
$subdirs
SUBEOF
fi

if [ "${LIVE}" -eq 1 ]; then
    for cfg_file in /run/chromeos-config/v1/chromeos/configs/*/audio/main/cras-config-dir; do
        [ -r "$cfg_file" ] || continue
        IFS= read -r subdir < "$cfg_file" 2>/dev/null || subdir=""
        install_curve_to_subdir "$subdir"
    done
fi

# 4. Install SOF microphone mixer & CRAS input watchdog
tmp_mic="${WORK_DIR}/lnl-mic-daemon"
cat > "$tmp_mic" <<'MICEOF'
#!/bin/sh
# Pure POSIX sh SOF microphone mixer and CRAS input watchdog.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

PROC_ASOUND="${LNL_MIC_PROC_ASOUND:-/proc/asound}"

get_sof_card_index() {
    idx=""
    if [ -r "${PROC_ASOUND}/cards" ]; then
        idx=$(awk '/sof-hda-dsp|sofhdadsp/ && $1 ~ /^[0-9]+$/ { print $1; exit }' "${PROC_ASOUND}/cards" 2>/dev/null || true)
    fi
    printf '%s
' "${idx:-0}"
}

CARD_IDX=$(get_sof_card_index)

apply_alsa_mixer() {
    CARD_IDX=$(get_sof_card_index)
    amixer -c "$CARD_IDX" cset "name='Dmic0 Capture Switch'" on,on,on,on >/dev/null 2>&1 ||         amixer -c "$CARD_IDX" cset numid=49 on,on,on,on >/dev/null 2>&1 || true
    amixer -c "$CARD_IDX" cset "name='Dmic0 Capture Volume'" 45,45 >/dev/null 2>&1 ||         amixer -c "$CARD_IDX" cset numid=48 45,45 >/dev/null 2>&1 || true
    amixer -c "$CARD_IDX" cset "name='Capture Switch'" on,on >/dev/null 2>&1 ||         amixer -c "$CARD_IDX" cset numid=7 on,on >/dev/null 2>&1 || true
    amixer -c "$CARD_IDX" cset "name='Capture Volume'" 57,57 >/dev/null 2>&1 ||         amixer -c "$CARD_IDX" cset numid=6 57,57 >/dev/null 2>&1 || true
    return 0
}

select_internal_mic() {
    target_node="${1:-}"
    [ -n "$target_node" ] || return 0

    case "$target_node" in
        *:*) ;;
        *) return 0 ;;
    esac

    dev_id="${target_node%%:*}"
    sub_id="${target_node#*:}"
    case "$dev_id" in
        ''|*[!0-9]*) return 0 ;;
    esac
    case "$sub_id" in
        ''|*[!0-9]*) return 0 ;;
    esac
    dev_id=${dev_id#"${dev_id%%[!0]*}"}; : "${dev_id:=0}"
    sub_id=${sub_id#"${sub_id%%[!0]*}"}; : "${sub_id:=0}"

    cras_test_client --select_input "$target_node" >/dev/null 2>&1 || true
    cras_test_client --capture_gain 2000 >/dev/null 2>&1 || true

    node_uint64=$(( (dev_id << 32) | sub_id ))
    dbus-send --system --type=method_call --dest=org.chromium.cras \
        /org/chromium/cras org.chromium.cras.Control.SetInputNodeGain \
        "uint64:${node_uint64}" int32:100 >/dev/null 2>&1 || true
    return 0
}

get_cras_input_state() {
    diag="${1:-0}"
    CARD_IDX=$(get_sof_card_index)
    cras_test_client --dump_server_info 2>/dev/null | awk -v diag="$diag" -v card="$CARD_IDX" '
    /^[ \t]*Input Devices:/ { sec = "IDEV"; next }
    /^[ \t]*Input Nodes:/   { sec = "INODE"; next }
    /^[ \t]*Selected Input Node:/ {
        for (i = 1; i <= NF; i++) {
            if ($i ~ /^[0-9]+:[0-9]+$/ && $i != "0:0") {
                sel_node = $i
            }
        }
        sec = ""
        next
    }
    /^[ \t]*(Output Devices|Output Nodes|Attached clients|Selected Output Node|Num active|System |Capture |Audio Thread)/ {
        sec = ""
        next
    }

    sec == "IDEV" && $1 ~ /^[0-9]+$/ {
        dev_info[$1] = $0
        next
    }

    sec == "INODE" {
        id = ""
        id_idx = 0
        for (i = 1; i <= 3 && i <= NF; i++) {
            if ($i ~ /^[0-9]+:[0-9]+$/) {
                id = $i
                id_idx = i
                break
            }
        }
        if (id == "") next

        split(id, parts, ":")
        dev_id = parts[1]
        ui_gain = $(id_idx + 2)

        plugged = "no"
        plug_idx = id_idx + 3
        for (i = id_idx + 1; i <= NF; i++) {
            if ($i == "yes" || $i == "no") {
                plugged = $i
                plug_idx = i
                break
            }
        }

        type = ""
        type_idx = plug_idx + 3
        for (i = plug_idx + 2; i <= NF; i++) {
            if ($i ~ /^[A-Z][A-Z0-9_]+$/ && $i != "X") {
                type = $i
                type_idx = i
                break
            }
        }

        if (type ~ /LOOPBACK/) next

        is_active = 0
        node_name = ""
        for (i = type_idx + 1; i <= NF; i++) {
            tok = $i
            if (i == type_idx + 1) {
                if (tok == "X" || tok ~ /^[0-9]+$/) {
                    continue
                }
                if (tok ~ /^(X|[0-9]+)?\*/) {
                    is_active = 1
                    sub(/^(X|[0-9]+)?\*/, "", tok)
                }
            } else if (tok ~ /^\*/) {
                is_active = 1
                sub(/^\*/, "", tok)
            }
            if (tok != "") {
                node_name = (node_name == "" ? tok : node_name " " tok)
            }
        }

        node_active[id] = is_active
        if (is_active) {
            any_active_count++
        }

        dinfo = dev_info[dev_id]
        is_sof = (dinfo ~ /sof-hda-dsp/)
        is_16k = (node_name ~ /16kHz/ || dinfo ~ /16kHz/)
        r06 = "(:|hw:)" card ",6([^0-9]|$)"
        r07 = "(:|hw:)" card ",7([^0-9]|$)"
        r00 = "(:|hw:)" card ",0([^0-9]|$)"
        is_pcm06 = (dinfo ~ r06 || node_name ~ r06)
        is_pcm07 = (dinfo ~ r07 || node_name ~ r07)
        is_pcm00 = (dinfo ~ r00 || node_name ~ r00)
        is_dmic_name = (node_name ~ /^DMIC/ || dinfo ~ /DMIC/)

        if (type ~ /^BLUETOOTH/ || type == "USB" || type == "HEADPHONE") {
            is_ext[id] = 1
            if (is_active) {
                ext_active = 1
            }
        } else if (type == "MIC" && plugged == "yes" && !is_pcm06 && !is_pcm07 && !is_dmic_name) {
            is_ext[id] = 1
            ext_active = 1
        }

        score = 0
        if (is_sof && !is_16k && (is_pcm06 || is_dmic_name)) {
            score = 100
            if (is_pcm06 && is_dmic_name) score += 5
            if (plugged == "yes") score += 5
        }
        else if (plugged == "yes" && !is_16k && !is_pcm00 && (type == "INTERNAL_MIC" || type == "FRONT_MIC" || type == "REAR_MIC")) {
            score = 85
            if (is_sof) score += 5
        }
        else if (is_sof && (is_16k || is_pcm07)) {
            score = 40
        }
        else if (is_sof && is_pcm00 && !(type == "MIC" && plugged == "yes")) {
            score = 20
        }

        if (diag == "1") {
            printf "DIAG_NODE id=%s dev=%s plugged=%s active=%d ui_gain=%s type=%s score=%d name=\"%s\" dev_info=\"%s\"\n", \
                id, dev_id, plugged, is_active, ui_gain, type, score, node_name, dinfo
        }

        if (score > best_score) {
            best_score = score
            best_id = id
        }
        next
    }

    END {
        if (sel_node != "" && is_ext[sel_node]) {
            ext_active = 1
        }
        if (diag == "1") {
            printf "DIAG_SUMMARY sel_node=%s best_id=%s best_score=%d ext_active=%d\n", \
                sel_node, best_id, best_score, ext_active
        }
        if (ext_active) {
            print "EXTERNAL_ACTIVE:" best_id
        } else if (best_id == "") {
            print "NO_TARGET:"
        } else if (node_active[best_id] && any_active_count == 1 && (sel_node == "" || sel_node == best_id)) {
            print "INTERNAL_ACTIVE:" best_id
        } else {
            print "NEEDS_SWITCH:" best_id
        }
    }'
    return 0
}

run_iteration() {
    apply_alsa_mixer
    cras_out="$(get_cras_input_state || true)"
    state="${cras_out%%:*}"
    target_node="${cras_out#*:}"

    if [ "$state" = "NEEDS_SWITCH" ] && [ -n "$target_node" ]; then
        if [ "$prev_state" = "EXTERNAL_ACTIVE" ] && [ "$once_mode" -eq 0 ]; then
            sleep 3
            cras_out="$(get_cras_input_state || true)"
            state="${cras_out%%:*}"
            target_node="${cras_out#*:}"
        fi
        if [ "$state" = "NEEDS_SWITCH" ] && [ -n "$target_node" ]; then
            select_internal_mic "$target_node"
            state="INTERNAL_ACTIVE"
            gain_initialized=1
        fi
    elif [ "$state" = "INTERNAL_ACTIVE" ] && [ -n "$target_node" ] && [ "$gain_initialized" -eq 0 ]; then
        select_internal_mic "$target_node"
        gain_initialized=1
    fi

    if [ -n "$state" ]; then
        prev_state="$state"
    fi
    return 0
}

if [ "${1:-}" = "--diagnose" ]; then
    get_cras_input_state 1
    exit 0
fi

prev_state=""
gain_initialized=0
once_mode=0

if [ "${1:-}" = "--once" ]; then
    once_mode=1
    run_iteration
    exit 0
fi

i=0
while [ "$i" -lt 30 ]; do
    CARD_IDX=$(get_sof_card_index); [ -d "${PROC_ASOUND}/card${CARD_IDX}" ] && break
    i=$((i + 1))
    sleep 1
done

now_sec() {
    IFS='. ' read -r _up_s _ < /proc/uptime 2>/dev/null || _up_s=""
    [ -n "$_up_s" ] && printf '%s\n' "$_up_s" || date +%s

}

i=0
stable_cnt=0
while [ "$i" -lt 30 ]; do
    run_iteration
    if [ "$gain_initialized" -eq 1 ] && { [ "$prev_state" = "INTERNAL_ACTIVE" ] || [ "$prev_state" = "EXTERNAL_ACTIVE" ]; }; then
        stable_cnt=$((stable_cnt + 1))
        [ "$stable_cnt" -ge 2 ] && break
    else
        stable_cnt=0
    fi
    i=$((i + 1))
    sleep 2
done

EV_DIR=$(mktemp -d /run/.lnl-mic-ev.XXXXXX)
chmod 0700 "$EV_DIR"
EV_FIFO="${EV_DIR}/events.fifo"
mkfifo -m 0600 "$EV_FIFO"

dbus_pid=""
tick_pid=""
mic_cleanup() {
    if [ -n "${tick_pid:-}" ]; then
        pkill -P "$tick_pid" 2>/dev/null || true
        kill "$tick_pid" 2>/dev/null || true
    fi
    [ -n "${dbus_pid:-}" ] && kill "$dbus_pid" 2>/dev/null || true
    rm -rf -- "$EV_DIR" 2>/dev/null || true
}
trap 'mic_cleanup' EXIT
trap 'trap - EXIT INT TERM; mic_cleanup; exit 0' INT TERM

exec 8<>"$EV_FIFO"

if command -v dbus-monitor >/dev/null 2>&1; then
    dbus-monitor --system \
        "type='signal',interface='org.chromium.cras.Control'" \
        "type='signal',interface='org.chromium.PowerManager',member='SuspendDone'" >&8 2>/dev/null &
    dbus_pid=$!
fi

(
    while sleep 60; do
        printf 'TICK\n'
    done
) >&8 2>/dev/null &
tick_pid=$!
last_switch_sec=0
while IFS= read -r ev <&8; do
    case "$ev" in
        *member=NodesChanged*|*member=ActiveInputNodeChanged*|*member=SuspendDone*|EVENT)
            cur_sec=$(now_sec)
            [ $((cur_sec - last_switch_sec)) -lt 2 ] && continue
            ;;
        TICK) ;;
        *) continue ;;
    esac

    CARD_IDX=$(get_sof_card_index)
    m49=$(amixer -c "$CARD_IDX" cget "name='Dmic0 Capture Switch'" 2>/dev/null || amixer -c "$CARD_IDX" cget numid=49 2>/dev/null || true)
    m48=$(amixer -c "$CARD_IDX" cget "name='Dmic0 Capture Volume'" 2>/dev/null || amixer -c "$CARD_IDX" cget numid=48 2>/dev/null || true)
    need_mix=0
    case "$m49" in
        *values=on,on,on,on*) ;;
        *) need_mix=1 ;;
    esac
    case "$m48" in
        *values=45,45*) ;;
        *) need_mix=1 ;;
    esac
    [ "$need_mix" -eq 1 ] && apply_alsa_mixer

    cras_out="$(get_cras_input_state || true)"
    state="${cras_out%%:*}"
    target_node="${cras_out#*:}"

    if [ "$state" = "NEEDS_SWITCH" ] && [ -n "$target_node" ]; then
        if [ "$prev_state" = "EXTERNAL_ACTIVE" ]; then
            sleep 3
            cras_out="$(get_cras_input_state || true)"
            state="${cras_out%%:*}"
            target_node="${cras_out#*:}"
        fi
        if [ "$state" = "NEEDS_SWITCH" ] && [ -n "$target_node" ]; then
            select_internal_mic "$target_node"
            last_switch_sec=$(now_sec)
            prev_state="INTERNAL_ACTIVE"
        elif [ -n "$state" ]; then
            prev_state="$state"
        fi
    elif [ -n "$state" ]; then
        prev_state="$state"
    fi
done
MICEOF
install_from_file "$tmp_mic" "${ROOT}/usr/sbin/lnl-mic-daemon" 0755 "$REF_BIN" "u:object_r:cros_unconfined_exec:s0" || mark_err 16

tmp_micc="${WORK_DIR}/lnl-mic.conf"
cat > "$tmp_micc" <<'MICCEOF'
description "Lunar Lake / Arrow Lake SOF microphone mixer and CRAS input watchdog"
author "brunch-lunar-lake"

start on stopped startup
stop on stopping system-services or starting halt or starting reboot
respawn
respawn limit 10 60

exec /usr/sbin/lnl-mic-daemon >/dev/null 2>&1
MICCEOF
install_from_file "$tmp_micc" "${ROOT}/etc/init/lnl-mic.conf" 0644 "$REF_INIT" "u:object_r:cros_conf_file:s0" || mark_err 32

if [ "$LIVE" -eq 1 ] && [ "$ret" -eq 0 ]; then
    command -v restart >/dev/null 2>&1 && run_priv restart cras 2>/dev/null || true
    if command -v initctl >/dev/null 2>&1; then
        run_priv initctl reload-configuration 2>/dev/null || true
        run_priv initctl stop lnl-mic 2>/dev/null || true
        run_priv initctl start lnl-mic 2>/dev/null || true
    fi
fi

exit "$ret"
