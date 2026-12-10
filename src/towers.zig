const std = @import("std");
const linux = std.os.linux;

pub const CellTower = struct {
    id: []const u8,
    name: []const u8,
    lat: f64,
    lon: f64,
    height_ft: f64,
};

pub const NearestTowerResult = struct {
    tower: CellTower,
    distance_miles: f64,
};

pub fn haversineMiles(lat1_deg: f64, lon1_deg: f64, lat2_deg: f64, lon2_deg: f64) f64 {
    const earth_radius_miles: f64 = 3958.7613;
    const deg_to_rad: f64 = std.math.pi / 180.0;

    const phi1 = lat1_deg * deg_to_rad;
    const phi2 = lat2_deg * deg_to_rad;
    const dphi = (lat2_deg - lat1_deg) * deg_to_rad;
    const dlambda = (lon2_deg - lon1_deg) * deg_to_rad;

    const sin_dphi_2 = @sin(dphi * 0.5);
    const sin_dlam_2 = @sin(dlambda * 0.5);

    const a = sin_dphi_2 * sin_dphi_2 +
        @cos(phi1) * @cos(phi2) * sin_dlam_2 * sin_dlam_2;
    const clamped_a = if (a > 1.0) 1.0 else if (a < 0.0) 0.0 else a;
    const c = 2.0 * std.math.atan2(@sqrt(clamped_a), @sqrt(1.0 - clamped_a));

    return earth_radius_miles * c;
}

pub fn findNearestTower(towers: []const CellTower, prop_lat: f64, prop_lon: f64) ?NearestTowerResult {
    if (towers.len == 0) return null;

    var best_idx: usize = 0;
    var best_dist = haversineMiles(prop_lat, prop_lon, towers[0].lat, towers[0].lon);

    var i: usize = 1;
    while (i < towers.len) : (i += 1) {
        const d = haversineMiles(prop_lat, prop_lon, towers[i].lat, towers[i].lon);
        if (d < best_dist) {
            best_dist = d;
            best_idx = i;
        }
    }

    return NearestTowerResult{
        .tower = towers[best_idx],
        .distance_miles = best_dist,
    };
}

fn readEntireFileRaw(allocator: std.mem.Allocator, path: [*:0]const u8) ?[]u8 {
    const fd_rc = linux.openat(linux.AT.FDCWD, path, .{ .ACCMODE = .RDONLY }, 0);
    const fd_signed: isize = @bitCast(fd_rc);
    if (fd_signed < 0) return null;
    const fd: linux.fd_t = @intCast(fd_rc);
    defer _ = linux.close(fd);

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    var buf: [4096]u8 = undefined;
    while (true) {
        const rd_rc = linux.read(fd, &buf, buf.len);
        const rd_signed: isize = @bitCast(rd_rc);
        if (rd_signed <= 0) break;
        const n: usize = @intCast(rd_signed);
        out.appendSlice(allocator, buf[0..n]) catch return null;
    }

    return out.toOwnedSlice(allocator) catch null;
}

pub fn loadTowersCSV(allocator: std.mem.Allocator) !std.ArrayList(CellTower) {
    var list = std.ArrayList(CellTower).empty;
    errdefer list.deinit(allocator);

    const raw = readEntireFileRaw(allocator, "data/towers.csv") orelse return list;
    defer allocator.free(raw);

    var lines = std.mem.splitScalar(u8, raw, '\n');
    var line_no: usize = 0;
    while (lines.next()) |raw_line| : (line_no += 1) {
        const line = std.mem.trim(u8, raw_line, " \r\t");
        if (line.len == 0) continue;
        if (line_no == 0 and std.mem.startsWith(u8, line, "TOWER_ID")) continue;

        var fields = std.mem.splitScalar(u8, line, ',');
        const id_raw = std.mem.trim(u8, fields.next() orelse continue, " \t\"");
        const name_raw = std.mem.trim(u8, fields.next() orelse continue, " \t\"");
        const lat_raw = std.mem.trim(u8, fields.next() orelse continue, " \t\"");
        const lon_raw = std.mem.trim(u8, fields.next() orelse continue, " \t\"");
        const hgt_raw = std.mem.trim(u8, fields.next() orelse "0", " \t\"");

        if (id_raw.len == 0) continue;

        const lat = std.fmt.parseFloat(f64, lat_raw) catch continue;
        const lon = std.fmt.parseFloat(f64, lon_raw) catch continue;
        const height_ft = std.fmt.parseFloat(f64, hgt_raw) catch 0.0;

        try list.append(allocator, CellTower{
            .id = try allocator.dupe(u8, id_raw),
            .name = try allocator.dupe(u8, name_raw),
            .lat = lat,
            .lon = lon,
            .height_ft = height_ft,
        });
    }

    return list;
}
