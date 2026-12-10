const std = @import("std");

pub const TaxRecord = struct {
    apn: []const u8,
    unpaid_taxes: f64,
    yearly_tax: f64,
    interest_rate: f64,
};
