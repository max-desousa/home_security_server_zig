//! Mutual TLS ingress for cameras.
//!
//! A connection on the camera port is accepted only when the peer presents a
//! certificate signed by certs/ca.crt and this process proves it holds
//! certs/node.key. After that handshake, the only HTTP request served is
//! POST /archival/...

const std = @import("std");
const tls = @import("tls");
const ComplexStream = @import("complexStream");
const archive = @import("archive.zig");

pub const CameraCredentials = struct {
    auth : tls.config.CertKeyPair,
    root_ca : tls.config.cert.Bundle,

    pub fn load(allocator : std.mem.Allocator, io : std.Io) !CameraCredentials {
        var cert_dir = std.Io.Dir.openDir(.cwd(), io, "certs", .{}) catch |err| {
            std.log.err("Could not open certs/ ({any}). Copy the server node files node.crt, node.key, and ca.crt there.", .{ err });
            return err;
        };
        defer cert_dir.close(io);

        var auth = try tls.config.CertKeyPair.fromFilePath(allocator, io, cert_dir, "node.crt", "node.key");
        errdefer auth.deinit(allocator);

        const root_ca = try tls.config.cert.fromFilePath(allocator, io, cert_dir, "ca.crt");
        return .{ .auth = auth, .root_ca = root_ca };
    }

    pub fn deinit(self : *CameraCredentials, allocator : std.mem.Allocator) void {
        self.auth.deinit(allocator);
        self.root_ca.deinit(allocator);
    }
};

pub fn handle_camera_upload(
    allocator : std.mem.Allocator,
    io : std.Io,
    stream : std.Io.net.Stream,
    creds : *CameraCredentials,
) void {
    serve(allocator, io, stream, creds) catch |err| {
        std.log.err("Camera connection closed: {any}", .{ err });
    };
}

fn serve(
    allocator : std.mem.Allocator,
    io : std.Io,
    stream : std.Io.net.Stream,
    creds : *CameraCredentials,
) !void {
    var tcp_read_buf : [tls.input_buffer_len]u8 = undefined;
    var tcp_write_buf : [tls.output_buffer_len]u8 = undefined;
    var tcp_reader = stream.reader(io, &tcp_read_buf);
    var tcp_writer = stream.writer(io, &tcp_write_buf);

    // IoSource is only used while the handshake runs. The finished connection
    // does not keep the Random pointer.
    const rng_src : std.Random.IoSource = .{ .io = io };
    var tls_conn = tls.server(&tcp_reader.interface, &tcp_writer.interface, .{
        .rng = rng_src.interface(),
        .auth = &creds.auth,
        .client_auth = .{
            .root_ca = creds.root_ca,
            .auth_type = .require,
        },
        .now = std.Io.Timestamp.now(io, .real),
    }) catch |err| {
        std.log.err("Camera mutual TLS handshake failed: {any}", .{ err });
        return err;
    };
    defer tls_conn.close() catch {};

    // This buffer has to hold the whole HTTP head. std.http.Server refuses a
    // head larger than the reader buffer.
    var app_read_buf : [8192]u8 = undefined;
    var app_write_buf : [8192]u8 = undefined;
    var tls_reader = tls_conn.reader(&app_read_buf);
    var tls_writer = tls_conn.writer(&app_write_buf);

    var complex_stream = try ComplexStream.create(stream, &.{}, &.{});
    try complex_stream.setup_on_reader_writer(&tls_reader.interface, &tls_writer.interface);

    const method = complex_stream.header_method orelse return error.NoMethod;
    if (method != .POST) {
        try complex_stream.request.respond("", .{
            .status = .method_not_allowed,
            .keep_alive = false,
        });
        return error.CameraRequestRejected;
    }
    if (!archive.is_archival_request(&complex_stream)) {
        try complex_stream.request.respond("", .{
            .status = .not_found,
            .keep_alive = false,
        });
        return error.CameraRequestRejected;
    }

    std.log.info("Accepted camera upload {s}", .{ complex_stream.header_target });
    archive.archive_payload(allocator, io, &complex_stream);
}
