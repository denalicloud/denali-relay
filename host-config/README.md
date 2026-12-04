# Host Configuration

Files to be deployed manually on the host system (not inside Docker containers).

## fail2ban

Protects SMTP ports 25, 465 and 587 from SASL brute-force attacks.

Important notes:

- The mail ports are published by Docker, so traffic goes through the `FORWARD` chain.
  The `ufw` action and `ufw deny` do not block it. The jail uses `iptables-multiport` on
  the `DOCKER-USER` chain instead.
- The relay log is in UTC. The jail sets `logtimezone = UTC`; without it fail2ban ignores
  the lines when the host timezone is not UTC and bans far fewer attackers than expected.
- Set `ignoreip` in the jail with your maintenance IPs, your own servers and trusted
  customer IPs before enabling it.

### Install

```bash
cp fail2ban/filter.d/relay-postfix-sasl.conf /etc/fail2ban/filter.d/
cp fail2ban/jail.d/relay-postfix-sasl.conf /etc/fail2ban/jail.d/
systemctl restart fail2ban
fail2ban-client status relay-postfix-sasl
iptables -S DOCKER-USER | grep f2b-relay-sasl   # the jump to the f2b chain must be there
```

## DOCKER-USER permanent blocks

`docker-user/docker-user-block.sh` re-applies permanent blocks (abusive IPs or CIDRs) on
ports 25, 465 and 587. Fill the `BLOCKED` and `BRUTE` lists on the host, then enable the unit
so the rules survive reboots and Docker restarts.

```bash
cp docker-user/docker-user-block.sh /usr/local/sbin/ && chmod +x /usr/local/sbin/docker-user-block.sh
cp systemd/docker-user-block.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now docker-user-block.service
iptables -L DOCKER-USER -n -v
```

## systemd — relay-postfix-log

Forwards Postfix container logs to `/var/log/relay-postfix.log` on the host.
Required by fail2ban to read Postfix authentication failures.

### Install

```bash
touch /var/log/relay-postfix.log
cp systemd/relay-postfix-log.service /etc/systemd/system/
systemctl daemon-reload
systemctl enable --now relay-postfix-log
```
