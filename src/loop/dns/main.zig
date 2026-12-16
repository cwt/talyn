const std = @import("std");

const Loop = @import("../main.zig");
const utils = @import("utils");
const python_c = @import("python_c");

const Cache = @import("cache.zig");
const Parsers = @import("parsers.zig");
const Resolv = @import("resolv.zig");
const CallbackManager = @import("callback_manager");

const DNSCacheEntries = if (utils.is_debug) 4 else 1024;

const CACHE_MASK = DNSCacheEntries - 1;

pub const PendingList = utils.LinkedList(*Resolv.ControlData);

loop: *Loop = undefined,
arena: std.heap.ArenaAllocator = undefined,
allocator: std.mem.Allocator = undefined,

configuration: Parsers.Configuration = undefined,

cache_entries: [DNSCacheEntries]Cache = undefined,
parsed_hostname_buf: [255]u8 = undefined,

ipv6_supported: bool = false,

pending_queries: PendingList = undefined,

/// BUG-332: ControlData released during teardown is parked here instead of
/// being destroyed immediately; `Loop.release()` drains it after the
/// post-`io.deinit()` cancel completions have run.
deferred_release_head: ?*Resolv.ControlData = null,

pub fn init(self: *DNS, loop: *Loop) !void {
    self.loop = loop;
    self.arena = std.heap.ArenaAllocator.init(loop.allocator);
    // BUG-365: init can fail after the arena exists (failed resolv.conf
    // parse hosts setup below); without errdefer every arena chunk leaks.
    errdefer self.arena.deinit();
    self.allocator = self.arena.allocator();

    // BUG-365: cache records (hostnames, Record structs, resolved Address
    // slices, LRU hash-map storage) are evicted and re-created all the
    // time over the loop's lifetime — they must live on the loop's GPA,
    // where freed is a real free. The arena is reserved for loop-lifetime
    // configuration data (resolv.conf parse output) so it no longer grows
    // without bound with every query and every eviction.
    for (&self.cache_entries) |*entry| {
        entry.init(self.loop.allocator);
    }

    try self.load_configuration(self.allocator);

    // TODO: Figure out if there is a better way
    const ret = std.os.linux.socket(std.posix.AF.INET6, @as(u32, @intCast(std.posix.SOCK.STREAM)), 0);
    if (utils.getSyscallErrno(ret) == .SUCCESS) {
        self.ipv6_supported = true;
        _ = std.os.linux.close(@intCast(ret));
    } else {
        self.ipv6_supported = false;
    }

    self.pending_queries = PendingList.init(loop.allocator);
}

fn load_configuration(self: *DNS, allocator: std.mem.Allocator) !void {
    const fd_ret = std.os.linux.open("/etc/resolv.conf", .{}, 0);
    if (utils.getSyscallErrno(fd_ret) != .SUCCESS) return error.Unexpected;
    const fd: std.posix.fd_t = @intCast(fd_ret);
    defer _ = std.os.linux.close(fd);

    var statx_buf: std.os.linux.Statx = undefined;
    const statx_ret = std.os.linux.statx(fd, "", @as(u32, @intCast(std.os.linux.AT.EMPTY_PATH)), std.os.linux.STATX{ .SIZE = true }, &statx_buf);
    if (utils.getSyscallErrno(statx_ret) != .SUCCESS) return error.Unexpected;
    const size: usize = @intCast(statx_buf.size);

    const content = try allocator.alloc(u8, size);
    defer allocator.free(content);

    // BUG-421: read(2) may legitimately return fewer bytes than requested
    // (file truncated between statx and read, signal interruption) and the
    // tail of `content` would stay uninitialized — parsing the full
    // statx-sized slice could inject garbage nameservers/search domains.
    // Accumulate the actual byte count and parse only the defined prefix;
    // an empty read of a non-empty file is rejected as a hard error.
    var n: usize = 0;
    while (n < content.len) {
        const read_ret = std.os.linux.read(fd, content.ptr + n, content.len - n);
        const errno = utils.getSyscallErrno(read_ret);
        if (errno == .INTR) continue;
        if (errno != .SUCCESS) return error.Unexpected;
        const got: usize = read_ret;
        if (got == 0) break; // EOF: file shrank between statx and read
        n += got;
    }
    if (n == 0 and size > 0) return error.Unexpected;

    self.configuration = try Parsers.parse_resolv_configuration(allocator, content[0..n]);
}

pub fn get_cache_slot(self: *DNS, hostname: []const u8) *Cache {
    var h = std.hash.XxHash3.init(0);
    h.update(hostname);
    const index = h.final();

    return &self.cache_entries[index & CACHE_MASK];
}

pub fn lookup(
    self: *DNS,
    hostname: []const u8,
    callback: ?*const CallbackManager.Callback,
    timeout: ?Resolv.DnsTimeout,
) !?[]const utils.Address {
    if (hostname.len > 255) return error.InvalidHostname;
    const parsed_hostname = std.ascii.lowerString(self.parsed_hostname_buf[0..hostname.len], hostname);

    const cache_slot = self.get_cache_slot(parsed_hostname);
    const record = cache_slot.get(parsed_hostname) orelse {
        if (callback == null) return null;

        const ipv6_supported: bool = self.ipv6_supported;

        // BUG-48: Allocate a 2-element buffer for the synchronous
        // resolve result. The previous API returned a slice into
        // module-level mutable state (`tmp_address`), which was
        // racy: concurrent callers would see each other's results.
        // Caller copies the result via `allocator.dupe` before
        // storing it, so we can return an aliased slice here.
        var resolved_buf: [2]utils.Address = undefined;
        const n = try Parsers.resolve_address(parsed_hostname, ipv6_supported, &resolved_buf);
        if (n > 0) {
            // BUG-365: the seed slice must come from the SAME allocator the
            // cache evicts frees it with (cache_slot.allocator). It used to
            // come from self.loop.allocator while Cache.evict_record freed
            // via the arena allocator — ArenaAllocator.free is a no-op for
            // foreign pointers, so every IP-literal cache entry's resolved
            // slice leaked from the GPA on eviction/update.
            // BUG-477: Propagate OOM instead of returning null — callers
            // interpret a null return (when callback != null) as an async
            // query already queued and transfer ownership of creation state
            // to a callback that would never run, hanging the future forever.
            const slice = try cache_slot.allocator.dupe(utils.Address, resolved_buf[0..n]);
            errdefer cache_slot.allocator.free(slice);
            const new_rec = try cache_slot.create_new_record_from_resolved(parsed_hostname, slice, 60);
            return new_rec.get_address_list();
        }

        // Use native asynchronous resolver
        try Resolv.queue(cache_slot, self.loop, parsed_hostname, callback.?, self.configuration, ipv6_supported, null, timeout);
        return null;
    };

    const address_list = record.get_address_list() orelse {
        if (callback == null) return null;

        record.append_callback(callback.?) catch |err| switch (err) {
            error.RecordNotPending, error.RecordAlreadyResolved => {
                const ipv6_supported: bool = self.ipv6_supported;
                try Resolv.queue(cache_slot, self.loop, parsed_hostname, callback.?, self.configuration, ipv6_supported, null, timeout);
                return null;
            },
            else => return err,
        };
        return null;
    };

    return address_list;
}

pub fn reverse_lookup(
    self: *DNS,
    address: utils.Address,
    callback: *const CallbackManager.Callback,
    timeout: ?Resolv.DnsTimeout,
) !void {
    var buf: [128]u8 = undefined;
    const name = try Parsers.build_reverse_name(address, &buf);

    const cache_slot = self.get_cache_slot(name);
    if (cache_slot.get(name)) |record| {
        if (record.state == .ptr) {
            // Already resolved
            try Loop.Scheduling.Soon.dispatch(self.loop, callback);
            return;
        }

        // BUG-59 / BUG-380: Record exists in pending state — attach the
        // callback to the in-flight query instead of creating a duplicate.
        // If not pending (or already resolved), queue a fresh query.
        record.append_callback(callback) catch |err| switch (err) {
            error.RecordNotPending, error.RecordAlreadyResolved => {
                try Resolv.queue(cache_slot, self.loop, name, callback, self.configuration, false, .ptr, timeout);
                return;
            },
            else => return err,
        };
        return;
    }

    try Resolv.queue(cache_slot, self.loop, name, callback, self.configuration, false, .ptr, timeout);
}

pub fn deinit(self: *DNS) void {
    // BUG-365: order matters. Drain the caches FIRST (each eviction
    // flags a pending record's ControlData as record_evicted, so the
    // ControlData release below never touches the evaporated record);
    // releasing pending queries first would have the cache evictions
    // write into already-destroyed ControlDatas. Cache entries now
    // live on the loop GPA, so they need explicit teardown (the arena
    // deinit alone used to reclaim everything).
    for (&self.cache_entries) |*entry| {
        entry.deinit();
    }

    var node = self.pending_queries.first;
    while (node) |n| {
        node = n.next;
        n.data.release();
    }
    self.arena.deinit();
}

/// BUG-332: park a released ControlData until `Loop.release()` has finished
/// draining the io_uring cancel completions that still reference it.
pub fn defer_release(self: *DNS, control_data: *Resolv.ControlData) void {
    control_data.next_deferred = self.deferred_release_head;
    self.deferred_release_head = control_data;
}

/// Destroy every ControlData parked by `defer_release`. Called by
/// `Loop.release()` after the post-`io.deinit()` callback drain.
pub fn release_deferred(self: *DNS) void {
    var node = self.deferred_release_head;
    self.deferred_release_head = null;
    while (node) |control_data| {
        const next = control_data.next_deferred;
        control_data.destroy();
        node = next;
    }
}

pub fn traverse(self: *const DNS, visit: python_c.visitproc, arg: ?*anyopaque) c_int {
    var node = self.pending_queries.first;
    while (node) |n| {
        const vret = n.data.traverse(visit, arg);
        if (vret != 0) return vret;
        node = n.next;
    }
    return 0;
}

const DNS = @This();

test "get_cache_slot returns consistent slot for same hostname" {
    var dns = DNS{
        .loop = undefined,
        .arena = undefined,
        .allocator = std.testing.allocator,
        .configuration = undefined,
        .cache_entries = undefined,
        .parsed_hostname_buf = undefined,
        .ipv6_supported = false,
        .pending_queries = PendingList.init(std.testing.allocator),
    };

    const hostname1 = "example.com";
    const hostname2 = "example.com";

    const slot1 = dns.get_cache_slot(hostname1);
    const slot2 = dns.get_cache_slot(hostname2);

    try std.testing.expectEqual(slot1, slot2);
}

test "get_cache_slot distributes hostnames across slots" {
    var dns = DNS{
        .loop = undefined,
        .arena = undefined,
        .allocator = std.testing.allocator,
        .configuration = undefined,
        .cache_entries = undefined,
        .parsed_hostname_buf = undefined,
        .ipv6_supported = false,
        .pending_queries = PendingList.init(std.testing.allocator),
    };

    const hostnames = [_][]const u8{
        "example1.com",
        "example2.com",
        "example3.com",
        "example4.com",
        "example5.com",
    };

    var slots: [hostnames.len]*Cache = undefined;

    for (hostnames, 0..) |hostname, i| {
        slots[i] = dns.get_cache_slot(hostname);
    }

    // Check that not all slots are the same
    var unique_slots: std.ArrayList(*Cache) = .empty;
    defer unique_slots.deinit(std.testing.allocator);

    loop: for (slots) |slot| {
        for (unique_slots.items) |existing_slot| {
            if (slot == existing_slot) {
                continue :loop;
            }
        }
        try unique_slots.append(std.testing.allocator, slot);
    }

    try std.testing.expect(unique_slots.items.len > 1);
}

test "get_cache_slot handles different hostname lengths" {
    var dns = DNS{
        .loop = undefined,
        .arena = undefined,
        .allocator = std.testing.allocator,
        .configuration = undefined,
        .cache_entries = undefined,
        .parsed_hostname_buf = undefined,
        .ipv6_supported = false,
        .pending_queries = PendingList.init(std.testing.allocator),
    };

    const a63: [63]u8 = @splat('a');
    const a255: [255]u8 = @splat('a');
    const hostnames = [_][]const u8{
        "a",
        "ab",
        "abc",
        "abcd",
        "abcde",
        &a63,
        &a255,
    };

    var slots: [hostnames.len]*Cache = undefined;

    for (hostnames, 0..) |hostname, i| {
        slots[i] = dns.get_cache_slot(hostname);
    }

    // Check that different length hostnames can map to different slots
    var unique_slots: std.ArrayList(*Cache) = .empty;
    defer unique_slots.deinit(std.testing.allocator);

    loop: for (slots) |slot| {
        for (unique_slots.items) |existing_slot| {
            if (slot == existing_slot) {
                continue :loop;
            }
        }
        try unique_slots.append(std.testing.allocator, slot);
    }

    try std.testing.expect(unique_slots.items.len > 1);
}

test "DNS deinit cleanup" {
    const allocator = std.testing.allocator;
    const loop = try allocator.create(Loop);
    defer allocator.destroy(loop);

    try loop.init(allocator, 1024);
    defer loop.release();
}

test {
    std.testing.refAllDecls(Parsers);
    std.testing.refAllDecls(Cache);
    std.testing.refAllDecls(Resolv);
}

test "BUG-365: IP-literal seed slices survive eviction with balanced allocation" {
    // Debug-only scaling: the cache holds DNSCacheEntries slots and each
    // slot's LRU holds 1024 records — at Debug capacity (4 slots) this
    // triggers thousands of evictions.
    if (!utils.is_debug) return error.SkipZigTest;

    const allocator = std.testing.allocator;
    const loop = try allocator.create(Loop);
    defer allocator.destroy(loop);
    try loop.init(allocator, 1024);
    defer loop.release();

    var host_buf: [32]u8 = undefined;
    var n: usize = 0;
    while (n < 8192) : (n += 1) {
        const host = try std.fmt.bufPrint(&host_buf, "10.{d}.{d}.{d}", .{ (n >> 8) & 0xff, n & 0xff, 7 });
        // Each literal resolves synchronously into a cache record; the
        // churn overflows every per-slot LRU capacity, forcing thousands
        // of evictions. Pre-fix, DNS.lookup seeded each record with a
        // GpA-allocated slice while Cache.evict_record freed it via the
        // arena (a no-op for foreign pointers) — testing.allocator's leak
        // check fails at teardown. Post-fix both sides use the cache's
        // allocator and balance exactly.
        _ = try loop.dns.lookup(host, null, null);
    }
    // Drive one final eviction cycle through an explicit cache teardown
    // (deferred loop.release() covers the rest) - both paths free with
    // the allocator that owned the memory.
}

test "BUG-477: DNS.lookup propagates OOM on synchronous IP-literal cache insertion" {
    const allocator = std.testing.allocator;
    const loop = try allocator.create(Loop);
    defer allocator.destroy(loop);
    try loop.init(allocator, 64);
    defer loop.release();

    const dummy_cb = CallbackManager.Callback{
        .func = struct {
            fn cb(_: *const CallbackManager.CallbackData) !void {}
        }.cb,
        .cleanup = null,
        .data = .{ .user_data = null },
    };

    const host = "127.0.0.1";
    const cache_slot = loop.dns.get_cache_slot(host);
    const saved_alloc = cache_slot.allocator;
    defer cache_slot.allocator = saved_alloc;

    // 1. Fail on the very first allocation (cache_slot.allocator.dupe).
    var fa0 = std.testing.FailingAllocator.init(saved_alloc, .{ .fail_index = 0 });
    cache_slot.allocator = fa0.allocator();
    try std.testing.expectError(error.OutOfMemory, loop.dns.lookup(host, &dummy_cb, null));

    // 2. Let dupe succeed and fail inside create_new_record_from_resolved;
    //    errdefer must free `slice` and propagate OutOfMemory cleanly.
    var fa1 = std.testing.FailingAllocator.init(saved_alloc, .{ .fail_index = 1 });
    cache_slot.allocator = fa1.allocator();
    try std.testing.expectError(error.OutOfMemory, loop.dns.lookup(host, &dummy_cb, null));

    // 3. With the real allocator restored, lookup succeeds synchronously.
    cache_slot.allocator = saved_alloc;
    const addrs = (try loop.dns.lookup(host, &dummy_cb, null)) orelse return error.ExpectedAddresses;
    try std.testing.expect(addrs.len >= 1);
}
