# Benchmarks

Engine changes are measured with `idm-bench`, not judged by intuition. Several ideas that sounded better were slower until the benchmark showed why.

## The tool

```sh
swift build -c release --product idm-bench      # always measure release builds
.build/release/idm-bench [options]
```

| Option | Default | Meaning |
|---|---|---|
| `--size MB` | 200 | Size of the test file |
| `--rate MB/s` | 4 | Speed limit per connection on the local server |
| `--connections 1,4,8` | 1,4,8,16 | Connection counts to try |
| `--slow-every N` | off | Every Nth connection runs 10× slower |
| `--compare-splitting` | off | Also run plain halving next to the adaptive scheduler |
| `--runs N` | 1 | Repeat each configuration and report the median (and range) |
| `--url URL` | — | Download a real URL instead of using the local server |

Without `--url`, the tool starts `TestHTTPServer` on `127.0.0.1`. That server limits the speed of each TCP connection, which imitates servers that throttle per connection, the case where IDM-style downloading helps. Every result is checked byte for byte. The output also shows the number of TCP connections actually used and the HTTP protocol.

`IDM_TRACE=1` prints every scheduler decision (halve, split, takeover, release) with timestamps and speeds.

**Variance:** in "slow connection" scenarios, which connections end up slow depends on the order they connect, so single runs can differ by about 50%. Use `--runs 3` or more for those.

## Results

The results below were measured on 2026-11-27 on an Apple-silicon Mac over loopback. "Before" is the first version of the engine: one shared URLSession, byte-by-byte reading, and plain halving.

### Uneven connections: adaptive scheduler vs. plain halving

40 MB file, 2 MB/s per connection, every 2nd connection 10× slower, median of 5 runs:

| Connections | Halving | Adaptive | Faster by |
|---|---|---|---|
| 4 | 14.41 s | **9.06 s** | 37% |
| 8 | 9.14 s | **5.36 s** | 41% |

### Before and after (200 MB file)

| Scenario | Connections | Before | After |
|---|---|---|---|
| 4 MB/s per connection | 1 | 50.0 s | 50.0 s |
| | 16 | 3.16 s, 29 TCP connections | 3.15 s, 16 TCP connections |
| Every 4th connection slow | 4 | 18.8 s | **16.3 s** (best possible ≈ 16.1 s) |
| | 8 | 9.45 s | **8.97 s** |
| | 16 | 5.42 s | **5.31 s** |
| No speed limit | 1 | 337 MB/s | **530 MB/s** |
| | 8 | 825 MB/s | **959 MB/s** |

With an even per-connection limit, speed grows linearly with connections in both versions (4, 16, 31, 63 MB/s for 1, 4, 8 and 16 connections). That's expected: splitting cleverly only matters when connections differ.

### Real server

`https://proof.ovh.net/files/10Mb.dat`, which negotiated HTTP/3, single runs over the internet:

| Connections | Time | Speed | Connections used |
|---|---|---|---|
| 1 | 3.92 s | 2.7 MB/s | 1 |
| 8 | 2.04 s | 5.1 MB/s | 8 |

The trace showed takeovers of slow connections on this real server too. The same server once answered the probe with HTTP 429 (too many requests); handling that is on the to-do list.

## What the benchmark caught

The first version of adaptive splitting was **slower** than halving at 4 connections (13.7 s vs. 13.1 s). Tracing showed three causes:

1. Segments too new to measure were split 50/50, even when the connection asking was a slow one. **Fix:** remember each connection's speed from its previous segment and size its share by it.
2. Workers with nothing to claim exited, so no one was left to take over the last slow segment. **Fix:** idle workers wait and retry while work remains.
3. Slow connections only checked for a takeover after filling their 256 KiB buffer, which took seconds. **Fix:** also write and check every 200 ms.

A fourth problem: those waiting workers added up to 200 ms at the end of every download, which showed up as unlimited-speed downloads being slower with more connections. **Fix:** stop all workers as soon as every byte is written.
