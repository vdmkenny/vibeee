//! sndd: the sound service.
//!
//! One process, one event loop, and a routing graph in the middle: every
//! program that makes or takes sound is a node with ports, the hardware
//! is a node like any other, and links decide who hears whom. Fan-in is
//! mixed, fan-out is copied, and the defaults point at the hardware until
//! somebody points them elsewhere.
//!
//! Frames ride shared rings; the channel carries only the graph's verbs.
//! The pace of everything is the hardware's period interrupt: the service
//! wakes when the engine finishes a period, mixes the next one from
//! whatever feeds the sink, and goes back to sleep. An idle machine takes
//! no interrupts and burns nothing; a playing one wakes at the period
//! rate and does a bounded mix each time. Nothing here polls.

const ac97 = @import("ac97.zig");
const audio = @import("lib").audio;
const dev = @import("dev.zig");
const es1370 = @import("es1370.zig");
const graph_mod = @import("lib").audiograph;
const hda = @import("hda.zig");
const irqroute = @import("ulib").irqroute;
const lib = @import("lib");
const log = @import("ulib").log;
const out = @import("ulib").out;
const pci = @import("ulib").pci;
const proto = @import("proto").audio;
const proto_devices = @import("proto").devices;
const std = @import("std");
const sys = @import("sys");
const quit = @import("ulib").quit;

/// The drivers this build knows. Which silicon each fits is the device
/// manager's knowledge, declared in `/lib/drivers/*.man`; this table only
/// joins an assigned name to the code compiled in beside this file.
const Driver = struct {
    name: []const u8,
    ops: dev.PcmOps,
};

const DRIVERS = [_]Driver{
    .{ .name = ac97.name, .ops = ac97.ops },
    .{ .name = hda.name, .ops = hda.ops },
    .{ .name = es1370.name, .ops = es1370.ops },
};

/// One driven device is this machine's world; the array exists so a second
/// is a constant away.
const MAX_DEVICES = 2;

var devices: [MAX_DEVICES]dev.PcmDev = undefined;
var device_count: usize = 0;

/// Which graph ports belong to the hardware, per device.
const DevicePorts = struct {
    sink: graph_mod.PortId = graph_mod.NONE,
    source: graph_mod.PortId = graph_mod.NONE,
};
var device_ports: [MAX_DEVICES]DevicePorts = @splat(.{});

var graph = graph_mod.Graph{};

/// The ring behind a client port, kept by port slot. A slot's segment is
/// made once and handed to each successive port on it: a program that opens
/// and drops a port repeatedly then costs nothing, and what is held is
/// bounded by the number of slots rather than by how often they turn over.
const ClientRing = struct {
    shm: u32 = 0,
    ev: u32 = 0,
    view: ?proto.View = null,
    /// The depth the segment was made for. A slot is kept for the next port
    /// that takes it, but only at the same depth: the client builds its
    /// view from the depth it asked for, and a smaller segment under a
    /// larger view is written past its end.
    depth: proto.Depth = .prompt,
    base: [*]u8 = undefined,

    fn release(self: *ClientRing) void {
        if (self.view == null) return;
        sys.shmUnmap(self.base);
        sys.close(self.shm);
        sys.close(self.ev);
        self.* = .{};
    }
};
var rings: [graph_mod.MAX_PORTS]ClientRing = @splat(.{});

var service: u32 = 0;
var doorbell: u32 = 0;

/// After this many consecutive silent periods the playback engine stops:
/// roughly a tenth of a second of nothing is a machine with nothing to
/// say, and a stopped engine is a machine taking no interrupts.
const QUIET_LIMIT = 16;

export fn _start() callconv(.c) noreturn {
    snddMain();
}

fn snddMain() noreturn {
    const channel = sys.svcRegister(proto.SERVICE) catch {
        log.note("sndd", "already serving; letting this instance stand down");
        sys.exit(0);
    };
    service = @intCast(channel);

    probe();
    if (device_count == 0 and assigned == 0) {
        log.warn("sndd", "the device manager assigned no sound hardware");
    }

    doorbell = sys.eventCreate() catch {
        log.fail("sndd", "no doorbell; giving up");
        sys.exit(1);
    };

    serve();
}

fn probe() void {
    var index: u32 = 0;
    while (device_count < MAX_DEVICES) : (index += 1) {
        var assignment = proto_devices.Assignment{};
        proto_devices.claimNext(proto.SERVICE, index, &assignment) catch break;

        assigned += 1;
        var known = false;
        for (DRIVERS) |driver| {
            if (!std.mem.eql(u8, driver.name, assignment.driverSlice())) continue;
            known = true;
            attach(driver, @bitCast(assignment.location));
        }

        // An assignment this build cannot drive is worth naming. "No sound
        // hardware" and "sound hardware nobody here can drive" are different
        // problems with the same silence, and the second one names the
        // driver that would have to exist.
        if (!known) {
            log.begin("sndd", .bad);
            out.text("assigned ");
            out.text(assignment.driverSlice());
            out.text(", which this build has no driver for");
            log.end();
        }
    }
}

/// How many devices the manager offered, whether or not any could be driven.
var assigned: usize = 0;

fn attach(driver: Driver, location: pci.Location) void {
    sys.claimDevice(location) catch {
        log.warn("sndd", "the device is already claimed");
        return;
    };

    var candidate = dev.PcmDev{
        .name = driver.name,
        .ops = driver.ops,
        .location = location,
        .conversion = dev.Conversion.of(driver.ops.rate) orelse {
            log.fail("sndd", "the device runs at a rate this service cannot convert");
            sys.releaseDevice(location) catch {};
            return;
        },
    };

    if (!driver.ops.open(location)) {
        sys.releaseDevice(location) catch {};
        return;
    }

    if (irqroute.routedLine("sndd", location)) |gsi| {
        if (sys.irqAttach(gsi)) |taken| {
            candidate.irq = taken;
            candidate.irq_gsi = gsi;
            // The quiesced INTx pin opens only once the handler path
            // stands, the same order every driver keeps.
            pci.enableInterrupt(location);
        } else |err| {
            log.begin("sndd", .warn);
            out.text("line ");
            out.decimal(gsi);
            out.text(" refused: ");
            out.text(@errorName(err));
            log.end();
            sys.releaseDevice(location) catch {};
            return;
        }
    } else {
        log.warn("sndd", "no interrupt line; device unused");
        sys.releaseDevice(location) catch {};
        return;
    }

    // The hardware enters the graph as an ordinary node: one sink that is
    // the way out of the machine, one source that is the way in. The
    // defaults point at the first hardware until somebody repoints them.
    const node_name = graph_mod.Name.of(driver.name) orelse return;
    const node = graph.addNode(node_name, .device, 0) catch return;
    const sink = graph.addPort(node, graph_mod.Name.of("out").?, .sink) catch return;
    const source = graph.addPort(node, graph_mod.Name.of("in").?, .source) catch return;
    device_ports[device_count] = .{ .sink = sink, .source = source };
    if (graph.default_sink == graph_mod.NONE) graph.default_sink = sink;
    if (graph.default_source == graph_mod.NONE) graph.default_source = source;

    devices[device_count] = candidate;
    device_count += 1;
    log.note("sndd", "driving the hardware");
}

// ---------------------------------------------------------------------------
// The event loop
// ---------------------------------------------------------------------------

fn serve() noreturn {
    var sources: [3 + MAX_DEVICES]u32 = undefined;
    sources[0] = service;
    sources[1] = doorbell;
    var source_count: usize = 2;
    for (devices[0..device_count]) |device| {
        sources[source_count] = device.irq;
        source_count += 1;
    }
    // The machine coming back from a sleep. A controller that lost its
    // power lost its ring pointers, its stream descriptors and everything
    // its codec was told, so the hardware is opened again.
    const wake_event = sys.watchWake() catch 0;
    const wake_index: ?usize = if (wake_event != 0) source_count else null;
    if (wake_event != 0) {
        sources[source_count] = wake_event;
        source_count += 1;
    }

    // The supervisor's request to go, last so the engines keep their
    // places. Answered by stopping what is playing, so the codec is not
    // left fetching from memory nobody owns.
    const quit_event = quit.event();
    const quit_index: ?usize = if (quit_event != 0) source_count else null;
    if (quit_event != 0) {
        sources[source_count] = quit_event;
        source_count += 1;
    }

    while (true) {
        // A running engine paces the loop with its own interrupts; the
        // deadline is only the stall watchdog. A silent machine waits
        // forever and costs nothing.
        const timeout: usize = if (anyRunning()) 150_000 else sys.FOREVER;
        const woke = sys.waitMany(sources[0..source_count], timeout) catch continue;

        if (woke < 0) {
            recoverStall();
            continue;
        }

        const index: usize = @intCast(woke);
        if (wake_index != null and index == wake_index.?) {
            takeTheHardwareAgain();
            continue;
        }
        if (quit_index != null and index == quit_index.?) {
            for (devices[0..device_count]) |*device| {
                if (device.running[@backingInt(dev.Direction.playback)]) stopPlayback(device);
            }
            sys.exit(0);
        }
        if (index == 0) {
            drain();
        } else if (index == 1) {
            wakeSinks();
        } else {
            const device = &devices[index - 2];
            const done = device.ops.irq();
            if (done.any()) advance(device, done);
            sys.irqAck(device.irq, done.any() or done.other);
        }
    }
}

/// Open every device again, the machine having been asleep.
///
/// The hardware only. The graph is this service's own and nothing in it
/// moved: the nodes, the ports and whatever anybody connected are all still
/// true, and a client's stream still points where it pointed. What is no
/// longer true is everything the controller was holding, which `open` writes
/// afresh.
///
/// Whatever was playing is not resumed. The ring it was fetching from is
/// still there but the engine's place in it is not, and a stream picked up
/// mid-buffer is a burst of noise; a client that wants to go on asks again.
fn takeTheHardwareAgain() void {
    for (devices[0..device_count]) |*device| {
        device.running = .{ false, false };

        if (!device.ops.open(device.location)) {
            log.warn("sndd", "the device did not open again after the sleep");
            continue;
        }
        // The pin is quiesced by the open, and opens again once the handler
        // path stands, which is the order every driver here keeps.
        pci.enableInterrupt(device.location);
        log.note("sndd", "driving the hardware again");
    }
}

fn anyRunning() bool {
    for (devices[0..device_count]) |device| {
        if (device.running[0] or device.running[1]) return true;
    }
    return false;
}

/// The watchdog fired with an engine running: the period interrupts have
/// stopped arriving. Stop and restart rather than guess why.
fn recoverStall() void {
    for (devices[0..device_count], 0..) |*device, i| {
        if (!device.running[@backingInt(dev.Direction.playback)]) continue;
        log.warn("sndd", "playback stalled; restarting the engine");
        stopPlayback(device);
        startPlaybackIfFed(device, &device_ports[i]);
    }
}

/// A producer rang: someone pushed frames or made a link worth serving.
fn wakeSinks() void {
    for (devices[0..device_count], 0..) |*device, i| {
        startPlaybackIfFed(device, &device_ports[i]);
        syncCapture(device, &device_ports[i]);
    }
}

fn startPlaybackIfFed(device: *dev.PcmDev, dports: *const DevicePorts) void {
    const playing = &device.running[@backingInt(dev.Direction.playback)];
    if (playing.* or dports.sink == graph_mod.NONE) return;
    if (!graph.hasSource(dports.sink)) return;

    // The driver primes the ring silent and starts with the whole ring
    // valid; the service mixes real audio ahead of the play position from
    // the first period interrupt on. The fill counter begins one ring
    // ahead, which is what keeps the last-valid mark leading the engine.
    device.quiet_periods = 0;
    if (device.ops.start(.playback)) {
        playing.* = true;
        device.fill = dev.PERIODS;
        device.conversion.restart(.playback);
    }
}

fn stopPlayback(device: *dev.PcmDev) void {
    device.ops.stop(.playback);
    device.running[@backingInt(dev.Direction.playback)] = false;
}

/// Capture runs exactly while something is linked from the device source.
fn syncCapture(device: *dev.PcmDev, dports: *const DevicePorts) void {
    const capturing = &device.running[@backingInt(dev.Direction.capture)];
    const wanted = dports.source != graph_mod.NONE and sinksOf(dports.source) != 0;
    if (wanted and !capturing.*) {
        device.drain = 0;
        device.conversion.restart(.capture);
        if (device.ops.start(.capture)) capturing.* = true;
    } else if (!wanted and capturing.*) {
        device.ops.stop(.capture);
        capturing.* = false;
    }
}

fn sinksOf(source: graph_mod.PortId) usize {
    var listed: [graph_mod.MAX_LINKS]graph_mod.PortId = undefined;
    return graph.sinksFrom(source, &listed).len;
}

/// Periods completed: refill playback behind the engine, hand capture
/// forward, and stop a stream that has gone quiet.
fn advance(device: *dev.PcmDev, done: dev.Completions) void {
    const found = indexOf(device) orelse return;
    const dports = &device_ports[found];

    // One fresh period mixed ahead for each the engine finished, its
    // last-valid mark walked forward to match. The engine never overtakes
    // the mark, so it never halts mid-tone.
    for (0..done.playback) |_| {
        mixPeriod(device, dports.sink);
    }
    if (done.playback != 0 and device.quiet_periods >= QUIET_LIMIT) {
        stopPlayback(device);
    }

    for (0..done.capture) |_| {
        pourPeriod(device, dports.source);
        // The drained slot is the engine's again, one lap behind it.
        device.ops.queued(.capture, (device.drain +% dev.PERIODS - 1) % dev.PERIODS);
    }
}

fn indexOf(device: *dev.PcmDev) ?usize {
    for (devices[0..device_count], 0..) |*candidate, i| {
        if (candidate == device) return i;
    }
    return null;
}

/// One playback period into the device's next slot, at the device's rate.
fn mixPeriod(device: *dev.PcmDev, sink: graph_mod.PortId) void {
    const buf = device.ops.period(.playback, device.fill);
    const filled = device.fill;
    device.fill +%= 1;
    device.ops.queued(.playback, filled);
    const period: []i16 = @alignCast(std.mem.bytesAsSlice(i16, buf));

    switch (device.conversion) {
        .none => mix(device, sink, period),
        .hz44100 => |*rates| {
            var mixed: [dev.MIX_SAMPLES]i16 = undefined;
            const frames = rates.playback.takes(dev.PERIOD_FRAMES);
            const at_service_rate = mixed[0 .. frames * dev.SHAPE.channels];
            mix(device, sink, at_service_rate);
            _ = rates.playback.run(at_service_rate, period);
        },
    }
}

/// Everything linked into the sink, mixed with each feeder's own volume
/// into `samples`, at the service's rate.
fn mix(device: *dev.PcmDev, sink: graph_mod.PortId, samples: []i16) void {
    @memset(samples, 0);

    if (sink == graph_mod.NONE) return;
    const sink_port = graph.portAt(sink) orelse return;

    var feeders: [graph_mod.MAX_LINKS]graph_mod.PortId = undefined;
    const feeding = graph.sourcesInto(sink, &feeders);

    var heard = false;
    var scratch: [dev.MIX_SAMPLES]i16 = undefined;
    for (feeding) |feeder| {
        const port = graph.portAt(feeder) orelse continue;
        const ring = rings[feeder].view orelse continue;

        const got = ring.frames.pop(std.mem.sliceAsBytes(scratch[0..samples.len]));
        if (got == 0) {
            ring.ctrl.starved +%= 1;
            continue;
        }
        heard = true;
        sys.eventSignal(rings[feeder].ev);

        // A muted sink is drained and signalled like any other. Mute silences
        // what comes out; it does not stop the stream. A feeder whose ring is
        // not emptied fills up and blocks on it, which stops the program.
        // Only the mixing is skipped, because the period is already silence.
        if (sink_port.muted) continue;

        const volume = audio.Volume{ .percent = port.volume, .muted = port.muted };
        audio.blend(volume.amplitude(), scratch[0 .. got / 2], samples);
    }

    if (heard) {
        // Measured off the mixed output rather than any one feeder, because
        // what a meter answers is "what is coming out", and what comes out
        // is the mix. The walk already touched every sample; the peak is a
        // comparison in a loop that exists.
        peaks.left = @max(peaks.left, audio.level(samples, 2, 0));
        peaks.right = @max(peaks.right, audio.level(samples, 2, 1));
        peaks.playing = 1;
    }

    device.quiet_periods = if (heard) 0 else device.quiet_periods +| 1;
}

/// The loudest since anybody last asked. Reading takes them, so every reader
/// sees the interval since the previous read rather than an all-time high.
var peaks: proto.LevelInfo = .{};

fn getLevels(token: u32) void {
    const answer = peaks;
    peaks = .{};
    replyBody(token, .{ .levels = answer });
}

/// One capture period: the device's frames, at the service's rate, into
/// every ring linked from its source port, each with the source's volume
/// applied.
fn pourPeriod(device: *dev.PcmDev, source: graph_mod.PortId) void {
    const buf = device.ops.period(.capture, device.drain);
    device.drain +%= 1;
    if (source == graph_mod.NONE) return;

    const captured: []const i16 = @alignCast(std.mem.bytesAsSlice(i16, buf));
    var converted: [dev.MIX_SAMPLES]i16 = undefined;
    const samples: []const i16 = switch (device.conversion) {
        .none => captured,
        .hz44100 => |*rates| converted[0 .. rates.capture.run(captured, &converted).made * dev.SHAPE.channels],
    };

    const source_port = graph.portAt(source) orelse return;
    const volume = (audio.Volume{ .percent = source_port.volume, .muted = source_port.muted }).amplitude();
    peaks.capture = @max(peaks.capture, audio.level(samples, 1, 0));

    var listed: [graph_mod.MAX_LINKS]graph_mod.PortId = undefined;
    for (graph.sinksFrom(source, &listed)) |sink| {
        const ring = rings[sink].view orelse continue;
        if (volume == .unity) {
            _ = ring.frames.push(std.mem.sliceAsBytes(samples));
        } else {
            var scaled: [dev.MIX_SAMPLES]i16 = undefined;
            audio.scale(volume, samples, &scaled);
            _ = ring.frames.push(std.mem.sliceAsBytes(scaled[0..samples.len]));
        }
        sys.eventSignal(rings[sink].ev);
    }
}

// ---------------------------------------------------------------------------
// The channel: the graph's verbs
// ---------------------------------------------------------------------------

fn drain() void {
    while (true) {
        var message = sys.Message{};
        const request = sys.recv(service, &message, sys.POLL) orelse return;
        handle(&message, request.token);
    }
}

fn handle(message: *const sys.Message, token: u32) void {
    const req = proto.requestIn(message) orelse return refuse(token);
    // A tag is a byte a client chose; one this protocol does not define is
    // refused rather than switched on, which would end the service.
    if (!proto.known(req.tag)) return refuse(token);

    switch (req.tag) {
        .node_create => nodeCreate(req, message.sender, token),
        .port_create => portCreate(req, message.sender, token),
        .port_drop => portDrop(req, message.sender, token),
        .link => joinPorts(req, token, true),
        .unlink => joinPorts(req, token, false),
        .set_default => setDefault(req, token),
        .set_volume => setVolume(req, token),
        .get_node => getNode(req, token),
        .get_port => getPort(req, token),
        .get_link => getLink(req, token),
        .get_master => getMaster(token),
        .get_levels => getLevels(token),
    }
}

/// Take out the nodes of programs that have ended. No exit notice reaches
/// this service, and a player that crashed would otherwise keep its node and
/// its links in the graph for good.
fn forgetTheGone() void {
    for (graph.nodes) |node| {
        if (node.live and node.owner != 0 and !sys.alive(node.owner)) graph.removeOwner(node.owner);
    }
}

fn nodeCreate(req: *const proto.Req, sender: u32, token: u32) void {
    forgetTheGone();
    const node_name = graph_mod.Name.of(req.nameSlice()) orelse return refuse(token);
    const id = graph.addNode(node_name, .program, sender) catch return refuse(token);
    replyBody(token, .{ .id = id });
}

fn portCreate(req: *const proto.Req, sender: u32, token: u32) void {
    const node: graph_mod.NodeId = @intCast(req.a & 0xFFFF);
    const owner = graph.nodeAt(node) orelse return refuse(token);
    if (owner.owner != sender) return refuse(token);

    const port_name = graph_mod.Name.of(req.nameSlice()) orelse return refuse(token);
    const direction: graph_mod.Direction = if (req.dir == 0) .source else .sink;
    const port = graph.addPort(node, port_name, direction) catch return refuse(token);

    // What the program asked to have held. A name this build does not
    // know is the shallow one, which is the safe answer: sound that is
    // late is worse than sound a program has to keep up with.
    const depth: proto.Depth = if (req.depth == @backingInt(proto.Depth.steady))
        .steady
    else
        .prompt;

    const ring = &rings[port];
    if (ring.view != null and ring.depth != depth) ring.release();
    if (ring.view == null) {
        const created = sys.shmCreate(proto.shmBytes(depth)) catch {
            graph.removePort(port);
            return refuse(token);
        };
        const base = sys.shmMap(@intCast(created), .{ .writable = true }) orelse {
            sys.close(@intCast(created));
            graph.removePort(port);
            return refuse(token);
        };
        const ev = sys.eventCreate() catch {
            sys.shmUnmap(base);
            sys.close(@intCast(created));
            graph.removePort(port);
            return refuse(token);
        };
        ring.shm = @intCast(created);
        ring.ev = ev;
        ring.base = base;
        ring.depth = depth;
        ring.view = proto.View.of(base, depth);
    }
    ring.view.?.ctrl.* = .{};

    var reply = proto.Rep{ .body = .{ .port = port } };
    var answer = sys.Message.init(std.mem.asBytes(&reply), &.{ ring.shm, ring.ev, doorbell });
    sys.replyMsg(service, token, &answer) catch {};
}

fn portDrop(req: *const proto.Req, sender: u32, token: u32) void {
    const port: graph_mod.PortId = @intCast(req.a & 0xFFFF);
    const found = graph.portAt(port) orelse return refuse(token);
    const owner = graph.nodeAt(found.node) orelse return refuse(token);
    if (owner.owner != sender or owner.owner == 0) return refuse(token);
    graph.removePort(port);
    // A program's node exists for its ports, and the client has no message
    // to drop it: the last port going takes the node with it, or every
    // program that ever played would keep one of the graph's few nodes.
    if (!graph.hasPorts(found.node)) graph.removeNode(found.node);
    replyBody(token, .{ .id = 0 });
}

fn joinPorts(req: *const proto.Req, token: u32, joining: bool) void {
    const source: graph_mod.PortId = @intCast(req.a & 0xFFFF);
    const sink: graph_mod.PortId = @intCast(req.b & 0xFFFF);
    const outcome = if (joining) graph.link(source, sink) else graph.unlink(source, sink);
    outcome catch return refuse(token);
    replyBody(token, .{ .id = 0 });
    // The topology changed: engines may need to run, or may stand down.
    wakeSinks();
}

fn setDefault(req: *const proto.Req, token: u32) void {
    const port: graph_mod.PortId = @intCast(req.a & 0xFFFF);
    const found = graph.portAt(port) orelse return refuse(token);
    switch (found.direction) {
        .sink => graph.default_sink = port,
        .source => graph.default_source = port,
    }
    replyBody(token, .{ .id = 0 });
}

fn setVolume(req: *const proto.Req, token: u32) void {
    const port: graph_mod.PortId = @intCast(req.a & 0xFFFF);
    if (graph.portAt(port) == null) return refuse(token);
    graph.ports[port].volume = @intCast(@min(req.b, 100));
    graph.ports[port].muted = req.dir != 0;

    // The hardware sink's volume is the hardware's own: the codec has an
    // attenuator, and using it beats scaling every sample in software.
    for (devices[0..device_count], device_ports[0..device_count]) |*device, dports| {
        if (dports.sink == port) {
            device.ops.setMaster(.{
                .percent = graph.ports[port].volume,
                .muted = graph.ports[port].muted,
            });
        }
    }
    replyBody(token, .{ .id = 0 });
}

fn getNode(req: *const proto.Req, token: u32) void {
    const id: graph_mod.NodeId = @intCast(req.a & 0xFFFF);
    if (id >= graph_mod.MAX_NODES) return replyEnd(token);
    // A dead slot is a row to skip, not the end: the tables are sparse.
    const node = graph.nodeAt(id) orelse return replyBody(token, .{ .node = .{} });

    var info = proto.NodeInfo{ .kind = node.kind, .name_len = node.name.len };
    @memcpy(info.name[0..node.name.len], node.name.slice());
    replyBody(token, .{ .node = info });
}

fn getPort(req: *const proto.Req, token: u32) void {
    const id: graph_mod.PortId = @intCast(req.a & 0xFFFF);
    if (id >= graph_mod.MAX_PORTS) return replyEnd(token);
    const port = graph.portAt(id) orelse
        return replyBody(token, .{ .port_info = .{ .id = graph_mod.NONE } });

    var info = proto.PortInfo{
        .node = port.node,
        .id = id,
        .name_len = port.name.len,
        .direction = port.direction,
        .volume = port.volume,
        .muted = @intFromBool(port.muted),
        .default = @intFromBool(graph.default_sink == id or graph.default_source == id),
    };
    @memcpy(info.name[0..port.name.len], port.name.slice());
    replyBody(token, .{ .port_info = info });
}

fn getLink(req: *const proto.Req, token: u32) void {
    var seen: u32 = 0;
    for (graph.links) |edge| {
        if (!edge.live) continue;
        if (seen == req.a) {
            replyBody(token, .{ .link_info = .{ .source = edge.source, .sink = edge.sink } });
            return;
        }
        seen += 1;
    }
    replyEnd(token);
}

fn getMaster(token: u32) void {
    const sink = graph.default_sink;
    const port = graph.portAt(sink) orelse return refuse(token);
    replyBody(token, .{ .volume = .{
        .percent = port.volume,
        .muted = @intFromBool(port.muted),
    } });
}

fn refuse(token: u32) void {
    var reply = proto.Rep{ .status = .refused };
    replyWith(token, &reply);
}

fn replyEnd(token: u32) void {
    var reply = proto.Rep{ .status = .end };
    replyWith(token, &reply);
}

fn replyBody(token: u32, body: proto.Body) void {
    var reply = proto.Rep{ .body = body };
    replyWith(token, &reply);
}

fn replyWith(token: u32, reply: *const proto.Rep) void {
    proto.answer(service, token, reply);
}

comptime {
    _ = lib;
    _ = out;
}
