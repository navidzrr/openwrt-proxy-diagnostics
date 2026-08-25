# openwrt-proxy-diagnostics

Two small scripts for answering a question that "just run a speed test"
doesn't actually answer: **is a slow proxy CPU-bound, or RTT-bound** —
because the fix is completely different depending on which one it is, and
guessing wrong wastes real money (buying faster hardware for a latency
problem, or hunting for a closer server when the CPU is actually pinned).

## The core method: stream-scaling, not a single speedtest

```bash
./diagnose-proxy.sh https://speed.example.net/100MB.bin
```

Downloads the same URL through 1, 2, 4, 8, 16 parallel connections and
reads `/proc/stat` before and after each round for true CPU-busy
percentage — not `top`'s first snapshot, which is cumulative-since-boot
and reads as "97% idle" even under real load.

```
streams  aggregate      per-stream        cpu
1        32.0 Mbit      32.0 Mbit/stream  24%
2        63.3 Mbit      31.7 Mbit/stream  44%
4        129.8 Mbit     32.5 Mbit/stream  72%
8        192.2 Mbit     24.0 Mbit/stream  93%
16       190.5 Mbit     11.9 Mbit/stream  95%
```

This is a real result from a low-power ARM router (quad-core, no
AES/SHA crypto extensions) proxying over a high-latency link. Two
separate ceilings are visible in one table:

- **Aggregate throughput scales cleanly up to 4 streams, then flatlines
  right as CPU saturates at ~93–95%.** That's CPU-bound — proxied traffic
  gets decrypted and re-encrypted in userspace and can't take the kernel
  flow-offload path that direct traffic gets, so it costs meaningfully
  more CPU per Mbit. More streams past this point buys nothing.
- **Per-stream throughput sits flat at ~32 Mbit even at 4 streams, where
  CPU still has 28% headroom left.** That's bandwidth-delay product, not
  CPU — a single TCP connection can only have so much data in flight
  before it has to wait for an ACK, and on a high-RTT path that cap is
  low regardless of how idle the CPU is. This is why "my connection tests
  slow but the server isn't struggling" is a coherent, common finding:
  a single-threaded speed test measures exactly the ceiling this
  explains, not the machine's real capacity.

## Two things that look like fixes but aren't

**Switching cipher.** If the CPU has no AES-NI/ARM crypto extensions
(check `/proc/cpuinfo` — `aes`/`sha2` in the `Features` line), ChaCha20
is already the faster choice; "upgrading" to AES-GCM on that hardware
makes things worse, not better. Confirm what the CPU actually
accelerates before changing the cipher.

**Adding more relay hops "for redundancy" without measuring them.** A
plausible-looking config change (e.g. collapsing a double-hop chain, or
switching between two functionally similar proxy backends) can measure
*worse* than the existing setup despite looking simpler on paper. Always
A/B measure a proposed change against the live config rather than trust
that the more elegant-looking option wins — CPU-per-Mbit is the number
that settles it, not throughput alone, since a config that's faster only
because it uses more CPU isn't actually a fix on a CPU-bound box.

## Why the script uses fixed-size downloads instead of a time limit

An earlier version capped each stream with `timeout 5s curl ...`. That's
wrong in a way that isn't obvious until you hit it: `timeout` sends
SIGTERM to curl mid-transfer, and a SIGTERM'd curl process never reaches
the point where it prints its `-w` byte count — so every stream that
didn't finish inside the window silently reported **zero** bytes. The
symptom looks exactly like "throughput collapsed under load," when
what actually collapsed was the measurement.

The fix in [`diagnose-proxy.sh`](diagnose-proxy.sh) is `curl --range
0-N`: ask for a fixed, moderate byte count so curl runs to natural
completion and its self-reported size is trustworthy, with a generous
`SAFETY_TIMEOUT` only as a backstop against a truly hung connection.
(Caveat: a server that ignores range requests returns the full body
instead of the capped size — check `-w '%{http_code}'` if numbers look
implausibly large for the configured `BYTES_PER_STREAM`.)

## DNS latency: a separate, often bigger, perceived-slowness cause

```bash
./check-dns-mode.sh 203.0.113.20 example.com
```

Wraps `dig +tcp` vs `dig +notcp` against your resolver to make one thing
visible: if a proxy's remote DNS is configured over TCP, every cache miss
pays a full TCP handshake *before* the query is even sent — roughly 2×
the link RTT per lookup, not 1×. On a 120ms path that's the difference
between page loads feeling instant and feeling like they stall for
nearly half a second on every new domain, independent of the raw
throughput numbers above entirely.

The fix, if your proxy supports it, is switching remote DNS from
`tcp://` to `doh://` pointed at an **IP literal** (`https://1.1.1.1/dns-
query`), not a hostname — a hostname target needs its own DNS lookup to
bootstrap, which reintroduces the exact cost you're trying to remove.
DoH keeps one multiplexed HTTP/2 connection alive, so only the first
query pays setup; everything after is a single RTT.

## What these scripts don't try to do

No traffic generation beyond plain HTTP downloads and DNS queries — no
iperf3 orchestration, no protocol-specific proxy configuration. They
answer "is this CPU or latency" and "is DNS costing me a handshake per
lookup," which are the two questions that come up first, over and over,
before any protocol-specific tuning is worth attempting.
