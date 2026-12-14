rex_assets_present() (
    root=${1%/}
    manifest="$root/etc/ml_core/.brunch-rex-files"
    [ ! -L "$manifest" ] || exit 1
    if [ -e "$manifest" ]; then
        [ -f "$manifest" ] && [ -s "$manifest" ] || exit 1
        while IFS= read -r file || [ -n "$file" ]; do
            rex_valid_path "$file" && [ -f "$root/$file" ] && [ -s "$root/$file" ] || exit 1
        done < "$manifest"
    fi
    set -- "$root"/usr/lib64/libopenvino_ir_frontend.so.*
    [ -s "$1" ] || exit 1
    for path in etc/openvino/plugins.xml etc/ml_core/stable_delegate_settings.json \
        etc/ml_core/cacher_stable_delegate_settings.json \
        usr/lib64/libopenvino.so usr/lib64/libopenvino_c.so \
        usr/lib64/libopenvino_intel_npu_plugin.so \
        usr/lib64/libze_intel_vpu.so usr/lib64/libze_loader.so.1 \
        usr/lib64/libtensorflowlite_intel_openvino_delegate.so usr/lib64/libnpu_driver_compiler.so
    do
        [ -s "$root/$path" ] || exit 1
    done
)

rex_stage_assets() (
    set -eu
    src=$1
    dest=$2
    cd "$src"
    for dir in etc/openvino etc/ml_core; do
        [ -d "$dir" ] && [ ! -L "$dir" ] || exit 1
        mkdir -p "$dest/etc"
        cp -a -- "$dir" "$dest/etc/" || exit 1
    done
    find usr/lib64 \( -type f -o -type l \) \( -name 'libopenvino*' -o \
        -name 'libze_intel_vpu*' -o -name '*stable_delegate*' -o \
        -name 'libtensorflowlite_intel_openvino_delegate.so*' -o \
        -name 'libze_loader.so*' -o -name 'libnpu_driver_compiler.so*' \) \
        -print > "$dest/.rex-libraries" || exit 1
    while IFS= read -r path; do
        mkdir -p "$dest/${path%/*}" || exit 1
        cp -a -- "$path" "$dest/$path" || exit 1
    done < "$dest/.rex-libraries"
    rm -- "$dest/.rex-libraries" || exit 1
    rex_assets_present "$dest"
)

rex_valid_version() {
    case "$1" in ''|*[!0-9.]*) return 1 ;; esac
    printf '%s\n' "$1" | grep -Eq '^[0-9]+\.[0-9]+\.[0-9]+$'
}

rex_valid_path() {
    case "$1" in *[!a-zA-Z0-9_./+-]*|*/.*|*//*|*/) return 1 ;; esac
    case "$1" in etc/openvino/*|etc/ml_core/*|usr/lib64/*) return 0 ;; *) return 1 ;; esac
}

rex_identity() (
    if [ -L "$1" ]; then
        link=$(readlink "$1") || exit 1
        case "$link" in ''|.|..|*[!a-zA-Z0-9_.+-]*) exit 1 ;; esac
        printf 'link=%s\n' "$link"
    else
        [ -f "$1" ] || exit 1
        hash=$(sha256sum < "$1") || exit 1
        printf '%s\n' "${hash%% *}"
    fi
)

rex_assets_current() (
    root=${1%/}
    version=$2
    receipt="$root/etc/ml_core/.brunch-rex-release"
    [ -s "$receipt" ] && [ ! -L "$receipt" ] && rex_assets_present "$root" || exit 1
    {
        IFS= read -r header && [ "$header" = "rex $version" ] || exit 1
        count=0
        while read -r owner identity path; do
            case "$owner" in managed|shared) ;; *) exit 1 ;; esac
            rex_valid_path "$path" && [ "$(rex_identity "$root/$path")" = "$identity" ] || exit 1
            count=$((count+1))
        done
        [ "$count" -gt 0 ] || exit 1
    } < "$receipt"
    [ -s "$root/etc/ml_core/.brunch-rex-files" ] &&
        [ "$(sed '1d;s/^[^ ]* [^ ]* //' "$receipt")" = "$(cat "$root/etc/ml_core/.brunch-rex-files")" ]
)

rex_install_assets() (
    set -eu
    src=$1
    root=${2%/}
    version=${3:-}
    if [ "$#" -lt 3 ] && [ -f "$root/etc/lsb-release" ]; then
        version=$(sed -n 's/^CHROMEOS_RELEASE_VERSION=//p' "$root/etc/lsb-release")
    fi
    [ -z "$version" ] || rex_valid_version "$version" || exit 1
    cd "$src" || exit 1
    rex_assets_present "$src" || exit 1
    receipt="$root/etc/ml_core/.brunch-rex-release"
    files="$root/etc/ml_core/.brunch-rex-files"
    for dir in "$root/etc" "$root/etc/ml_core" "$root/etc/openvino" "$root/usr" "$root/usr/lib64"; do
        [ ! -L "$dir" ] || exit 1
    done
    mkdir -p -m 0755 "$root/etc/ml_core" || exit 1
    work=$(mktemp -d "$root/etc/ml_core/.rex-install.XXXXXXXX") || exit 1
    tmp=''
    trap 'if [ -n "$tmp" ]; then rm -f -- "$tmp"; fi; rm -rf -- "$work"' EXIT
    trap 'exit 1' INT TERM
    find etc usr \( -type f -o -type l \) -print > "$work/unsorted" || exit 1
    LC_ALL=C sort "$work/unsorted" > "$work/files" || exit 1
    printf 'rex %s\n' "$version" > "$work/receipt" || exit 1
    : > "$work/write" || exit 1
    while IFS= read -r path; do
        rex_valid_path "$path" && [ -f "$path" ] || exit 1
        expected=$(rex_identity "$path") || exit 1
        dst="$root/$path"
        dir=${dst%/*}
        while [ "$dir" != "$root" ] && [ -n "$dir" ]; do
            [ ! -L "$dir" ] || exit 1
            dir=${dir%/*}
        done
        owner=managed
        if [ -e "$dst" ] || [ -L "$dst" ]; then
            current=$(rex_identity "$dst") || exit 1
            old=''
            if [ -s "$receipt" ] && [ ! -L "$receipt" ]; then
                old=$(awk -v p="$path" '$1=="managed" && $3==p {print $2; exit}' "$receipt")
            fi
            if [ "$current" = "$expected" ]; then
                if [ -z "$old" ]; then owner=shared; fi
            elif [ -n "$old" ] && [ "$old" = "$current" ] && [ -n "$version" ]; then
                printf '%s\n' "$path" >> "$work/write" || exit 1
            else
                echo "Incompatible existing rex asset: $dst" >&2; exit 1
            fi
        else
            printf '%s\n' "$path" >> "$work/write" || exit 1
        fi
        printf '%s %s %s\n' "$owner" "$expected" "$path" >> "$work/receipt" || exit 1
    done < "$work/files"
    while IFS= read -r path; do
        dst="$root/$path"
        dir=${dst%/*}
        mkdir -p -m 0755 -- "$dir" || exit 1
        tmp=$(mktemp "$dir/.rex-asset.XXXXXX") || exit 1
        if [ -L "$path" ]; then
            rm -f -- "$tmp" && ln -s -- "$(readlink "$path")" "$tmp" || exit 1
        else
            cp -p -- "$path" "$tmp" || exit 1
        fi
        mv -T -- "$tmp" "$dst" || exit 1
        tmp=''
        if [ -n "$root" ] && command -v setfattr >/dev/null 2>&1; then
            case "$path" in etc/*) type=cros_conf_file ;; *) type=cros_system_file ;; esac
            setfattr -h -n security.selinux -v "u:object_r:$type:s0" "$dst" || exit 1
            case "$path" in etc/*) setfattr -n security.selinux -v "u:object_r:cros_conf_file:s0" "$dir" || exit 1 ;; esac
        elif command -v restorecon >/dev/null 2>&1; then
            restorecon "$dir" "$dst" || exit 1
        fi
    done < "$work/write"
    if [ -n "$version" ] && [ -s "$receipt" ]; then
        while read -r owner identity path; do
            [ "$owner" = managed ] && rex_valid_path "$path" || continue
            grep -Fqx -- "$path" "$work/files" && continue
            if [ "$(rex_identity "$root/$path" 2>/dev/null)" = "$identity" ]; then
                rm -f -- "$root/$path" || exit 1
            fi
        done < "$receipt"
    fi
    chmod 0644 "$work/files" "$work/receipt" || exit 1
    setfattr -h -n security.selinux -v u:object_r:cros_conf_file:s0 "$work/files" "$work/receipt" || exit 1
    mv -T -- "$work/files" "$files" || exit 1
    if [ -n "$version" ]; then
        mv -T -- "$work/receipt" "$receipt" && rex_assets_current "$root" "$version" || exit 1
    else
        rex_assets_present "$root" || exit 1
    fi
)

rex_check_tree() (
    base=$1
    version=$2
    splash=$3
    [ -d "$base" ] && [ ! -L "$base" ] && [ ! -L "$splash" ] || exit 1
    grep -Fqx "DONOR_PLATFORM=$version" "$base/donor_meta.env" &&
        grep -Eq '^DONOR_BOARD=rex(-signed-[a-zA-Z0-9_-]+)?$' "$base/donor_meta.env" || exit 1
    for f in camera/usr/bin/cros_camera_service camera/usr/lib64/libcros_camera.so \
        camera/usr/lib64/libcros_camera_android_deps.so camera/usr/lib64/libcros_camera_device_config.so \
        camera/usr/share/cros-camera/g3_libs.squash camera/etc/camera/effects_config.json \
        dlc_entries/ml-core-dlc.entry dlc_entries/timeofday-dlc.entry \
        dlc_images/timeofday-dlc/package/dlc.img npu.tar.gz; do
        [ -s "$base/$f" ] && [ ! -L "$base/$f" ] || exit 1
    done
    for f in images_100_percent/boot_splash_frame01.png images_200_percent/boot_splash_frame01.png \
        splash_animation.json oobe_wallpaper.jpg; do
        [ -s "$splash/$f" ] && [ ! -L "$splash/$f" ] || exit 1
    done
)

rex_verify_members() (
    case "$2" in
        all) sha256sum -c "$1" >/dev/null; exit $? ;;
        camera) pattern='/(camera/|donor_meta\.env$)' ;;
        npu) pattern='/(npu\.tar\.gz|donor_meta\.env)$' ;;
        plus) pattern='/(dlc_entries/|dlc_images/|splash/|donor_meta\.env$)|  cbplus-bootsplash/|  time-of-day-' ;;
        *) exit 1 ;;
    esac
    grep -E "$pattern" "$1" | sha256sum -c - >/dev/null
)

rex_sealed() (
    cd "$1" || exit 1
    [ ! -L CONTENTS.sha256 ] && [ -s CONTENTS.sha256 ] &&
        [ -z "$(find . ! -type f ! -type d -print -quit)" ] || exit 1
    awk 'NF!=2 || length($1)!=64 || $1~/[^0-9a-f]/ || $2!~/^\.\/[a-zA-Z0-9+_.\/-]+$/ || $2~/\/\./ {exit 1}' CONTENTS.sha256 || exit 1
    [ "$(find . -type f ! -name CONTENTS.sha256 | LC_ALL=C sort)" = "$(cut -c 67- CONTENTS.sha256)" ] &&
        rex_verify_members CONTENTS.sha256 "${2:-all}"
)

# Only an unprovisioned install may use the stock stack. A pending
# transaction, broken pointer or partial legacy bundle must fail validation.
rex_unprovisioned() (
    rex_valid_version "$2" || exit 1
    [ -d "$1/packages" ] && [ ! -L "$1/packages" ] || exit 1
    for path in "$1/.brunch-update" "$1/packages/rex-current-$2"; do
        [ ! -e "$path" ] && [ ! -L "$path" ] || exit 1
    done
    legacy=$1/packages/cbplus-donor
    [ ! -L "$legacy" ] || exit 1
    [ -e "$legacy" ] || exit 0
    [ -d "$legacy" ] || exit 1
    entry=$(find "$legacy" -mindepth 1 -print -quit) || exit 1
    [ -z "$entry" ]
)

rex_bundle() (
    packages=$1
    version=$2
    rex_valid_version "$version" || exit 1
    [ -d "$packages" ] && [ ! -L "$packages" ] || exit 1
    ptr=$packages/rex-current-$version
    if [ -e "$ptr" ] || [ -L "$ptr" ]; then
        [ -f "$ptr" ] && [ ! -L "$ptr" ] || exit 1
        token=$(cat "$ptr") || exit 1
        case "$token" in *[!a-zA-Z0-9]*|'') exit 1 ;; esac
        [ "${#token}" -eq 8 ] || exit 1
        base=$packages/rex-bundle-$version-$token
        rex_check_tree "$base" "$version" "$base/splash" && rex_sealed "$base" "${3:-all}" || exit 1
    else
        base=$packages/cbplus-donor
        rex_check_tree "$base" "$version" "$packages/cbplus-bootsplash" || exit 1
        legacy=$packages/../patches/packages/rex-legacy.sha256
        [ -s "$legacy" ] && [ ! -L "$legacy" ] &&
            (cd "$packages" && rex_verify_members "$legacy" "${3:-all}") || exit 1
    fi
    printf '%s\n' "$base"
)
rex_cached_archive() (
    base=$(rex_bundle "$1" "$2" "${3:-all}") || exit 1
    printf '%s\n' "$base/npu.tar.gz"
)
