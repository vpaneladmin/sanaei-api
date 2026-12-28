#!/usr/bin/env bash
# Control the installed service. systemd launches Nginx and PHP-FPM directly.
set -Eeuo pipefail
export PATH=/usr/sbin:/usr/bin:/sbin:/bin
here=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
action=${1:-status}
if (($# > 0)); then shift; fi
case "$action" in
    -h|--help)
        echo 'sudo bash vpanel.sh [status|start|stop|restart|logs|check|bind|remove]'
        echo 'sudo bash vpanel.sh bind --bind LOCAL_IPV4 --allow CALLER_IPV4'
        echo 'sudo bash vpanel.sh bind --local'
        exit 0 ;;
    start|stop|restart|logs|status|check|bind|remove) ;;
    *) echo 'Unknown action. Use --help.' >&2; exit 2 ;;
esac
[[ $EUID -eq 0 ]] || { echo 'Run with sudo or as root.' >&2; exit 1; }
if [[ $action != check && ! -f /etc/vpanel-api/managed-v1 ]]; then
    echo 'No managed VPanel deployment. Run the new install.sh first.' >&2
    exit 1
fi
if [[ $action != bind && $# -ne 0 ]]; then
    echo 'Only bind accepts additional options.' >&2
    exit 2
fi
case "$action" in
    logs) exec journalctl -u vpanel -u vpanel-php -u vpanel-reload.path -u vpanel-reload -b -n 100 --no-pager ;;
    stop) exec systemctl stop vpanel.service ;;
esac
for dir in "$here" "$here/sanaei-api" "$here/vpanel/sanaei-api"; do
    if [[ -f $dir/install.sh && -f $dir/deploy/probe.php ]]; then
        if [[ $action == start || $action == restart ]]; then
            systemctl "$action" vpanel.service
            action=status
        fi
        exec /bin/bash "$dir/install.sh" "$action" "$@"
    fi
done
echo 'Keep vpanel.sh beside the patched install.sh and deploy/ directory.' >&2
exit 1
