# Shared by the cbplus donor importer and the generated standalone updater.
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
    # The OpenVINO delegate loads the compiler and Level Zero backend dynamically.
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
    # Preflight the whole set. Only replace a previously managed, unmodified file.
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
    mv -T -- "$work/files" "$files" || exit 1
    if [ -n "$version" ]; then
        mv -T -- "$work/receipt" "$receipt" && rex_assets_current "$root" "$version" || exit 1
    else
        rex_assets_present "$root" || exit 1
    fi
)

# ROOT-C stores a version-specific archive. Older installs ship one in the full cbplus donor cache.
rex_cached_archive() (
    packages=$1
    version=$2
    rex_valid_version "$version" || exit 1
    archive="$packages/rex-libs-$version.tar.gz"
    if [ ! -f "$archive" ]; then
        meta="$packages/cbplus-donor/donor_meta.env"
        grep -Eq '^DONOR_BOARD=rex(-signed-[a-zA-Z0-9_-]+)?$' "$meta" 2>/dev/null &&
            grep -Fqx "DONOR_PLATFORM=$version" "$meta" || exit 1
        archive="$packages/cbplus-donor/npu.tar.gz"
    fi
    [ -s "$archive" ] && [ ! -L "$archive" ] && printf '%s\n' "$archive"
)
