const std = @import("std");
const linux = std.os.linux;
const bulk_importer = @import("bulk_importer.zig");

const fd_t = linux.fd_t;
const DEFAULT_MODEL = "llama3.2:1b";

pub fn formatMoney(allocator: std.mem.Allocator, amount: f64) ![]u8 {
    const neg = amount < 0.0;
    const abs_val = if (neg) -amount else amount;
    const cents_total: u64 = @intFromFloat(@round(abs_val * 100.0));
    const dollars = cents_total / 100;
    const cents = cents_total % 100;

    var digits_buf: [32]u8 = undefined;
    const digits = try std.fmt.bufPrint(&digits_buf, "{d}", .{dollars});

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    if (neg) try out.append(allocator, '-');

    for (digits, 0..) |ch, idx| {
        if (idx > 0 and (digits.len - idx) % 3 == 0) {
            try out.append(allocator, ',');
        }
        try out.append(allocator, ch);
    }

    const cents_str = try std.fmt.allocPrint(allocator, ".{d:0>2}", .{cents});
    defer allocator.free(cents_str);
    try out.appendSlice(allocator, cents_str);

    return try out.toOwnedSlice(allocator);
}

fn appendJsonEscaped(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice(allocator, "\\\""),
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '\n' => try out.appendSlice(allocator, "\\n"),
            '\r' => try out.appendSlice(allocator, "\\r"),
            '\t' => try out.appendSlice(allocator, "\\t"),
            else => {
                if (c >= 0x20 and c <= 0x7E) {
                    try out.append(allocator, c);
                } else {
                    try out.append(allocator, ' ');
                }
            },
        }
    }
}

fn writeAllSocket(fd: fd_t, bytes: []const u8) bool {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const rc = linux.write(fd, bytes[sent..].ptr, bytes.len - sent);
        const signed: isize = @bitCast(rc);
        if (signed <= 0) return false;
        sent += @intCast(signed);
    }
    return true;
}

fn httpPostOllamaGenerate(allocator: std.mem.Allocator, json_body: []const u8) ?[]u8 {
    const sock_rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0);
    const sock_signed: isize = @bitCast(sock_rc);
    if (sock_signed < 0) return null;
    const fd: fd_t = @intCast(sock_rc);
    defer _ = linux.close(fd);

    // Keep connect/recv snappy so fallback never stalls HTTP requests
    var tv = linux.timeval{
        .sec = 4,
        .usec = 0,
    };
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&tv).ptr, @sizeOf(linux.timeval));
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.SNDTIMEO, std.mem.asBytes(&tv).ptr, @sizeOf(linux.timeval));

    var addr = linux.sockaddr.in{
        .family = linux.AF.INET,
        .port = std.mem.nativeToBig(u16, 11434),
        .addr = std.mem.nativeToBig(u32, 0x7F000001),
        .zero = std.mem.zeroes([8]u8),
    };

    const conn_rc = linux.connect(fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in));
    const conn_signed: isize = @bitCast(conn_rc);
    if (conn_signed < 0) return null;

    const req_hdr = std.fmt.allocPrint(
        allocator,
        "POST /api/generate HTTP/1.1\r\nHost: 127.0.0.1:11434\r\nContent-Type: application/json\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{json_body.len},
    ) catch return null;
    defer allocator.free(req_hdr);

    if (!writeAllSocket(fd, req_hdr)) return null;
    if (!writeAllSocket(fd, json_body)) return null;

    var raw_resp = std.ArrayList(u8).empty;
    defer raw_resp.deinit(allocator);

    var chunk: [4096]u8 = undefined;
    while (true) {
        const rd_rc = linux.read(fd, &chunk, chunk.len);
        const rd_signed: isize = @bitCast(rd_rc);
        if (rd_signed <= 0) break;
        const n: usize = @intCast(rd_signed);
        raw_resp.appendSlice(allocator, chunk[0..n]) catch return null;
    }

    const sep_idx = std.mem.indexOf(u8, raw_resp.items, "\r\n\r\n") orelse return null;
    const body_bytes = raw_resp.items[sep_idx + 4 ..];
    if (body_bytes.len == 0) return null;

    return allocator.dupe(u8, body_bytes) catch null;
}

fn extractOllamaResponseField(allocator: std.mem.Allocator, json_text: []const u8) ?[]u8 {
    const key = "\"response\"";
    const key_pos = std.mem.indexOf(u8, json_text, key) orelse return null;
    const after_key = json_text[key_pos + key.len ..];

    const colon_pos = std.mem.indexOfScalar(u8, after_key, ':') orelse return null;
    var i: usize = colon_pos + 1;
    while (i < after_key.len and (after_key[i] == ' ' or after_key[i] == '\t' or after_key[i] == '\r' or after_key[i] == '\n')) {
        i += 1;
    }
    if (i >= after_key.len or after_key[i] != '"') return null;
    i += 1;

    var out = std.ArrayList(u8).empty;
    errdefer out.deinit(allocator);

    while (i < after_key.len) {
        const c = after_key[i];
        if (c == '"') {
            if (out.items.len == 0) {
                out.deinit(allocator);
                return null;
            }
            return out.toOwnedSlice(allocator) catch null;
        }
        if (c == '\\' and i + 1 < after_key.len) {
            const esc = after_key[i + 1];
            switch (esc) {
                'n' => out.append(allocator, '\n') catch return null,
                'r' => out.append(allocator, '\r') catch return null,
                't' => out.append(allocator, '\t') catch return null,
                '"' => out.append(allocator, '"') catch return null,
                '\\' => out.append(allocator, '\\') catch return null,
                '/' => out.append(allocator, '/') catch return null,
                else => out.append(allocator, esc) catch return null,
            }
            i += 2;
        } else {
            out.append(allocator, c) catch return null;
            i += 1;
        }
    }

    out.deinit(allocator);
    return null;
}

fn queryLocalOllama(allocator: std.mem.Allocator, prompt: []const u8) ?[]u8 {
    var payload = std.ArrayList(u8).empty;
    defer payload.deinit(allocator);

    payload.appendSlice(allocator, "{\"model\":\"") catch return null;
    payload.appendSlice(allocator, DEFAULT_MODEL) catch return null;
    payload.appendSlice(allocator, "\",\"prompt\":\"") catch return null;
    appendJsonEscaped(allocator, &payload, prompt) catch return null;
    payload.appendSlice(allocator, "\",\"stream\":false}") catch return null;

    const resp_body = httpPostOllamaGenerate(allocator, payload.items) orelse return null;
    defer allocator.free(resp_body);

    return extractOllamaResponseField(allocator, resp_body);
}

fn fallbackLitigationPackage(
    allocator: std.mem.Allocator,
    p: bulk_importer.DelinquentParcel,
    filing_date: []const u8,
    unpaid_str: []const u8,
    yearly_str: []const u8,
    assessed_str: []const u8,
    market_str: []const u8,
    return_str: []const u8,
) ![]u8 {
    return try std.fmt.allocPrint(allocator,
        \\EIGHTH JUDICIAL DISTRICT COURT OF THE STATE OF NEVADA
        \\IN AND FOR THE COUNTY OF CLARK
        \\Case No.: A-26-984122-C | Dept. No.: VIII | Filing Date: {s}
        \\Plaintiff: CLARK COUNTY TAX LIEN INVESTMENT SYNDICATE, LLC
        \\Defendant: {s}; DOES 1 through 20
        \\COMPLAINT TO FORECLOSE DELINQUENT TAX LIEN & QUIET TITLE (NRS CH. 361)
        \\
        \\1. Plaintiff brings this action under NRS Chapter 361 to foreclose a delinquent real property tax lien and quiet title in Clark County, Nevada.
        \\
        \\2. Real Property Description (Single-Spaced): APN {s} | Situs: {s} | Area: {d} sq ft ({d:.2} sq ft/$ unpaid).
        \\
        \\3. Defendant {s} is the record owner subject to delinquent taxes, penalties, and interest of ${s} (Annual Tax: ${s}).
        \\
        \\4. Assessed Value is ${s} with an estimated market value of ${s}; statutory 6-month return at 10% per annum is +${s} as of {s}.
        \\
        \\5. WHEREFORE, Plaintiff requests foreclosure of the tax lien on APN {s}, quiet title barring equity of redemption, costs, and statutory interest.
    , .{
        filing_date,
        p.owner_name,
        p.apn,
        p.address,
        p.sqft,
        p.sqftPerDollar(),
        p.owner_name,
        unpaid_str,
        yearly_str,
        assessed_str,
        market_str,
        return_str,
        filing_date,
        p.apn,
    });
}

pub fn generateLitigationPackage(
    allocator: std.mem.Allocator,
    p: bulk_importer.DelinquentParcel,
    filing_date: []const u8,
) ![]u8 {
    const unpaid_str = try formatMoney(allocator, p.unpaid_taxes);
    defer allocator.free(unpaid_str);

    const yearly_str = try formatMoney(allocator, p.yearly_tax);
    defer allocator.free(yearly_str);

    const assessed_str = try formatMoney(allocator, p.assessed_value);
    defer allocator.free(assessed_str);

    const market_str = try formatMoney(allocator, p.real_estate_value);
    defer allocator.free(market_str);

    const return_str = try formatMoney(allocator, p.sixMonthReturn());
    defer allocator.free(return_str);

    const prompt = try std.fmt.allocPrint(
        allocator,
        "Draft a concise, formal Clark County Nevada Eighth Judicial District Court complaint under NRS Chapter 361 for APN {s}, Owner {s}, Situs {s}, SqFt {d} ({d:.2} sqft/$), Unpaid Taxes ${s}, Annual Tax ${s}, Assessed Value ${s}, Market Value ${s}, 6-Month 10% Return +${s}, Filing Date {s}. Keep caption and property description single-spaced and numbered allegations clear.",
        .{
            p.apn,
            p.owner_name,
            p.address,
            p.sqft,
            p.sqftPerDollar(),
            unpaid_str,
            yearly_str,
            assessed_str,
            market_str,
            return_str,
            filing_date,
        },
    );
    defer allocator.free(prompt);

    if (queryLocalOllama(allocator, prompt)) |ai_text| {
        return ai_text;
    }

    return try fallbackLitigationPackage(
        allocator,
        p,
        filing_date,
        unpaid_str,
        yearly_str,
        assessed_str,
        market_str,
        return_str,
    );
}
