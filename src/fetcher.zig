const std = @import("std");
const http = std.http;

pub const CountyParcel = struct {
    apn: []const u8,
    address: []const u8,
    sqft: u32,
    assessed_value: f64,
    market_value: f64,
    unpaid_taxes: f64,
};

pub fn fetchParcelFromGIS(allocator: std.mem.Allocator, apn_query: []const u8) !CountyParcel {
    // Zig 0.17.1 http.Client requires an explicit io execution context
    var client = http.Client{
        .allocator = allocator,
        .io = .{},
    };
    defer client.deinit();

    const url_str = try std.fmt.allocPrint(
        allocator,
        "https://maps.clarkcountynv.gov/arcgis/rest/services/Assessor/ParcelEx/MapServer/0/query?where=APN%3D%27{s}%27&outFields=*&f=json",
        .{apn_query},
    );
    defer allocator.free(url_str);

    const uri = try std.Uri.parse(url_str);
    var server_header_buffer: [8192]u8 = undefined;
    
    var req = try client.open(.GET, uri, .{
        .server_header_buffer = &server_header_buffer,
    });
    defer req.deinit();

    try req.send();
    try req.finish();
    try req.wait();

    const body = try req.reader().readAllAlloc(allocator, 1024 * 1024 * 5);
    defer allocator.free(body);

    const parsed = try std.json.parseFromSlice(struct {
        features: []struct {
            attributes: struct {
                APN: []const u8,
                SITE_ADDR: ?[]const u8,
                SQFT: ?u32,
                NET_ASSESS_VAL: ?f64,
                YEARLY_TAX: ?f64,
            },
        },
    }, allocator, body, .{ .ignore_unknown_fields = true });
    defer parsed.deinit();

    if (parsed.value.features.len == 0) {
        return error.ParcelNotFound;
    }

    const attrs = parsed.value.features[0].attributes;
    const assessed = attrs.NET_ASSESS_VAL orelse 0.0;

    return CountyParcel{
        .apn = try allocator.dupe(u8, attrs.APN),
        .address = try allocator.dupe(u8, attrs.SITE_ADDR orelse "Unknown Address"),
        .sqft = attrs.SQFT orelse 0,
        .assessed_value = assessed,
        .market_value = assessed / 0.35,
        .unpaid_taxes = attrs.YEARLY_TAX orelse 0.0,
    };
}
