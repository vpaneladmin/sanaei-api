#!/usr/bin/env bash
# Bootstrap from an extracted checkout or a verified local release archive.
set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
usage() {
    cat <<'HELP'
sudo bash auto.sh [install|check|status|bind|remove] [OPTIONS]
sudo bash auto.sh --archive FILE.tar.gz --sha256 HASH [install|check|status] [OPTIONS]
Run inside the extracted release, or specify an archive and its trusted SHA-256.
Remote use: install --bind SERVER_PRIVATE_IP --allow CALLER_PRIVATE_IP
To replace an original vpanel.sh service: install --replace-legacy
HELP
}
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
is_source() {
    [[ -f $1/install.sh && -f $1/api/composer.lock && -f $1/api/.env.example &&
       -f $1/deploy/probe.php && -f $1/deploy/vpanel-php.service ]]
}
case "${1:-}" in
  -h|--help) usage; exit 0 ;;
  --archive)
    [[ $# -ge 4 && $3 == --sha256 && $4 =~ ^[[:xdigit:]]{64}$ ]] ||
        fail 'Supply --archive FILE --sha256 HASH.'
    archive=$2
    expected=${4,,}
    shift 4
    [[ -f $archive ]] || fail 'Cannot find the release archive.'
    temp=$(mktemp -d /var/tmp/vpanel-extract.XXXXXXXX)
    trap 'rm -rf -- "$temp"' EXIT
    trap 'exit 130' INT TERM
    cp -- "$archive" "$temp/release.tar.gz"
    actual=$(sha256sum "$temp/release.tar.gz")
    [[ ${actual%% *} == "$expected" ]] || fail 'Archive checksum mismatch.'
    tar --extract --gzip --no-same-owner --no-same-permissions \
        --file="$temp/release.tar.gz" --directory="$temp"
    is_source "$temp/vpanel/sanaei-api" || fail 'This is not a VPanel Ubuntu LTS release.'
    /bin/bash "$temp/vpanel/sanaei-api/install.sh" "$@"
    ;;
  *)
    for dir in "$here" "$here/sanaei-api" "$here/vpanel/sanaei-api"; do
        if is_source "$dir"; then exec /bin/bash "$dir/install.sh" "$@"; fi
    done
    usage >&2
    fail 'The patched Laravel application and deploy directory are required. Extract the full archive.'
    ;;
esac
