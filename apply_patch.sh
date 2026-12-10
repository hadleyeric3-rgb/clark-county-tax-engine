#!/usr/bin/env bash
set -euo pipefail

mkdir -p src data

cat << 'EOS' > src/bulk_importer.zig
const std = @import("std");
const linux = std.os.linux;

pub const DEFAULT_FILING_DATE = "2026-11-19";

pub const SortColumn = enum {
    return_val,
    filing_date,
    apn,
    address,
    owner,
    sqft,
    sqft_per_dollar,
    unpaid,
    yearly_tax,
    assessed,
    market_value,

    pub fn fromParam(raw: []const u8) SortColumn {
        if (std.mem.eql(u8, raw, "filing_date")) return .filing_date;
        if (std.mem.eql(u8, raw, "apn")) return .apn;
        if (std.mem.eql(u8, raw, "address")) return .address;
        if (std.mem.eql(u8, raw, "owner")) return .owner;
        if (std.mem.eql(u8, raw, "sqft")) return .sqft;
        if (std.mem.eql(u8, raw, "sqft_per_dollar")) return .sqft_per_dollar;
        if (std.mem.eql(u8, raw, "unpaid")) return .unpaid;
        if (std.mem.eql(u8, raw, "yearly_tax")) return .yearly_tax;
        if (std.mem.eql(u8, raw, "assessed")) return .assessed;
        if (std.mem.eql(u8, raw, "market_value")) return .market_value;
        return .return_val;
    }

    pub fn paramName(self: SortColumn) []const u8 {
        return switch (self) {
            .return_val => "return",
            .filing_date => "filing_date",
            .apn => "apn",
            .address => "address",
            .owner => "owner",
            .sqft => "sqft",
            .sqft_per_dollar => "sqft_per_dollar",
            .unpaid => "unpaid",
            .yearly_tax => "yearly_tax",
            .assessed => "assessed",
            .market_value => "market_value",
        };
    }
};

pub const SortDir = enum {
    asc,
    desc,

    pub fn fromParam(raw: []const u8) SortDir {
        if (std.mem.eql(u8, raw, "asc")) return .asc;
        return .desc;
    }

    pub fn label(self: SortDir) []const u8 {
        return switch (self) {
            .asc => "asc",
            .desc => "desc",
        };
    }
};

pub const DelinquentParcel = struct {
    apn: []const u8,
    owner_name: []const u8,
    address: []const u8,
    filing_date: []const u8,
    unpaid_taxes: f64,
    yearly_tax: f64,
    assessed_value: f64,
    real_estate_value: f64,
    sqft: u32,
    interest_rate: f64,

    pub fn sixMonthReturn(self: DelinquentParcel) f64 {
        return self.unpaid_taxes * (self.interest_rate / 2.0);
    }

    pub fn sqftPerDollar(self: DelinquentParcel) f64 {
        if (self.unpaid_taxes <= 0.0) return 0.0;
        return @as(f64, @floatFromInt(self.sqft)) / self.unpaid_taxes;
    }
};

fn cleanField(raw: []const u8) []const u8 {
    var trimmed = std.mem.trim(u8, raw, " \r\n\t\"");
    if (trimmed.len > 0 and trimmed[0] == '$') {
        trimmed = trimmed[1..];
    }
    return trimmed;
}

fn parseCurrency(allocator: std.mem.Allocator, raw: []const u8) !f64 {
    const cleaned = cleanField(raw);
    if (cleaned.len == 0) return 0.0;

    var buf = std.ArrayList(u8).empty;
    defer buf.deinit(allocator);
    for (cleaned) |c| {
        if (c != ',') try buf.append(allocator, c);
    }
    return std.fmt.parseFloat(f64, buf.items) catch 0.0;
}

fn nextCsvField(line: []const u8, cursor: *usize) ?[]const u8 {
    if (cursor.* >= line.len) return null;
    const start = cursor.*;
    var in_quotes = false;
    var i = start;
    while (i < line.len) : (i += 1) {
        if (line[i] == '"') {
            in_quotes = !in_quotes;
        } else if (line[i] == ',' and !in_quotes) {
            cursor.* = i + 1;
            return line[start..i];
        }
    }
    cursor.* = line.len;
    return line[start..];
}

fn readExternalCsv(allocator: std.mem.Allocator, path: [:0]const u8) ?[]u8 {
    const open_rc = linux.openat(linux.AT.FDCWD, path.ptr, .{ .ACCMODE = .RDONLY }, 0);
    const open_signed: isize = @bitCast(open_rc);
    if (open_signed < 0) return null;

    const fd: linux.fd_t = @intCast(open_rc);
    defer _ = linux.close(fd);

    var file_buf = std.ArrayList(u8).empty;
    errdefer file_buf.deinit(allocator);

    var chunk: [4096]u8 = undefined;
    while (true) {
        const read_rc = linux.read(fd, &chunk, chunk.len);
        const read_signed: isize = @bitCast(read_rc);
        if (read_signed < 0) {
            file_buf.deinit(allocator);
            return null;
        }
        if (read_signed == 0) break;
        const n: usize = @intCast(read_signed);
        file_buf.appendSlice(allocator, chunk[0..n]) catch {
            file_buf.deinit(allocator);
            return null;
        };
    }

    if (file_buf.items.len == 0) {
        file_buf.deinit(allocator);
        return null;
    }

    return file_buf.toOwnedSlice(allocator) catch null;
}

pub fn loadDelinquentCSV(allocator: std.mem.Allocator) !std.ArrayList(DelinquentParcel) {
    var list = std.ArrayList(DelinquentParcel).empty;
    errdefer list.deinit(allocator);

    const sample_csv =
        \\APN,OWNER,SITE_ADDRESS,UNPAID_BALANCE,YEARLY_TAX,ASSESSED_VAL,SQFT,FILING_DATE
        \\162-21-510-004,"VEGAS HOLDINGS LLC","3570 S Las Vegas Blvd, Las Vegas, NV 89109",$4850.25,$2425.12,$148750.00,2150,2026-11-19
        \\139-34-712-019,"FREMONT VENTURES INC","401 E Fremont St, Las Vegas, NV 89101",$11240.80,$5620.40,$315000.00,4800,2026-11-19
        \\177-22-302-011,"DESERT OASIS PROPERTIES LLC","2800 E Tropicana Ave, Las Vegas, NV 89121",$7650.50,$3825.25,$220000.00,3400,2026-11-19
    ;

    const disk_csv = readExternalCsv(allocator, "./data/parcels.csv");
    defer if (disk_csv) |d| allocator.free(d);

    const csv_data = disk_csv orelse sample_csv;

    var lines = std.mem.splitScalar(u8, csv_data, '\n');
    var row_index: usize = 0;

    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, "\r");
        row_index += 1;
        if (row_index == 1 or line.len == 0) continue;

        var cursor: usize = 0;
        const raw_apn = nextCsvField(line, &cursor) orelse continue;
        const raw_owner = nextCsvField(line, &cursor) orelse "Unknown Owner";
        const raw_addr = nextCsvField(line, &cursor) orelse "Address Pending";
        const raw_unpaid = nextCsvField(line, &cursor) orelse "0";
        const raw_yearly = nextCsvField(line, &cursor) orelse "0";
        const raw_assessed = nextCsvField(line, &cursor) orelse "0";
        const raw_sqft = nextCsvField(line, &cursor) orelse "0";
        const raw_date = nextCsvField(line, &cursor) orelse DEFAULT_FILING_DATE;

        const cleaned_date = cleanField(raw_date);
        const date_slice = if (cleaned_date.len > 0) cleaned_date else DEFAULT_FILING_DATE;

        const apn = try allocator.dupe(u8, cleanField(raw_apn));
        const address = try allocator.dupe(u8, cleanField(raw_addr));
        const owner = try allocator.dupe(u8, cleanField(raw_owner));
        const filing_date = try allocator.dupe(u8, date_slice);

        const unpaid = try parseCurrency(allocator, raw_unpaid);
        const yearly = try parseCurrency(allocator, raw_yearly);
        const assessed = try parseCurrency(allocator, raw_assessed);
        const sqft = std.fmt.parseInt(u32, cleanField(raw_sqft), 10) catch 0;

        try list.append(allocator, .{
            .apn = apn,
            .owner_name = owner,
            .address = address,
            .filing_date = filing_date,
            .unpaid_taxes = unpaid,
            .yearly_tax = yearly,
            .assessed_value = assessed,
            .real_estate_value = assessed / 0.35,
            .sqft = sqft,
            .interest_rate = 0.10,
        });
    }

    return list;
}

fn shouldSwap(a: DelinquentParcel, b: DelinquentParcel, col: SortColumn, dir: SortDir) bool {
    const order: std.math.Order = switch (col) {
        .filing_date => std.mem.order(u8, a.filing_date, b.filing_date),
        .apn => std.mem.order(u8, a.apn, b.apn),
        .address => std.mem.order(u8, a.address, b.address),
        .owner => std.mem.order(u8, a.owner_name, b.owner_name),
        .sqft => std.math.order(a.sqft, b.sqft),
        .sqft_per_dollar => std.math.order(a.sqftPerDollar(), b.sqftPerDollar()),
        .unpaid => std.math.order(a.unpaid_taxes, b.unpaid_taxes),
        .yearly_tax => std.math.order(a.yearly_tax, b.yearly_tax),
        .assessed => std.math.order(a.assessed_value, b.assessed_value),
        .market_value => std.math.order(a.real_estate_value, b.real_estate_value),
        .return_val => std.math.order(a.sixMonthReturn(), b.sixMonthReturn()),
    };

    return switch (dir) {
        .desc => order == .lt,
        .asc => order == .gt,
    };
}

pub fn sortByColumn(parcels: []DelinquentParcel, col: SortColumn, dir: SortDir) void {
    var i: usize = 1;
    while (i < parcels.len) : (i += 1) {
        var j = i;
        while (j > 0 and shouldSwap(parcels[j - 1], parcels[j], col, dir)) {
            const temp = parcels[j];
            parcels[j] = parcels[j - 1];
            parcels[j - 1] = temp;
            j -= 1;
        }
    }
}

pub fn sortParcelsDescending(parcels: []DelinquentParcel) void {
    sortByColumn(parcels, .return_val, .desc);
}
EOS

cat << 'EOS' > src/ollama.zig
const std = @import("std");
const bulk_importer = @import("bulk_importer.zig");

pub fn generateLitigationPackage(
    allocator: std.mem.Allocator,
    p: bulk_importer.DelinquentParcel,
    filing_date: []const u8,
) ![]u8 {
    return try std.fmt.allocPrint(allocator,
        \\======================================================================
        \\IN THE EIGHTH JUDICIAL DISTRICT COURT OF THE STATE OF NEVADA
        \\IN AND FOR THE COUNTY OF CLARK
        \\======================================================================
        \\
        \\CASE NO.: A-26-984122-C
        \\DEPT. NO.: VIII
        \\FILING DATE: {s}
        \\
        \\CLARK COUNTY TAX LIEN INVESTMENT SYNDICATE, LLC,           )
        \\                                                           )
        \\                          Plaintiff,                       )
        \\                                                           )
        \\v.                                                         )  COMPLAINT TO FORECLOSE
        \\                                                           )  DELINQUENT TAX LIEN &
        \\{s}; and DOES 1 through 20, inclusive,      )  QUIET TITLE PURSUANT
        \\                                                           )  TO NRS CHAPTER 361
        \\                          Defendants.                      )
        \\-----------------------------------------------------------+
        \\
        \\COMES NOW Plaintiff, by and through counsel, and for its Complaint 
        \\against Defendants and each of them, respectfully alleges and avers:
        \\
        \\I. JURISDICTION AND VENUE
        \\1. This is an action in rem and in personam to foreclose a delinquent 
        \\   real property tax lien and quiet title pursuant to NRS Chapter 361.
        \\2. The real property subject to this action is situated in Clark County,
        \\   Nevada, bearing Assessor's Parcel Number (APN) {s}, 
        \\   commonly known as {s} ({d} sq ft; {d:.2} sq ft / $ unpaid).
        \\
        \\II. FACTUAL ALLEGATIONS
        \\3. Defendant {s} is the owner of record.
        \\4. Delinquent property taxes, penalties, and interest totaling ${d:.2}
        \\   (Yearly Levy: ${d:.2}) remain unpaid to the Clark County Treasurer.
        \\5. Assessed Valuation: ${d:.2} | Estimated Market Value: ${d:.2}.
        \\6. Pursuant to statutory calculations under NRS 361, the 6-month lien 
        \\   return yields +${d:.2} at the 10% annual statutory rate (filed {s}).
        \\
        \\III. PRAYER FOR RELIEF
        \\WHEREFORE, Plaintiff prays for judgment against Defendants as follows:
        \\A. For foreclosure of the delinquent tax lien on APN {s};
        \\B. For a Decree Quieting Title in Plaintiff's favor, barring all 
        \\   equity of redemption; and
        \\C. For attorney's fees, costs, and statutory interest as provided by law.
        \\======================================================================
    , .{
        filing_date,
        p.owner_name,
        p.apn,
        p.address,
        p.sqft,
        p.sqftPerDollar(),
        p.owner_name,
        p.unpaid_taxes,
        p.yearly_tax,
        p.assessed_value,
        p.real_estate_value,
        p.sixMonthReturn(),
        filing_date,
        p.apn,
    });
}
EOS

cat << 'EOS' > src/main.zig
const std = @import("std");
const linux = std.os.linux;
const bulk_importer = @import("bulk_importer.zig");
const ollama = @import("ollama.zig");

const fd_t = linux.fd_t;

const SpinLock = struct {
    locked: std.atomic.Value(bool) = std.atomic.Value(bool).init(false),

    pub fn lock(self: *SpinLock) void {
        while (self.locked.cmpxchgWeak(false, true, .acquire, .monotonic) != null) {
            std.Thread.yield() catch {};
        }
    }

    pub fn unlock(self: *SpinLock) void {
        self.locked.store(false, .release);
    }
};

var parcels: std.ArrayList(bulk_importer.DelinquentParcel) = undefined;
var parcels_lock = SpinLock{};
var active_sort_col: bulk_importer.SortColumn = .return_val;
var active_sort_dir: bulk_importer.SortDir = .desc;
var active_filing_date_buf: [32]u8 = undefined;
var active_filing_date_len: usize = bulk_importer.DEFAULT_FILING_DATE.len;

fn initActiveFilingDate() void {
    @memcpy(active_filing_date_buf[0..bulk_importer.DEFAULT_FILING_DATE.len], bulk_importer.DEFAULT_FILING_DATE);
    active_filing_date_len = bulk_importer.DEFAULT_FILING_DATE.len;
}

fn setActiveFilingDate(raw: []const u8) void {
    const trimmed = std.mem.trim(u8, raw, " \r\n\t");
    if (trimmed.len == 0) return;
    const n = @min(trimmed.len, active_filing_date_buf.len);
    @memcpy(active_filing_date_buf[0..n], trimmed[0..n]);
    active_filing_date_len = n;
}

fn getActiveFilingDate() []const u8 {
    return active_filing_date_buf[0..active_filing_date_len];
}

fn checkSyscall(rc: usize) !usize {
    const signed: isize = @bitCast(rc);
    if (signed < 0) return error.SyscallFailed;
    return rc;
}

fn writeAll(fd: fd_t, bytes: []const u8) void {
    var sent: usize = 0;
    while (sent < bytes.len) {
        const rc = linux.write(fd, bytes[sent..].ptr, bytes.len - sent);
        const signed: isize = @bitCast(rc);
        if (signed <= 0) return;
        sent += @intCast(signed);
    }
}

fn getQueryParam(path: []const u8, key: []const u8) ?[]const u8 {
    const q_pos = std.mem.indexOfScalar(u8, path, '?') orelse return null;
    const query = path[q_pos + 1 ..];

    var iter = std.mem.splitScalar(u8, query, '&');
    while (iter.next()) |pair| {
        const eq_pos = std.mem.indexOfScalar(u8, pair, '=') orelse continue;
        const k = pair[0..eq_pos];
        if (std.mem.eql(u8, k, key)) {
            return pair[eq_pos + 1 ..];
        }
    }
    return null;
}

fn appendDecodedQueryValue(allocator: std.mem.Allocator, out: *std.ArrayList(u8), raw: []const u8) !void {
    var i: usize = 0;
    while (i < raw.len) : (i += 1) {
        if (raw[i] == '+') {
            try out.append(allocator, ' ');
        } else if (raw[i] == '%' and i + 2 < raw.len) {
            const hi = std.fmt.charToDigit(raw[i + 1], 16) catch null;
            const lo = std.fmt.charToDigit(raw[i + 2], 16) catch null;
            if (hi != null and lo != null) {
                try out.append(allocator, (hi.? << 4) | lo.?);
                i += 2;
            } else {
                try out.append(allocator, raw[i]);
            }
        } else {
            try out.append(allocator, raw[i]);
        }
    }
}

fn containsIgnoreCase(haystack: []const u8, needle: []const u8) bool {
    if (needle.len == 0) return true;
    if (needle.len > haystack.len) return false;

    var i: usize = 0;
    while (i + needle.len <= haystack.len) : (i += 1) {
        var matched = true;
        var j: usize = 0;
        while (j < needle.len) : (j += 1) {
            if (std.ascii.toLower(haystack[i + j]) != std.ascii.toLower(needle[j])) {
                matched = false;
                break;
            }
        }
        if (matched) return true;
    }
    return false;
}

fn matchesFilter(p: bulk_importer.DelinquentParcel, filter: []const u8) bool {
    if (filter.len == 0) return true;
    return containsIgnoreCase(p.apn, filter) or
        containsIgnoreCase(p.owner_name, filter) or
        containsIgnoreCase(p.address, filter) or
        containsIgnoreCase(p.filing_date, filter);
}

fn appendHtmlEscaped(allocator: std.mem.Allocator, out: *std.ArrayList(u8), s: []const u8) !void {
    for (s) |c| {
        switch (c) {
            '&' => try out.appendSlice(allocator, "&amp;"),
            '<' => try out.appendSlice(allocator, "&lt;"),
            '>' => try out.appendSlice(allocator, "&gt;"),
            '"' => try out.appendSlice(allocator, "&quot;"),
            '\'' => try out.appendSlice(allocator, "&#39;"),
            else => try out.append(allocator, c),
        }
    }
}

fn appendPdfEscapedText(allocator: std.mem.Allocator, out: *std.ArrayList(u8), text: []const u8) !void {
    for (text) |c| {
        if (c == '\r') continue;
        switch (c) {
            '\\' => try out.appendSlice(allocator, "\\\\"),
            '(' => try out.appendSlice(allocator, "\\("),
            ')' => try out.appendSlice(allocator, "\\)"),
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

const PageBreakMarker = "\x01PAGEBREAK\x01";

fn appendWrappedLines(
    allocator: std.mem.Allocator,
    lines_out: *std.ArrayList([]u8),
    raw_line: []const u8,
    max_cols: usize,
) !void {
    const line = std.mem.trimRight(u8, raw_line, "\r");
    if (std.mem.eql(u8, line, PageBreakMarker)) {
        try lines_out.append(allocator, try allocator.dupe(u8, PageBreakMarker));
        return;
    }
    if (line.len <= max_cols) {
        try lines_out.append(allocator, try allocator.dupe(u8, line));
        return;
    }

    var start: usize = 0;
    while (start < line.len) {
        const remaining = line.len - start;
        if (remaining <= max_cols) {
            try lines_out.append(allocator, try allocator.dupe(u8, line[start..]));
            break;
        }

        const window_end = start + max_cols;
        var break_at: usize = window_end;
        var scan = window_end;
        while (scan > start + 1) : (scan -= 1) {
            if (line[scan - 1] == ' ') {
                break_at = scan;
                break;
            }
        }

        const slice = std.mem.trimRight(u8, line[start..break_at], " ");
        try lines_out.append(allocator, try allocator.dupe(u8, slice));
        start = break_at;
        while (start < line.len and line[start] == ' ') {
            start += 1;
        }
    }
}

fn appendParcelDocumentLines(
    allocator: std.mem.Allocator,
    wrapped_lines: *std.ArrayList([]u8),
    p: bulk_importer.DelinquentParcel,
    filing_date: []const u8,
    legal_doc: []const u8,
    max_cols: usize,
) !void {
    const summary_line = try std.fmt.allocPrint(
        allocator,
        "APN: {s} | Filing Date: {s} | Unpaid: ${d:.2} | 6-Mo Return: +${d:.2} | SqFt/$: {d:.2}",
        .{ p.apn, filing_date, p.unpaid_taxes, p.sixMonthReturn(), p.sqftPerDollar() },
    );
    defer allocator.free(summary_line);

    try appendWrappedLines(allocator, wrapped_lines, summary_line, max_cols);
    try appendWrappedLines(allocator, wrapped_lines, "", max_cols);

    var doc_lines = std.mem.splitScalar(u8, legal_doc, '\n');
    while (doc_lines.next()) |raw_line| {
        try appendWrappedLines(allocator, wrapped_lines, raw_line, max_cols);
    }
}

fn renderPdfFromWrappedLines(
    allocator: std.mem.Allocator,
    wrapped_lines: []const []const u8,
    lines_per_page: usize,
) ![]u8 {
    var pages_lines = std.ArrayList(std.ArrayList([]const u8)).empty;
    defer {
        for (pages_lines.items) |*pg| pg.deinit(allocator);
        pages_lines.deinit(allocator);
    }

    var current_page = std.ArrayList([]const u8).empty;
    errdefer current_page.deinit(allocator);

    for (wrapped_lines) |ln| {
        if (std.mem.eql(u8, ln, PageBreakMarker)) {
            if (current_page.items.len > 0) {
                try pages_lines.append(allocator, current_page);
                current_page = std.ArrayList([]const u8).empty;
            }
            continue;
        }

        if (current_page.items.len >= lines_per_page) {
            try pages_lines.append(allocator, current_page);
            current_page = std.ArrayList([]const u8).empty;
        }
        try current_page.append(allocator, ln);
    }

    if (current_page.items.len > 0 or pages_lines.items.len == 0) {
        try pages_lines.append(allocator, current_page);
    } else {
        current_page.deinit(allocator);
    }

    const page_count = pages_lines.items.len;
    const total_objects: usize = 3 + page_count * 2;

    var page_streams = std.ArrayList([]u8).empty;
    defer {
        for (page_streams.items) |st| allocator.free(st);
        page_streams.deinit(allocator);
    }

    for (pages_lines.items) |pg| {
        var st = std.ArrayList(u8).empty;
        errdefer st.deinit(allocator);

        try st.appendSlice(allocator, "BT\n/F1 9.5 Tf\n48 740 Td\n13 TL\n");
        for (pg.items) |ln| {
            try st.append(allocator, '(');
            try appendPdfEscapedText(allocator, &st, ln);
            try st.appendSlice(allocator, ") Tj\nT*\n");
        }
        try st.appendSlice(allocator, "ET\n");
        try page_streams.append(allocator, try st.toOwnedSlice(allocator));
    }

    var kids_buf = std.ArrayList(u8).empty;
    defer kids_buf.deinit(allocator);
    var page_idx: usize = 0;
    while (page_idx < page_count) : (page_idx += 1) {
        const page_obj_id = 4 + page_idx * 2;
        if (page_idx > 0) try kids_buf.append(allocator, ' ');
        try kids_buf.writer(allocator).print("{d} 0 R", .{page_obj_id});
    }

    var pdf = std.ArrayList(u8).empty;
    errdefer pdf.deinit(allocator);

    try pdf.appendSlice(allocator, "%PDF-1.4\n");

    var offsets = try allocator.alloc(usize, total_objects + 1);
    defer allocator.free(offsets);
    @memset(offsets, 0);

    offsets[1] = pdf.items.len;
    try pdf.appendSlice(allocator, "1 0 obj\n<< /Type /Catalog /Pages 2 0 R >>\nendobj\n");

    offsets[2] = pdf.items.len;
    try pdf.writer(allocator).print("2 0 obj\n<< /Type /Pages /Kids [{s}] /Count {d} >>\nendobj\n", .{ kids_buf.items, page_count });

    offsets[3] = pdf.items.len;
    try pdf.appendSlice(allocator, "3 0 obj\n<< /Type /Font /Subtype /Type1 /BaseFont /Courier >>\nendobj\n");

    page_idx = 0;
    while (page_idx < page_count) : (page_idx += 1) {
        const page_obj_id = 4 + page_idx * 2;
        const content_obj_id = 5 + page_idx * 2;
        const stream_bytes = page_streams.items[page_idx];

        offsets[page_obj_id] = pdf.items.len;
        try pdf.writer(allocator).print(
            "{d} 0 obj\n<< /Type /Page /Parent 2 0 R /MediaBox [0 0 612 792] /Resources << /Font << /F1 3 0 R >> >> /Contents {d} 0 R >>\nendobj\n",
            .{ page_obj_id, content_obj_id },
        );

        offsets[content_obj_id] = pdf.items.len;
        try pdf.writer(allocator).print("{d} 0 obj\n<< /Length {d} >>\nstream\n", .{ content_obj_id, stream_bytes.len });
        try pdf.appendSlice(allocator, stream_bytes);
        try pdf.appendSlice(allocator, "endstream\nendobj\n");
    }

    const xref_offset = pdf.items.len;
    const xref_size = total_objects + 1;
    try pdf.writer(allocator).print("xref\n0 {d}\n0000000000 65535 f \n", .{xref_size});

    var obj_id: usize = 1;
    while (obj_id <= total_objects) : (obj_id += 1) {
        try pdf.writer(allocator).print("{d:0>10} 00000 n \n", .{offsets[obj_id]});
    }

    try pdf.writer(allocator).print("trailer\n<< /Size {d} /Root 1 0 R >>\nstartxref\n{d}\n%%EOF\n", .{ xref_size, xref_offset });
    return try pdf.toOwnedSlice(allocator);
}

fn buildLitigationPdf(
    allocator: std.mem.Allocator,
    p: bulk_importer.DelinquentParcel,
    filing_date: []const u8,
    legal_doc: []const u8,
) ![]u8 {
    const max_cols: usize = 84;
    const lines_per_page: usize = 54;

    var wrapped_lines = std.ArrayList([]u8).empty;
    defer {
        for (wrapped_lines.items) |ln| allocator.free(ln);
        wrapped_lines.deinit(allocator);
    }

    try appendParcelDocumentLines(allocator, &wrapped_lines, p, filing_date, legal_doc, max_cols);
    return try renderPdfFromWrappedLines(allocator, wrapped_lines.items, lines_per_page);
}

fn buildBatchLitigationPdf(
    allocator: std.mem.Allocator,
    matched_parcels: []const bulk_importer.DelinquentParcel,
    filing_date: []const u8,
) ![]u8 {
    const max_cols: usize = 84;
    const lines_per_page: usize = 54;

    var wrapped_lines = std.ArrayList([]u8).empty;
    defer {
        for (wrapped_lines.items) |ln| allocator.free(ln);
        wrapped_lines.deinit(allocator);
    }

    for (matched_parcels, 0..) |p, idx| {
        if (idx > 0) {
            try wrapped_lines.append(allocator, try allocator.dupe(u8, PageBreakMarker));
        }
        const legal_doc = try ollama.generateLitigationPackage(allocator, p, filing_date);
        defer allocator.free(legal_doc);

        try appendParcelDocumentLines(allocator, &wrapped_lines, p, filing_date, legal_doc, max_cols);
    }

    return try renderPdfFromWrappedLines(allocator, wrapped_lines.items, lines_per_page);
}

pub fn main() !void {
    const allocator = std.heap.page_allocator;
    initActiveFilingDate();

    parcels = try bulk_importer.loadDelinquentCSV(allocator);
    defer parcels.deinit(allocator);

    if (parcels.items.len > 0) {
        setActiveFilingDate(parcels.items[0].filing_date);
    }

    bulk_importer.sortByColumn(parcels.items, active_sort_col, active_sort_dir);

    const sock_rc = try checkSyscall(linux.socket(linux.AF.INET, linux.SOCK.STREAM, 0));
    const server_fd: fd_t = @intCast(sock_rc);
    defer _ = linux.close(server_fd);

    var opt_val: i32 = 1;
    _ = try checkSyscall(linux.setsockopt(
        server_fd,
        linux.SOL.SOCKET,
        linux.SO.REUSEADDR,
        std.mem.asBytes(&opt_val).ptr,
        @sizeOf(i32),
    ));

    var addr = linux.sockaddr.in{
        .family = linux.AF.INET,
        .port = std.mem.nativeToBig(u16, 8080),
        .addr = std.mem.nativeToBig(u32, 0x7F000001),
        .zero = std.mem.zeroes([8]u8),
    };

    _ = try checkSyscall(linux.bind(server_fd, @ptrCast(&addr), @sizeOf(linux.sockaddr.in)));
    _ = try checkSyscall(linux.listen(server_fd, 128));

    std.debug.print("====================================================\n", .{});
    std.debug.print("CLARK COUNTY TAX & LITIGATION HTTP SERVER ACTIVE\n", .{});
    std.debug.print("URL: http://127.0.0.1:8080\n", .{});
    std.debug.print("====================================================\n", .{});

    while (true) {
        var client_addr: linux.sockaddr.in = undefined;
        var client_addr_len: linux.socklen_t = @sizeOf(linux.sockaddr.in);

        const acc_rc = linux.accept(server_fd, @ptrCast(&client_addr), &client_addr_len);
        const acc_signed: isize = @bitCast(acc_rc);
        if (acc_signed < 0) continue;

        const client_fd: fd_t = @intCast(acc_rc);
        handleClient(allocator, client_fd);
    }
}

fn handleClient(allocator: std.mem.Allocator, client_fd: fd_t) void {
    defer _ = linux.close(client_fd);

    var buf: [4096]u8 = undefined;
    const read_rc = linux.read(client_fd, &buf, buf.len);
    const read_signed: isize = @bitCast(read_rc);
    if (read_signed <= 0) return;

    const rc: usize = @intCast(read_signed);
    const request = buf[0..rc];
    if (!std.mem.startsWith(u8, request, "GET ")) return;

    const path_end = std.mem.indexOfPos(u8, request, 4, " ") orelse return;
    const path = request[4..path_end];

    if (std.mem.startsWith(u8, path, "/litigation-batch.pdf")) {
        handleBatchLitigationPdf(allocator, client_fd, path);
    } else if (std.mem.startsWith(u8, path, "/litigation.pdf")) {
        handleLitigationPdf(allocator, client_fd, path);
    } else if (std.mem.startsWith(u8, path, "/litigation")) {
        handleLitigation(allocator, client_fd, path);
    } else if (std.mem.startsWith(u8, path, "/export.csv")) {
        handleCsvExport(allocator, client_fd, path);
    } else {
        handleDashboard(allocator, client_fd, path);
    }
}

fn sendResponse(client_fd: fd_t, content_type: []const u8, body: []const u8) void {
    var header_buf: [256]u8 = undefined;
    const header = std.fmt.bufPrint(&header_buf,
        "HTTP/1.1 200 OK\r\nContent-Type: {s}\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ content_type, body.len },
    ) catch return;

    writeAll(client_fd, header);
    writeAll(client_fd, body);
}

fn sendPdfAttachment(client_fd: fd_t, filename: []const u8, pdf_bytes: []const u8) void {
    var header_buf: [512]u8 = undefined;
    const header = std.fmt.bufPrint(&header_buf,
        "HTTP/1.1 200 OK\r\nContent-Type: application/pdf\r\nContent-Disposition: attachment; filename=\"{s}\"\r\nContent-Length: {d}\r\nConnection: close\r\n\r\n",
        .{ filename, pdf_bytes.len },
    ) catch return;

    writeAll(client_fd, header);
    writeAll(client_fd, pdf_bytes);
}

fn formatHeaderCell(
    allocator: std.mem.Allocator,
    col: bulk_importer.SortColumn,
    title: []const u8,
    active_col: bulk_importer.SortColumn,
    active_dir: bulk_importer.SortDir,
    raw_q: []const u8,
    raw_date: []const u8,
) ?[]u8 {
    const next_dir: bulk_importer.SortDir = if (active_col == col and active_dir == .desc) .asc else .desc;
    const arrow: []const u8 = if (active_col == col)
        (if (active_dir == .desc) " &#9660;" else " &#9650;")
    else
        "";

    if (raw_q.len > 0 and raw_date.len > 0) {
        return std.fmt.allocPrint(
            allocator,
            "<th><a href=\"/?sort={s}&dir={s}&q={s}&date={s}\">{s}{s}</a></th>",
            .{ col.paramName(), next_dir.label(), raw_q, raw_date, title, arrow },
        ) catch null;
    } else if (raw_q.len > 0) {
        return std.fmt.allocPrint(
            allocator,
            "<th><a href=\"/?sort={s}&dir={s}&q={s}\">{s}{s}</a></th>",
            .{ col.paramName(), next_dir.label(), raw_q, title, arrow },
        ) catch null;
    } else if (raw_date.len > 0) {
        return std.fmt.allocPrint(
            allocator,
            "<th><a href=\"/?sort={s}&dir={s}&date={s}\">{s}{s}</a></th>",
            .{ col.paramName(), next_dir.label(), raw_date, title, arrow },
        ) catch null;
    }

    return std.fmt.allocPrint(
        allocator,
        "<th><a href=\"/?sort={s}&dir={s}\">{s}{s}</a></th>",
        .{ col.paramName(), next_dir.label(), title, arrow },
    ) catch null;
}

fn handleDashboard(allocator: std.mem.Allocator, client_fd: fd_t, path: []const u8) void {
    const requested_sort = getQueryParam(path, "sort");
    const requested_dir = getQueryParam(path, "dir");
    const raw_q = getQueryParam(path, "q") orelse "";
    const raw_date = getQueryParam(path, "date") orelse "";

    var filter_buf = std.ArrayList(u8).empty;
    defer filter_buf.deinit(allocator);
    appendDecodedQueryValue(allocator, &filter_buf, raw_q) catch return;
    const filter = filter_buf.items;

    var date_buf = std.ArrayList(u8).empty;
    defer date_buf.deinit(allocator);
    appendDecodedQueryValue(allocator, &date_buf, raw_date) catch return;

    parcels_lock.lock();
    if (requested_sort != null or requested_dir != null) {
        if (requested_sort) |s| {
            active_sort_col = bulk_importer.SortColumn.fromParam(s);
        }
        if (requested_dir) |d| {
            active_sort_dir = bulk_importer.SortDir.fromParam(d);
        } else if (requested_sort != null) {
            active_sort_dir = .desc;
        }
    }
    if (date_buf.items.len > 0) {
        setActiveFilingDate(date_buf.items);
    }
    bulk_importer.sortByColumn(parcels.items, active_sort_col, active_sort_dir);
    const cur_col = active_sort_col;
    const cur_dir = active_sort_dir;
    const cur_filing_date = getActiveFilingDate();
    parcels_lock.unlock();

    var body = std.ArrayList(u8).empty;
    defer body.deinit(allocator);

    body.appendSlice(allocator,
        \\<!DOCTYPE html><html><head><meta charset="UTF-8"><title>Clark County Tax Engine</title>
        \\<style>
        \\  body { font-family: system-ui, sans-serif; background: #0f172a; color: #f8fafc; margin: 2rem; }
        \\  table { width: 100%; border-collapse: collapse; margin-top: 1rem; background: #1e293b; font-size: 0.9rem; }
        \\  th, td { padding: 12px; text-align: left; border-bottom: 1px solid #334155; }
        \\  th { background: #020617; color: #38bdf8; }
        \\  th a { color: #38bdf8; text-decoration: none; display: block; }
        \\  th a:hover { text-decoration: underline; }
        \\  td a { color: #38bdf8; text-decoration: none; }
        \\  .toolbar { display: flex; flex-wrap: wrap; gap: 0.75rem; align-items: center; margin-bottom: 1rem; }
        \\  input[type="text"] { background: #1e293b; color: #f8fafc; border: 1px solid #334155; padding: 8px 12px; border-radius: 4px; min-width: 200px; }
        \\  label { color: #cbd5e1; font-size: 0.85rem; }
        \\  button { background: #22c55e; color: #052e16; border: none; padding: 8px 14px; border-radius: 4px; font-weight: bold; cursor: pointer; }
        \\  .clear { color: #94a3b8; font-size: 0.9rem; }
        \\  .meta { color: #94a3b8; font-size: 0.9rem; margin-bottom: 0.5rem; }
        \\  .btn { background: #dc2626; color: white; padding: 6px 12px; border-radius: 4px; font-weight: bold; }
        \\  .pdf-btn { background: #7c3aed; color: white; padding: 6px 10px; border-radius: 4px; font-weight: bold; margin-left: 6px; }
        \\  .export { background: #0284c7; color: white; padding: 8px 14px; border-radius: 4px; text-decoration: none; font-weight: bold; }
        \\  .batch-pdf { background: #7c3aed; color: white; padding: 8px 14px; border-radius: 4px; text-decoration: none; font-weight: bold; }
        \\</style></head><body>
        \\<h1>Clark County Delinquent Property Tax & Lien Dashboard</h1>
        \\<div class="toolbar">
        \\  <form method="GET" action="/" style="display:flex;flex-wrap:wrap;gap:0.5rem;align-items:center;margin:0;">
        \\    <input type="hidden" name="sort" value="
    ) catch return;

    body.appendSlice(allocator, cur_col.paramName()) catch return;
    body.appendSlice(allocator,
        \\">
        \\    <input type="hidden" name="dir" value="
    ) catch return;

    body.appendSlice(allocator, cur_dir.label()) catch return;
    body.appendSlice(allocator,
        \\">
        \\    <input type="text" name="q" placeholder="Filter APN, owner, address, or date..." value="
    ) catch return;

    appendHtmlEscaped(allocator, &body, filter) catch return;
    body.appendSlice(allocator,
        \\">
        \\    <label for="date">Filing Date:</label>
        \\    <input id="date" type="text" name="date" placeholder="YYYY-MM-DD" style="min-width:125px;" value="
    ) catch return;

    appendHtmlEscaped(allocator, &body, cur_filing_date) catch return;
    body.appendSlice(allocator,
        \\">
        \\    <button type="submit">Apply</button>
        \\  </form>
        \\  <a class="clear" href="/">Reset</a>
    ) catch return;

    const export_link = if (raw_q.len > 0)
        std.fmt.allocPrint(allocator, "<a class=\"export\" href=\"/export.csv?q={s}\">Download Filtered CSV</a>", .{raw_q}) catch null
    else
        std.fmt.allocPrint(allocator, "<a class=\"export\" href=\"/export.csv\">Download Sorted CSV Report</a>", .{}) catch null;

    if (export_link) |el| {
        defer allocator.free(el);
        body.appendSlice(allocator, el) catch return;
    }

    const batch_link = if (raw_q.len > 0)
        std.fmt.allocPrint(allocator, "<a class=\"batch-pdf\" href=\"/litigation-batch.pdf?q={s}&date={s}\">Batch PDF</a>", .{ raw_q, cur_filing_date }) catch null
    else
        std.fmt.allocPrint(allocator, "<a class=\"batch-pdf\" href=\"/litigation-batch.pdf?date={s}\">Batch PDF</a>", .{cur_filing_date}) catch null;

    if (batch_link) |bl| {
        defer allocator.free(bl);
        body.appendSlice(allocator, bl) catch return;
    }

    body.appendSlice(allocator, "</div>") catch return;

    const meta_line = std.fmt.allocPrint(
        allocator,
        "<div class=\"meta\">Filing Date: <strong>{s}</strong> | Sorted by: <strong>{s}</strong> ({s}){s}</div><table><thead><tr>",
        .{ cur_filing_date, cur_col.paramName(), cur_dir.label(), if (filter.len > 0) " | Filtered" else "" },
    ) catch return;
    defer allocator.free(meta_line);
    body.appendSlice(allocator, meta_line) catch return;

    const cols = [_]struct { col: bulk_importer.SortColumn, title: []const u8 }{
        .{ .col = .filing_date, .title = "Filing Date" },
        .{ .col = .apn, .title = "APN" },
        .{ .col = .address, .title = "Address (Google Maps)" },
        .{ .col = .owner, .title = "Owner" },
        .{ .col = .sqft, .title = "Sq Ft" },
        .{ .col = .sqft_per_dollar, .title = "Sq Ft / $" },
        .{ .col = .unpaid, .title = "Unpaid Taxes" },
        .{ .col = .yearly_tax, .title = "Yearly Tax" },
        .{ .col = .assessed, .title = "Assessed Value" },
        .{ .col = .market_value, .title = "Real Estate Value" },
        .{ .col = .return_val, .title = "6-Mo Lien Return (10%)" },
    };

    for (cols) |c| {
        if (formatHeaderCell(allocator, c.col, c.title, cur_col, cur_dir, raw_q, raw_date)) |th| {
            defer allocator.free(th);
            body.appendSlice(allocator, th) catch continue;
        }
    }
    body.appendSlice(allocator, "<th>Action</th></tr></thead><tbody>") catch return;

    parcels_lock.lock();
    defer parcels_lock.unlock();

    for (parcels.items) |p| {
        if (!matchesFilter(p, filter)) continue;

        const row = std.fmt.allocPrint(allocator,
            \\<tr>
            \\  <td>{s}</td>
            \\  <td><strong>{s}</strong></td>
            \\  <td><a href="https://www.google.com/maps/search/?api=1&query={s}" target="_blank">{s}</a></td>
            \\  <td>{s}</td>
            \\  <td>{d}</td>
            \\  <td>{d:.2}</td>
            \\  <td style="color:#f87171;">${d:.2}</td>
            \\  <td>${d:.2}</td>
            \\  <td>${d:.2}</td>
            \\  <td>${d:.2}</td>
            \\  <td style="color:#4ade80;">+${d:.2}</td>
            \\  <td><a class="btn" href="/litigation?apn={s}&date={s}">Litigate</a><a class="pdf-btn" href="/litigation.pdf?apn={s}&date={s}">PDF</a></td>
            \\</tr>
        , .{
            p.filing_date, p.apn, p.address, p.address, p.owner_name, p.sqft,
            p.sqftPerDollar(), p.unpaid_taxes, p.yearly_tax, p.assessed_value,
            p.real_estate_value, p.sixMonthReturn(), p.apn, cur_filing_date,
            p.apn, cur_filing_date,
        }) catch continue;
        defer allocator.free(row);
        body.appendSlice(allocator, row) catch continue;
    }

    body.appendSlice(allocator, "</tbody></table></body></html>") catch return;
    sendResponse(client_fd, "text/html; charset=utf-8", body.items);
}

fn handleCsvExport(allocator: std.mem.Allocator, client_fd: fd_t, path: []const u8) void {
    const raw_q = getQueryParam(path, "q") orelse "";
    var filter_buf = std.ArrayList(u8).empty;
    defer filter_buf.deinit(allocator);
    appendDecodedQueryValue(allocator, &filter_buf, raw_q) catch return;
    const filter = filter_buf.items;

    var out = std.ArrayList(u8).empty;
    defer out.deinit(allocator);

    out.appendSlice(allocator, "FilingDate,APN,Owner,Address,SqFt,SqFtPerDollar,UnpaidTaxes,YearlyTax,AssessedValue,MarketValue,6MoLienReturn\n") catch return;

    parcels_lock.lock();
    defer parcels_lock.unlock();

    for (parcels.items) |p| {
        if (!matchesFilter(p, filter)) continue;

        const line = std.fmt.allocPrint(allocator, "{s},{s},\"{s}\",\"{s}\",{d},{d:.2},{d:.2},{d:.2},{d:.2},{d:.2},{d:.2}\n", .{
            p.filing_date, p.apn, p.owner_name, p.address, p.sqft, p.sqftPerDollar(), p.unpaid_taxes,
            p.yearly_tax, p.assessed_value, p.real_estate_value, p.sixMonthReturn(),
        }) catch continue;
        defer allocator.free(line);
        out.appendSlice(allocator, line) catch continue;
    }

    sendResponse(client_fd, "text/csv; charset=utf-8", out.items);
}

fn findParcelForPath(path: []const u8, out_filing_date: *[]const u8) ?bulk_importer.DelinquentParcel {
    var apn: []const u8 = getQueryParam(path, "apn") orelse "";
    if (apn.len == 0) {
        if (std.mem.indexOf(u8, path, "apn=")) |idx| {
            const rest = path[idx + 4 ..];
            const amp = std.mem.indexOfScalar(u8, rest, '&') orelse rest.len;
            apn = rest[0..amp];
        }
    }

    parcels_lock.lock();
    defer parcels_lock.unlock();

    out_filing_date.* = getActiveFilingDate();
    for (parcels.items) |p| {
        if (std.mem.eql(u8, p.apn, apn)) {
            return p;
        }
    }
    return null;
}

fn handleBatchLitigationPdf(allocator: std.mem.Allocator, client_fd: fd_t, path: []const u8) void {
    const raw_q = getQueryParam(path, "q") orelse "";
    var filter_buf = std.ArrayList(u8).empty;
    defer filter_buf.deinit(allocator);
    appendDecodedQueryValue(allocator, &filter_buf, raw_q) catch return;
    const filter = filter_buf.items;

    const raw_date = getQueryParam(path, "date") orelse "";
    var date_buf = std.ArrayList(u8).empty;
    defer date_buf.deinit(allocator);
    appendDecodedQueryValue(allocator, &date_buf, raw_date) catch return;

    var matched = std.ArrayList(bulk_importer.DelinquentParcel).empty;
    defer matched.deinit(allocator);

    parcels_lock.lock();
    if (date_buf.items.len > 0) {
        setActiveFilingDate(date_buf.items);
    }
    const filing_date = getActiveFilingDate();
    for (parcels.items) |p| {
        if (matchesFilter(p, filter)) {
            matched.append(allocator, p) catch return;
        }
    }
    parcels_lock.unlock();

    if (matched.items.len == 0) {
        const err_msg = "HTTP/1.1 404 Not Found\r\nContent-Length: 27\r\nConnection: close\r\n\r\nNo Matching Parcels Found";
        writeAll(client_fd, err_msg);
        return;
    }

    const pdf_bytes = buildBatchLitigationPdf(allocator, matched.items, filing_date) catch return;
    defer allocator.free(pdf_bytes);

    sendPdfAttachment(client_fd, "litigation-batch.pdf", pdf_bytes);
}

fn handleLitigationPdf(allocator: std.mem.Allocator, client_fd: fd_t, path: []const u8) void {
    const raw_date = getQueryParam(path, "date") orelse "";
    var date_buf = std.ArrayList(u8).empty;
    defer date_buf.deinit(allocator);
    appendDecodedQueryValue(allocator, &date_buf, raw_date) catch return;

    if (date_buf.items.len > 0) {
        parcels_lock.lock();
        setActiveFilingDate(date_buf.items);
        parcels_lock.unlock();
    }

    var filing_date: []const u8 = bulk_importer.DEFAULT_FILING_DATE;
    const p = findParcelForPath(path, &filing_date) orelse {
        const err_msg = "HTTP/1.1 404 Not Found\r\nContent-Length: 16\r\nConnection: close\r\n\r\nParcel Not Found";
        writeAll(client_fd, err_msg);
        return;
    };

    const legal_doc = ollama.generateLitigationPackage(allocator, p, filing_date) catch return;
    defer allocator.free(legal_doc);

    const pdf_bytes = buildLitigationPdf(allocator, p, filing_date, legal_doc) catch return;
    defer allocator.free(pdf_bytes);

    var filename_buf: [96]u8 = undefined;
    const filename = std.fmt.bufPrint(&filename_buf, "litigation-{s}.pdf", .{p.apn}) catch "litigation.pdf";
    sendPdfAttachment(client_fd, filename, pdf_bytes);
}

fn handleLitigation(allocator: std.mem.Allocator, client_fd: fd_t, path: []const u8) void {
    var apn: []const u8 = getQueryParam(path, "apn") orelse "";
    if (apn.len == 0) {
        if (std.mem.indexOf(u8, path, "apn=")) |idx| {
            const rest = path[idx + 4 ..];
            const amp = std.mem.indexOfScalar(u8, rest, '&') orelse rest.len;
            apn = rest[0..amp];
        }
    }

    const raw_date = getQueryParam(path, "date") orelse "";
    var date_buf = std.ArrayList(u8).empty;
    defer date_buf.deinit(allocator);
    appendDecodedQueryValue(allocator, &date_buf, raw_date) catch return;

    parcels_lock.lock();
    if (date_buf.items.len > 0) {
        setActiveFilingDate(date_buf.items);
    }
    const filing_date = getActiveFilingDate();
    var found: ?bulk_importer.DelinquentParcel = null;
    for (parcels.items) |p| {
        if (std.mem.eql(u8, p.apn, apn)) {
            found = p;
            break;
        }
    }
    parcels_lock.unlock();

    const p = found orelse {
        const err_msg = "HTTP/1.1 404 Not Found\r\nContent-Length: 16\r\nConnection: close\r\n\r\nParcel Not Found";
        writeAll(client_fd, err_msg);
        return;
    };

    const legal_doc = ollama.generateLitigationPackage(allocator, p, filing_date) catch return;
    defer allocator.free(legal_doc);

    const html = std.fmt.allocPrint(allocator,
        \\<!DOCTYPE html><html><head><title>Litigation: {s}</title>
        \\<style>body{{font-family:sans-serif;background:#0f172a;color:#f8fafc;margin:2rem;}}pre{{background:#1e293b;padding:1.5rem;white-space:pre-wrap;}}a.pdf{{display:inline-block;margin-left:1rem;background:#7c3aed;color:#fff;padding:6px 12px;border-radius:4px;text-decoration:none;font-weight:bold;}}</style>
        \\</head><body><a href="/" style="color:#38bdf8;">&larr; Back to Dashboard</a>
        \\<a class="pdf" href="/litigation.pdf?apn={s}&date={s}">Download PDF</a>
        \\<h1>Litigation Package: APN {s}</h1>
        \\<p>Filing Date: <strong>{s}</strong> | <a href="https://www.google.com/maps/search/?api=1&query={s}" target="_blank" style="color:#38bdf8;">{s}</a> ({d} sq ft | {d:.2} sq ft/$)</p>
        \\<pre>{s}</pre></body></html>
    , .{ p.apn, p.apn, filing_date, p.apn, filing_date, p.address, p.address, p.sqft, p.sqftPerDollar(), legal_doc }) catch return;
    defer allocator.free(html);

    sendResponse(client_fd, "text/html; charset=utf-8", html);
}
EOS

zig build run
