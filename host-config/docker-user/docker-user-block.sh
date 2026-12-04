#!/bin/bash
# Permanently block abusive IPs/CIDRs on the mail ports published by Docker.
# `ufw deny` does not work for Docker published ports (FORWARD chain): use DOCKER-USER.
# Idempotent: safe to run repeatedly. The -C check must carry the same -m comment as the rule.
# Format: space separated IPs or CIDRs. Keep the reason in the comment next to the list.
BLOCKED=""   # e.g. "203.0.113.10"   # reason, date
BRUTE=""     # e.g. "198.51.100.0/24" # SASL brute force, date

block() {
  local list="$1" comment="$2" ip
  for ip in $list; do
    iptables -C DOCKER-USER -s "$ip" -p tcp -m multiport --dports 25,465,587 -m comment --comment "$comment" -j REJECT --reject-with tcp-reset 2>/dev/null \
    || iptables -I DOCKER-USER -s "$ip" -p tcp -m multiport --dports 25,465,587 -m comment --comment "$comment" -j REJECT --reject-with tcp-reset
  done
}

block "$BLOCKED" "abuse relay"
block "$BRUTE" "brute sasl"
