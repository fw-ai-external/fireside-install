#!/bin/bash
# Run by prepare.sh when the host has an egress proxy.
set -euo pipefail
: "${EGRESS_PROXY:?}"
# With an egress proxy, only the gate may reach it. Jobs run on the Docker
# network GATE_SUBNET; the gate holds GATE_IP there. Drop the jobs' traffic to
# the proxy before Docker forwards it, so a job cannot skip the gate by using
# the proxy itself. The gate's own traffic leaves either from GATE_IP or from
# Docker's default network, outside GATE_SUBNET. The rules are rewritten on
# every start (they do not survive a reboot), the RETURN above the DROP.
: "${GATE_SUBNET:?}" "${GATE_IP:?}"
hostport="${EGRESS_PROXY#http://}"
hostport="${hostport%/}"
proxy_host="${hostport%:*}"
proxy_port="${hostport##*:}"
# The proxy's host goes to iptables as given: an IPv4 address (the network
# module's proxy_address) or a name. iptables resolves a name itself, through
# the C library (Container-Optimized OS has no getent), and writes one rule
# per IPv4 address, so a job can't reach the proxy at another of its
# addresses. A name that doesn't resolve fails the insert, and the script.
# Addresses are read when the rules are written, on every start.
for _ in $(seq 30); do
  iptables -w -L DOCKER-USER -n >/dev/null 2>&1 && break
  sleep 2
done
drop=(DOCKER-USER -s "$GATE_SUBNET" -d "$proxy_host" -p tcp --dport "$proxy_port" -j DROP)
gate=(DOCKER-USER -s "$GATE_IP" -d "$proxy_host" -p tcp --dport "$proxy_port" -j RETURN)
while iptables -w -D "${gate[@]}" 2>/dev/null; do :; done
while iptables -w -D "${drop[@]}" 2>/dev/null; do :; done
iptables -w -I "${drop[@]}"
iptables -w -I "${gate[@]}"
# What was written, for the console: a name's addresses appear here.
iptables -w -S DOCKER-USER | grep -e "--dport $proxy_port " >&2 || true
