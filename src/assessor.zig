const std = @import("std");

pub const AssessorRecord = struct {
    apn: []const u8,
    address: []const u8,
    sqft: u32,
    assessed_value: f64,
    real_estate_value: f64,
};
