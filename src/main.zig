const std = @import("std");
const config = @import("config");
const options = @import("options");
const threads = @import("threads");
const auth = @import("auth");
const serverOps = @import("serverOps");


//Global const's
// Thread count.
// 1 thread accepts browser HTTP
// 1 thread accepts camera mutual TLS
// The rest route those connections
const MAX_THREAD_COUNT = options.max_threads;
const MAX_PARSING_THEADS = MAX_THREAD_COUNT - 2;


//##############################################################################
// Function:    main
//
// Description: This is the program entry point. It builds the allocator and
//              the threaded IO instance, installs the custom SIGINT handler
//              so threads.Running can shut everything down cleanly, then
//              loads config.zap.
//
//              After config is in place, one accept thread and N
//              connection-router threads are started against a shared stream
//              queue. The leftover loop just waits on the running flag until
//              Ctrl+C (or another cancellation) flips it.
//##############################################################################
pub fn main() !void {
    //**************************************************************************
    // BEGIN BOILER PLATE (Creating allocators and io)
    //**************************************************************************

    // Create allocator needed for multiple aspects of the program
    var allocator_object : std.heap.DebugAllocator(.{}) = .init;
    defer _ = allocator_object.deinit();
    const allocator = allocator_object.allocator();

    // Create threaded instance with multithreading support
    var threaded : std.Io.Threaded = .init(
        allocator,
        .{ 
            .environ = .empty,
            .concurrent_limit = .limited(MAX_THREAD_COUNT),
        }
    );
    defer threaded.deinit();

    // get io instance.
    const io = threaded.io();

    //**************************************************************************
    // END BOILER PLATE
    //**************************************************************************


    // Set up SIGINT handler for graceful closing
    var action : std.posix.Sigaction = .{
        .handler = .{ .handler = threads.ctrl_c_override },
        .mask = std.posix.sigemptyset(),
        .flags = 0,
    };
    std.posix.sigaction(.INT, &action, null);

    // Reading/establishing config file
    try config.establish_config(io, allocator);
    defer auth.freeAllocations(allocator);
    std.log.info("Desired Host from config: {s}", .{ config.get_desired_host() });

    var camera_credentials = try serverOps.CameraCredentials.load(allocator, io);
    defer camera_credentials.deinit(allocator);

    //Create queue for transferring connections between threads. 
    var buffer_for_streams : [25]threads.AcceptedConnection = undefined;
    var queue_for_streams : std.Io.Queue(threads.AcceptedConnection) = .init(&buffer_for_streams);

    var group : std.Io.Group = .init;
    defer group.await(io) catch {};

    try group.concurrent(io, threads.accept, .{ io, &queue_for_streams });
    try group.concurrent(io, threads.accept_cameras, .{ io, &queue_for_streams });

    //Create threads for operations/parsing accepted connections.
    for (0..MAX_PARSING_THEADS) |i| {
        try group.concurrent(
            io, 
            threads.connection_router,
            .{
                allocator,
                io,
                &queue_for_streams,
                @intCast(i),
                &camera_credentials,
            }
        );
    }

    //empty loop to wait for Ctrl+C thanks to sig override.
    while (threads.Running.load(.seq_cst)) {
    }
    group.cancel(io);
}
