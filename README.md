# `zzdds-microzig`

Reusable MicroZig MCU adapter for freestanding [`zzdds`](https://github.com/zz-iot/zzdds) targeting Cortex-M33 (`Raspberry Pi Pico 2 W` / RP2350 + CYW43439 Wi-Fi + lwIP raw UDP).

## Overview

Provides the MCU-side runtime, transport, and allocator primitives specified by `zzdds/docs/design/concurrency/mcu-adapter.md`:

- **`BoundedFreeList`** (`src/allocator.zig`): reclaiming fixed-buffer allocator with live/high-water telemetry.
- **`RxRing`** (`src/rx_ring.zig`): bounded static-slot UDP receive ring (`chained_mode = .drop` or `.copy` via `ChainAccumulator`) so lwIP `udp_recv` callbacks never run DDS code.
- **`MulticastTable` & `Cyw43McastHook`** (`src/multicast.zig`, `src/cyw43_mcast.zig`): L3 IGMP join/leave plus L2 RFC-1112 multicast MAC alias refcounting and rollback.
- **`UdpTransportCore` & `LwipOps`** (`src/udp_transport.zig`, `src/lwip_ops.zig`): `zzdds.transport.Transport` implementation over lwIP raw UDP PCBs with nonblocking TX (`WouldBlock` on transient queue pressure) and loopback filtering (`vtCanReach`).
- **`ProgressBackendAdapter`** (`src/progress_backend.zig`): drives `net.Interface.pollMax` + `RxRing` drain inside `zzdds.runtime.Runtime.drive()`.
- **`stack_watermark`** (`src/stack_watermark.zig`): Cortex-M33 stack painting and peak usage measurement.

## Build & Test (Zig 0.17.1)

`zzdds` is pinned directly from `zz-iot/zzdds` `main` in `build.zig.zon`. Firmware builds currently require a local sibling checkout of `../microzig` with the three pending upstream patches (`Interface.pollMax`, `udp_pcb_count`, and `<lwip/igmp.h>`).

### Host unit tests
```bash
zig build test
```

### Hardware bring-up & gate examples (Pico 2 W)
- **Gate A (unicast RTPS ping/pong):**
  ```bash
  zig build -Drelease -Drtps-unicast=true -Dwifi-config=/abs/path/to/secrets.zig -Dpeer-ip=<HOST_IP>
  zig build build-unicast-peer
  ./zig-out/bin/unicast_peer --iface <IFACE> --pico-ip <PICO_IP>
  ```
- **Gate B / Gate C (SPDP multicast + 48 KiB fragmented round-trip):**
  ```bash
  zig build -Drelease -Drtps-frag=true -Dwifi-config=/abs/path/to/secrets.zig -Dmulticast=true
  zig build build-frag-peer
  ./zig-out/bin/frag_peer --iface <IFACE> --bytes 49152 --count 5
  ```
- **Standalone probes:**
  - `zig build -Drelease` — minimal runtime probe
  - `zig build -Drelease -Dparticipant=true` — in-process typed participant probe
  - `zig build -Drelease -Dwifi-config=/abs/path/to/secrets.zig` — Wi-Fi UDP echo probe
