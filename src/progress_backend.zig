//! Cooperative MCU `ProgressBackend` implementing the 5 required hooks of
//! `zzdds.runtime.ProgressBackend.Vtable` (docs/design/concurrency/mcu-adapter.md#mcu-progress-backend-and-bounded-service).
//!
//! Leaves all 5 POSIX readiness hooks (`register`, `unregister`, `arm_output`,
//! `pause_input`, `resume_input`) null. Each `service(budget)` call:
//!   1. Runs a bounded NIC poll (`ops.pollMax(max_nic_frames)`), keeping
//!      worst-case service latency bounded under sustained LAN/broadcast load.
//!   2. Checks for link/IP transitions and notifies `LocatorChangeHandler`.
//!   3. Drains at most `budget` queued datagrams from the transport's static
//!      RX ring into `zzdds` `ReceiveHandler`s.

const std = @import("std");
const dds = @import("zzdds");
const runtime = dds.runtime;
const ProgressBackend = runtime.ProgressBackend;
const ServiceResult = runtime.ServiceResult;

pub const BackendStats = struct {
    service_calls: u64 = 0,
    nic_frames_polled: u64 = 0,
    nic_poll_errors: u32 = 0,
    rx_slots_serviced: u64 = 0,
    wait_calls: u64 = 0,
    max_service_gap_us: u64 = 0,
    max_service_duration_us: u64 = 0,
};

pub fn ProgressBackendAdapter(comptime TransportType: type, comptime Ops: type) type {
    return struct {
        const Self = @This();

        transport_ptr: *TransportType,
        ops: *Ops,
        max_nic_frames: usize = 6,
        wake_seq: u32 = 0,
        last_service_start_ns: ?i64 = null,
        stats: BackendStats = .{},

        pub fn init(transport_ptr: *TransportType, ops: *Ops, max_nic_frames: usize) Self {
            return .{
                .transport_ptr = transport_ptr,
                .ops = ops,
                .max_nic_frames = max_nic_frames,
            };
        }

        /// Wire the transport's `on_recv` wake hook to this backend. Must be
        /// called once the backend lives at its stable address.
        pub fn bindTransportWake(self: *Self) void {
            self.transport_ptr.setWakeHook(self, vtWake);
        }

        pub fn progressBackend(self: *Self) ProgressBackend {
            return .{
                .ctx = self,
                .vtable = &vtable,
            };
        }

        pub fn hasPendingRx(self: *const Self) bool {
            return self.transport_ptr.hasPendingRx();
        }

        pub fn backendStats(self: *const Self) BackendStats {
            return self.stats;
        }

        pub fn resetLatencyStats(self: *Self) void {
            self.stats.max_service_gap_us = 0;
            self.stats.max_service_duration_us = 0;
            self.last_service_start_ns = null;
        }

        const vtable: ProgressBackend.Vtable = .{
            .wake = vtWake,
            .wake_all = vtWake,
            .prepare_wait = vtPrepareWait,
            .wait = vtWait,
            .service = vtService,
        };

        fn of(ctx: *anyopaque) *Self {
            return @ptrCast(@alignCast(ctx));
        }

        fn vtWake(ctx: *anyopaque) void {
            const self = of(ctx);
            self.wake_seq +%= 1;
        }

        fn vtPrepareWait(ctx: *anyopaque) u32 {
            return of(ctx).wake_seq;
        }

        /// v1 cooperative superloop mode: return immediately if woken or RX is
        /// pending; otherwise sleep at most 1 ms (clamped to deadline) via `ops.sleepShortUs`.
        /// Applications driving with `rt.drive(max_turns, 0)` never enter `wait`.
        fn vtWait(ctx: *anyopaque, deadline_ns: ?i64, token: u32) void {
            const self = of(ctx);
            self.stats.wait_calls +%= 1;
            if (self.wake_seq != token or self.transport_ptr.hasPendingRx()) return;
            const now_ns = self.ops.nowNs();
            var sleep_us: u64 = 1000;
            if (deadline_ns) |dl| {
                if (dl <= now_ns) return;
                const rem_us: u64 = @intCast(@divTrunc(dl - now_ns, 1000));
                if (rem_us == 0) return;
                if (rem_us < sleep_us) sleep_us = rem_us;
            }
            self.ops.sleepShortUs(sleep_us);
        }

        fn vtService(ctx: *anyopaque, budget: u32) ServiceResult {
            const self = of(ctx);
            const start_ns = self.ops.nowNs();
            if (self.last_service_start_ns) |prev| {
                if (start_ns >= prev) {
                    const gap_us: u64 = @intCast(@divTrunc(start_ns - prev, 1000));
                    if (gap_us > self.stats.max_service_gap_us) {
                        self.stats.max_service_gap_us = gap_us;
                    }
                }
            }
            self.last_service_start_ns = start_ns;
            self.stats.service_calls +%= 1;

            // 1. Bounded NIC poll (also runs lwIP timers once).
            if (self.ops.pollMax(self.max_nic_frames)) |frames| {
                self.stats.nic_frames_polled +%= frames;
            } else |_| {
                self.stats.nic_poll_errors +%= 1;
            }

            // 2. Detect link up/down or DHCP IP transitions.
            _ = self.transport_ptr.checkLocatorChange();

            // 3. Drain at most `budget` slots from the static RX ring into zzdds.
            const res = self.transport_ptr.drainRx(budget);
            self.stats.rx_slots_serviced +%= res.serviced;

            const end_ns = self.ops.nowNs();
            if (end_ns >= start_ns) {
                const dur_us: u64 = @intCast(@divTrunc(end_ns - start_ns, 1000));
                if (dur_us > self.stats.max_service_duration_us) {
                    self.stats.max_service_duration_us = dur_us;
                }
            }
            return res;
        }
    };
}
