const builtin = @import("builtin");

const python_c = @import("python_c");
const talyn = @import("talyn");

const utils = @import("utils");
const future = talyn.Future;
const task = talyn.Task;
const loop = talyn.Loop;
const handle = talyn.Handle;
const timer_handle = talyn.TimerHandle;
const transports = talyn.Transports;

const static_talyn_types = .{ &future.Python.FutureType, &task.PythonTaskType, &handle.PythonHandleType, &timer_handle.PythonTimerHandleType, &utils.PseudoSocket.PseudoSocketType };

const static_talyn_modules_name = .{ "Future\x00", "Task\x00", "Handle\x00", "TimerHandle\x00", "PseudoSocket\x00" };

const dynamic_talyn_modules_init_fns = .{ loop.Python.create_type, transports.Stream.create_type, transports.StreamServer.create_type, transports.Datagram.create_type, transports.Subprocess.create_type };

const dynamic_talyn_types_ptrs = .{ &loop.Python.LoopType, &transports.Stream.StreamType, &transports.StreamServer.StreamServerType, &transports.Datagram.DatagramTransportType, &transports.Subprocess.SubprocessType };

const dynamic_talyn_modules_names = .{ "Loop\x00", "StreamTransport\x00", "StreamServer\x00", "DatagramTransport\x00", "SubprocessTransport\x00" };

fn module_cleanup(_: *python_c.PyObject) callconv(.c) void {
    // BUG-305: release the cached Python module references on EVERY
    // teardown, including free-threaded builds. The historical skip of
    // Python object cleanup in free-threading mode guarded against
    // teardown segfaults that traced back to the BUG-41-era double-decref
    // of type objects — which BUG-41 already removed. Plain Py_DecRef of
    // imported modules carries no such hazard: CPython's free-threaded
    // runtime supports concurrent reference counting, and interpreter
    // finalization reaches module dealloc after world threads are joined.
    //
    // release_python_imports() is itself race-safe under free-threading:
    // it swap-extracts each cached reference (BUG-305), so even if this
    // callback were invoked concurrently or reentrantly, every reference
    // would be decremented exactly once.
    utils.PythonImports.release_python_imports();
    if (builtin.single_threaded) {
        deinitialize_talyn_types();
    }
    // NOTE: Do NOT call utils.gpa.deinit() here. Under the -Ddebug-alloc
    // build the DebugAllocator's internal tracking structures can still be
    // locked (pointer-stability) at interpreter teardown, which turns the
    // cleanup into a hard panic (SIGABRT) instead of a clean exit. The OS
    // reclaims the memory at process exit, so skipping the explicit deinit
    // has no observable effect in production (c_allocator deinit is a no-op
    // anyway) and keeps debug-alloc teardown crash-free.
}

const std = @import("std");

fn ensure_fd_limit() void {
    // Raise RLIMIT_NOFILE before any types are initialized.
    // pytest collection and IO fixed-file registration both need
    // more than the SSH-default 1024 fds.
    // BUG-481 / BUG-260: Never lower an already-higher inherited soft limit,
    // and never ask for more than the hard limit rlim.max.
    const min_nofile: std.posix.rlim_t = 8256;
    const rlim = std.posix.getrlimit(.NOFILE) catch return;
    const target = @min(@max(rlim.cur, min_nofile), rlim.max);
    if (target > rlim.cur) {
        std.posix.setrlimit(.NOFILE, .{ .cur = target, .max = rlim.max }) catch |err| std.log.warn("setrlimit failed: {s}", .{@errorName(err)});
    }
}

fn decref_unregistered_dynamic_types(start_idx: usize, end_idx: usize) void {
    // Save/restore any active Python exception across heap-type decrefs
    // (BUG-346 ownership discipline: PyErr_SetRaisedException steals `saved_exc`).
    const saved_exc = python_c.PyErr_GetRaisedException();
    inline for (dynamic_talyn_types_ptrs, 0..) |ptr, idx| {
        if (idx >= start_idx and idx < end_idx) {
            const type_obj: *python_c.PyObject = if (@typeInfo(@TypeOf(ptr.*)) == .optional)
                @ptrCast(ptr.*.?)
            else
                @ptrCast(ptr.*);
            python_c.py_decref(type_obj);
        }
    }
    if (saved_exc) |exc| {
        python_c.PyErr_SetRaisedException(exc);
    }
}

fn initialize_talyn_types(created_dynamic_count: *usize) !void {
    ensure_fd_limit();
    inline for (static_talyn_types) |v| {
        if (python_c.PyType_Ready(v) < 0) {
            return error.PythonError;
        }
    }

    inline for (dynamic_talyn_modules_init_fns) |func| {
        try func();
        created_dynamic_count.* += 1;
    }
}

fn deinitialize_talyn_types() void {
    // BUG-41: Do NOT decref the type objects here. They were added to the
    // module via `PyModule_AddObjectRef` and our creation reference was already
    // released, so the module now owns them. If we also decref here, the second
    // decref underflows the refcount and causes use-after-free on interpreter
    // shutdown. Any unregistered heap types on a failed init path are released
    // by `decref_unregistered_dynamic_types` before calling this function.
    //
    // We still clear the dynamic-type pointer slots so any future accidental
    // access hits a clear null/undefined rather than a dangling pointer.
    inline for (dynamic_talyn_types_ptrs) |ptr| {
        if (@typeInfo(@TypeOf(ptr.*)) == .optional) {
            ptr.* = null;
        } else {
            ptr.* = undefined;
        }
    }
}

fn z_talyn_module_exec(module: *python_c.PyObject) !void {
    utils.init_gpa();
    loop.init_module(utils.gpa.allocator());

    try utils.PythonImports.initialize_python_imports();
    errdefer utils.PythonImports.release_python_imports();

    // BUG-484: Perform module initialization inside a `!void` helper so
    // errdefers actually execute on error, and track created/released dynamic
    // heap types so any type not yet released is decref'd on partial-init
    // failure (without double-decrefing types already registered on `module`).
    var created_dynamic_count: usize = 0;
    var released_dynamic_count: usize = 0;
    errdefer {
        decref_unregistered_dynamic_types(released_dynamic_count, created_dynamic_count);
        deinitialize_talyn_types();
    }

    try initialize_talyn_types(&created_dynamic_count);

    // Populate the module with the Talyn types.
    // BUG-451: PyModule_AddObject steals a reference only on SUCCESS, so a
    // failed add left the PyType_FromSpecWithBases reference owned by nobody.
    // PyModule_AddObjectRef never steals: the module takes its own reference
    // on success, and we release ours on both paths via py_decref.
    inline for (dynamic_talyn_modules_names, dynamic_talyn_types_ptrs) |name, obj| {
        const type_obj: *python_c.PyObject = if (@typeInfo(@TypeOf(obj.*)) == .optional)
            @ptrCast(obj.*.?)
        else
            @ptrCast(obj.*);
        const added = python_c.PyModule_AddObjectRef(module, name, type_obj);
        // A heap type's deallocation can run Python code and replace the
        // error raised by AddObjectRef, so save/restore it around py_decref
        // (BUG-346 ownership discipline: SetRaisedException steals `raised`).
        const raised = python_c.PyErr_GetRaisedException();
        python_c.py_decref(type_obj);
        released_dynamic_count += 1;
        if (added < 0) {
            if (raised) |exc| python_c.PyErr_SetRaisedException(exc);
            return error.PythonError;
        }
    }

    // Static PyTypeObjects are immortal; no new reference was created for
    // these slots, so the non-stealing AddObjectRef needs no release here.
    inline for (static_talyn_modules_name, static_talyn_types) |name, obj| {
        if (python_c.PyModule_AddObjectRef(module, name, @as(*python_c.PyObject, @ptrCast(obj))) < 0) {
            return error.PythonError;
        }
    }

    // Declare free-threaded safety when applicable.
    if (@hasDecl(python_c._c, "PyUnstable_Module_SetGIL")) {
        if (python_c.PyUnstable_Module_SetGIL(module, python_c.Py_MOD_GIL_NOT_USED) < 0) {
            return error.PythonError;
        }
    }
}

fn talyn_module_exec(module: *python_c.PyObject) callconv(.c) c_int {
    z_talyn_module_exec(module) catch return -1;
    return 0;
}

var talyn_module_slots = [_]python_c.PyModuleDef_Slot{
    .{ .slot = python_c.Py_mod_exec, .value = @ptrCast(@constCast(&talyn_module_exec)) },
    .{ .slot = python_c.Py_mod_gil, .value = if (@hasDecl(python_c._c, "PyUnstable_Module_SetGIL")) python_c.Py_MOD_GIL_NOT_USED else null },
    .{ .slot = 0, .value = null },
};

var talyn_module = python_c.PyModuleDef{
    .m_base = if (@hasField(python_c.PyObject, "ob_tid")) .{
        .ob_base = if (@hasField(python_c.PyObject, "ob_flags")) .{
            .ob_tid = 0,
            .ob_flags = if (@hasDecl(python_c._c, "_Py_STATICALLY_ALLOCATED_FLAG")) python_c._c._Py_STATICALLY_ALLOCATED_FLAG else 0,
            .ob_mutex = .{},
            .ob_gc_bits = 0,
            .ob_ref_local = python_c._c._Py_IMMORTAL_REFCNT_LOCAL,
            .ob_ref_shared = 0,
            .ob_type = null,
        } else .{
            .ob_tid = 0,
            ._padding = if (@hasDecl(python_c._c, "_Py_STATICALLY_ALLOCATED_FLAG")) python_c._c._Py_STATICALLY_ALLOCATED_FLAG else 0,
            .ob_mutex = .{},
            .ob_gc_bits = 0,
            .ob_ref_local = python_c._c._Py_IMMORTAL_REFCNT_LOCAL,
            .ob_ref_shared = 0,
            .ob_type = null,
        },
        .m_init = null,
        .m_index = 0,
        .m_copy = null,
    } else .{
        .ob_base = @import("std").mem.zeroes(python_c.PyObject),
        .m_init = null,
        .m_index = 0,
        .m_copy = null,
    },
    .m_name = "talyn_zig\x00",
    .m_doc = "Talyn: A lightning-fast Zig-powered event loop for Python's asyncio.\x00",
    .m_size = 0,
    .m_methods = null,
    .m_slots = @ptrCast(&talyn_module_slots),
    .m_free = @ptrCast(&module_cleanup),
};

export fn PyInit_talyn_zig() ?*python_c.PyObject {
    return python_c.PyModuleDef_Init(&talyn_module);
}
