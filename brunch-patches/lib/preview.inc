# Chromium DataPack v5, little endian. Re-index only the one reviewed
# compressed personalization resource. Preserve other data and aliases.
pack_index() (
    export LC_ALL=C
    size=$(stat -c %s "$1") || exit 1
    [ "$size" -ge 18 ] && [ "$size" -lt 1073741824 ] || exit 1
    od -An -v -tu1 -N 12 "$1" > "$2.header" || exit 1
    read -r ver b c d enc f g h lo hi al ah < "$2.header" || exit 1
    [ "$ver$b$c$d:$enc$f$g$h" = 5000:1000 ] || exit 1
    count=$((lo+256*hi))
    aliases=$((al+256*ah))
    end=$((12+6*(count+1)+4*aliases))
    [ "$count" -gt 0 ] && [ "$end" -le "$size" ] || exit 1
    od -An -v -tu1 -N "$end" "$1" > "$2.bytes" || exit 1
    awk -v n="$count" -v m="$aliases" -v end="$end" -v size="$size" -v shift="${3:-0}" -v info="$2.info" '
        function u(i) {return a[i]+256*a[i+1]}
        function put(v) {printf "%c%c",v%256,int(v/256)%256}
        {for(i=1;i<=NF;i++) a[z++]=$i}
        END {
            if(z!=end) exit 1
            for(i=0;i<12;i++) printf "%c",a[i]
            for(i=0;i<=n;i++) {
                p=12+6*i; id=u(p); off=u(p+2)+65536*u(p+4)
                if((i==0 && off!=end) || off<prev || off>size) exit 1
                if(i<n && (id<=last || seen[id]++)) exit 1
                if(i==n && (id!=0 || off!=size)) exit 1
                if(last==33836) {start=prev; stop=off; found=1}
                last=id; prev=off
                if(found) off+=shift
                put(id); put(off); put(int(off/65536))
            }
            for(i=0;i<m;i++) {
                p=12+6*(n+1)+4*i; id=u(p); ref=u(p+2)
                if(id==0 || seen[id]++ || ref>=n || (i && id<=old) || u(12+6*ref)==33836) exit 1
                old=id; put(id); put(ref)
            }
            if(!found) exit 1; printf "%010d %010d\n",start,stop
        }' "$2.bytes" > "$2.idx" || exit 1
    [ "$(stat -c %s "$2.idx")" = "$((end+22))" ] &&
        tail -c 22 "$2.idx" | awk '{print $1+0,$2+0}' > "$2.info" && truncate -s "$end" "$2.idx"
)

pack_slice() {
    dd if="$1" bs=1M iflag=skip_bytes,count_bytes skip="$2" count="$(($3-$2))" status=none
}

prepare_preview() (
    pak=$1; payload=$2; work=$3
    export LC_ALL=C
    [ -s "$pak" ] && [ -f "$pak" ] && [ ! -L "$pak" ] || exit 1
    # The local thumbnail override is separate from the Rex Time of Day DLC.
    [ ! -L "$payload" ] || exit 1
    if [ ! -e "$payload" ]; then
        echo "No local Time of Day override. Keeping Chrome's previews." >&2
        exit 0
    fi
    [ -f "$payload" ] && [ -s "$payload" ] || exit 1
    original=a04512664c84f056c3fe7e9e2bf764332b0009ae4636ffba26aa54036e2e2ee9
    repaired=285705933526292a4d96c4514925cbfa79fc463263a6e850b8e24063d91d4699
    [ "$(sha256sum < "$payload")" = "$repaired  -" ] || exit 1
    pack_index "$pak" "$work/in" || { echo 'Unsupported or corrupt DataPack v5 index or missing resource 33836' >&2; exit 1; }
    read -r start stop < "$work/in.info" || exit 1
    pack_slice "$pak" "$start" "$stop" > "$work/resource" || exit 1
    case "$(sha256sum < "$work/resource")" in
        "$repaired  -") exit 0 ;;
        "$original  -") ;;
        *) echo 'Chrome personalization resource 33836 changed. Review a new preview payload before updating.' >&2; exit 1 ;;
    esac
    delta=$(($(stat -c %s "$payload") - (stop-start)))
    pack_index "$pak" "$work/new" "$delta" || exit 1
    index=$(stat -c %s "$work/new.idx") || exit 1
    bytes=$(stat -c %s "$pak") || exit 1
    out=$work/personalization.pak
    {
        cat "$work/new.idx" &&
        pack_slice "$pak" "$index" "$start" &&
        cat "$payload" &&
        pack_slice "$pak" "$stop" "$bytes"
    } > "$out" || exit 1
    [ "$(stat -c %s "$out")" = "$((bytes+delta))" ] &&
        pack_index "$out" "$work/check" &&
        [ "$(cat "$work/check.info")" = "$start $((stop+delta))" ] &&
        pack_slice "$out" "$start" "$((stop+delta))" > "$work/check.payload" &&
        [ "$(sha256sum < "$work/check.payload")" = "$repaired  -" ] || exit 1
    if [ "$(sha256sum < "$pak")" = '5d870ffec317d72a35f56531b458e954f3b8c27b8295db278352b62f933c1e88  -' ]; then
        [ "$(sha256sum < "$out")" = '96c08e7a63de613968724cfe92bb20ffb771405ba965a03fff4f4938034b7695  -' ] || exit 1
    fi
)
