//! climux library root: pure/shared modules (protocol, vt, layout) plus
//! the server/client/pty plumbing so `zig build test` discovers all tests.
const std = @import("std");
pub const protocol = @import("protocol.zig");
pub const config = @import("config.zig");
pub const state = @import("state.zig");
pub const vt = @import("vt.zig");
pub const layout = @import("layout.zig");
pub const pty = @import("pty.zig");
pub const server = @import("server.zig");
pub const client = @import("client.zig");
pub const mcp = @import("mcp.zig");
pub const service = @import("service.zig");

test {
    std.testing.refAllDecls(@This());
}
