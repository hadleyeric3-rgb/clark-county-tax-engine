const std = @import("std");

pub fn runFileUtilsSimple(allocator: std.mem.Allocator) !void {
    _ = allocator;
    var args = std.process.args();
    _ = args.next(); // skip exe name
    
    const command = args.next() orelse return;
    const target = args.next() orelse return;

    if (std.mem.eql(u8, command, "mkdir")) {
        try std.fs.cwd().makePath(target);
        std.debug.print("Created directory: {s}\n", .{target});
    } else if (std.mem.eql(u8, command, "touch")) {
        const file = try std.fs.cwd().createFile(target, .{ .read = true });
        file.close();
        std.debug.print("Created file: {s}\n", .{target});
    }
}
