prepare_camera_pair() {
    service_in=$1
    effects_in=$2
    outdir=$3
    svc=$outdir/cros_camera_service
    so=$outdir/libcros_camera.so
    [ "$(sha256sum < "$service_in")" = '348720a66d880a25bb39dd37886dfe88880c773f06e335c223ae1d1dc1b9a2b0  -' ] &&
    [ "$(sha256sum < "$effects_in")" = '722a72beecec22713b6c05f3e34b4a210e02477d34e167ae774118db1d21e91b  -' ] ||
        { echo 'Unrecognized camera ABI. Supply a reviewed source build or a matching recipe.' >&2; return 1; }
    cp "$service_in" "$svc" && cp "$effects_in" "$so" || return 1
    printf '\000\000\000\000' | dd of="$svc" bs=1 seek=489472 conv=notrunc status=none || return 1
    for site in A:995787 B:995917 C:998647 D:1010575 C:1019175; do
        kind=${site%:*}; off=${site#*:}
        case "$kind" in
            A)
                printf '\110\215\173\154\152\001\130\253\260\001\253\272\000\002\000\000\061\366' | \
                    dd of="$so" bs=1 seek="$off" count=18 conv=notrunc status=none || return 1
                ;;
            B)
                printf '\110\215\273\250\004\000\000\061\366\152\001\130\211\107\370\260\001\211\107\374\061\322\266\002' | \
                    dd of="$so" bs=1 seek="$off" count=24 conv=notrunc status=none || return 1
                ;;
            C)
                printf '\110\215\275\270\373\377\377\061\366\152\001\130\211\107\370\260\001\211\107\374\061\322\266\002' | \
                    dd of="$so" bs=1 seek="$off" count=24 conv=notrunc status=none || return 1
                ;;
            D)
                printf '\061\366\111\215\176\024\061\300\110\253\253\260\001\253\260\001\253\272\000\002\000\000\017\037\000' | \
                    dd of="$so" bs=1 seek="$off" count=25 conv=notrunc status=none || return 1
                ;;
            *) exit 1 ;;
        esac
    done
    [ "$(sha256sum < "$svc")" = '7d0d354db0fbd32608a039a5da7d3f914504c0cf1a3f8328d8d3476b5759546f  -' ] &&
    [ "$(sha256sum < "$so")" = 'aade845fc545888908d895fe71014c9fd66d81c5a47ce1cbc15c8de6bbf14701  -' ]
}
