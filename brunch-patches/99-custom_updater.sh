#!/bin/sh
# Install pure POSIX sh hardened auto-updater (/usr/share/brunch-updater/update and /usr/sbin/update).

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

if [ -n "${TARGET_ROOT:-}" ]; then
    ROOT="${TARGET_ROOT%/}"
elif [ -d /roota/etc ]; then
    ROOT="/roota"
else
    ROOT=""
fi

ret=0
mark_err() { ret=$((ret | $1)); }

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

REF_BIN="${ROOT}/usr/bin/mawk"
[ -f "$REF_BIN" ] || REF_BIN="${ROOT}/bin/sh"
REF_INIT="${ROOT}/etc/init/cras.conf"
[ -f "$REF_INIT" ] || REF_INIT="${ROOT}/etc/init/ui.conf"

write_update_script() {
    target="$1"
    t_dir=$(dirname -- "$target")
    t_base=$(basename -- "$target")
    mkdir -p "$t_dir"
    TMP_FILE=$(mktemp "${t_dir}/.${t_base}.tmp.XXXXXX")
    cat << 'UPDATER_EOF' > "$TMP_FILE"
#!/bin/sh
# Pure POSIX sh Hardened Auto-Updater for ASUS X1607CA (jihanum/brunch-x1607ca + volteer).
# Uses only POSIX /bin/sh, awk, sed, bsdtar, curl, sha1sum, sha256sum, cgpt, pv (no Python, Bash, or /usr/local).

set -eu
(set -o pipefail) 2>/dev/null && set -o pipefail
umask 022

export PATH="/usr/sbin:/usr/bin:/sbin:/bin"

GITHUB_REPO="jihanum/brunch-x1607ca"
REQUIRE_RECOVERY_SHA1="true" 

STATE_DIR="${BRUNCH_UPDATER_STATE_DIR:-/mnt/stateful_partition/brunch/updater}"
WORK_DIR="${STATE_DIR}/tmp"
MNT_CHECK="${STATE_DIR}/mnt_verify"
BRUNCH_STAGING_DIR="${BRUNCH_UPDATER_STAGING_DIR:-/mnt/stateful_partition/unencrypted/brunch_updater}"
STATE_FILE="${STATE_DIR}/version_state.env"
LOG_FILE="${STATE_DIR}/updater.log"
LOCK_FILE="${BRUNCH_UPDATER_LOCK_FILE:-/run/brunch_updater.lock}"

get_lsb_val() {
    file="$1"
    key="$2"
    default_val="$3"
    val=""
    if [ -f "$file" ]; then
        val=$(awk -F= -v k="$key" '
            $1 == k {
                v = substr($0, length(k) + 2)
                gsub(/[\r\n"\047]/, "", v)
                if (v != "") { print v; exit }
            }
        ' "$file" 2>/dev/null || true)
    fi
    if [ -n "$val" ]; then
        printf '%s\n' "$val"
    else
        printf '%s\n' "$default_val"
    fi
}

CROS_BOARD="${BRUNCH_UPDATER_BOARD:-$(get_lsb_val /etc/lsb-release "CHROMEOS_RELEASE_BOARD" "volteer")}"
CROS_BOARD="${CROS_BOARD%%-*}"
[ -n "$CROS_BOARD" ] || CROS_BOARD="volteer"
CROS_CHANNEL="${BRUNCH_UPDATER_CHANNEL:-$(get_lsb_val /etc/lsb-release "CHROMEOS_RELEASE_TRACK" "stable-channel")}"
CROS_CHANNEL="${CROS_CHANNEL%-channel}"
[ -n "$CROS_CHANNEL" ] || CROS_CHANNEL="stable"

parse_brunch_info() {
    awk -v raw="${1:-}" '
    function is_leap(y) {
        return ((y % 4 == 0 && y % 100 != 0) || (y % 400 == 0))
    }
    function valid_date(d,    y, m, day, mdays) {
        if (length(d) != 8 || d !~ /^20[0-9][0-9][0-9][0-9][0-9][0-9]$/) return 0
        y = substr(d, 1, 4) + 0
        m = substr(d, 5, 2) + 0
        day = substr(d, 7, 2) + 0
        if (m < 1 || m > 12 || day < 1) return 0
        if (m == 2) mdays = is_leap(y) ? 29 : 28
        else if (m == 4 || m == 6 || m == 9 || m == 11) mdays = 30
        else mdays = 31
        return (day <= mdays)
    }
    END {
        milestone = "0"
        s = raw
        while (match(s, /r[0-9][0-9][0-9]?/)) {
            pre = (RSTART > 1) ? substr(s, RSTART - 1, 1) : ""
            post = (RSTART + RLENGTH <= length(s)) ? substr(s, RSTART + RLENGTH, 1) : ""
            if (pre !~ /[a-zA-Z0-9]/ && post !~ /[0-9]/) {
                milestone = substr(s, RSTART + 1, RLENGTH - 1)
                break
            }
            s = substr(s, RSTART + 1)
        }
        best_date = "0"
        s = raw
        while (match(s, /20[0-9][0-9][0-9][0-9][0-9][0-9]/)) {
            cand = substr(s, RSTART, 8)
            if (valid_date(cand)) {
                best_date = cand
            }
            s = substr(s, RSTART + 1)
        }
        printf "%s|%s\n", milestone, best_date
    }' </dev/null
}

is_newer_version() {
    awk -v a="$1" -v b="$2" 'BEGIN {
        if (a == b) exit 1
        na = split(a, pa, ".")
        nb = split(b, pb, ".")
        m = (na > nb) ? na : nb
        for (i = 1; i <= m; i++) {
            va = (i <= na && pa[i] ~ /^[0-9]+$/) ? pa[i] + 0 : 0
            vb = (i <= nb && pb[i] ~ /^[0-9]+$/) ? pb[i] + 0 : 0
            if (va > vb) exit 0
            if (va < vb) exit 1
        }
        exit 1
    }'
}

sanitize_state_val() {
    printf '%s' "$1" | tr -cd 'A-Za-z0-9._+-'
}

load_state_file() {
    sf="$1"
    [ -f "$sf" ] && [ ! -L "$sf" ] || return 0
    while IFS= read -r line; do
        case "$line" in
            ''|\#*) continue ;;
            *=*)
                k="${line%%=*}"
                v="${line#*=}"
                v=$(printf '%s' "$v" | tr -d '"'\''\r\n' | tr -cd 'A-Za-z0-9._+-')
                case "$k" in
                    RECORDED_CROS_MILESTONE) RECORDED_CROS_MILESTONE="$v" ;;
                    RECORDED_CROS_PLATFORM_VERSION) RECORDED_CROS_PLATFORM_VERSION="$v" ;;
                    RECORDED_BRUNCH_RELEASE) RECORDED_BRUNCH_RELEASE="$v" ;;
                    RECORDED_BRUNCH_MILESTONE) RECORDED_BRUNCH_MILESTONE="$v" ;;
                    RECORDED_BRUNCH_DATE) RECORDED_BRUNCH_DATE="$v" ;;
                esac
                ;;
        esac
    done < "$sf"
    return 0
}

parse_github_release_json() {
    awk '
    { buf = buf $0 "\n" }
    function skip_ws() {
        while (pos <= len && substr(buf, pos, 1) ~ /[ \t\r\n]/) pos++
    }
    function read_str(    out, ch, esc) {
        if (substr(buf, pos, 1) != "\"") return ""
        pos++
        out = ""
        while (pos <= len) {
            ch = substr(buf, pos, 1)
            pos++
            if (ch == "\"") break
            if (ch == "\\") {
                esc = substr(buf, pos, 1)
                pos++
                if (esc == "n") out = out "\n"
                else if (esc == "r") out = out "\r"
                else if (esc == "t") out = out "\t"
                else out = out esc
            } else {
                out = out ch
            }
        }
        return out
    }
    function read_num(    s) {
        s = ""
        while (pos <= len && substr(buf, pos, 1) ~ /[0-9.-]/) {
            s = s substr(buf, pos, 1)
            pos++
        }
        return s
    }
    function skip_val(    ch, d) {
        skip_ws()
        ch = substr(buf, pos, 1)
        if (ch == "\"") {
            read_str()
            return
        }
        if (ch == "{" || ch == "[") {
            d = 0
            while (pos <= len) {
                ch = substr(buf, pos, 1)
                if (ch == "\"") { read_str(); continue }
                if (ch == "{" || ch == "[") d++
                else if (ch == "}" || ch == "]") {
                    d--
                    pos++
                    if (d <= 0) break
                    continue
                }
                pos++
            }
            return
        }
        while (pos <= len && substr(buf, pos, 1) !~ /[,\]\} \t\r\n]/) pos++
    }
    function parse_asset_obj(    k, a_name, a_url, a_size, a_dig, ch, score) {
        pos++
        a_name = ""; a_url = ""; a_size = "0"; a_dig = ""
        while (pos <= len) {
            skip_ws()
            ch = substr(buf, pos, 1)
            if (ch == "}") { pos++; break }
            if (ch == ",") { pos++; continue }
            if (ch != "\"") { pos++; continue }
            k = read_str()
            skip_ws()
            if (substr(buf, pos, 1) == ":") pos++
            skip_ws()
            if (k == "name" && substr(buf, pos, 1) == "\"") a_name = read_str()
            else if (k == "browser_download_url" && substr(buf, pos, 1) == "\"") a_url = read_str()
            else if (k == "digest" && substr(buf, pos, 1) == "\"") a_dig = read_str()
            else if (k == "size") a_size = read_num()
            else skip_val()
        }
        if (a_name ~ /\.tar\.gz$/) {
            score = (tolower(a_name) ~ /^brunch/) ? 2 : 1
            if (score > best_score) {
                best_score = score
                best_name = a_name
                best_url = a_url
                best_size = (a_size ~ /^[0-9]+$/) ? a_size : "0"
                best_dig = a_dig
            }
        }
    }
    END {
        len = length(buf)
        pos = 1
        tag = ""; rel_name = ""; body = ""
        best_score = 0; best_name = ""; best_url = ""; best_size = "0"; best_dig = ""
        skip_ws()
        if (substr(buf, pos, 1) != "{") exit 1
        pos++
        while (pos <= len) {
            skip_ws()
            c = substr(buf, pos, 1)
            if (c == "}") break
            if (c == ",") { pos++; continue }
            if (c != "\"") { pos++; continue }
            key = read_str()
            skip_ws()
            if (substr(buf, pos, 1) == ":") pos++
            skip_ws()
            if (key == "tag_name" && substr(buf, pos, 1) == "\"") tag = read_str()
            else if (key == "name" && substr(buf, pos, 1) == "\"") rel_name = read_str()
            else if (key == "body" && substr(buf, pos, 1) == "\"") body = read_str()
            else if (key == "assets" && substr(buf, pos, 1) == "[") {
                pos++
                while (pos <= len) {
                    skip_ws()
                    ac = substr(buf, pos, 1)
                    if (ac == "]") { pos++; break }
                    if (ac == ",") { pos++; continue }
                    if (ac == "{") parse_asset_obj()
                    else skip_val()
                }
            } else {
                skip_val()
            }
        }
        if (tag == "" || best_url == "") exit 1
        body_sha = ""
        if (match(body, /release_sha256sum=[0-9a-fA-F]+/) && RLENGTH == 82) {
            body_sha = tolower(substr(body, RSTART + 18, 64))
        }
        asset_sha = ""
        if (index(best_dig, "sha256:") == 1) {
            asset_sha = tolower(substr(best_dig, 8))
        }
        if (body_sha != "" && asset_sha != "" && body_sha != asset_sha) {
            print "ERR_DIGEST_MISMATCH"
            exit 2
        }
        final_sha = (body_sha != "") ? body_sha : asset_sha
        if (length(final_sha) != 64 || final_sha !~ /^[0-9a-f]+$/) {
            print "ERR_NO_VALID_SHA256"
            exit 3
        }
        gsub(/[|\r\n]/, " ", tag)
        gsub(/[|\r\n]/, " ", rel_name)
        gsub(/[|\r\n]/, " ", best_name)
        printf "%s|%s|%s|%s|%s %s %s\n", tag, best_url, best_size, final_sha, tag, rel_name, best_name
    }'
}

parse_recovery_sources() {
    rec_json="$1"
    cros_html="$2"
    board="$3"
    channel="$4"
    target_ms="$5"
    dash_json="${6:-}"

    res=$(awk -v board="$board" -v chan="$channel" -v ms="$target_ms" '
    { buf = buf $0 "\n" }
    function skip_ws() {
        while (pos <= len && substr(buf, pos, 1) ~ /[ \t\r\n]/) pos++
    }
    function read_str(    out, ch, esc) {
        if (substr(buf, pos, 1) != "\"") return ""
        pos++
        out = ""
        while (pos <= len) {
            ch = substr(buf, pos, 1)
            pos++
            if (ch == "\"") break
            if (ch == "\\") {
                esc = substr(buf, pos, 1)
                pos++
                out = out esc
            } else {
                out = out ch
            }
        }
        return out
    }
    function read_num(    s) {
        s = ""
        while (pos <= len && substr(buf, pos, 1) ~ /[0-9.-]/) {
            s = s substr(buf, pos, 1)
            pos++
        }
        return s
    }
    function skip_val(    ch, d) {
        skip_ws()
        ch = substr(buf, pos, 1)
        if (ch == "\"") { read_str(); return }
        if (ch == "{" || ch == "[") {
            d = 0
            while (pos <= len) {
                ch = substr(buf, pos, 1)
                if (ch == "\"") { read_str(); continue }
                if (ch == "{" || ch == "[") d++
                else if (ch == "}" || ch == "]") {
                    d--; pos++
                    if (d <= 0) break
                    continue
                }
                pos++
            }
            return
        }
        while (pos <= len && substr(buf, pos, 1) !~ /[,\]\} \t\r\n]/) pos++
    }
    function ver_gt(a, b,    pa, pb, na, nb, m, i, va, vb) {
        na = split(a, pa, ".")
        nb = split(b, pb, ".")
        m = (na > nb) ? na : nb
        for (i = 1; i <= m; i++) {
            va = (i <= na && pa[i] ~ /^[0-9]+$/) ? pa[i] + 0 : 0
            vb = (i <= nb && pb[i] ~ /^[0-9]+$/) ? pb[i] + 0 : 0
            if (va > vb) return 1
            if (va < vb) return 0
        }
        return 0
    }
    function parse_obj(    k, u, cv, pv, chn, chn_norm, chn_want, sha, fsz, c) {
        pos++
        u = ""; cv = ""; pv = ""; chn = ""; sha = ""; fsz = "0"
        while (pos <= len) {
            skip_ws()
            c = substr(buf, pos, 1)
            if (c == "}") { pos++; break }
            if (c == ",") { pos++; continue }
            if (c != "\"") { pos++; continue }
            k = read_str()
            skip_ws()
            if (substr(buf, pos, 1) == ":") pos++
            skip_ws()
            if (k == "url" && substr(buf, pos, 1) == "\"") u = read_str()
            else if (k == "chrome_version" && substr(buf, pos, 1) == "\"") cv = read_str()
            else if (k == "version" && substr(buf, pos, 1) == "\"") pv = read_str()
            else if (k == "channel" && substr(buf, pos, 1) == "\"") chn = read_str()
            else if (k == "sha1" && substr(buf, pos, 1) == "\"") sha = read_str()
            else if (k == "filesize" || k == "file_size" || k == "zipfilesize") fsz = read_num()
            else skip_val()
        }
        chn_want = tolower(chan); sub(/-channel$/, "", chn_want)
        chn_norm = tolower(chn); sub(/-channel$/, "", chn_norm)
        if (index(u, "_" board "_recovery_") > 0 &&
            (cv == ms || index(cv, ms ".") == 1) &&
            (chn_norm == chn_want || index(tolower(u), "_recovery_" chn_want "-channel_") > 0) &&
            pv != "") {
            if (best_pv == "" || ver_gt(pv, best_pv)) {
                best_pv = pv; best_url = u; best_sha = sha
                best_fsz = (fsz ~ /^[0-9]+$/) ? fsz : "0"
            }
        }
    }
    END {
        len = length(buf)
        pos = 1
        best_pv = ""; best_url = ""; best_sha = ""; best_fsz = "0"
        skip_ws()
        if (substr(buf, pos, 1) != "[") exit 1
        pos++
        while (pos <= len) {
            skip_ws()
            c = substr(buf, pos, 1)
            if (c == "]") break
            if (c == ",") { pos++; continue }
            if (c == "{") parse_obj()
            else skip_val()
        }
        if (best_url != "") {
            printf "recovery2.json|%s|%s|%s|%s\n", best_url, best_pv, best_sha, best_fsz
            exit 0
        }
        exit 1
    }' "$rec_json" 2>/dev/null || true)

    if [ -n "$res" ]; then
        printf '%s\n' "$res"
        return 0
    fi

    if [ -s "$cros_html" ]; then
        res=$(awk -v board="$board" -v chan="$channel" -v ms="$target_ms" '
        { buf = buf $0 " " }
        function ver_gt(a, b,    pa, pb, na, nb, m, i, va, vb) {
            na = split(a, pa, ".")
            nb = split(b, pb, ".")
            m = (na > nb) ? na : nb
            for (i = 1; i <= m; i++) {
                va = (i <= na && pa[i] ~ /^[0-9]+$/) ? pa[i] + 0 : 0
                vb = (i <= nb && pb[i] ~ /^[0-9]+$/) ? pb[i] + 0 : 0
                if (va > vb) return 1
                if (va < vb) return 0
            }
            return 0
        }
        function has_word(txt, w,    s, pre, post) {
            s = txt
            while (match(s, w)) {
                pre = (RSTART > 1) ? substr(s, RSTART - 1, 1) : ""
                post = (RSTART + RLENGTH <= length(s)) ? substr(s, RSTART + RLENGTH, 1) : ""
                if (pre !~ /[0-9A-Za-z_]/ && post !~ /[0-9A-Za-z_]/) return 1
                s = substr(s, RSTART + 1)
            }
            return 0
        }
        END {
            chn_want = tolower(chan); sub(/-channel$/, "", chn_want)
            url_re = "^https://dl\\.google\\.com/dl/edgedl/chromeos/recovery/chromeos_[0-9.]+_" board "_recovery_" chn_want "-channel_[^[:space:]\"\047<>]+\\.bin\\.zip$"
            best_pv = ""; best_url = ""
            s = buf
            while (match(s, /<[Aa][[:space:]][^>]*>/)) {
                tag = substr(s, RSTART, RLENGTH)
                rest = substr(s, RSTART + RLENGTH)
                end_pos = match(rest, /<\/[Aa]>/)
                if (end_pos == 0) break
                inner = substr(rest, 1, RSTART - 1)
                s = substr(rest, RSTART + RLENGTH)
                href = ""
                if (match(tag, /[Hh][Rr][Ee][Ff]="[^"]*"/)) {
                    href = substr(tag, RSTART + 6, RLENGTH - 7)
                } else if (match(tag, /[Hh][Rr][Ee][Ff]=\047[^\047]*\047/)) {
                    href = substr(tag, RSTART + 6, RLENGTH - 7)
                }
                if (href !~ url_re) continue
                gsub(/<[^>]*>/, " ", inner)
                if (!has_word(inner, ms)) continue
                tmp = href
                sub(/^.*\/chromeos_/, "", tmp)
                sub("_" board "_recovery_.*$", "", tmp)
                if (tmp ~ /^[0-9.]+$/ && (best_pv == "" || ver_gt(tmp, best_pv))) {
                    best_pv = tmp; best_url = href
                }
            }
            if (best_url != "") {
                printf "cros.tech|%s|%s||0\n", best_url, best_pv
                exit 0
            }
            exit 1
        }' "$cros_html" 2>/dev/null || true)
        if [ -n "$res" ]; then
            printf '%s\n' "$res"
            return 0
        fi
    fi

    if [ -n "$dash_json" ] && [ -s "$dash_json" ]; then
        awk -v board="$board" -v chan="$channel" -v ms="$target_ms" '
        { buf = buf $0 }
        END {
            chn_want = tolower(chan); sub(/-channel$/, "", chn_want)
            pat = "\"" board "\":"
            bpos = index(buf, pat)
            if (bpos == 0) exit 1
            sub_buf = substr(buf, bpos)
            pr = index(sub_buf, "\"pushRecoveries\":")
            if (pr == 0) exit 1
            pr_buf = substr(sub_buf, pr)
            ob = index(pr_buf, "{")
            cb = index(pr_buf, "}")
            if (ob == 0 || cb <= ob) exit 1
            block = substr(pr_buf, ob, cb - ob + 1)
            url_pat = "\"" ms "\":[[:space:]]*\"https://dl\\.google\\.com/dl/edgedl/chromeos/recovery/chromeos_[0-9.]+_" board "_recovery_[^\"]+\\.bin\\.zip\""
            if (!match(block, url_pat)) exit 1
            ent = substr(block, RSTART, RLENGTH)
            sub(/^[^\"]*\"[^\"]*\":[[:space:]]*\"/, "", ent)
            sub(/\"$/, "", ent)
            if (index(tolower(ent), "_recovery_" chn_want "-channel_") == 0) exit 1
            pv = ent; sub(/^.*\/chromeos_/, "", pv); sub("_" board "_recovery_.*$", "", pv)
            if (pv ~ /^[0-9.]+$/) {
                printf "chromiumdash|%s|%s||0\n", ent, pv
                exit 0
            }
            exit 1
        }' "$dash_json" 2>/dev/null
        return $?
    fi
    return 1
}

extract_recovery_bin() {
    zip_path="$1"
    out_dir="$2"
    bin_list=$(bsdtar -tf "$zip_path" 2>/dev/null || return 1)
    bin_count=0
    target_member=""
    old_ifs=$IFS
    IFS='
'
    for entry in $bin_list; do
        case "$entry" in
            */*|*..*) continue ;;
            *.bin)
                bin_count=$((bin_count + 1))
                target_member="$entry"
                ;;
        esac
    done
    IFS=$old_ifs
    if [ "$bin_count" -ne 1 ] || [ -z "$target_member" ]; then
        printf 'ERROR: Expected exactly 1 top-level .bin in ZIP, found %s\n' "$bin_count" >&2
        return 1
    fi
    out_bin="${out_dir}/${target_member}"
    if [ -L "$out_bin" ]; then
        printf 'ERROR: Refusing symlink output path %s\n' "$out_bin" >&2
        return 1
    fi
    if ! bsdtar -xOf "$zip_path" "$target_member" > "$out_bin"; then
        rm -f -- "$out_bin"
        printf 'ERROR: ZIP CRC/extraction failed for %s\n' "$target_member" >&2
        return 1
    fi
    printf '%s\n' "$out_bin"
}

validate_download_url() {
    kind="$1"
    url="$2"
    _SQ="'"; _DQ='"'
    case "$url" in
        -*|*[[:space:]\<\>\|]*|*"$_SQ"*|*"$_DQ"*) return 1 ;;
    esac
    case "$kind" in
        brunch)
            case "$url" in
                "https://github.com/${GITHUB_REPO}/releases/download/"*) return 0 ;;
            esac ;;
        recovery)
            case "$url" in
                "https://dl.google.com/dl/edgedl/chromeos/recovery/"*) return 0 ;;
            esac ;;
    esac
    return 1
}

if [ "${BRUNCH_UPDATER_LIB_ONLY:-0}" = "1" ]; then
    return 0 2>/dev/null || exit 0
fi

DRY_RUN=false
while [ $# -gt 0 ]; do
    case "$1" in
        -h|--help)
            printf 'Usage: update [-h|--help] [--check|--dry-run]\n'
            printf 'Hardened Brunch/ChromeOS auto-updater (%s / %s / %s).\n' "$GITHUB_REPO" "$CROS_BOARD" "$CROS_CHANNEL"
            exit 0
            ;;
        --check|--dry-run)
            DRY_RUN=true
            ;;
        *)
            printf 'ERROR: Unknown option: %s\n' "$1" >&2
            printf 'Usage: update [-h|--help] [--check|--dry-run]\n' >&2
            exit 1
            ;;
    esac
    shift
done

if [ "$(id -u)" -ne 0 ]; then
    printf 'ERROR: This updater must be run as root.\n' >&2
    exit 1
fi

umask 077
for guard_path in "$STATE_DIR" "$WORK_DIR" "$MNT_CHECK" "$BRUNCH_STAGING_DIR" "$LOCK_FILE" "$LOG_FILE"; do
    if [ -L "$guard_path" ]; then
        printf 'ERROR: Refusing symlink path: %s\n' "$guard_path" >&2
        exit 1
    fi
done

mkdir -p "$STATE_DIR" "$WORK_DIR" "$MNT_CHECK"
chmod 0700 "$STATE_DIR" "$WORK_DIR" "$MNT_CHECK"
: >> "$LOG_FILE"
chmod 0600 "$LOG_FILE" 2>/dev/null || true

exec 9> "$LOCK_FILE"
chmod 0600 "$LOCK_FILE" 2>/dev/null || true
if ! flock -n 9; then
    msg="[$(date '+%Y-%m-%d %H:%M:%S')] Updater is already running. Exiting."
    printf '%s\n' "$msg" >> "$LOG_FILE"
    [ -t 1 ] && printf '%s\n' "$msg"
    exit 0
fi

TEE_PID=""
FIFO_DIR=""
if [ -t 1 ] && command -v tee >/dev/null 2>&1; then
    FIFO_DIR=$(mktemp -d "${WORK_DIR}/.fifo.XXXXXX")
    chmod 0700 "$FIFO_DIR"
    LOG_FIFO="${FIFO_DIR}/log.fifo"
    mkfifo -m 0600 "$LOG_FIFO"
    tee -a "$LOG_FILE" < "$LOG_FIFO" &
    TEE_PID=$!
    exec > "$LOG_FIFO" 2>&1
else
    exec >> "$LOG_FILE" 2>&1
fi

printf '==========================================\n'
printf '[%s] Starting update check (Board: %s, Channel: %s)...\n' \
    "$(date '+%Y-%m-%d %H:%M:%S')" "$CROS_BOARD" "$CROS_CHANNEL"

for cmd in curl bsdtar sed awk tar cgpt rootdev pv sha1sum sha256sum flock mount umount df; do
    if ! command -v "$cmd" >/dev/null 2>&1; then
        printf "ERROR: Required command '%s' is not installed or not in PATH.\n" "$cmd"
        exit 1
    fi
done

cleanup() {
    umount "$MNT_CHECK" 2>/dev/null || true
    if [ -n "${TEE_PID:-}" ]; then
        exec >/dev/null 2>&1
        wait "$TEE_PID" 2>/dev/null || true
        TEE_PID=""
    fi
    rm -rf -- "$WORK_DIR" "$BRUNCH_STAGING_DIR" 2>/dev/null || true
    mkdir -p "$WORK_DIR" 2>/dev/null || true
    chmod 0700 "$WORK_DIR" 2>/dev/null || true
}
trap 'cleanup' EXIT
trap 'trap - EXIT INT TERM; cleanup; exit 130' INT
trap 'trap - EXIT INT TERM; cleanup; exit 143' TERM

net_i=1
while [ "$net_i" -le 12 ]; do
    if curl --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 60 -fsSI https://api.github.com >/dev/null 2>&1; then
        break
    fi
    if [ "$net_i" -eq 12 ]; then
        printf 'ERROR: No network connection after 60 seconds. Aborting.\n'
        exit 1
    fi
    net_i=$((net_i + 1))
    sleep 5
done

SYS_MILESTONE=$(get_lsb_val /etc/lsb-release "CHROMEOS_RELEASE_CHROME_MILESTONE" "0")
SYS_PLATFORM_VER=$(get_lsb_val /etc/lsb-release "CHROMEOS_RELEASE_VERSION" "0.0.0")
SYS_BRUNCH_RAW=$(tr -d '\r\n' < /etc/brunch_version 2>/dev/null || printf 'none')

SYS_PARSED=$(parse_brunch_info "$SYS_BRUNCH_RAW")
SYS_BRUNCH_MILESTONE=${SYS_PARSED%%|*}
SYS_BRUNCH_DATE=${SYS_PARSED#*|}

RECORDED_CROS_MILESTONE=""
RECORDED_CROS_PLATFORM_VERSION=""
RECORDED_BRUNCH_RELEASE=""
RECORDED_BRUNCH_MILESTONE=""
RECORDED_BRUNCH_DATE=""

load_state_file "$STATE_FILE"

if [ -z "${RECORDED_CROS_MILESTONE}" ] || [ "${RECORDED_CROS_MILESTONE}" = "0" ]; then
    RECORDED_CROS_MILESTONE="$SYS_MILESTONE"
fi
if [ -z "${RECORDED_CROS_PLATFORM_VERSION}" ] || [ "${RECORDED_CROS_PLATFORM_VERSION}" = "0.0.0" ]; then
    RECORDED_CROS_PLATFORM_VERSION="$SYS_PLATFORM_VER"
fi
RECORDED_BRUNCH_RELEASE="${RECORDED_BRUNCH_RELEASE:-$SYS_BRUNCH_RAW}"

REC_PARSED=$(parse_brunch_info "$RECORDED_BRUNCH_RELEASE")
PARSED_REC_MS=${REC_PARSED%%|*}
PARSED_REC_DATE=${REC_PARSED#*|}
if [ -z "${RECORDED_BRUNCH_MILESTONE}" ] || [ "${RECORDED_BRUNCH_MILESTONE}" = "0" ]; then
    RECORDED_BRUNCH_MILESTONE="$PARSED_REC_MS"
fi
if [ -z "${RECORDED_BRUNCH_DATE}" ] || [ "${RECORDED_BRUNCH_DATE}" = "0" ]; then
    RECORDED_BRUNCH_DATE="$PARSED_REC_DATE"
fi

printf "Installed System    : ChromeOS r%s (%s) | Brunch '%s' (r%s, Date: %s)\n" \
    "$SYS_MILESTONE" "$SYS_PLATFORM_VER" "$SYS_BRUNCH_RAW" "$SYS_BRUNCH_MILESTONE" "$SYS_BRUNCH_DATE"
printf "Recorded State      : ChromeOS r%s (%s) | Brunch '%s' (r%s, Date: %s)\n" \
    "$RECORDED_CROS_MILESTONE" "$RECORDED_CROS_PLATFORM_VERSION" "$RECORDED_BRUNCH_RELEASE" "$RECORDED_BRUNCH_MILESTONE" "$RECORDED_BRUNCH_DATE"

GH_API_URL="https://api.github.com/repos/${GITHUB_REPO}/releases/latest"
GH_JSON=$(curl --proto '=https' --tlsv1.2 --connect-timeout 20 --max-time 60 --retry 3 --retry-delay 2 -fsSL "$GH_API_URL")
BRUNCH_PARSED=$(printf '%s\n' "$GH_JSON" | parse_github_release_json)

IFS='|' read -r LATEST_BRUNCH_TAG BRUNCH_TAR_URL BRUNCH_TAR_SIZE BRUNCH_EXPECTED_SHA256 BRUNCH_COMBINED_META <<EOF
$BRUNCH_PARSED
EOF
BRUNCH_INFO=$(parse_brunch_info "$BRUNCH_COMBINED_META")
BRUNCH_MILESTONE=${BRUNCH_INFO%%|*}
BRUNCH_DATE=${BRUNCH_INFO#*|}

if ! validate_download_url brunch "$BRUNCH_TAR_URL"; then
    printf 'ERROR: Untrusted Brunch release URL: %s\n' "$BRUNCH_TAR_URL"
    exit 1
fi

if [ "$BRUNCH_MILESTONE" = "0" ] || [ "$BRUNCH_DATE" = "0" ]; then
    printf "ERROR: Could not extract valid milestone (rXXX) and build date (YYYYMMDD) from GitHub release '%s'.\n" "$LATEST_BRUNCH_TAG"
    exit 1
fi

printf 'Latest GitHub Brunch: %s (Target: r%s, Build Date: %s)\n' "$LATEST_BRUNCH_TAG" "$BRUNCH_MILESTONE" "$BRUNCH_DATE"
printf 'Brunch SHA-256      : %s\n' "$BRUNCH_EXPECTED_SHA256"

RECOVERY_JSON_FILE="${WORK_DIR}/recovery2.json"
CROS_HTML_FILE="${WORK_DIR}/cros_tech.html"
DASH_JSON_FILE="${WORK_DIR}/chromiumdash.json"
: > "$RECOVERY_JSON_FILE"
: > "$CROS_HTML_FILE"
: > "$DASH_JSON_FILE"

REC_FETCH_OK=0
RECOVERY_PARSED=""

if curl --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 30 --retry 2 --retry-delay 2 -fsSL "https://dl.google.com/dl/edgedl/chromeos/recovery/recovery2.json" -o "$RECOVERY_JSON_FILE" 2>/dev/null && [ -s "$RECOVERY_JSON_FILE" ]; then
    REC_FETCH_OK=1
    RECOVERY_PARSED=$(parse_recovery_sources "$RECOVERY_JSON_FILE" "" "$CROS_BOARD" "$CROS_CHANNEL" "$BRUNCH_MILESTONE" "" || true)
fi

if [ -z "$RECOVERY_PARSED" ]; then
    if curl --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 20 --retry 1 -fsSL -A "Mozilla/5.0" "https://cros.tech/device/${CROS_BOARD}/" -o "$CROS_HTML_FILE" 2>/dev/null && [ -s "$CROS_HTML_FILE" ]; then
        REC_FETCH_OK=1
    elif curl --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 20 --retry 1 -fsSL -A "Mozilla/5.0" "https://cros.tech/board/${CROS_BOARD}/" -o "$CROS_HTML_FILE" 2>/dev/null && [ -s "$CROS_HTML_FILE" ]; then
        REC_FETCH_OK=1
    else
        : > "$CROS_HTML_FILE"
    fi
    if [ -s "$CROS_HTML_FILE" ]; then
        RECOVERY_PARSED=$(parse_recovery_sources "" "$CROS_HTML_FILE" "$CROS_BOARD" "$CROS_CHANNEL" "$BRUNCH_MILESTONE" "" || true)
    fi
fi

if [ -z "$RECOVERY_PARSED" ]; then
    if curl --proto '=https' --tlsv1.2 --connect-timeout 15 --max-time 25 --retry 2 --retry-delay 2 -fsSL "https://chromiumdash.appspot.com/cros/fetch_serving_builds?deviceCategory=ChromeOS" -o "$DASH_JSON_FILE" 2>/dev/null && [ -s "$DASH_JSON_FILE" ]; then
        REC_FETCH_OK=1
        RECOVERY_PARSED=$(parse_recovery_sources "" "" "$CROS_BOARD" "$CROS_CHANNEL" "$BRUNCH_MILESTONE" "$DASH_JSON_FILE" || true)
    else
        : > "$DASH_JSON_FILE"
    fi
fi

RECOVERY_AVAILABLE=true
[ -n "$RECOVERY_PARSED" ] || RECOVERY_AVAILABLE=false

CROS_IS_NEWER=false
BRUNCH_IS_NEWER=false

if [ "$BRUNCH_MILESTONE" -gt "$RECORDED_BRUNCH_MILESTONE" ]; then
    BRUNCH_IS_NEWER=true
elif [ "$BRUNCH_MILESTONE" -eq "$RECORDED_BRUNCH_MILESTONE" ] && [ "$BRUNCH_DATE" -gt "$RECORDED_BRUNCH_DATE" ]; then
    BRUNCH_IS_NEWER=true
fi

if [ "$RECOVERY_AVAILABLE" = "true" ]; then
    IFS='|' read -r RECOVERY_SOURCE RECOVERY_ZIP_URL LATEST_CROS_PLATFORM_VER RECOVERY_SHA1 RECOVERY_ZIP_SIZE <<EOF
$RECOVERY_PARSED
EOF
    printf 'Matched Recovery    : Milestone r%s | Platform %s (Source: %s)\n' "$BRUNCH_MILESTONE" "$LATEST_CROS_PLATFORM_VER" "$RECOVERY_SOURCE"
    if ! validate_download_url recovery "$RECOVERY_ZIP_URL"; then
        printf 'ERROR: Untrusted recovery download URL: %s\n' "$RECOVERY_ZIP_URL"
        exit 1
    fi

    if [ "$BRUNCH_MILESTONE" -gt "$RECORDED_CROS_MILESTONE" ] || \
       { [ "$BRUNCH_MILESTONE" -eq "$RECORDED_CROS_MILESTONE" ] && is_newer_version "$LATEST_CROS_PLATFORM_VER" "$RECORDED_CROS_PLATFORM_VERSION"; }; then
        CROS_IS_NEWER=true
    fi
else
    if [ "$REC_FETCH_OK" -eq 0 ]; then
        printf 'ERROR: Failed to fetch ChromeOS recovery metadata from all endpoints (network/DNS timeout).\n'
        exit 1
    fi
    printf 'Notice              : No recovery image found online for Milestone r%s.\n' "$BRUNCH_MILESTONE"
fi

DO_UPDATE_CROS=false
DO_UPDATE_BRUNCH=false

if [ "$CROS_IS_NEWER" = "true" ] && [ "$BRUNCH_IS_NEWER" = "true" ]; then
    DO_UPDATE_CROS=true
    DO_UPDATE_BRUNCH=true
elif [ "$BRUNCH_IS_NEWER" = "true" ] && \
     { [ "$BRUNCH_MILESTONE" -eq "$RECORDED_BRUNCH_MILESTONE" ] || [ "$BRUNCH_MILESTONE" -eq "$SYS_MILESTONE" ]; }; then
    DO_UPDATE_BRUNCH=true
fi

if [ "$DO_UPDATE_CROS" != "true" ] && [ "$DO_UPDATE_BRUNCH" != "true" ]; then
    printf 'No update required (CROS_IS_NEWER=%s, BRUNCH_IS_NEWER=%s). Exiting.\n' "$CROS_IS_NEWER" "$BRUNCH_IS_NEWER"
    exit 0
fi

if [ "$DO_UPDATE_CROS" = "true" ] && [ "$REQUIRE_RECOVERY_SHA1" = "true" ] && [ -z "${RECOVERY_SHA1:-}" ]; then
    printf 'ERROR: Recovery image came from %s without a recovery2.json SHA-1, and REQUIRE_RECOVERY_SHA1=true. Aborting.\n' "$RECOVERY_SOURCE"
    exit 1
fi

printf 'Update Plan         : Flash ChromeOS=%s | Flash Brunch=%s\n' "$DO_UPDATE_CROS" "$DO_UPDATE_BRUNCH"

if [ "$DO_UPDATE_CROS" = "true" ]; then
    MIN_FREE_KB=$((9 * 1024 * 1024))
    DYNAMIC_REQ_KB=$(( (BRUNCH_TAR_SIZE + RECOVERY_ZIP_SIZE * 3) / 1024 + (1536 * 1024) ))
    if [ "$DYNAMIC_REQ_KB" -gt "$MIN_FREE_KB" ]; then
        MIN_FREE_KB="$DYNAMIC_REQ_KB"
    fi
else
    MIN_FREE_KB=$((2 * 1024 * 1024))
fi

STATE_AVAIL_KB=$(df -Pk "$STATE_DIR" | awk 'NR == 2 { print $4 }')
printf 'Stateful Space      : %s MB free (need %s MB)\n' "$((STATE_AVAIL_KB / 1024))" "$((MIN_FREE_KB / 1024))"
if [ "$STATE_AVAIL_KB" -lt "$MIN_FREE_KB" ]; then
    printf 'ERROR: Insufficient stateful partition space: %s MB free, need %s MB.\n' "$((STATE_AVAIL_KB / 1024))" "$((MIN_FREE_KB / 1024))"
    exit 1
fi

if [ "${DRY_RUN:-false}" = "true" ]; then
    printf 'Dry-run (--check) complete: update plan and disk space validated without flashing.\n'
    exit 0
fi

set --
if [ "$DO_UPDATE_BRUNCH" = "true" ]; then
    BRUNCH_ARCHIVE="${WORK_DIR}/brunch_latest.tar.gz"
    printf 'Downloading Brunch archive (%s)...\n' "$LATEST_BRUNCH_TAG"
    curl --proto '=https' --tlsv1.2 --connect-timeout 15 --speed-limit 10240 --speed-time 60 -fL --retry 3 -o "$BRUNCH_ARCHIVE" -- "$BRUNCH_TAR_URL"

    ACTUAL_SHA256=$(sha256sum "$BRUNCH_ARCHIVE" | awk '{print tolower($1)}')
    if [ "$ACTUAL_SHA256" != "$BRUNCH_EXPECTED_SHA256" ]; then
        printf 'ERROR: Brunch SHA-256 mismatch! Expected %s, got %s.\n' "$BRUNCH_EXPECTED_SHA256" "$ACTUAL_SHA256"
        exit 1
    fi
    printf 'Brunch SHA-256 verified.\n'

    if ! tar -tzf "$BRUNCH_ARCHIVE" rootc.img >/dev/null 2>&1 && ! tar -tzf "$BRUNCH_ARCHIVE" ./rootc.img >/dev/null 2>&1; then
        printf 'ERROR: Brunch archive does not contain rootc.img.\n'
        exit 1
    fi
    set -- "$@" -f "$BRUNCH_ARCHIVE"
fi

if [ "$DO_UPDATE_CROS" = "true" ]; then
    RECOVERY_ZIP="${WORK_DIR}/recovery.bin.zip"
    printf 'Downloading ChromeOS recovery archive...\n'
    curl --proto '=https' --tlsv1.2 --connect-timeout 15 --speed-limit 10240 --speed-time 60 -fL --retry 3 -o "$RECOVERY_ZIP" -- "$RECOVERY_ZIP_URL"

    if [ -n "${RECOVERY_SHA1:-}" ]; then
        ACTUAL_SHA1=$(sha1sum "$RECOVERY_ZIP" | awk '{print tolower($1)}')
        EXPECTED_SHA1=$(printf '%s' "$RECOVERY_SHA1" | tr '[:upper:]' '[:lower:]')
        if [ "$EXPECTED_SHA1" != "$ACTUAL_SHA1" ]; then
            printf 'ERROR: Recovery ZIP SHA-1 mismatch! Expected %s, got %s.\n' "$RECOVERY_SHA1" "$ACTUAL_SHA1"
            exit 1
        fi
        printf 'Recovery ZIP SHA-1 checksum verified.\n'
    fi

    printf 'Verifying ZIP CRC integrity and extracting ChromeOS .bin via bsdtar...\n'
    RECOVERY_BIN=$(extract_recovery_bin "$RECOVERY_ZIP" "$WORK_DIR")
    rm -f -- "$RECOVERY_ZIP"

    if [ -z "$RECOVERY_BIN" ] || [ ! -f "$RECOVERY_BIN" ]; then
        printf 'ERROR: Failed to extract recovery .bin file.\n'
        exit 1
    fi

    if [ "$(cgpt show -i 3 -l "$RECOVERY_BIN" 2>/dev/null || true)" != "ROOT-A" ]; then
        printf 'ERROR: Extracted recovery .bin does not contain a valid ROOT-A partition at index 3.\n'
        exit 1
    fi

    ROOTA_START_SECTOR=$(cgpt show -i 3 -b "$RECOVERY_BIN")
    ROOTA_OFFSET=$(( ROOTA_START_SECTOR * 512 ))
    if ! mount -o ro,noload,nosuid,nodev,noexec,loop,offset="$ROOTA_OFFSET" "$RECOVERY_BIN" "$MNT_CHECK" 2>/dev/null; then
        mount -o ro,nosuid,nodev,noexec,loop,offset="$ROOTA_OFFSET" "$RECOVERY_BIN" "$MNT_CHECK"
    fi
    BIN_MILESTONE=$(get_lsb_val "${MNT_CHECK}/etc/lsb-release" "CHROMEOS_RELEASE_CHROME_MILESTONE" "0")
    BIN_PLATFORM_VER=$(get_lsb_val "${MNT_CHECK}/etc/lsb-release" "CHROMEOS_RELEASE_VERSION" "none")
    BIN_BOARD=$(get_lsb_val "${MNT_CHECK}/etc/lsb-release" "CHROMEOS_RELEASE_BOARD" "none")
    umount "$MNT_CHECK"

    if [ "${BIN_BOARD%%-*}" != "$CROS_BOARD" ] || [ "$BIN_MILESTONE" != "$BRUNCH_MILESTONE" ] || [ "$BIN_PLATFORM_VER" != "$LATEST_CROS_PLATFORM_VER" ]; then
        printf 'ERROR: Pre-flash .bin inspection failed! Found board=%s, milestone=%s, platform=%s.\n' "$BIN_BOARD" "$BIN_MILESTONE" "$BIN_PLATFORM_VER"
        exit 1
    fi
    printf 'Pre-flash .bin verified: board=%s, milestone=%s, platform=%s.\n' "$BIN_BOARD" "$BIN_MILESTONE" "$BIN_PLATFORM_VER"
    set -- "$@" -r "$RECOVERY_BIN"
fi

printf 'Running: /usr/sbin/chromeos-update %s\n' "$*"
/usr/sbin/chromeos-update "$@"

DEST_DISK=$(rootdev -d)
case "$DEST_DISK" in
    *[0-9]) PART_PREFIX="${DEST_DISK}p" ;;
    *) PART_PREFIX="${DEST_DISK}" ;;
esac
PART_ROOTB=$(cgpt find -l ROOT-B "$DEST_DISK" 2>/dev/null | head -n 1 || true)
[ -n "$PART_ROOTB" ] && [ -b "$PART_ROOTB" ] || PART_ROOTB="${PART_PREFIX}5"
PART_ROOTC=$(cgpt find -l ROOT-C "$DEST_DISK" 2>/dev/null | head -n 1 || true)
[ -n "$PART_ROOTC" ] && [ -b "$PART_ROOTC" ] || PART_ROOTC="${PART_PREFIX}7"

if [ "$DO_UPDATE_CROS" = "true" ]; then
    KERN_B_PRIO=$(cgpt show -i 4 -P "$DEST_DISK")
    if [ "$KERN_B_PRIO" -ne 15 ]; then
        printf 'ERROR: Post-update verification failed: KERN-B priority is %s (expected 15).\n' "$KERN_B_PRIO"
        exit 1
    fi

    if ! mount -o ro,noload,nosuid,nodev,noexec "$PART_ROOTB" "$MNT_CHECK" 2>/dev/null; then
        mount -o ro,nosuid,nodev,noexec "$PART_ROOTB" "$MNT_CHECK"
    fi
    FLASHED_PLATFORM_VER=$(get_lsb_val "${MNT_CHECK}/etc/lsb-release" "CHROMEOS_RELEASE_VERSION" "none")
    FLASHED_MILESTONE=$(get_lsb_val "${MNT_CHECK}/etc/lsb-release" "CHROMEOS_RELEASE_CHROME_MILESTONE" "0")
    umount "$MNT_CHECK"

    if [ "$FLASHED_PLATFORM_VER" != "$LATEST_CROS_PLATFORM_VER" ] || [ "$FLASHED_MILESTONE" != "$BRUNCH_MILESTONE" ]; then
        printf 'ERROR: Partition 5 verification failed! Found %s (%s), expected %s (%s).\n' \
            "$FLASHED_MILESTONE" "$FLASHED_PLATFORM_VER" "$BRUNCH_MILESTONE" "$LATEST_CROS_PLATFORM_VER"
        exit 1
    fi
    printf 'Verified Partition 5 (ROOT-B): ChromeOS %s (%s).\n' "$FLASHED_MILESTONE" "$FLASHED_PLATFORM_VER"
    RECORDED_CROS_MILESTONE="$BRUNCH_MILESTONE"
    RECORDED_CROS_PLATFORM_VERSION="$LATEST_CROS_PLATFORM_VER"
fi

if [ "$DO_UPDATE_BRUNCH" = "true" ]; then
    if ! mount -o ro,noload,nosuid,nodev,noexec "$PART_ROOTC" "$MNT_CHECK" 2>/dev/null; then
        mount -o ro,nosuid,nodev,noexec "$PART_ROOTC" "$MNT_CHECK"
    fi
    if [ ! -s "${MNT_CHECK}/initramfs.img" ] || [ ! -s "${MNT_CHECK}/packages/base.tar.gz" ] || [ ! -s "${MNT_CHECK}/kernel" ]; then
        umount "$MNT_CHECK"
        printf 'ERROR: Partition 7 (ROOTC) is missing core files (initramfs.img, kernel, or packages/base.tar.gz).\n'
        exit 1
    fi

    FLASHED_BRUNCH_VER=$( { tar -xOzf "${MNT_CHECK}/packages/base.tar.gz" etc/brunch_version 2>/dev/null || \
                            tar -xOzf "${MNT_CHECK}/packages/base.tar.gz" ./etc/brunch_version 2>/dev/null; } | tr -d '\r\n' || true )
    umount "$MNT_CHECK"

    FLASHED_INFO=$(parse_brunch_info "$FLASHED_BRUNCH_VER")
    FLASHED_BRUNCH_MS=${FLASHED_INFO%%|*}
    FLASHED_BRUNCH_DATE=${FLASHED_INFO#*|}
    if [ "$FLASHED_BRUNCH_MS" != "$BRUNCH_MILESTONE" ] || [ "$FLASHED_BRUNCH_DATE" != "$BRUNCH_DATE" ]; then
        printf "ERROR: Partition 7 (ROOTC) version mismatch! Found '%s' (r%s, %s), expected '%s' (r%s, %s).\n" \
            "$FLASHED_BRUNCH_VER" "$FLASHED_BRUNCH_MS" "$FLASHED_BRUNCH_DATE" "$LATEST_BRUNCH_TAG" "$BRUNCH_MILESTONE" "$BRUNCH_DATE"
        exit 1
    fi
    printf "Verified Partition 7 (ROOTC): '%s' (r%s, Date: %s) installed.\n" "$FLASHED_BRUNCH_VER" "$FLASHED_BRUNCH_MS" "$FLASHED_BRUNCH_DATE"
    RECORDED_BRUNCH_RELEASE="$LATEST_BRUNCH_TAG"
    RECORDED_BRUNCH_MILESTONE="$BRUNCH_MILESTONE"
    RECORDED_BRUNCH_DATE="$BRUNCH_DATE"
fi

TMP_STATE=$(mktemp "${STATE_DIR}/.version_state.tmp.XXXXXX")
cat <<EOF > "$TMP_STATE"
RECORDED_CROS_MILESTONE="$(sanitize_state_val "$RECORDED_CROS_MILESTONE")"
RECORDED_CROS_PLATFORM_VERSION="$(sanitize_state_val "$RECORDED_CROS_PLATFORM_VERSION")"
RECORDED_BRUNCH_RELEASE="$(sanitize_state_val "$RECORDED_BRUNCH_RELEASE")"
RECORDED_BRUNCH_MILESTONE="$(sanitize_state_val "$RECORDED_BRUNCH_MILESTONE")"
RECORDED_BRUNCH_DATE="$(sanitize_state_val "$RECORDED_BRUNCH_DATE")"
EOF
chmod 0600 "$TMP_STATE"
mv -f "$TMP_STATE" "$STATE_FILE"

printf '[%s] Update verified and recorded! Reboot manually whenever ready.\n' "$(date '+%Y-%m-%d %H:%M:%S')"
UPDATER_EOF
    chmod 0755 "$TMP_FILE"
    mv -f "$TMP_FILE" "$target"
    TMP_FILE=""
    set_selinux_ctx "$target" "$REF_BIN" "u:object_r:cros_system_file:s0"
}

install_update_copy() {
    src_u="$1"
    dst_u="$2"
    err_b="$3"
    d_dir=$(dirname -- "$dst_u")
    d_base=$(basename -- "$dst_u")
    mkdir -p "$d_dir"
    [ ! -L "$dst_u" ] || rm -f -- "$dst_u"
    TMP_FILE=$(mktemp "${d_dir}/.${d_base}.tmp.XXXXXX")
    if cp -p "$src_u" "$TMP_FILE" && chmod 0755 "$TMP_FILE" && mv -f "$TMP_FILE" "$dst_u"; then
        TMP_FILE=""
        set_selinux_ctx "$dst_u" "$REF_BIN" "u:object_r:cros_system_file:s0"
    else
        rm -f -- "$TMP_FILE" 2>/dev/null || true
        TMP_FILE=""
        mark_err "$err_b"
    fi
}

if write_update_script "${ROOT}/usr/share/brunch-updater/update"; then
    install_update_copy "${ROOT}/usr/share/brunch-updater/update" "${ROOT}/usr/sbin/update" 2
    install_update_copy "${ROOT}/usr/share/brunch-updater/update" "${ROOT}/usr/bin/update" 2
else
    rm -f -- "${TMP_FILE:-}" 2>/dev/null || true
    TMP_FILE=""
    mark_err 1
fi

if [ -d "${ROOT}/usr/local/bin" ] && [ ! -L "${ROOT}/usr/local/bin" ]; then
    ul_meta=$(stat -c '%u %a' "${ROOT}/usr/local/bin" 2>/dev/null || printf '')
    if [ "${ul_meta%% *}" = "0" ]; then
        ul_perm=${ul_meta#* }
        ul_ok=1
        case "$ul_perm" in
            ''|*[!0-7]*) ul_ok=0 ;;
            *)
                ul_oct=$((0${ul_perm}))
                [ $((ul_oct & 022)) -eq 0 ] || ul_ok=0
                ;;
        esac
        if [ "$ul_ok" -eq 1 ]; then
                need_sync=0
                if [ ! -e "${ROOT}/usr/local/bin/update" ]; then
                    need_sync=1
                elif [ -f "${ROOT}/usr/local/bin/update" ] && [ ! -L "${ROOT}/usr/local/bin/update" ]; then
                    src_h=$(sha256sum "${ROOT}/usr/share/brunch-updater/update" 2>/dev/null | awk '{print $1}' || true)
                    dst_h=$(sha256sum "${ROOT}/usr/local/bin/update" 2>/dev/null | awk '{print $1}' || true)
                    if [ "$src_h" != "$dst_h" ]; then
                        need_sync=1
                    fi
                fi
                if [ "$need_sync" -eq 1 ]; then
                    TMP_FILE=$(mktemp "${ROOT}/usr/local/bin/.update.tmp.XXXXXX")
                    if cp -p "${ROOT}/usr/share/brunch-updater/update" "$TMP_FILE" && \
                       chmod 0755 "$TMP_FILE" && \
                       mv -f "$TMP_FILE" "${ROOT}/usr/local/bin/update"; then
                        TMP_FILE=""
                    else
                        rm -f -- "$TMP_FILE" 2>/dev/null || true
                        TMP_FILE=""
                        mark_err 2
                    fi
                fi
        fi
    fi
fi

mkdir -p "${ROOT}/etc/init"
TMP_FILE=$(mktemp "${ROOT}/etc/init/.brunch-install-update.conf.tmp.XXXXXX")
if cat << 'UPSTART_EOF' > "$TMP_FILE" && chmod 0644 "$TMP_FILE" && mv -f "$TMP_FILE" "${ROOT}/etc/init/brunch-install-update.conf"
description "Ensure /usr/local/bin/update is synced after stateful partition mount when /usr/local is root-safe"
author "Brunch Patch"

start on started boot-services

task

script
    export PATH="/usr/sbin:/usr/bin:/sbin:/bin"
    is_root_unwritable() {
        target="$1"
        [ -e "$target" ] && [ ! -L "$target" ] || return 1
        meta=$(stat -c '%u %a' "$target" 2>/dev/null || printf '')
        uid=${meta%% *}
        perm=${meta#* }
        [ "$uid" = "0" ] || return 1
        case "$perm" in
            ''|*[!0-7]*) return 1 ;;
        esac
        perm_oct=$((0${perm}))
        [ $((perm_oct & 022)) -eq 0 ] || return 1
        return 0
    }
    if [ -f /usr/share/brunch-updater/update ] && [ ! -L /usr/share/brunch-updater/update ]; then
        if is_root_unwritable /usr/local && is_root_unwritable /usr/local/bin; then
            need_sync=0
            if [ ! -e /usr/local/bin/update ]; then
                need_sync=1
            elif [ -f /usr/local/bin/update ] && [ ! -L /usr/local/bin/update ]; then
                src_h=$(sha256sum /usr/share/brunch-updater/update 2>/dev/null | awk '{print $1}' || true)
                dst_h=$(sha256sum /usr/local/bin/update 2>/dev/null | awk '{print $1}' || true)
                if [ "$src_h" != "$dst_h" ]; then
                    need_sync=1
                fi
            fi
            if [ "$need_sync" -eq 1 ]; then
                tmp_u=$(mktemp /usr/local/bin/.update.tmp.XXXXXX)
                if cp -p /usr/share/brunch-updater/update "$tmp_u" && chmod 0755 "$tmp_u" && mv -f "$tmp_u" /usr/local/bin/update; then
                    :
                else
                    rm -f -- "$tmp_u" 2>/dev/null || true
                fi
            fi
        fi
    fi
end script
UPSTART_EOF
then
    TMP_FILE=""
    set_selinux_ctx "${ROOT}/etc/init/brunch-install-update.conf" "$REF_INIT" "u:object_r:cros_conf_file:s0"
else
    mark_err 4
fi

exit "$ret"
