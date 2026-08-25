#!/usr/bin/env bash
# Measures the actual cost of DNS resolution through a tunneled/proxied
# path, and shows why "remote DNS over TCP" specifically is expensive on
# a high-latency link — it isn't the RTT itself, it's paying a fresh TCP
# handshake for nearly every cache miss.
#
# Usage: check-dns-mode.sh <resolver-ip> <domain-to-resolve>
set -uo pipefail

RESOLVER="${1:?usage: check-dns-mode.sh <resolver-ip> <domain>}"
DOMAIN="${2:?usage: check-dns-mode.sh <resolver-ip> <domain>}"

echo "Baseline RTT to resolver:"
ping -c 3 "$RESOLVER" 2>/dev/null | tail -2

echo
echo "Cold TCP-DNS lookup (simulates a fresh connection per query, which is"
echo "what remote_dns_protocol=tcp does on every cache miss):"
if command -v dig &>/dev/null; then
    dig +tcp +time=3 "@$RESOLVER" "$DOMAIN" | grep -E "Query time|SERVER"
else
    echo "  'dig' not available — install bind-tools/dnsutils to run this check."
fi

echo
echo "UDP-DNS lookup for comparison (single round trip, no handshake):"
if command -v dig &>/dev/null; then
    dig +notcp +time=3 "@$RESOLVER" "$DOMAIN" | grep -E "Query time|SERVER"
fi

echo
echo "Why this matters at high RTT: a TCP handshake costs one full RTT"
echo "before the query itself can even be sent — so 'query time' for a"
echo "cold TCP lookup is roughly 2x the link RTT, not 1x. On a 120ms link"
echo "that's the difference between ~130ms and ~380ms per cache miss."
echo
echo "The fix, if your proxy supports it: switch remote DNS resolution"
echo "from tcp:// to doh:// (DNS-over-HTTPS) pointed at an IP LITERAL, not"
echo "a hostname — e.g. https://1.1.1.1/dns-query, not https://dns.google/"
echo "dns-query. A hostname target needs its own DNS lookup to bootstrap,"
echo "which is the exact chicken-and-egg cost you're trying to avoid."
echo "DoH keeps one HTTP/2 connection alive and multiplexed, so only the"
echo "first query pays connection setup — everything after is one RTT."
