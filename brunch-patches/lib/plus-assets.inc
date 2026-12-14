run_dlc_metadata_util() { target_tool /usr/bin/dlc_metadata_util "$@"; }
get_dlc_meta_fields() {
    _gm_id="$1"
    _gm_root="$2"
    _gm_cache="$3"
    _gm_json=""
    _gm_img_json="${_gm_root}/opt/google/dlc/${_gm_id}/package/imageloader.json"
    if [ -f "$_gm_img_json" ] && [ ! -L "$_gm_img_json" ]; then
        _gm_json=$(cat -- "$_gm_img_json" 2>/dev/null || printf '')
    fi
    if [ -z "$_gm_json" ] && [ -d "${_gm_root}/opt/google/dlc" ]; then
        _gm_json=$(run_dlc_metadata_util --metadata_dir="${_gm_root}/opt/google/dlc" --get --id="$_gm_id" 2>/dev/null || printf '')
    fi
    if [ -z "$_gm_json" ] && [ -n "$_gm_cache" ] && [ -f "${_gm_cache}/dlc_entries/${_gm_id}.entry" ] && [ ! -L "${_gm_cache}/dlc_entries/${_gm_id}.entry" ]; then
        _gm_json=$(cat -- "${_gm_cache}/dlc_entries/${_gm_id}.entry" 2>/dev/null || printf '')
    fi
    [ -n "$_gm_json" ] || return 1

    printf '%s\n' "$_gm_json" | target_tool /usr/bin/jq -er '
        (.manifest // .) |
        [(.scaled | if . then 1 else 0 end),
         (."preload-allowed" | if . then 1 else 0 end),
         (has("artifacts-meta") | if . then 1 else 0 end),
         .size, ."image-sha256-hash"] | map(tostring) | join(" ")'
}

install_dlc_images() {
    [ -d "$DONOR_CACHE" ] || return 1

    for dimg in "$DONOR_CACHE"/dlc_images/*/package/dlc.img; do
        [ -s "$dimg" ] && [ ! -L "$dimg" ] || continue
        did=${dimg%/package/dlc.img}; did=${did##*/}
        case "$did" in ''|.*|-*|*[!A-Za-z0-9_-]*) return 1 ;; esac
        fields=$(get_dlc_meta_fields "$did" "$ROOT" "$DONOR_CACHE") || return 1
        expected=${fields##* }
        [ "${#expected}" = 64 ] && [ "$(sha256sum < "$dimg")" = "$expected  -" ] ||
            { echo "Invalid preload $did" >&2; return 1; }
        seed=$ROOT/usr/share/brunch/preload/$did
        ensure_dir_ctx "$seed" u:object_r:cros_usr_dirs:s0
        ensure_workdir
        printf '%s\n' "$expected" > "$WORK_DIR/image.sha256"
        atomic_install_file "$dimg" "$seed/dlc.img" 0644 "" u:object_r:cros_system_file:s0
        atomic_install_file "$WORK_DIR/image.sha256" "$seed/sha256" 0644 "" u:object_r:cros_system_file:s0
    done
}

install_cached_dlc_assets() {
    [ -d "$DONOR_CACHE" ] || return 0

    if [ -d "${DONOR_CACHE}/dlc_entries" ]; then
        dlc_dir="${ROOT}/opt/google/dlc"
        run_priv mkdir -p -- "$dlc_dir"
        ensure_workdir
        existing_dlcs=$(run_dlc_metadata_util --metadata_dir="$dlc_dir" --list) || return 1
        stage_dlc=$(mktemp -d "${WORK_DIR}/dlc_stage.XXXXXX")
        cp -a -- "${dlc_dir}/." "${stage_dlc}/"
        stage_dirty=0

        for entry_file in "${DONOR_CACHE}/dlc_entries/"*.entry; do
            [ -f "$entry_file" ] && [ ! -L "$entry_file" ] || continue
            ebase=$(basename -- "$entry_file")
            dlc_id=${ebase%.entry}
            case "$dlc_id" in
                ''|-*|*[!A-Za-z0-9._-]*) continue ;;
            esac

            case "$existing_dlcs" in
                *"\"${dlc_id}\""*)
                    [ "$dlc_id" = timeofday-dlc ] || continue
                    run_dlc_metadata_util --metadata_dir="$dlc_dir" --get --id="$dlc_id" > "$WORK_DIR/existing.entry" || return 1
                    [ "$(sha256sum < "$WORK_DIR/existing.entry")" = "$(sha256sum < "$entry_file")" ] && continue
                    ;;
            esac

            run_dlc_metadata_util --metadata_dir="$stage_dlc" --set --id="$dlc_id" --file="$entry_file" >/dev/null ||
                { echo "Could not register DLC $dlc_id" >&2; return 1; }
            stage_dirty=1
        done

        if [ "$stage_dirty" -eq 1 ]; then
            for ms in "${stage_dlc}/_metadata_"*; do
                [ -f "$ms" ] && [ ! -L "$ms" ] || continue
                msb=$(basename -- "$ms")
                atomic_install_file "$ms" "${dlc_dir}/${msb}" 0644 "${dlc_dir}/_powerwash_safe_" "u:object_r:cros_system_file:s0"
            done
            for old_ms in "${dlc_dir}/_metadata_"*; do
                [ -f "$old_ms" ] && [ ! -L "$old_ms" ] || continue
                old_b=$(basename -- "$old_ms")
                [ -f "${stage_dlc}/${old_b}" ] || run_priv rm -f -- "$old_ms"
            done
        fi

        for sf in "${dlc_dir}/_metadata_"*; do
            [ -f "$sf" ] && [ ! -L "$sf" ] || continue
            run_priv chown 0:0 -- "$sf"
            run_priv chmod 0644 -- "$sf"
            restore_selinux "$sf" "${dlc_dir}/_powerwash_safe_" "u:object_r:cros_system_file:s0"
        done
    fi

    install_dlc_images
}

