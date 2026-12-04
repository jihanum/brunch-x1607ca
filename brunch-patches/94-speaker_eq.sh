#!/bin/sh
# Apply CRAS EQ2 + 3-Band DRC speaker profile for ASUS Vivobook 16 (X1607CA).

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

printf 'Applying optimized CRAS EQ2 + 3-Band DRC profile for ASUS Vivobook 16 (X1607CA)\n'

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="${TARGET_ROOT%/}"
elif [ -d /roota/etc ]; then
    ROOT="/roota"
else
    ROOT=""
fi

TMP_FILE=""
cleanup() { [ -n "${TMP_FILE:-}" ] && rm -f -- "$TMP_FILE" || true; }
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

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

for UCM in \
    "${ROOT}/usr/share/alsa/ucm2/conf.d/sof-hda-dsp/HiFi.conf" \
    "${ROOT}/usr/share/alsa/ucm2/Intel/sof-hda-dsp/HiFi.conf" \
    "${ROOT}/usr/share/alsa/ucm2/HDA/HiFi-analog.conf"
do
    if [ -f "$UCM" ] && [ ! -L "$UCM" ] && ! grep -q 'DspName "speaker_eq"' "$UCM"; then
        ucm_dir=$(dirname -- "$UCM")
        TMP_FILE=$(mktemp "${ucm_dir}/.HiFi.conf.tmp.XXXXXX")
        awk '
            /(^|[. \t])SectionDevice\."Speaker"/ { s = 1 }
            s && /^[ \t]*Value[ \t]*\{/ && !d {
                print
                print "\t\tDspName \"speaker_eq\""
                d = 1
                s = 0
                next
            }
            { print }
        ' "$UCM" > "$TMP_FILE"
        chmod 0644 "$TMP_FILE"
        mv -f "$TMP_FILE" "$UCM"
        TMP_FILE=""
        set_selinux_ctx "$UCM" "" "u:object_r:cros_system_file:s0"
    fi
done

HDA_UCM_DIR="${ROOT}/usr/share/alsa/ucm2/conf.d/sof-hda-dsp"
if [ -f "${HDA_UCM_DIR}/HiFi.conf" ]; then
    for UCM_MASTER in \
        "${HDA_UCM_DIR}/sof-hda-dsp.conf" \
        "${HDA_UCM_DIR}/sof-skl_hda_card.conf"
    do
        [ -d "$UCM_MASTER" ] && [ ! -L "$UCM_MASTER" ] && continue
        [ ! -L "$UCM_MASTER" ] || rm -f -- "$UCM_MASTER"
        u_base=$(basename -- "$UCM_MASTER")
        TMP_FILE=$(mktemp "${HDA_UCM_DIR}/.${u_base}.tmp.XXXXXX")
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
                printf '
SectionUseCase."HDMI1" {
	File "Hdmi.conf"
	Comment "HDMI/DisplayPort"
}
'
            fi
        } > "$TMP_FILE"
        chmod 0644 "$TMP_FILE"
        mv -f "$TMP_FILE" "$UCM_MASTER"
        TMP_FILE=""
        set_selinux_ctx "$UCM_MASTER" "" "u:object_r:cros_system_file:s0"
    done
fi

mkdir -p "${ROOT}/etc/cras"
[ ! -L "${ROOT}/etc/cras/dsp.ini" ] || rm -f -- "${ROOT}/etc/cras/dsp.ini"
TMP_FILE=$(mktemp "${ROOT}/etc/cras/.dsp.ini.tmp.XXXXXX")
cat << 'DSP' > "$TMP_FILE"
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
DSP

chmod 0644 "$TMP_FILE"
mv -f "$TMP_FILE" "${ROOT}/etc/cras/dsp.ini"
TMP_FILE=""
set_selinux_ctx "${ROOT}/etc/cras/dsp.ini" "" "u:object_r:cros_system_file:s0"
exit 0
