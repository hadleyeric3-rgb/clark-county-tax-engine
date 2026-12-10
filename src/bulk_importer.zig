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
    tax_dist: []const u8 = "",
    assr_acres: f64 = 0.0,
    calc_acres: f64 = 0.0,
    parcel_type: i32 = 0,
    label_class: i32 = 0,
    shape_area: f64 = 0.0,
    shape_length: f64 = 0.0,
    ring_x: f64 = 0.0,
    ring_y: f64 = 0.0,
    centroid_x: f64 = 0.0,
    centroid_y: f64 = 0.0,
    bbox_dx: f64 = 0.0,
    bbox_dy: f64 = 0.0,
    ring_count: usize = 0,
    ring_vertices: usize = 0,
    pdf_status: []const u8 = "",

    pub fn shapeAcres(self: DelinquentParcel) f64 {
        return self.shape_area / 43560.0;
    }

    pub fn acreageDiff(self: DelinquentParcel) f64 {
        return self.shapeAcres() - self.assr_acres;
    }

    pub fn effectiveTaxRate(self: DelinquentParcel) f64 {
        if (self.real_estate_value <= 0.0) return 0.0;
        return (self.yearly_tax / self.real_estate_value) * 100.0;
    }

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

fn parseJsonNumberAfter(slice: []const u8, key: []const u8) ?f64 {
    return parseJsonNumberFrom(slice, key, 0);
}

fn parseJsonNumberFrom(slice: []const u8, key: []const u8, min_pos: usize) ?f64 {
    if (min_pos >= slice.len) return null;
    const k_pos = std.mem.indexOfPos(u8, slice, min_pos, key) orelse return null;
    const colon_pos = std.mem.indexOfPos(u8, slice, k_pos + key.len, ":") orelse return null;
    var i = colon_pos + 1;
    while (i < slice.len and (slice[i] == ' ' or slice[i] == '\t')) : (i += 1) {}
    if (i >= slice.len) return null;
    if (std.mem.startsWith(u8, slice[i..], "null")) return null;
    const start = i;
    while (i < slice.len and ((slice[i] >= '0' and slice[i] <= '9') or slice[i] == '.' or slice[i] == '-' or slice[i] == '+' or slice[i] == 'e' or slice[i] == 'E')) : (i += 1) {}
    if (i == start) return null;
    return std.fmt.parseFloat(f64, slice[start..i]) catch null;
}
fn parseJsonStringAfter(slice: []const u8, key: []const u8) ?[]const u8 {
    const k_pos = std.mem.indexOf(u8, slice, key) orelse return null;
    const colon_pos = std.mem.indexOfPos(u8, slice, k_pos + key.len, ":") orelse return null;
    const q1 = std.mem.indexOfPos(u8, slice, colon_pos + 1, "\"") orelse return null;
    const q2 = std.mem.indexOfPos(u8, slice, q1 + 1, "\"") orelse return null;
    return slice[q1 + 1 .. q2];
}

const GismoMeta = struct {
    tax_dist: []const u8,
    assr_acres: f64,
    calc_acres: f64,
    parcel_type: i32,
    label_class: i32,
    shape_area: f64,
    shape_length: f64,
    ring_x: f64,
    ring_y: f64,
    centroid_x: f64,
    centroid_y: f64,
    bbox_dx: f64,
    bbox_dy: f64,
    ring_count: usize,
    ring_vertices: usize,
};

fn loadGismoIndex(allocator: std.mem.Allocator) std.StringHashMap(GismoMeta) {
    var map = std.StringHashMap(GismoMeta).init(allocator);
    const raw = readExternalCsv(allocator, "./data/gismo_sample.json") orelse return map;
    defer allocator.free(raw);

    var search_pos: usize = 0;
    while (std.mem.indexOfPos(u8, raw, search_pos, "\"APN\"")) |apn_key_pos| {
        const attr_start = if (apn_key_pos > 640) apn_key_pos - 640 else 0;
        const geom_end = @min(raw.len, apn_key_pos + 2400);
        const win = raw[attr_start..geom_end];

        const apn_val = parseJsonStringAfter(win, "\"APN\"") orelse {
            search_pos = apn_key_pos + 5;
            continue;
        };
        const td_val = parseJsonStringAfter(win, "\"TAX_DIST\"") orelse "";
        const assr_val = parseJsonNumberAfter(win, "\"ASSR_ACRES\"") orelse 0.0;
        const calc_val = parseJsonNumberAfter(win, "\"CALC_ACRES\"") orelse 0.0;
        const ptype_val: i32 = @intFromFloat(parseJsonNumberAfter(win, "\"PARCELTYPE\"") orelse 0.0);
        const lclass_val: i32 = @intFromFloat(parseJsonNumberAfter(win, "\"Label_Class\"") orelse 0.0);
        const area_val = parseJsonNumberAfter(win, "\"Shape.STArea()\"") orelse 0.0;
        const attr_marker = std.mem.indexOf(u8, win, "\"attributes\"") orelse 0;
        const len_val = parseJsonNumberFrom(win, "\"Shape.STLength()\"", attr_marker) orelse 0.0;

        var rx: f64 = 0.0;
        var ry: f64 = 0.0;
        var cx: f64 = 0.0;
        var cy: f64 = 0.0;
        var bdx: f64 = 0.0;
        var bdy: f64 = 0.0;
        var rcount: usize = 0;
        var verts: usize = 0;
        if (std.mem.indexOf(u8, win, "\"rings\"")) |r_pos| {
            if (std.mem.indexOfPos(u8, win, r_pos, "[[[")) |c_start| {
                const coord_slice = win[c_start + 3 .. @min(win.len, c_start + 128)];
                var parts = std.mem.splitScalar(u8, coord_slice, ',');
                const x_str = std.mem.trim(u8, parts.next() orelse "", " []");
                const y_str = std.mem.trim(u8, parts.next() orelse "", " []");
                rx = std.fmt.parseFloat(f64, x_str) catch 0.0;
                ry = std.fmt.parseFloat(f64, y_str) catch 0.0;
            }
            if (std.mem.indexOfPos(u8, win, r_pos, "]]")) |r_end| {
                const rings_seg = win[r_pos..@min(win.len, r_end + 2)];
                var sum_x: f64 = 0.0;
                var sum_y: f64 = 0.0;
                var min_x: f64 = std.math.inf(f64);
                var max_x: f64 = -std.math.inf(f64);
                var min_y: f64 = std.math.inf(f64);
                var max_y: f64 = -std.math.inf(f64);

                var k: usize = 0;
                while (k < rings_seg.len) : (k += 1) {
                    if (k + 1 < rings_seg.len and rings_seg[k] == ']' and rings_seg[k + 1] == ',') {
                        verts += 1;
                    }
                    if (k + 2 < rings_seg.len and rings_seg[k] == ']' and rings_seg[k + 1] == ',' and rings_seg[k + 2] == '[') {
                        rcount += 1;
                    }
                    if (rings_seg[k] == '[') {
                        const pair_end_opt = std.mem.indexOfScalarPos(u8, rings_seg, k + 1, ']');
                        if (pair_end_opt) |pe| {
                            const inner = rings_seg[k + 1 .. pe];
                            if (std.mem.indexOfScalar(u8, inner, ',')) |comma_i| {
                                const xs = std.mem.trim(u8, inner[0..comma_i], " []");
                                const ys = std.mem.trim(u8, inner[comma_i + 1 ..], " []");
                                if (std.fmt.parseFloat(f64, xs)) |xv| {
                                    if (std.fmt.parseFloat(f64, ys)) |yv| {
                                        sum_x += xv;
                                        sum_y += yv;
                                        if (xv < min_x) min_x = xv;
                                        if (xv > max_x) max_x = xv;
                                        if (yv < min_y) min_y = yv;
                                        if (yv > max_y) max_y = yv;
                                    } else |_| {}
                                } else |_| {}
                                k = pe;
                            }
                        }
                    }
                }
                if (verts > 0) {
                    verts += 1;
                    rcount += 1;
                    const vf: f64 = @floatFromInt(verts);
                    cx = sum_x / vf;
                    cy = sum_y / vf;
                    if (max_x >= min_x) bdx = max_x - min_x;
                    if (max_y >= min_y) bdy = max_y - min_y;
                }
            }
        }

        const apn_key = allocator.dupe(u8, apn_val) catch {
            search_pos = apn_key_pos + 5;
            continue;
        };
        const td_duped = allocator.dupe(u8, td_val) catch "";
        map.put(apn_key, .{
            .tax_dist = td_duped,
            .assr_acres = assr_val,
            .calc_acres = calc_val,
            .parcel_type = ptype_val,
            .label_class = lclass_val,
            .shape_area = area_val,
            .shape_length = len_val,
            .ring_x = rx,
            .ring_y = ry,
            .centroid_x = cx,
            .centroid_y = cy,
            .bbox_dx = bdx,
            .bbox_dy = bdy,
            .ring_count = rcount,
            .ring_vertices = verts,
        }) catch {};

        search_pos = apn_key_pos + 5;
    }
    return map;
}

const PdfDelinquencyEntry = struct {
    amount: f64,
    status: []const u8,
};

fn loadPdfDelinquencyLookup(allocator: std.mem.Allocator) std.StringHashMap(PdfDelinquencyEntry) {
    var map = std.StringHashMap(PdfDelinquencyEntry).init(allocator);
    const raw = readExternalCsv(allocator, "./data/pdf_delinquency_lookup.tsv") orelse return map;
    defer allocator.free(raw);

    var lines = std.mem.splitScalar(u8, raw, '\n');
    while (lines.next()) |raw_line| {
        const line = std.mem.trim(u8, raw_line, " \r\t");
        if (line.len == 0) continue;
        var cols = std.mem.splitScalar(u8, line, '\t');
        const apn_col = cols.next() orelse continue;
        const amt_col = cols.next() orelse "0";
        const st_col = cols.next() orelse "PDF_MATCH";
        const key = allocator.dupe(u8, apn_col) catch continue;
        const st_duped = allocator.dupe(u8, st_col) catch "PDF_MATCH";
        const amt_val = std.fmt.parseFloat(f64, amt_col) catch 0.0;
        map.put(key, .{ .amount = amt_val, .status = st_duped }) catch {};
    }
    return map;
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

    const estimated_rows = std.mem.count(u8, csv_data, "\n");
    if (estimated_rows > 1) {
        try list.ensureTotalCapacity(allocator, estimated_rows - 1);
    }

    var apn_arena: std.ArrayList(u8) = .empty;
    if (estimated_rows > 1) {
        try apn_arena.ensureTotalCapacity(allocator, (estimated_rows - 1) * 16);
    }

    var interned_strings = std.StringHashMap([]const u8).init(allocator);
    defer interned_strings.deinit();
    var gismo_map = loadGismoIndex(allocator);
    defer gismo_map.deinit();
    var pdf_map = loadPdfDelinquencyLookup(allocator);
    defer pdf_map.deinit();

    var lines_iter = std.mem.splitScalar(u8, csv_data, '\n');
    var row_index: usize = 0;

    while (lines_iter.next()) |raw_line| {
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

        const cleaned_addr = cleanField(raw_addr);
        const address = if (interned_strings.get(cleaned_addr)) |existing|
            existing
        else blk: {
            const duped = try allocator.dupe(u8, cleaned_addr);
            try interned_strings.put(duped, duped);
            break :blk duped;
        };

        const cleaned_owner = cleanField(raw_owner);
        const owner = if (interned_strings.get(cleaned_owner)) |existing|
            existing
        else blk: {
            const duped = try allocator.dupe(u8, cleaned_owner);
            try interned_strings.put(duped, duped);
            break :blk duped;
        };

        const filing_date = if (interned_strings.get(date_slice)) |existing|
            existing
        else blk: {
            const duped = try allocator.dupe(u8, date_slice);
            try interned_strings.put(duped, duped);
            break :blk duped;
        };

        const cleaned_apn = cleanField(raw_apn);
        const apn_start = apn_arena.items.len;
        try apn_arena.appendSlice(allocator, cleaned_apn);
        const apn = apn_arena.items[apn_start..apn_arena.items.len];

        const unpaid = try parseCurrency(allocator, raw_unpaid);
        const yearly = try parseCurrency(allocator, raw_yearly);
        const assessed = try parseCurrency(allocator, raw_assessed);
        const sqft = std.fmt.parseInt(u32, cleanField(raw_sqft), 10) catch 0;

        const gismo_meta = gismo_map.get(cleaned_apn);
        try list.append(allocator, .{
            .apn = apn,
            .owner_name = owner,
            .address = address,
            .filing_date = filing_date,
            .yearly_tax = yearly,
            .assessed_value = assessed,
            .real_estate_value = assessed / 0.35,
            .sqft = sqft,
            .interest_rate = 0.10,
            .tax_dist = if (gismo_meta) |gm| gm.tax_dist else "",
            .assr_acres = if (gismo_meta) |gm| gm.assr_acres else 0.0,
            .calc_acres = if (gismo_meta) |gm| gm.calc_acres else 0.0,
            .parcel_type = if (gismo_meta) |gm| gm.parcel_type else 0,
            .label_class = if (gismo_meta) |gm| gm.label_class else 0,
            .shape_area = if (gismo_meta) |gm| gm.shape_area else 0.0,
            .shape_length = if (gismo_meta) |gm| gm.shape_length else 0.0,
            .ring_x = if (gismo_meta) |gm| gm.ring_x else 0.0,
            .ring_y = if (gismo_meta) |gm| gm.ring_y else 0.0,
            .centroid_x = if (gismo_meta) |gm| gm.centroid_x else 0.0,
            .centroid_y = if (gismo_meta) |gm| gm.centroid_y else 0.0,
            .bbox_dx = if (gismo_meta) |gm| gm.bbox_dx else 0.0,
            .bbox_dy = if (gismo_meta) |gm| gm.bbox_dy else 0.0,
            .ring_count = if (gismo_meta) |gm| gm.ring_count else 0,
            .ring_vertices = if (gismo_meta) |gm| gm.ring_vertices else 0,
            .pdf_status = if (pdf_map.get(cleaned_apn)) |pm| pm.status else "",
            .unpaid_taxes = if (pdf_map.get(cleaned_apn)) |pm| (if (pm.amount > 0.0 and unpaid == 0.0) pm.amount else unpaid) else unpaid,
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
