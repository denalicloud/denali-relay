#!/bin/bash
# relay-admin.sh — Denali PRO SA relay user management
# Usage: ./relay-admin.sh <command> [arguments]

set -uo pipefail

SASL_PASSWD="/opt/relay/postfix/sasl/sasl_passwd"
QUOTA_CONF="/opt/relay/policy-daemon/quota.conf"
COMPOSE_DIR="/opt/relay"
MAIN_CF="${RELAY_MAIN_CF:-/opt/relay/postfix/main.cf}"   # override only for tests

REDIS_PASS=$(grep requirepass /opt/relay/redis/redis.conf 2>/dev/null | awk '{print $2}')

usage() {
    echo "Usage: $0 <command> [arguments]"
    echo ""
    echo "Available commands:"
    echo "  add <user@domain> <password> [quota]   Add user (default quota: 1000)"
    echo "  remove <user@domain>                   Remove user"
    echo "  passwd <user@domain> <new_password>    Change password"
    echo "  quota <user@domain> <new_limit>        Change monthly quota"
    echo "  list                                   List users and quotas"
    echo "  stats                                  Redis counters for current month"
    echo "  reset <user@domain>                    Reset user's monthly counter"
    echo "  smarthost on <host[:port]> [-f] [reason]  Forward ALL outbound mail through an external server"
    echo "  smarthost off                          Back to direct delivery (removes the forwarding)"
    echo "  smarthost status                       Show current forwarding state"
    echo "  smarthost help [host] [port]           Print the commands to prepare the remote server"
    exit 1
}

redis_cmd() {
    docker compose -f "$COMPOSE_DIR/docker-compose.yml" exec -T redis \
        redis-cli -a "$REDIS_PASS" "$@" < /dev/null 2>/dev/null | grep -v "Warning" || true
}

restart_postfix() {
    echo "→ Restarting postfix..."
    docker compose -f "$COMPOSE_DIR/docker-compose.yml" restart postfix
}

restart_policy() {
    echo "→ Restarting policy-daemon..."
    docker compose -f "$COMPOSE_DIR/docker-compose.yml" restart policy-daemon
}

restart_webui() {
    echo "→ Restarting webui..."
    docker compose -f "$COMPOSE_DIR/docker-compose.yml" restart webui
}

cmd_add() {
    local userhost="$1"
    local pass="$2"
    local quota="${3:-1000}"

    [ -z "$userhost" ] || [ -z "$pass" ] && { echo "Error: specify user@domain and password"; exit 1; }

    if grep -q "^${userhost}" "$SASL_PASSWD" 2>/dev/null; then
        echo "Error: user $userhost already exists"
        exit 1
    fi

    printf '%s\t%s\n' "$userhost" "$pass" >> "$SASL_PASSWD"
    chmod 600 "$SASL_PASSWD"

    sed -i "/^\[quotas\]/a ${userhost} = ${quota}" "$QUOTA_CONF"

    echo "✓ User $userhost added with quota $quota"
    restart_postfix
    restart_policy
}

cmd_remove() {
    local userhost="$1"
    [ -z "$userhost" ] && { echo "Error: specify user@domain"; exit 1; }

    if ! grep -q "^${userhost}" "$SASL_PASSWD" 2>/dev/null; then
        echo "Error: user $userhost not found"
        exit 1
    fi

    local user="${userhost%@*}"
    local domain="${userhost#*@}"

    sed -i "/^${userhost}/d" "$SASL_PASSWD"
    sed -i "/^${userhost}/d" "$QUOTA_CONF"

    docker compose -f "$COMPOSE_DIR/docker-compose.yml" exec -T postfix \
        saslpasswd2 -d -u "$domain" "$user" < /dev/null 2>/dev/null || true

    local key="quota:$(date +%Y-%m):${userhost}"
    redis_cmd del "$key" > /dev/null

    echo "✓ User $userhost removed"
    restart_postfix
    restart_policy
    restart_webui
}

cmd_passwd() {
    local userhost="$1"
    local newpass="$2"
    [ -z "$userhost" ] || [ -z "$newpass" ] && { echo "Error: specify user@domain and new password"; exit 1; }

    if ! grep -q "^${userhost}" "$SASL_PASSWD" 2>/dev/null; then
        echo "Error: user $userhost not found"
        exit 1
    fi

    sed -i "s|^${userhost}\t.*|${userhost}\t${newpass}|" "$SASL_PASSWD"
    chmod 600 "$SASL_PASSWD"

    echo "✓ Password updated for $userhost"
    restart_postfix
    restart_webui
}

cmd_quota() {
    local userhost="$1"
    local newquota="$2"
    [ -z "$userhost" ] || [ -z "$newquota" ] && { echo "Error: specify user@domain and quota"; exit 1; }

    if ! grep -q "^${userhost}" "$QUOTA_CONF" 2>/dev/null; then
        echo "Error: user $userhost not found in quota.conf"
        exit 1
    fi

    sed -i "s|^${userhost} = .*|${userhost} = ${newquota}|" "$QUOTA_CONF"

    echo "✓ Quota updated for $userhost: $newquota"
    restart_policy
}

cmd_list() {
    echo "=== Relay users and quotas ==="
    printf "%-35s %s\n" "USER" "MONTHLY QUOTA"
    echo "---------------------------------------------------"
    while IFS=$'\t' read -r userhost pass; do
        [ -z "$userhost" ] && continue
        quota=$(grep "^${userhost}" "$QUOTA_CONF" 2>/dev/null | awk -F' = ' '{print $2}')
        quota="${quota:-default}"
        printf "%-35s %s\n" "$userhost" "$quota"
    done < "$SASL_PASSWD"
}

cmd_stats() {
    local month count quota
    month=$(date +%Y-%m)
    echo "=== Send counters — $month ==="
    printf "%-35s %s\n" "USER" "SENT"
    echo "---------------------------------------------------"
    while IFS=$'\t' read -r userhost pass; do
        [ -z "$userhost" ] && continue
        count=$(docker compose -f "$COMPOSE_DIR/docker-compose.yml" exec -T redis \
            redis-cli -a "$REDIS_PASS" get "quota:${month}:${userhost}" \
            < /dev/null 2>/dev/null | grep -v "Warning" | tr -d '[:space:]') || true
        [ -z "$count" ] || [ "$count" = "nil" ] && count="0"
        quota=$(grep "^${userhost}" "$QUOTA_CONF" 2>/dev/null | awk -F' = ' '{print $2}')
        quota="${quota:-default}"
        printf "%-35s %s\n" "$userhost" "${count}/${quota}"
    done < "$SASL_PASSWD"
}

cmd_reset() {
    local userhost="$1"
    [ -z "$userhost" ] && { echo "Error: specify user@domain"; exit 1; }

    local key="quota:$(date +%Y-%m):${userhost}"
    redis_cmd del "$key" > /dev/null
    echo "✓ Counter reset for $userhost"
}


# ---------------------------------------------------------------------------
# Temporary smarthost (forward all outbound mail through an external server).
# Typical use: this relay's IP is blacklisted and a clean server relays for it.
# The block in main.cf is delimited by markers, so "off" removes exactly it.
# Domains listed in postfix/transport (e.g. libero.it) keep their own routing.
# ---------------------------------------------------------------------------
SH_BEGIN="# BEGIN SMARTHOST TEMP"
SH_END="# END SMARTHOST TEMP"

sh_postfix() {
    docker compose -f "$COMPOSE_DIR/docker-compose.yml" exec -T postfix "$@" < /dev/null
}

sh_reload() {
    if [ "${RELAY_NO_RELOAD:-0}" = "1" ]; then
        echo "→ (test mode) reload skipped"
        return 0
    fi
    sh_postfix postfix check >/dev/null 2>&1 || { echo "Error: postfix check failed"; return 1; }
    sh_postfix postfix reload 2>&1 | tail -1
}

sh_current() {
    if [ "${RELAY_NO_RELOAD:-0}" = "1" ]; then
        grep -E '^relayhost *=' "$MAIN_CF" | tail -1 | sed 's/^relayhost *= *//'
    else
        sh_postfix postconf -h relayhost 2>/dev/null | tr -d '\r'
    fi
}

sh_block_present() { grep -q "^${SH_BEGIN}" "$MAIN_CF" 2>/dev/null; }

cmd_smarthost_status() {
    local cur
    cur=$(sh_current)
    echo "=== Smarthost ==="
    if sh_block_present; then
        echo "Forwarding: ON  -> relayhost = ${cur}"
        grep "^${SH_BEGIN}" "$MAIN_CF"
    else
        echo "Forwarding: OFF (direct delivery) -> relayhost = [${cur}]"
    fi
    if [ "${RELAY_NO_RELOAD:-0}" != "1" ]; then
        echo "Queue: $(sh_postfix postqueue -p 2>/dev/null | tail -1)"
    fi
}

cmd_smarthost_on() {
    local target="" force=0 reason="" host port
    while [ $# -gt 0 ]; do
        case "$1" in
            -f|--force) force=1 ;;
            *) if [ -z "$target" ]; then target="$1"; else reason="${reason:+$reason }$1"; fi ;;
        esac
        shift
    done
    [ -z "$target" ] && { echo "Error: specify host[:port], e.g. smarthost on relay.example.net:2525"; exit 1; }

    host="${target%%:*}"
    port="25"
    [[ "$target" == *:* ]] && port="${target##*:}"
    [[ "$host" =~ ^[A-Za-z0-9]([A-Za-z0-9.-]*[A-Za-z0-9])?$ ]] || { echo "Error: invalid host '$host'"; exit 1; }
    [[ "$port" =~ ^[0-9]+$ ]] && [ "$port" -ge 1 ] && [ "$port" -le 65535 ] || { echo "Error: invalid port '$port'"; exit 1; }
    reason=$(printf '%s' "$reason" | tr -cd '[:alnum:] ._,:/@()-')

    if sh_block_present; then
        echo "Error: smarthost already ON ($(grep "^relayhost" "$MAIN_CF" | tail -1)). Run 'smarthost off' first."
        exit 1
    fi
    if grep -Eq '^relayhost *= *[^ ]' "$MAIN_CF"; then
        echo "Error: main.cf already has a relayhost outside the managed block. Not touching it."
        exit 1
    fi

    if ! timeout 6 bash -c "exec 3<>/dev/tcp/${host}/${port}" 2>/dev/null; then
        if [ "$force" -ne 1 ]; then
            echo "Error: cannot connect to ${host}:${port} from this server (firewall on the remote side?)."
            echo "Open it first (see the commands below) or use -f to force."
            sh_remote_help "$host" "$port"
            exit 1
        fi
        echo "Warning: ${host}:${port} not reachable, forced."
    fi

    local ts bak
    ts=$(date +%Y%m%d-%H%M%S)
    bak="${MAIN_CF}.bak-smarthost-${ts}"
    cp -a "$MAIN_CF" "$bak"

    {
        echo ""
        echo "${SH_BEGIN} $(date +%d/%m/%Y) (${reason:-no reason given}) - run 'relay-admin.sh smarthost off' to go back to direct delivery"
        echo "relayhost = [${host}]:${port}"
        echo "${SH_END}"
    } >> "$MAIN_CF"

    if ! sh_reload; then
        echo "Reload failed, restoring $bak"
        cp -a "$bak" "$MAIN_CF"
        sh_reload || true
        exit 1
    fi

    echo "✓ Smarthost ON -> [${host}]:${port}"
    echo "  Backup: $bak"
    echo "  relayhost now: $(sh_current)"
    echo "  Note: domains in postfix/transport keep their own routing."
    echo "  Go back with: $0 smarthost off"
}

cmd_smarthost_off() {
    if ! sh_block_present; then
        echo "Smarthost is already OFF (no managed block in main.cf)."
        exit 0
    fi
    local ts bak
    ts=$(date +%Y%m%d-%H%M%S)
    bak="${MAIN_CF}.bak-smarthost-${ts}"
    cp -a "$MAIN_CF" "$bak"

    sed -i "/^${SH_BEGIN}/,/^${SH_END}/d" "$MAIN_CF"
    # drop the blank line(s) left at the end of the file
    sed -i -e :a -e '/^\n*$/{$d;N;ba' -e '}' "$MAIN_CF"

    if ! sh_reload; then
        echo "Reload failed, restoring $bak"
        cp -a "$bak" "$MAIN_CF"
        sh_reload || true
        exit 1
    fi
    echo "✓ Smarthost OFF: direct delivery restored"
    echo "  Backup (with smarthost): $bak"
    echo "  relayhost now: [$(sh_current)]"
}

sh_remote_help() {
    local host="$1" port="$2" myip
    myip=$(ip route get 1.1.1.1 2>/dev/null | grep -oP 'src \K\S+' | head -1)
    myip="${myip:-<THIS_RELAY_IP>}"
    cat <<EOF

On the remote server (${host}) a dedicated smtpd service is needed, reachable only from this relay:

  # /etc/postfix/master.cf (append), then: postfix check && systemctl reload postfix
  ${port}      inet  n       -       y       -       -       smtpd
    -o syslog_name=postfix/relay-smarthost
    -o mynetworks=${myip}/32
    -o smtpd_relay_restrictions=permit_mynetworks,reject
    -o smtpd_recipient_restrictions=permit_mynetworks,reject
    -o smtpd_client_message_rate_limit=30
    -o smtpd_client_connection_count_limit=5
    -o smtpd_sasl_auth_enable=no

  ufw allow from ${myip} to any port ${port} proto tcp comment 'relay smarthost temp'

To close it afterwards: remove that block from master.cf, reload postfix and
  ufw delete allow from ${myip} to any port ${port} proto tcp
EOF
}

# Main
case "${1:-}" in
    add)    cmd_add "${2:-}" "${3:-}" "${4:-}" ;;
    remove) cmd_remove "${2:-}" ;;
    passwd) cmd_passwd "${2:-}" "${3:-}" ;;
    quota)  cmd_quota "${2:-}" "${3:-}" ;;
    list)   cmd_list ;;
    stats)  cmd_stats ;;
    reset)  cmd_reset "${2:-}" ;;
    smarthost)
        case "${2:-}" in
            on)     shift 2; cmd_smarthost_on "$@" ;;
            off)    cmd_smarthost_off ;;
            status) cmd_smarthost_status ;;
            help)   sh_remote_help "${3:-<remote-host>}" "${4:-2525}" ;;
            *)      usage ;;
        esac ;;
    *)      usage ;;
esac
