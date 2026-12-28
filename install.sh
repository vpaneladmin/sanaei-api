#!/usr/bin/env bash
# VPanel Sanaei installer for Ubuntu LTS. Run from the extracted distribution.
set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin LC_ALL=C DEBIAN_FRONTEND=noninteractive
umask 022
src=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
base=/opt/vpanel-sanaei
conf=/etc/vpanel-api
units=/etc/systemd/system
db=/etc/x-ui/x-ui.db
url=http://127.0.0.1:8009
files=(vpanel.service vpanel-php.service vpanel-reload.path vpanel-reload.service)
bind='' peer='' legacy=0 action=install
fail() { printf 'ERROR: %s\n' "$*" >&2; exit 1; }
usage() {
    cat <<'HELP'
sudo bash install.sh [install|check|status|bind|remove] [options]
  install                       Install or update this distribution. Keeps its APP_KEY.
  check                         Check OS, x-ui service, DB path and port. No changes.
  status                        Check the live services, SQLite schema and API responses.
  bind --bind IP --allow IP      Also listen on this server IP for ONE trusted caller.
  bind --local                  Revert to loopback only.
  remove                        Stop API and retain a backup. Never removes 3x-ui.
  install --replace-legacy      Explicitly replace a known vpanel.sh unit. Back it up.
  Default: loopback only. No firewall rules are changed. TCP 8009 is plain HTTP.
HELP
}
if [[ $# -gt 0 && $1 != -* ]]; then action=$1; shift; fi
while (($#)); do
    case "$1" in
      --bind) bind=${2:?Missing IPv4}; shift 2 ;;
      --allow) peer=${2:?Missing caller IPv4}; shift 2 ;;
      --local) bind=127.0.0.1; peer=; shift ;;
      --replace-legacy) legacy=1; shift ;;
      -h|--help) usage; exit 0 ;;
      *) fail "Unknown option: $1" ;;
    esac
done
case "$action" in install|check|status|bind|remove) ;; *) usage; exit 2 ;; esac
[[ $EUID -eq 0 ]] || fail 'Run with sudo or as root.'
# shellcheck disable=SC1091
. /etc/os-release
case "$ID/$VERSION_ID" in
    ubuntu/24.04) pv=8.3 ;;
    ubuntu/26.04) pv=8.5 ;;
    *) fail "Unsupported OS $ID $VERSION_ID. Use Ubuntu 24.04 or 26.04 LTS." ;;
esac
php=/usr/bin/php$pv
[[ -d /run/systemd/system ]] || fail 'Boot with systemd. WSL/chroot or an unbooted image is insufficient.'
valid_ip() {
    local octet
    [[ $1 =~ ^([0-9]{1,3}\.){3}[0-9]{1,3}$ ]] || return 1
    local IFS=.
    for octet in $1; do
        [[ $octet == 0 || $octet != 0* ]] && (( 10#$octet < 256 )) || return 1
    done
    [[ $1 != 0.* && $1 != 255.* ]]
}
validate_bind() {
    valid_ip "$bind" || fail 'Use an assigned IPv4 address, not a wildcard.'
    if [[ $bind == 127.0.0.1 ]]; then
        [[ -z $peer ]] || fail 'For a remote caller give both --bind IP and --allow IP.'
    else
        if [[ $bind == 127.* ]] || ! valid_ip "$peer" || [[ $peer == 127.* || $peer == "$bind" ]]; then
            fail 'Supply the separate trusted caller IPv4 with --allow. Prefer private networking.'
        fi
    fi
}
health() {
    local answer='' n
    for n in {1..20}; do
        if answer=$(curl --noproxy '*' -fsS --max-time 4 "$url/" 2>/dev/null) && [[ $answer == 'API is alive!' ]]; then
            break
        fi
        sleep 1
    done
    [[ $answer == 'API is alive!' ]] || fail "No valid response at $url/. Inspect journalctl -u vpanel -u vpanel-php"
    systemctl is-active --quiet x-ui.service || fail 'x-ui.service is not active.'
    for n in vpanel.service vpanel-php.service vpanel-reload.path; do
        systemctl is-active --quiet "$n" || fail "$n is not active."
    done
    runuser -u vpanel-api -- "$php" "$conf/probe.php" "$db" writable
    # shellcheck disable=SC2016
    curl --noproxy '*' -fsS --max-time 15 "$url/inbounds" |
        "$php" -r '$r=json_decode(stream_get_contents(STDIN),true); exit((($r["status"]??null)==="success" && is_array($r["data"]??null)) ? 0 : 1);' ||
        fail 'Laravel responded but the 3x-ui data check failed.'
    # shellcheck disable=SC2016
    curl --noproxy '*' -fsS --max-time 15 "$url/server" |
        "$php" -r '$r=json_decode(stream_get_contents(STDIN),true); exit(isset($r["cpu"],$r["memory"],$r["storage"])?0:1);' ||
        fail 'Server metrics failed. Check free, awk and PHP exec settings.'
    printf 'OK  Ubuntu %s / PHP %s / %s / SQLite / server metrics\n' "$VERSION_ID" "$pv" "$answer"
    printf 'Local: %s\n' "$url"
    if [[ $bind != 127.0.0.1 ]]; then printf 'Remote: http://%s:8009 (caller %s only)\n' "$bind" "$peer"; fi
}
is_managed=0
if [[ -f $conf/managed-v1 && -L $base/current ]]; then is_managed=1; fi
if [[ -z $bind ]]; then
    [[ $action != bind ]] || fail 'Choose --local or --bind IP --allow IP.'
    if ((is_managed)) && [[ -z $peer ]]; then
        read -r bind peer < "$conf/listen"
    else bind=127.0.0.1; fi
fi
validate_bind
if [[ $action == status ]]; then
    ((is_managed)) || fail 'No managed installation.'
    health
    exit 0
fi
if [[ $action == bind || $action == remove ]]; then
    ((is_managed)) || fail 'Only an installation managed by this kit can be changed.'
fi
if [[ $action != check ]]; then
    exec 9>/run/vpanel-sanaei.lock
    flock -n 9 || fail 'Another VPanel install is running.'
fi
if [[ $action == remove ]]; then
    read -r -p 'Archive this API and disable its services? Enter REMOVE to confirm: ' confirm
    [[ $confirm == REMOVE ]] || fail 'Cancelled.'
    archive=$(mktemp -d /var/backups/vpanel-remove.XXXXXXXX)
    systemctl disable --now vpanel.service
    systemctl stop vpanel-reload.path vpanel-php.service vpanel-reload.service
    for item in "${files[@]}"; do mv "$units/$item" "$archive/"; done
    systemctl daemon-reload
    for file in "$db" "$db-wal" "$db-shm" "$db-journal" /etc/x-ui; do
        if [[ -e $file && ! -L $file ]] && getfacl -cp "$file" | grep '^user:vpanel-api:' >/dev/null; then
            setfacl -x u:vpanel-api "$file"
        fi
    done
    mv "$conf" "$archive/config"
    mv "$base" "$archive/application"
    printf 'Archived in %s. x-ui and OS packages were retained.\n' "$archive"
    exit 0
fi
if (( !is_managed )); then
    [[ ! -e $base && ! -L $base && ! -e $conf && ! -L $conf ]] || fail 'Existing unmanaged deployment paths. Inspect before installing.'
    for item in vpanel-php.service vpanel-reload.path vpanel-reload.service; do
        [[ ! -e $units/$item && ! -L $units/$item ]] || fail "Unmanaged $item exists."
    done
    if systemctl cat vpanel.service >/dev/null 2>&1 || [[ -e $units/vpanel.service ]]; then
        if ((!legacy)) || [[ ! -f $units/vpanel.service || -L $units/vpanel.service ]] || ! grep -Eq '^ExecStart=/bin/bash /usr/local/bin/vpanel\.sh[[:space:]]*$' "$units/vpanel.service"; then
          fail 'Existing vpanel.service. Inspect it. For the original installer use install --replace-legacy.'
        fi
    elif command -v ss >/dev/null && [[ -n $(ss -H -ltn 'sport = :8009') ]]; then
        fail 'Port 8009 is already occupied. No services were stopped.'
    fi
fi
if [[ ! -r /usr/share/zoneinfo/Asia/Tehran ]]; then
    if [[ $action == install ]] && systemctl cat x-ui.service >/dev/null 2>&1; then
        apt-get -o Acquire::Retries=3 -o APT::Update::Error-Mode=any update
        apt-get -o DPkg::Lock::Timeout=180 --no-install-recommends -y install tzdata
        # A restarting panel may be in its normal systemd retry delay.
        for _ in {1..10}; do
            if systemctl is-active --quiet x-ui.service; then break; fi
            sleep 1
        done
    else
        fail 'Missing timezone data. Install tzdata for 3x-ui and ensure x-ui.service is running.'
    fi
fi
systemctl is-active --quiet x-ui.service || fail 'Start 3x-ui on this machine first. x-ui.service must be active.'
[[ -f $db && -s $db && ! -L $db && ! -L /etc/x-ui ]] || fail "Expected existing local SQLite database $db"
if [[ $action == check ]]; then
    printf 'Ubuntu %s, target PHP %s, active 3x-ui, database file OK.\n' "$VERSION_ID" "$pv"
    if [[ -x $php ]] && "$php" -r 'exit(extension_loaded("pdo_sqlite")?0:1);'; then
        "$php" "$src/deploy/probe.php" "$db"
    else echo 'SQLite schema will be checked after installing PHP.'; fi
    exit 0
fi
if [[ $action == install ]]; then
    [[ -f $src/api/composer.lock && -f $src/api/artisan && -f $src/api/.env.example ]] || fail 'Extract the whole package first.'
    packages=(ca-certificates curl procps mawk iproute2 acl nginx util-linux "php$pv-cli" "php$pv-fpm" "php$pv-common" "php$pv-xml" "php$pv-curl" "php$pv-mbstring" "php$pv-sqlite3" "php$pv-zip")
    if [[ ! -f $src/api/vendor/autoload.php ]]; then packages+=(composer unzip); fi
    apt-get -o Acquire::Retries=3 -o APT::Update::Error-Mode=any update
    if ! apt-cache show "php$pv-fpm" >/dev/null 2>&1; then
        echo 'PHP-FPM not found. Enabling the Ubuntu universe component.'
        apt-get -o DPkg::Lock::Timeout=180 install --no-install-recommends -y software-properties-common
        add-apt-repository --yes --no-update universe
        apt-get -o Acquire::Retries=3 -o APT::Update::Error-Mode=any update
    fi
    for item in "${packages[@]}"; do
        if ! apt-cache show "$item" >/dev/null 2>&1; then
            fail "Missing $item. Check the Ubuntu main and universe repositories."
        fi
    done
    fresh_nginx=0
    if [[ ! -e /etc/nginx && ! -x /usr/sbin/nginx ]]; then fresh_nginx=1; fi
    apt-get -o Acquire::Retries=3 -o DPkg::Lock::Timeout=180 --no-install-recommends -y install "${packages[@]}"
    if ((fresh_nginx)); then
        # The API runs an isolated server. Do not leave a newly installed default site on port 80.
        systemctl disable --now nginx.service
    fi
    "$php" "$src/deploy/probe.php" "$db"
    for item in vpanel-api vpanel-web; do
        if ! id "$item" >/dev/null 2>&1; then
            useradd --system --user-group --no-create-home --home-dir /nonexistent --shell /usr/sbin/nologin "$item"
        else
            [[ $(id -u "$item") != 0 && $(id -gn "$item") == "$item" && $(getent passwd "$item" | cut -d: -f7) == /usr/sbin/nologin ]] || fail "Conflicting account $item"
        fi
    done
fi
if [[ $bind != 127.0.0.1 ]]; then
    ip -o -4 addr show | awk '{split($4,a,"/");print a[1]}' | grep -Fx "$bind" >/dev/null ||
        fail "IPv4 $bind is not assigned locally. Use the private interface address for NAT."
fi
install -d -m 0755 /var/backups
backup=$(mktemp -d /var/backups/vpanel-before.XXXXXXXX)
active=0 enabled=0 switched=0 acl_changed=0
old='' new=''
if systemctl is-active --quiet vpanel.service; then active=1; fi
if systemctl is-enabled --quiet vpanel.service 2>/dev/null; then enabled=1; fi
if ((is_managed)); then
    old=$(readlink -f "$base/current")
    [[ $old == "$base"/releases/* && -f $old/.env ]] || fail 'Invalid current release.'
    cp -a "$conf" "$backup/config"
    printf '%s\n' "$old" > "$backup/previous-release"
fi
for item in "${files[@]}"; do
    if [[ -e $units/$item ]]; then cp -a "$units/$item" "$backup/$item"; fi
done
if [[ -f /usr/local/bin/vpanel.sh ]]; then cp -a /usr/local/bin/vpanel.sh "$backup/legacy.sh"; fi
rollback() {
    local rc=$? item
    if (( rc == 0 )); then return; fi
    set +e
    printf 'Install failed (code %s). Backup: %s\n' "$rc" "$backup" >&2
    if ((switched)); then
        journalctl -u vpanel -u vpanel-php -b -n 16 --no-pager >&2
        if [[ -f /run/vpanel-php/fpm.log ]]; then tail -n 10 /run/vpanel-php/fpm.log >&2; fi
        systemctl disable --now vpanel.service
        for item in "${files[@]}"; do
            rm -f "$units/$item"
            if [[ -e $backup/$item ]]; then cp -a "$backup/$item" "$units/$item"; fi
        done
        if [[ -d $conf ]]; then mv "$conf" "$backup/failed-config"; fi
        if [[ -d $backup/config ]]; then cp -a "$backup/config" "$conf"; fi
        rm -f "$base/current"
        if [[ -n $old ]]; then ln -s "$old" "$base/current"; fi
        systemctl daemon-reload
    fi
    if ((acl_changed)); then setfacl --restore="$backup/before.acl"; fi
    if [[ -n $new && -d $new ]]; then mv "$new" "$backup/failed-release"; fi
    if ((!is_managed)); then rmdir "$base/releases" "$base" 2>/dev/null || true; fi
    if ((switched && enabled)); then systemctl enable vpanel.service; fi
    if ((switched && active)); then systemctl start vpanel.service; fi
    exit "$rc"
}
trap rollback EXIT
trap 'exit 130' INT TERM
if [[ $action == install ]]; then
    if ((!is_managed)) && [[ ! -e $units/vpanel.service && -n $(ss -H -ltn 'sport = :8009') ]]; then
        fail 'Another process already uses TCP 8009.'
    fi
    install -d -m 0755 "$base" "$base/releases"
    new=$(mktemp -d "$base/releases/api.XXXXXXXX")
    cp -a "$src/api/." "$new/"
    rm -f "$new"/bootstrap/cache/*.php "$new/.env"
    install -d "$new/storage/framework/"{cache/data,sessions,views} "$new/storage/logs" "$new/bootstrap/cache"
    if [[ -n $old ]]; then
        key=$(sed -n 's/^APP_KEY=//p' "$old/.env")
        [[ $key =~ ^base64:[A-Za-z0-9+/]{43}=$ ]] || fail 'Invalid prior key. No rotation performed.'
    else
        key=$("$php" -r 'echo "base64:".base64_encode(random_bytes(32));')
    fi
    { grep -v '^APP_KEY=' "$new/.env.example"; printf 'APP_KEY=%s\n' "$key"; } > "$new/.env"
    unset key
    chown -R root:vpanel-api "$new"
    chmod -R u=rwX,g=rX,o= "$new"
    chown -R vpanel-api:vpanel-api "$new/storage" "$new/bootstrap/cache"
    (
        cd "$new"
        if [[ ! -f vendor/autoload.php ]]; then
            install -d -o vpanel-api -g vpanel-api -m 0750 vendor
            runuser -u vpanel-api -- env COMPOSER_HOME="$new/storage/composer" "$php" /usr/bin/composer install \
              --no-dev --no-scripts --no-plugins --no-interaction --prefer-dist --optimize-autoloader
            chown -R root:vpanel-api vendor
            chmod -R u=rwX,g=rX,o= vendor
        fi
        runuser -u vpanel-api -- "$php" artisan package:discover --no-interaction --no-ansi >/dev/null
        runuser -u vpanel-api -- "$php" artisan route:list --except-vendor --no-ansi >/dev/null
    )
    chown -R root:vpanel-api "$new/bootstrap/cache"
    chmod -R u=rwX,g=rX,o= "$new/bootstrap/cache"
    paths=(/etc/x-ui "$db")
    for item in "$db-wal" "$db-shm" "$db-journal"; do
        if [[ -f $item && ! -L $item ]]; then paths+=("$item"); fi
    done
    getfacl -p "${paths[@]}" > "$backup/before.acl"
    acl_changed=1
    setfacl -m u:vpanel-api:-wx /etc/x-ui
    setfacl -m u:vpanel-api:rw- "${paths[@]:1}"
    install -m 0644 "$src/deploy/probe.php" "$new/probe.php"
    runuser -u vpanel-api -- "$php" "$new/probe.php" "$db" writable
    rm -f "$new/probe.php"
fi
listen='' allow='' name='' pattern=''
if [[ $bind != 127.0.0.1 ]]; then
    listen="listen $bind:8009;"
    allow="allow $peer;"
    name=$bind
    pattern="|${bind//./[.]}"
fi
sed -e "s;@HOST@;$name;g" -e "s;@HOSTRX@;$pattern;g" \
    -e "s#@LISTEN@#$listen#g" -e "s#@ALLOW@#$allow#g" "$src/deploy/nginx.conf" > "$backup/next.conf"
switched=1
if ((active)); then systemctl stop vpanel.service; fi
install -d -m 0755 "$conf"
install -m 0644 "$backup/next.conf" "$conf/nginx.conf"
printf '%s %s\n' "$bind" "$peer" > "$conf/listen"
if [[ $action == install ]]; then
    install -m 0644 "$src/deploy/php-fpm.conf" "$src/deploy/probe.php" "$conf/"
    for item in "${files[@]}"; do
        sed "s/@PHP@/$pv/g" "$src/deploy/$item" > "$units/$item"
        chmod 0644 "$units/$item"
    done
    ln -s "$new" "$base/next.$$"
    mv -Tf "$base/next.$$" "$base/current"
    touch "$conf/managed-v1"
fi
systemctl daemon-reload
systemctl enable vpanel.service
systemctl start vpanel.service
health
trap - EXIT INT TERM
printf 'Configuration backup: %s\n' "$backup"
