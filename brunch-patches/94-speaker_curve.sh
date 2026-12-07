#!/bin/sh
# Configure CRAS sof-hda-dsp speaker volume curves safely without path traversal.

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="$TARGET_ROOT"
    while [ "${ROOT%/}" != "$ROOT" ]; do ROOT="${ROOT%/}"; done
    [ "$TARGET_ROOT" = "/" ] && LIVE="${BRUNCH_LIVE:-1}" || LIVE="${BRUNCH_LIVE:-0}"
elif [ -d /roota/etc ]; then
    ROOT="/roota"
    LIVE="${BRUNCH_LIVE:-0}"
else
    ROOT=""
    LIVE="${BRUNCH_LIVE:-1}"
fi

CRAS_DIR="${ROOT}/etc/cras"
[ ! -L "$CRAS_DIR" ] || { printf 'ERROR: Refusing symlink %s\n' "$CRAS_DIR" >&2; exit 1; }
mkdir -p -- "${CRAS_DIR}"

TMP_CFG=""
cleanup() { [ -n "${TMP_CFG:-}" ] && rm -f -- "$TMP_CFG" || true; }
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

write_speaker_curve() {
    cat << 'EOF'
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
EOF
}

write_default_curve() {
    cat << 'EOF'
volume_curve = simple_step
volume_step = 50
max_volume = 0
EOF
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

TMP_CFG=$(mktemp "${CRAS_DIR}/.sof-hda-dsp.tmp.XXXXXX")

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
        "Headphone" \
        "Headphones" \
        "Headphone Jack" \
        "Headphone Mic Jack" \
        "Headset" \
        "Line Out" \
        "External Mic" \
        "HDMI" \
        "HDMI/DP" \
        "HDMI1" \
        "HDMI2" \
        "HDMI3" \
        "HDMI4" \
        "HDMI / DisplayPort" \
        "DisplayPort" \
        "USB" \
        "Bluetooth"
    do
        printf '[%s]\n' "$ext_node"
        write_default_curve
        printf '\n'
    done
} > "${TMP_CFG}"

chmod 0644 "${TMP_CFG}"
set_selinux_ctx "${TMP_CFG}" "" "u:object_r:cros_conf_file:s0"
mv -f -- "${TMP_CFG}" "${CRAS_DIR}/sof-hda-dsp"
TMP_CFG=""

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
            mkdir -m 0755 -- "$cur" || { IFS=$old_ifs; set +f; return 0; }
            set_selinux_ctx "$cur" "" "u:object_r:cros_conf_file:s0"
        fi
    done
    IFS=$old_ifs
    set +f

    dst_f="${cur}/sof-hda-dsp"
    TMP_CFG=$(mktemp "${cur}/.sof-hda-dsp.tmp.XXXXXX")
    cp -f -- "${CRAS_DIR}/sof-hda-dsp" "$TMP_CFG"
    chmod 0644 "$TMP_CFG"
    set_selinux_ctx "$TMP_CFG" "${CRAS_DIR}/sof-hda-dsp" "u:object_r:cros_conf_file:s0"
    mv -f -- "$TMP_CFG" "$dst_f"
    TMP_CFG=""
}

for dir in "${CRAS_DIR}"/*/; do
    [ -d "${dir%/}" ] && [ ! -L "${dir%/}" ] || continue
    sub_b=$(basename -- "${dir%/}")
    install_curve_to_subdir "$sub_b"
done

YAML_CFG="${ROOT}/usr/share/chromeos-config/yaml/config.yaml"
if [ -f "${YAML_CFG}" ]; then
    subdirs=$(awk '/^[ \t]*cras-config-dir:[ \t]*/ { sub(/#.*/, ""); sub(/^[ \t]*cras-config-dir:[ \t]*/, ""); gsub(/["'\''\r \t]/, ""); if ($0 != "" && !seen[$0]++) print $0 }' "${YAML_CFG}")
    while IFS= read -r subdir; do
        [ -n "${subdir}" ] || continue
        install_curve_to_subdir "$subdir"
    done <<EOF
$subdirs
EOF
fi

if [ "${LIVE}" -eq 1 ]; then
    for cfg_file in /run/chromeos-config/v1/chromeos/configs/*/audio/main/cras-config-dir; do
        [ -r "$cfg_file" ] || continue
        IFS= read -r subdir < "$cfg_file" 2>/dev/null || subdir=""
        install_curve_to_subdir "$subdir"
    done
fi

if [ "${LIVE}" -eq 1 ] && command -v restart >/dev/null 2>&1; then
    restart cras 2>/dev/null || true
fi

exit 0
