#!/bin/bash
# Container-Optimized OS's host firewall drops incoming connections, and it is
# reset on every boot: let the API's port in before each start. The VPC
# firewall rule still decides who may connect.
set -euo pipefail
: "${API_PORT:?}"
iptables -w -C INPUT -p tcp --dport "$API_PORT" -j ACCEPT 2>/dev/null ||
  iptables -w -A INPUT -p tcp --dport "$API_PORT" -j ACCEPT
