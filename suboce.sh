#!/bin/sh
# Linux VPS: downloads a static binary to a private temporary directory only.
set -eu
run_suboce() {
    umask 077
    case "$(uname -s)/$(uname -m)" in
        Linux/x86_64|Linux/amd64)
            arch=amd64
            digest=d78cf9b9a18f84bccf16d9bfbef7db340454fb201149560665bba57bbb883b2f ;;
        Linux/aarch64|Linux/arm64)
            arch=arm64
            digest=6b455c4c7c49f9ec4e23b9c5981ade5324e517d8ea5163f81578e63d15c53a11 ;;
        *) echo '仅支持 Linux amd64 / arm64' >&2; exit 1 ;;
    esac
    for tool in mktemp gzip sha256sum; do
        command -v "$tool" >/dev/null || { echo "缺少 $tool" >&2; exit 1; }
    done
    dir=$(mktemp -d "${TMPDIR:-/tmp}/suboce.XXXXXXXX")
    trap 'rm -f "$dir/client.gz" "$dir/client"; rmdir "$dir"' EXIT
    trap 'exit 130' INT TERM HUP
    url="https://raw.githubusercontent.com/jzhaox/Rules/main/suboce/v1/linux-$arch.gz"
    if command -v curl >/dev/null; then
        curl -fsSL --max-time 90 --retry 1 -o "$dir/client.gz" "$url"
    else
        wget -q -O "$dir/client.gz" "$url"
    fi
    gzip -dc "$dir/client.gz" > "$dir/client"
    output=$(sha256sum "$dir/client")
    if [ "${output%% *}" != "$digest" ]; then echo '校验不符，已停止。' >&2; exit 1; fi
    chmod 700 "$dir/client"
    "$dir/client" "$@"
}
run_suboce "$@"
