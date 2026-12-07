#!/bin/sh
# Apply CRAS Deep V-Scoop speaker EQ profile.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

OPTIONS="${1:-}"
case ",${OPTIONS}," in
    *,speaker_eq_drc,*) exit 0 ;;
esac

printf 'brunch: 99-speaker-eq: applying Deep V-Scoop (-3dB extra on 500Hz-2kHz)\n'

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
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

for UCM in \
    "${ROOT}/usr/share/alsa/ucm2/conf.d/sof-hda-dsp/HiFi.conf" \
    "${ROOT}/usr/share/alsa/ucm2/Intel/sof-hda-dsp/HiFi.conf" \
    "${ROOT}/usr/share/alsa/ucm2/HDA/HiFi-analog.conf"
do
    if [ -f "$UCM" ] && [ ! -L "$UCM" ] && ! grep -Eq '^[[:space:]]*DspName[[:space:]]+"speaker_eq"' "$UCM"; then
        ucm_dir=$(dirname -- "$UCM")
        TMP_FILE=$(mktemp "${ucm_dir}/.HiFi.conf.tmp.XXXXXX")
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
        ' "$UCM" > "$TMP_FILE" && [ -s "$TMP_FILE" ]; then
            chmod 0644 "$TMP_FILE"
            set_selinux_ctx "$TMP_FILE" "" "u:object_r:cros_usr_dirs:s0"
            mv -f -- "$TMP_FILE" "$UCM"
            TMP_FILE=""
        else
            rm -f -- "$TMP_FILE" 2>/dev/null || true
            TMP_FILE=""
        fi
    fi
done

HDA_UCM_DIR="${ROOT}/usr/share/alsa/ucm2/conf.d/sof-hda-dsp"
if [ -f "${HDA_UCM_DIR}/HiFi.conf" ]; then
    for UCM_MASTER in \
        "${HDA_UCM_DIR}/sof-hda-dsp.conf" \
        "${HDA_UCM_DIR}/sof-skl_hda_card.conf"
    do
        [ -d "$UCM_MASTER" ] && [ ! -L "$UCM_MASTER" ] && continue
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
                printf '\nSectionUseCase."HDMI1" {\n\tFile "Hdmi.conf"\n\tComment "HDMI/DisplayPort"\n}\n'
            fi
        } > "$TMP_FILE"
        chmod 0644 "$TMP_FILE"
        set_selinux_ctx "$TMP_FILE" "" "u:object_r:cros_usr_dirs:s0"
        [ -L "$UCM_MASTER" ] && [ -d "$UCM_MASTER" ] && rm -f -- "$UCM_MASTER"
        mv -f -- "$TMP_FILE" "$UCM_MASTER"
        TMP_FILE=""
    done
fi

mkdir -p "${ROOT}/etc/cras"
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
DSP

chmod 0644 "$TMP_FILE"
REF_CRAS="${ROOT}/etc/cras/board.ini"
[ -f "$REF_CRAS" ] || REF_CRAS="${ROOT}/etc/init/cras.conf"
set_selinux_ctx "$TMP_FILE" "$REF_CRAS" "u:object_r:cros_conf_file:s0"
dst_dsp="${ROOT}/etc/cras/dsp.ini"
[ -L "$dst_dsp" ] && [ -d "$dst_dsp" ] && rm -f -- "$dst_dsp"
mv -f -- "$TMP_FILE" "$dst_dsp"
TMP_FILE=""
exit 0
