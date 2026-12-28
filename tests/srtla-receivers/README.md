# SRTLA receivers for interop tests

`SrtlaReceiverInteropSuite` (in `MoblinTests/Moblin/Media/Srtla/Interop/`) runs the real
`SrtlaClient` against these receivers, built from pinned upstream commits:

| Service | Source | Loopback port | SRT sink port |
| --- | --- | --- | --- |
| belabox | [BELABOX/srtla](https://github.com/BELABOX/srtla) `37862da` | 57101 | 57201 |
| irlserver | [irlserver/srtla](https://github.com/irlserver/srtla) `877dc16` | 57102 | 57202 |
| openirl | [OpenIRL/srtla](https://github.com/OpenIRL/srtla) `2b19d40` | 57103 | 57203 |
| ceralive | [CERALIVE/srtla](https://github.com/CERALIVE/srtla) `e6b5b7f` | 57104 | 57204 |

Each receiver forwards SRT to `host.docker.internal` on its sink port, where the suite
listens and answers with SRT ACKs. Any Docker setup that maps `host.docker.internal` to
the Mac works, for example Docker Desktop or OrbStack.

```sh
docker compose -f tests/srtla-receivers/compose.yml up -d --build
xcodebuild test -scheme Moblin -destination 'platform=macOS,variant=Mac Catalyst' \
    -only-testing:MoblinTests/SrtlaReceiverInteropSuite
docker compose -f tests/srtla-receivers/compose.yml down
```

The suite only runs against receivers that answer a registration on their port, and it
is skipped when none do. A run takes about a minute per receiver.

Each test sends about 5 Mbit/s of SRT data over two links, each through a UDP proxy
that can inject faults:

- A fresh link joins while the first link delivers. It carries only copies until the
  receiver acknowledges it, then it carries originals. Nothing is lost.
- A link registers, but nothing else gets through, as in issue 631. It never carries
  originals, its reconnects back off, and nothing is lost.
- The first link dies right after a fresh link registers. The fresh link takes over
  within two seconds.
- A fresh link registers, but its SRTLA ACKs never arrive, and then the first link
  dies. The fresh link takes over once the first link has timed out, about six seconds
  later. Until then nothing gets through.
