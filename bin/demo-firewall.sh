#!/usr/bin/env bash
# Host firewall for the demo's two networks that have a route out (step 7). Docker's own
# rules let any container on a non-internal network open connections anywhere; these rules,
# in Docker's DOCKER-USER chain (evaluated before Docker's), narrow that down:
#   edge (nginx):   may answer clients, may NOT open any connection out of the machine
#   egress (Squid): may open TCP 443 and 80 (signature downloads, which Squid's own policy
#                   limits to the ClamAV mirror) and DNS; nothing else (no mail ports)
# Every other demo network is internal (no route at all). Refused attempts are logged with
# the prefix "estatepro-demo-fw".
#   sudo demo-firewall.sh apply | remove | status
# Run at boot after Docker (deploy/systemd/estatepro-demo-firewall.service). Idempotent: the
# rules live in their own chain, which is flushed and refilled.
set -euo pipefail
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
E="${DEMO_BUILD_DIR:-$ROOT/build}/compose.env"
[ -f "$E" ] || { echo "firewall: run bin/demo-init.sh first" >&2; exit 1; }
EDGE="$(grep '^EDGE_SUBNET=' "$E" | cut -d= -f2)"; EGRESS="$(grep '^EGRESS_SUBNET=' "$E" | cut -d= -f2)"
[ -n "$EDGE" ] && [ -n "$EGRESS" ] || { echo "firewall: EDGE_SUBNET/EGRESS_SUBNET missing from compose.env" >&2; exit 1; }
C="${DEMO_FW_CHAIN:-ESTATEPRO-DEMO}"
IPT="${IPTABLES:-iptables}"

remove() {
  while $IPT -D DOCKER-USER -j "$C" 2>/dev/null; do :; done
  $IPT -F "$C" 2>/dev/null || true; $IPT -X "$C" 2>/dev/null || true
}
case "${1:-status}" in
  apply)
    $IPT -nL DOCKER-USER > /dev/null 2>&1 || { echo "firewall: DOCKER-USER chain missing (is Docker running with iptables?)" >&2; exit 1; }
    $IPT -N "$C" 2>/dev/null || $IPT -F "$C"
    $IPT -A "$C" -m conntrack --ctstate ESTABLISHED,RELATED -j RETURN
    # traffic between containers of the same network is not ours to judge here
    $IPT -A "$C" -s "$EDGE" -d "$EDGE" -j RETURN
    $IPT -A "$C" -s "$EGRESS" -d "$EGRESS" -j RETURN
    # egress proxy: web ports and DNS only
    for p in 443 80; do $IPT -A "$C" -s "$EGRESS" -p tcp --dport "$p" -j RETURN; done
    $IPT -A "$C" -s "$EGRESS" -p udp --dport 53 -j RETURN
    $IPT -A "$C" -s "$EGRESS" -p tcp --dport 53 -j RETURN
    for net in "$EDGE" "$EGRESS"; do
      $IPT -A "$C" -s "$net" -m conntrack --ctstate NEW -m limit --limit 6/min -j LOG --log-prefix "estatepro-demo-fw " --log-level 4
      $IPT -A "$C" -s "$net" -m conntrack --ctstate NEW -j DROP
    done
    $IPT -A "$C" -j RETURN
    $IPT -C DOCKER-USER -j "$C" 2>/dev/null || $IPT -I DOCKER-USER 1 -j "$C"
    echo "firewall: applied (edge $EDGE: no new outbound; egress $EGRESS: 80, 443, 53 only)" ;;
  remove) remove; echo "firewall: removed" ;;
  status)
    if $IPT -C DOCKER-USER -j "$C" 2>/dev/null; then echo "firewall: active"; $IPT -nvL "$C"; else echo "firewall: NOT active"; exit 1; fi ;;
  *) echo "usage: demo-firewall.sh apply|remove|status" >&2; exit 2 ;;
esac
