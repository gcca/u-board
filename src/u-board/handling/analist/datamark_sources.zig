const std = @import("std");
const zap = @import("zap");

const uboard = @import("u-board");

const duckdb = @cImport({
    @cInclude("duckdb.h");
});

const duckdb_path = "data/dmark.db";
const table_row_limit: u64 = 350;

pub const DatamarkSourceListItem = struct {
    name: []const u8,
    description: []const u8,
    url_name: []const u8,
};

pub const DatamarkSourceColumn = struct {
    name: []const u8,
    sort_url: []const u8,
    is_sorted_asc: bool,
    is_sorted_desc: bool,
};

pub const DatamarkSourceCell = struct {
    value: []const u8,
};

pub const DatamarkSourceRow = struct {
    cells: []const DatamarkSourceCell,
};

pub const FilterKind = enum {
    text,
    number,
    boolean,
    date,
    datetime,
    fallback,
};

pub const FilterOpOption = struct {
    value: []const u8,
    label: []const u8,
    selected: bool,
};

const FilterColumn = struct {
    index: usize,
    index_str: []const u8,
    name: []const u8,
    kind: FilterKind,
    op: []const u8,
    v0: []const u8,
    v1: []const u8,
    has_filter: bool,
    is_shown: bool,
};

pub const FilterColumnView = struct {
    index_str: []const u8,
    name: []const u8,
    op: []const u8,
    v0: []const u8,
    v1: []const u8,
    ops: []const FilterOpOption,
    is_text: bool,
    is_number: bool,
    is_boolean: bool,
    is_date: bool,
    is_datetime: bool,
    is_fallback: bool,
    show_v1: bool,
    is_active: bool,
    is_shown: bool,
};

pub const ActiveFilter = struct {
    label: []const u8,
    summary: []const u8,
};

pub const DatamarkSourceTable = struct {
    name: []const u8,
    url_name: []const u8,
    has_error: bool,
    error_message: []const u8,
    columns: []const DatamarkSourceColumn,
    rows: []const DatamarkSourceRow,
    has_rows: bool,
    row_count_label: []const u8,
    filter_columns: []const FilterColumnView,
    has_filter_columns: bool,
    active_filters: []const ActiveFilter,
    has_active_filters: bool,
    export_b64: []const u8,
    has_export_data: bool,
};

pub fn listSources(allocator: std.mem.Allocator, db: *uboard.core.db.c.sqlite3) ![]DatamarkSourceListItem {
    const dbc = uboard.core.db.c;

    const valid_tables = try loadDuckDbTableNames(allocator);

    const sql = "SELECT name, description FROM datamark_source ORDER BY name ASC";
    var stmt: ?*dbc.sqlite3_stmt = null;
    if (dbc.sqlite3_prepare_v2(db, sql, -1, &stmt, null) != dbc.SQLITE_OK) {
        std.debug.print("failed to prepare datamark_source query\n", .{});
        return error.DatabaseError;
    }
    defer _ = dbc.sqlite3_finalize(stmt.?);

    var sources: std.array_list.AlignedManaged(DatamarkSourceListItem, null) = .init(allocator);

    while (dbc.sqlite3_step(stmt.?) == dbc.SQLITE_ROW) {
        const name_ptr = dbc.sqlite3_column_text(stmt.?, 0);
        const name_len = dbc.sqlite3_column_bytes(stmt.?, 0);
        const name = name_ptr[0..@intCast(name_len)];

        if (!containsName(valid_tables, name)) continue;

        const description_ptr = dbc.sqlite3_column_text(stmt.?, 1);
        const description_len = dbc.sqlite3_column_bytes(stmt.?, 1);
        const description = description_ptr[0..@intCast(description_len)];

        try sources.append(.{
            .name = try allocator.dupe(u8, name),
            .description = try allocator.dupe(u8, description),
            .url_name = try urlEncode(allocator, name),
        });
    }

    return sources.toOwnedSlice();
}

pub fn loadTable(allocator: std.mem.Allocator, db: *uboard.core.db.c.sqlite3, name: []const u8, r: zap.Request) !DatamarkSourceTable {
    const dbc = uboard.core.db.c;

    const exists_sql = "SELECT name FROM datamark_source WHERE name = ? LIMIT 1";
    var exists_stmt: ?*dbc.sqlite3_stmt = null;
    if (dbc.sqlite3_prepare_v2(db, exists_sql, -1, &exists_stmt, null) != dbc.SQLITE_OK) {
        std.debug.print("failed to prepare datamark_source lookup\n", .{});
        return error.DatabaseError;
    }
    defer _ = dbc.sqlite3_finalize(exists_stmt.?);

    if (dbc.sqlite3_bind_text(exists_stmt.?, 1, name.ptr, @intCast(name.len), null) != dbc.SQLITE_OK) {
        std.debug.print("failed to bind datamark_source name\n", .{});
        return error.DatabaseError;
    }

    if (dbc.sqlite3_step(exists_stmt.?) != dbc.SQLITE_ROW) {
        return errorTable(allocator, name, "Fuente Datamark no encontrada.");
    }

    const valid_tables = try loadDuckDbTableNames(allocator);
    if (!containsName(valid_tables, name)) {
        return errorTable(allocator, name, "Fuente Datamark no encontrada.");
    }

    var db_handle: duckdb.duckdb_database = null;
    const opened = duckdb.duckdb_open(duckdb_path, &db_handle) != duckdb.DuckDBError;
    defer if (opened) duckdb.duckdb_close(&db_handle);

    var conn: duckdb.duckdb_connection = null;
    if (opened) _ = duckdb.duckdb_connect(db_handle, &conn);
    defer if (conn != null) duckdb.duckdb_disconnect(&conn);

    if (conn == null) {
        return errorTable(allocator, name, "DuckDB no está disponible en data/dmark.db");
    }

    const table_ident = try quoteIdent(allocator, name);
    defer allocator.free(table_ident);

    const source_url_name = try urlEncode(allocator, name);

    const filter_columns = try probeFilterColumns(conn, table_ident, allocator);
    try parseFilterParams(r, filter_columns, allocator);
    try parseSelectedColumns(r, filter_columns, allocator);

    const sort_raw = try r.getParamStr(allocator, "sort");
    const sort_dir_raw = try r.getParamStr(allocator, "dir");
    const sort_desc = if (sort_dir_raw) |d| std.mem.eql(u8, d, "desc") else false;

    var sort_column_name: ?[]const u8 = null;
    if (sort_raw) |wanted| {
        for (filter_columns) |col| {
            if (std.mem.eql(u8, col.name, wanted)) {
                sort_column_name = col.name;
                break;
            }
        }
    }

    const query = try buildFilteredQuery(allocator, table_ident, filter_columns, sort_column_name, sort_desc);
    const query_z = try allocator.dupeZ(u8, query);
    defer allocator.free(query_z);

    var result: duckdb.duckdb_result = undefined;
    if (duckdb.duckdb_query(conn, query_z.ptr, &result) == duckdb.DuckDBError) {
        defer duckdb.duckdb_destroy_result(&result);
        const err_ptr = duckdb.duckdb_result_error(&result);
        const err_msg = if (err_ptr != null)
            try allocator.dupe(u8, std.mem.span(err_ptr))
        else
            "La consulta falló.";
        return errorTable(allocator, name, err_msg);
    }
    defer duckdb.duckdb_destroy_result(&result);

    const column_count = duckdb.duckdb_column_count(&result);
    var columns: std.array_list.AlignedManaged(DatamarkSourceColumn, null) = .init(allocator);
    var column: duckdb.idx_t = 0;
    while (column < column_count) : (column += 1) {
        const column_name = if (duckdb.duckdb_column_name(&result, column)) |ptr|
            try allocator.dupe(u8, std.mem.span(ptr))
        else
            try allocator.dupe(u8, "");

        const is_sorted = if (sort_column_name) |sc| std.mem.eql(u8, sc, column_name) else false;
        const is_sorted_asc = is_sorted and !sort_desc;
        const is_sorted_desc = is_sorted and sort_desc;
        const next_dir = if (is_sorted_asc) "desc" else "asc";
        const sort_url = try buildSortUrl(allocator, source_url_name, filter_columns, column_name, next_dir);

        try columns.append(.{
            .name = column_name,
            .sort_url = sort_url,
            .is_sorted_asc = is_sorted_asc,
            .is_sorted_desc = is_sorted_desc,
        });
    }

    const row_count = duckdb.duckdb_row_count(&result);
    var rows: std.array_list.AlignedManaged(DatamarkSourceRow, null) = .init(allocator);
    var row: duckdb.idx_t = 0;
    while (row < row_count) : (row += 1) {
        var cells: std.array_list.AlignedManaged(DatamarkSourceCell, null) = .init(allocator);
        column = 0;
        while (column < column_count) : (column += 1) {
            const cell_value = if (duckdb.duckdb_value_is_null(&result, column, row))
                try allocator.dupe(u8, "")
            else
                try valueString(allocator, &result, column, row);

            try cells.append(.{ .value = cell_value });
        }
        try rows.append(.{ .cells = try cells.toOwnedSlice() });
    }

    const row_count_label = if (row_count >= table_row_limit)
        try std.fmt.allocPrint(allocator, "{d} filas (límite alcanzado)", .{row_count})
    else
        try std.fmt.allocPrint(allocator, "{d} fila{s}", .{ row_count, if (row_count == 1) "" else "s" });

    const filter_views = try buildFilterColumnViews(filter_columns, allocator);
    const active_filters = try buildActiveFilters(filter_columns, allocator);

    const result_columns = try columns.toOwnedSlice();
    const result_rows = try rows.toOwnedSlice();
    const export_b64 = if (row_count > 0) try buildExportB64(allocator, result_columns, result_rows) else "";

    return .{
        .name = try allocator.dupe(u8, name),
        .url_name = source_url_name,
        .has_error = false,
        .error_message = "",
        .columns = result_columns,
        .rows = result_rows,
        .has_rows = row_count > 0,
        .row_count_label = row_count_label,
        .filter_columns = filter_views,
        .has_filter_columns = filter_views.len > 0,
        .active_filters = active_filters,
        .has_active_filters = active_filters.len > 0,
        .export_b64 = export_b64,
        .has_export_data = row_count > 0,
    };
}

fn errorTable(allocator: std.mem.Allocator, name: []const u8, message: []const u8) !DatamarkSourceTable {
    return .{
        .name = try allocator.dupe(u8, name),
        .url_name = try urlEncode(allocator, name),
        .has_error = true,
        .error_message = message,
        .columns = &.{},
        .rows = &.{},
        .has_rows = false,
        .row_count_label = "",
        .filter_columns = &.{},
        .has_filter_columns = false,
        .active_filters = &.{},
        .has_active_filters = false,
        .export_b64 = "",
        .has_export_data = false,
    };
}

fn loadDuckDbTableNames(allocator: std.mem.Allocator) ![]const []const u8 {
    std.fs.cwd().access(duckdb_path, .{}) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };

    var db: duckdb.duckdb_database = null;
    if (duckdb.duckdb_open(duckdb_path, &db) == duckdb.DuckDBError) return &.{};
    defer duckdb.duckdb_close(&db);

    var conn: duckdb.duckdb_connection = null;
    if (duckdb.duckdb_connect(db, &conn) == duckdb.DuckDBError) return &.{};
    defer duckdb.duckdb_disconnect(&conn);

    const sql = "SELECT table_name FROM information_schema.tables WHERE table_type = 'BASE TABLE'";
    var result: duckdb.duckdb_result = undefined;
    if (duckdb.duckdb_query(conn, sql, &result) == duckdb.DuckDBError) {
        defer duckdb.duckdb_destroy_result(&result);
        return &.{};
    }
    defer duckdb.duckdb_destroy_result(&result);

    const row_count = duckdb.duckdb_row_count(&result);
    var names: std.array_list.AlignedManaged([]const u8, null) = .init(allocator);
    var row: duckdb.idx_t = 0;
    while (row < row_count) : (row += 1) {
        try names.append(try valueString(allocator, &result, 0, row));
    }

    return names.toOwnedSlice();
}

fn containsName(names: []const []const u8, needle: []const u8) bool {
    for (names) |name| {
        if (std.mem.eql(u8, name, needle)) return true;
    }
    return false;
}

fn valueString(
    allocator: std.mem.Allocator,
    result: *duckdb.duckdb_result,
    column: duckdb.idx_t,
    row: duckdb.idx_t,
) ![]const u8 {
    const value = duckdb.duckdb_value_varchar(result, column, row) orelse return error.DuckDBNullValue;
    defer duckdb.duckdb_free(value);

    return allocator.dupe(u8, std.mem.span(value));
}

fn urlEncode(allocator: std.mem.Allocator, value: []const u8) ![]const u8 {
    var encoded: std.Io.Writer.Allocating = .init(allocator);
    defer encoded.deinit();

    for (value) |byte| {
        if (std.ascii.isAlphanumeric(byte) or byte == '-' or byte == '_' or byte == '.' or byte == '~') {
            try encoded.writer.writeByte(byte);
        } else {
            try encoded.writer.print("%{X:0>2}", .{byte});
        }
    }

    return encoded.toOwnedSlice();
}

// ── XLSX export ──────────────────────────────────────────────────────────────
//
// Client-side export via SheetJS (loaded once in analist/template/index.html).
// The server only serializes the already-fetched rows/columns to JSON and
// base64-encodes them for the browser to decode and hand to XLSX.utils —
// no server-side spreadsheet generation. Deliberately a fresh copy, not a
// call into admin/datamark_reports.zig's serializeReportExportJson — see
// [[feedback-role-isolation]].

fn escapeJsonString(alloc: std.mem.Allocator, s: []const u8) ![]const u8 {
    var out: std.array_list.AlignedManaged(u8, null) = .init(alloc);
    for (s) |c| {
        switch (c) {
            '"' => try out.appendSlice("\\\""),
            '\\' => try out.appendSlice("\\\\"),
            '\n' => try out.appendSlice("\\n"),
            '\r' => try out.appendSlice("\\r"),
            '\t' => try out.appendSlice("\\t"),
            '<' => try out.appendSlice("\\u003c"),
            else => try out.append(c),
        }
    }
    return try out.toOwnedSlice();
}

fn serializeExportJson(
    alloc: std.mem.Allocator,
    columns: []const DatamarkSourceColumn,
    rows: []const DatamarkSourceRow,
) ![]const u8 {
    var out: std.array_list.AlignedManaged(u8, null) = .init(alloc);
    try out.appendSlice("{\"columns\":[");
    for (columns, 0..) |col, i| {
        if (i > 0) try out.appendSlice(",");
        const esc = try escapeJsonString(alloc, col.name);
        defer alloc.free(esc);
        try out.print("\"{s}\"", .{esc});
    }
    try out.appendSlice("],\"rows\":[");
    for (rows, 0..) |row, ri| {
        if (ri > 0) try out.appendSlice(",");
        try out.appendSlice("[");
        for (row.cells, 0..) |cell, ci| {
            if (ci > 0) try out.appendSlice(",");
            const esc = try escapeJsonString(alloc, cell.value);
            defer alloc.free(esc);
            try out.print("\"{s}\"", .{esc});
        }
        try out.appendSlice("]");
    }
    try out.appendSlice("]}");
    return try out.toOwnedSlice();
}

fn buildExportB64(
    alloc: std.mem.Allocator,
    columns: []const DatamarkSourceColumn,
    rows: []const DatamarkSourceRow,
) ![]const u8 {
    const json = try serializeExportJson(alloc, columns, rows);
    defer alloc.free(json);

    const out_len = std.base64.standard.Encoder.calcSize(json.len);
    const buf = try alloc.alloc(u8, out_len);
    const encoded = std.base64.standard.Encoder.encode(buf, json);
    return encoded;
}

// ── Column filters ───────────────────────────────────────────────────────────
//
// Deliberately self-contained (not imported from admin/datamark_reports.zig) —
// see [[feedback-role-isolation]]. Adapted for a single quoted table identifier
// instead of an arbitrary wrapped view query.

fn duckdbColumnKind(column_type: c_uint) FilterKind {
    return switch (column_type) {
        duckdb.DUCKDB_TYPE_BOOLEAN => .boolean,
        duckdb.DUCKDB_TYPE_TINYINT,
        duckdb.DUCKDB_TYPE_SMALLINT,
        duckdb.DUCKDB_TYPE_INTEGER,
        duckdb.DUCKDB_TYPE_BIGINT,
        duckdb.DUCKDB_TYPE_UTINYINT,
        duckdb.DUCKDB_TYPE_USMALLINT,
        duckdb.DUCKDB_TYPE_UINTEGER,
        duckdb.DUCKDB_TYPE_UBIGINT,
        duckdb.DUCKDB_TYPE_FLOAT,
        duckdb.DUCKDB_TYPE_DOUBLE,
        duckdb.DUCKDB_TYPE_HUGEINT,
        duckdb.DUCKDB_TYPE_UHUGEINT,
        duckdb.DUCKDB_TYPE_DECIMAL,
        => .number,
        duckdb.DUCKDB_TYPE_DATE => .date,
        duckdb.DUCKDB_TYPE_TIMESTAMP,
        duckdb.DUCKDB_TYPE_TIMESTAMP_S,
        duckdb.DUCKDB_TYPE_TIMESTAMP_MS,
        duckdb.DUCKDB_TYPE_TIMESTAMP_NS,
        duckdb.DUCKDB_TYPE_TIMESTAMP_TZ,
        => .datetime,
        duckdb.DUCKDB_TYPE_VARCHAR,
        duckdb.DUCKDB_TYPE_ENUM,
        duckdb.DUCKDB_TYPE_UUID,
        => .text,
        else => .fallback,
    };
}

fn defaultOpForKind(kind: FilterKind) []const u8 {
    return switch (kind) {
        .text, .fallback => "contains",
        .number => "eq",
        .boolean => "any",
        .date, .datetime => "on",
    };
}

fn probeFilterColumns(
    conn: duckdb.duckdb_connection,
    table_ident: []const u8,
    alloc: std.mem.Allocator,
) ![]FilterColumn {
    const probe_sql = try std.fmt.allocPrintSentinel(alloc, "SELECT * FROM {s} LIMIT 0", .{table_ident}, 0);
    defer alloc.free(probe_sql);

    var result: duckdb.duckdb_result = undefined;
    if (duckdb.duckdb_query(conn, probe_sql.ptr, &result) == duckdb.DuckDBError) {
        defer duckdb.duckdb_destroy_result(&result);
        return error.QueryFailed;
    }
    defer duckdb.duckdb_destroy_result(&result);

    const col_count = duckdb.duckdb_column_count(&result);
    var columns: std.array_list.AlignedManaged(FilterColumn, null) = .init(alloc);

    var col: duckdb.idx_t = 0;
    while (col < col_count) : (col += 1) {
        const name_ptr = duckdb.duckdb_column_name(&result, col);
        const col_name = if (name_ptr == null) "" else try alloc.dupe(u8, std.mem.span(name_ptr));
        const kind = duckdbColumnKind(@intCast(duckdb.duckdb_column_type(&result, col)));
        const default_op = defaultOpForKind(kind);
        const index: usize = @intCast(col);

        try columns.append(.{
            .index = index,
            .index_str = try std.fmt.allocPrint(alloc, "{d}", .{index}),
            .name = col_name,
            .kind = kind,
            .op = default_op,
            .v0 = "",
            .v1 = "",
            .has_filter = false,
            .is_shown = true,
        });
    }

    return try columns.toOwnedSlice();
}

fn parseFilterParams(r: zap.Request, columns: []FilterColumn, alloc: std.mem.Allocator) !void {
    for (columns) |*col| {
        const op_key = try std.fmt.allocPrint(alloc, "f{d}_op", .{col.index});
        defer alloc.free(op_key);
        const v0_key = try std.fmt.allocPrint(alloc, "f{d}_v0", .{col.index});
        defer alloc.free(v0_key);
        const v1_key = try std.fmt.allocPrint(alloc, "f{d}_v1", .{col.index});
        defer alloc.free(v1_key);

        const raw_op = try r.getParamStr(alloc, op_key) orelse defaultOpForKind(col.kind);
        col.op = try normalizeOp(col.kind, raw_op, alloc);

        col.v0 = try r.getParamStr(alloc, v0_key) orelse "";
        col.v1 = try r.getParamStr(alloc, v1_key) orelse "";

        col.has_filter = evaluateHasFilter(col.*);
    }
}

fn parseSelectedColumns(r: zap.Request, columns: []FilterColumn, alloc: std.mem.Allocator) !void {
    var any_present = false;

    for (columns) |*col| {
        const key = try std.fmt.allocPrint(alloc, "col{d}", .{col.index});
        defer alloc.free(key);

        const present = (try r.getParamStr(alloc, key)) != null;
        if (present) any_present = true;
        col.is_shown = present;
    }

    // No `col{index}` params at all means the form was never submitted (first
    // load, or "Limpiar todo") — default to showing every column rather than
    // treating it the same as "user unchecked everything".
    if (!any_present) {
        for (columns) |*col| col.is_shown = true;
    }
}

fn buildSelectClause(alloc: std.mem.Allocator, columns: []const FilterColumn) ![]const u8 {
    var any_shown = false;
    for (columns) |col| {
        if (col.is_shown) {
            any_shown = true;
            break;
        }
    }
    if (!any_shown) return try alloc.dupe(u8, "*");

    var list: std.array_list.AlignedManaged(u8, null) = .init(alloc);
    var first = true;

    for (columns) |col| {
        if (!col.is_shown) continue;
        const ident = try quoteIdent(alloc, col.name);
        defer alloc.free(ident);

        if (!first) try list.appendSlice(", ");
        try list.appendSlice(ident);
        first = false;
    }

    return try list.toOwnedSlice();
}

fn buildFilteredQuery(
    alloc: std.mem.Allocator,
    table_ident: []const u8,
    columns: []const FilterColumn,
    sort_column_name: ?[]const u8,
    sort_desc: bool,
) ![]const u8 {
    const select_clause = try buildSelectClause(alloc, columns);
    defer alloc.free(select_clause);

    var where: std.array_list.AlignedManaged(u8, null) = .init(alloc);
    var first = true;

    for (columns) |col| {
        if (!col.has_filter) continue;
        const clause = try buildFilterClause(alloc, col);
        defer alloc.free(clause);

        if (!first) try where.appendSlice(" AND ");
        try where.appendSlice(clause);
        first = false;
    }

    const order_clause = if (sort_column_name) |sort_name| blk: {
        const ident = try quoteIdent(alloc, sort_name);
        defer alloc.free(ident);
        break :blk try std.fmt.allocPrint(alloc, " ORDER BY {s} {s}", .{ ident, if (sort_desc) "DESC" else "ASC" });
    } else try alloc.dupe(u8, "");
    defer alloc.free(order_clause);

    if (where.items.len == 0) {
        return try std.fmt.allocPrint(alloc, "SELECT {s} FROM {s}{s} LIMIT {d}", .{ select_clause, table_ident, order_clause, table_row_limit });
    }

    return try std.fmt.allocPrint(alloc, "SELECT {s} FROM {s} WHERE {s}{s} LIMIT {d}", .{ select_clause, table_ident, where.items, order_clause, table_row_limit });
}

fn buildSortUrl(
    alloc: std.mem.Allocator,
    source_url_name: []const u8,
    columns: []const FilterColumn,
    target_column_name: []const u8,
    target_dir: []const u8,
) ![]const u8 {
    var out: std.array_list.AlignedManaged(u8, null) = .init(alloc);
    try out.appendSlice("?name=");
    try out.appendSlice(source_url_name);

    for (columns) |col| {
        if (col.is_shown) {
            try out.print("&col{s}=1", .{col.index_str});
        }
        if (col.has_filter) {
            const op_encoded = try urlEncode(alloc, col.op);
            defer alloc.free(op_encoded);
            try out.print("&f{s}_op={s}", .{ col.index_str, op_encoded });

            if (col.v0.len > 0) {
                const v0_encoded = try urlEncode(alloc, col.v0);
                defer alloc.free(v0_encoded);
                try out.print("&f{s}_v0={s}", .{ col.index_str, v0_encoded });
            }
            if (col.v1.len > 0) {
                const v1_encoded = try urlEncode(alloc, col.v1);
                defer alloc.free(v1_encoded);
                try out.print("&f{s}_v1={s}", .{ col.index_str, v1_encoded });
            }
        }
    }

    const sort_encoded = try urlEncode(alloc, target_column_name);
    defer alloc.free(sort_encoded);
    try out.print("&sort={s}&dir={s}", .{ sort_encoded, target_dir });

    return try out.toOwnedSlice();
}

fn buildFilterColumnViews(
    columns: []const FilterColumn,
    alloc: std.mem.Allocator,
) ![]FilterColumnView {
    var views: std.array_list.AlignedManaged(FilterColumnView, null) = .init(alloc);

    for (columns) |col| {
        const ops = try buildOpOptions(col.kind, col.op, alloc);

        try views.append(.{
            .index_str = col.index_str,
            .name = col.name,
            .op = col.op,
            .v0 = col.v0,
            .v1 = col.v1,
            .ops = ops,
            .is_text = col.kind == .text,
            .is_number = col.kind == .number,
            .is_boolean = col.kind == .boolean,
            .is_date = col.kind == .date,
            .is_datetime = col.kind == .datetime,
            .is_fallback = col.kind == .fallback,
            .show_v1 = std.mem.eql(u8, col.op, "between"),
            .is_active = col.has_filter,
            .is_shown = col.is_shown,
        });
    }

    return try views.toOwnedSlice();
}

fn buildActiveFilters(
    columns: []const FilterColumn,
    alloc: std.mem.Allocator,
) ![]ActiveFilter {
    var filters: std.array_list.AlignedManaged(ActiveFilter, null) = .init(alloc);

    for (columns) |col| {
        if (!col.has_filter) continue;
        const summary = try filterSummary(alloc, col);
        try filters.append(.{
            .label = col.name,
            .summary = summary,
        });
    }

    return try filters.toOwnedSlice();
}

fn normalizeOp(kind: FilterKind, raw_op: []const u8, alloc: std.mem.Allocator) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw_op, " \t\r\n");
    if (!isAllowedOp(kind, trimmed)) return try alloc.dupe(u8, defaultOpForKind(kind));
    return try alloc.dupe(u8, trimmed);
}

fn isAllowedOp(kind: FilterKind, op: []const u8) bool {
    return switch (kind) {
        .text, .fallback => std.mem.eql(u8, op, "contains") or
            std.mem.eql(u8, op, "eq") or
            std.mem.eql(u8, op, "starts") or
            std.mem.eql(u8, op, "not_empty"),
        .number => std.mem.eql(u8, op, "eq") or
            std.mem.eql(u8, op, "ne") or
            std.mem.eql(u8, op, "gt") or
            std.mem.eql(u8, op, "gte") or
            std.mem.eql(u8, op, "lt") or
            std.mem.eql(u8, op, "lte") or
            std.mem.eql(u8, op, "between"),
        .boolean => std.mem.eql(u8, op, "any") or
            std.mem.eql(u8, op, "true") or
            std.mem.eql(u8, op, "false"),
        .date, .datetime => std.mem.eql(u8, op, "on") or
            std.mem.eql(u8, op, "before") or
            std.mem.eql(u8, op, "after") or
            std.mem.eql(u8, op, "between"),
    };
}

fn evaluateHasFilter(col: FilterColumn) bool {
    return switch (col.kind) {
        .boolean => std.mem.eql(u8, col.op, "true") or std.mem.eql(u8, col.op, "false"),
        .text, .fallback => blk: {
            if (std.mem.eql(u8, col.op, "not_empty")) return true;
            const v0 = std.mem.trim(u8, col.v0, " \t\r\n");
            break :blk v0.len > 0;
        },
        .number => blk: {
            if (std.mem.eql(u8, col.op, "between")) {
                break :blk isValidNumber(col.v0) and isValidNumber(col.v1);
            }
            break :blk isValidNumber(col.v0);
        },
        .date => blk: {
            if (std.mem.eql(u8, col.op, "between")) {
                break :blk isValidDate(col.v0) and isValidDate(col.v1);
            }
            break :blk isValidDate(col.v0);
        },
        .datetime => blk: {
            if (std.mem.eql(u8, col.op, "between")) {
                break :blk isValidDateTime(col.v0) and isValidDateTime(col.v1);
            }
            break :blk isValidDateTime(col.v0);
        },
    };
}

fn buildFilterClause(alloc: std.mem.Allocator, col: FilterColumn) ![]const u8 {
    const ident = try quoteIdent(alloc, col.name);
    defer alloc.free(ident);

    return switch (col.kind) {
        .boolean => buildBooleanClause(alloc, ident, col.op),
        .text => buildTextClause(alloc, ident, col.op, col.v0, false),
        .fallback => buildTextClause(alloc, ident, col.op, col.v0, true),
        .number => buildNumberClause(alloc, ident, col.op, col.v0, col.v1),
        .date => buildDateClause(alloc, ident, col.op, col.v0, col.v1),
        .datetime => buildDateTimeClause(alloc, ident, col.op, col.v0, col.v1),
    };
}

fn buildBooleanClause(alloc: std.mem.Allocator, ident: []const u8, op: []const u8) ![]const u8 {
    if (std.mem.eql(u8, op, "true")) return try std.fmt.allocPrint(alloc, "{s} = true", .{ident});
    if (std.mem.eql(u8, op, "false")) return try std.fmt.allocPrint(alloc, "{s} = false", .{ident});
    return error.InvalidFilter;
}

fn buildTextClause(
    alloc: std.mem.Allocator,
    ident: []const u8,
    op: []const u8,
    v0: []const u8,
    cast: bool,
) ![]const u8 {
    const col_expr = if (cast)
        try std.fmt.allocPrint(alloc, "CAST({s} AS VARCHAR)", .{ident})
    else
        try alloc.dupe(u8, ident);
    defer alloc.free(col_expr);

    if (std.mem.eql(u8, op, "not_empty")) {
        return try std.fmt.allocPrint(alloc, "({s} IS NOT NULL AND CAST({s} AS VARCHAR) != '')", .{ ident, ident });
    }

    const trimmed = std.mem.trim(u8, v0, " \t\r\n");
    const literal = try escapeSqlString(alloc, trimmed);
    defer alloc.free(literal);
    const lower_col = try std.fmt.allocPrint(alloc, "lower({s})", .{col_expr});
    defer alloc.free(lower_col);
    const lower_val = try std.fmt.allocPrint(alloc, "lower({s})", .{literal});
    defer alloc.free(lower_val);

    if (std.mem.eql(u8, op, "contains")) {
        return try std.fmt.allocPrint(alloc, "strpos({s}, {s}) > 0", .{ lower_col, lower_val });
    }
    if (std.mem.eql(u8, op, "starts")) {
        return try std.fmt.allocPrint(alloc, "startswith({s}, {s})", .{ lower_col, lower_val });
    }
    if (std.mem.eql(u8, op, "eq")) {
        return try std.fmt.allocPrint(alloc, "{s} = {s}", .{ col_expr, literal });
    }

    return error.InvalidFilter;
}

fn buildNumberClause(
    alloc: std.mem.Allocator,
    ident: []const u8,
    op: []const u8,
    v0: []const u8,
    v1: []const u8,
) ![]const u8 {
    const n0 = try parseNumberLiteral(alloc, v0);
    defer alloc.free(n0);

    if (std.mem.eql(u8, op, "eq")) return try std.fmt.allocPrint(alloc, "{s} = {s}", .{ ident, n0 });
    if (std.mem.eql(u8, op, "ne")) return try std.fmt.allocPrint(alloc, "{s} != {s}", .{ ident, n0 });
    if (std.mem.eql(u8, op, "gt")) return try std.fmt.allocPrint(alloc, "{s} > {s}", .{ ident, n0 });
    if (std.mem.eql(u8, op, "gte")) return try std.fmt.allocPrint(alloc, "{s} >= {s}", .{ ident, n0 });
    if (std.mem.eql(u8, op, "lt")) return try std.fmt.allocPrint(alloc, "{s} < {s}", .{ ident, n0 });
    if (std.mem.eql(u8, op, "lte")) return try std.fmt.allocPrint(alloc, "{s} <= {s}", .{ ident, n0 });

    if (std.mem.eql(u8, op, "between")) {
        const n1 = try parseNumberLiteral(alloc, v1);
        defer alloc.free(n1);
        return try std.fmt.allocPrint(alloc, "{s} BETWEEN {s} AND {s}", .{ ident, n0, n1 });
    }

    return error.InvalidFilter;
}

fn buildDateClause(
    alloc: std.mem.Allocator,
    ident: []const u8,
    op: []const u8,
    v0: []const u8,
    v1: []const u8,
) ![]const u8 {
    const d0 = try dateLiteral(alloc, v0);
    defer alloc.free(d0);

    if (std.mem.eql(u8, op, "on")) return try std.fmt.allocPrint(alloc, "{s} = {s}", .{ ident, d0 });
    if (std.mem.eql(u8, op, "before")) return try std.fmt.allocPrint(alloc, "{s} < {s}", .{ ident, d0 });
    if (std.mem.eql(u8, op, "after")) return try std.fmt.allocPrint(alloc, "{s} > {s}", .{ ident, d0 });

    if (std.mem.eql(u8, op, "between")) {
        const d1 = try dateLiteral(alloc, v1);
        defer alloc.free(d1);
        return try std.fmt.allocPrint(alloc, "{s} BETWEEN {s} AND {s}", .{ ident, d0, d1 });
    }

    return error.InvalidFilter;
}

fn buildDateTimeClause(
    alloc: std.mem.Allocator,
    ident: []const u8,
    op: []const u8,
    v0: []const u8,
    v1: []const u8,
) ![]const u8 {
    const t0 = try timestampLiteral(alloc, v0);
    defer alloc.free(t0);

    if (std.mem.eql(u8, op, "on")) return try std.fmt.allocPrint(alloc, "{s} = {s}", .{ ident, t0 });
    if (std.mem.eql(u8, op, "before")) return try std.fmt.allocPrint(alloc, "{s} < {s}", .{ ident, t0 });
    if (std.mem.eql(u8, op, "after")) return try std.fmt.allocPrint(alloc, "{s} > {s}", .{ ident, t0 });

    if (std.mem.eql(u8, op, "between")) {
        const t1 = try timestampLiteral(alloc, v1);
        defer alloc.free(t1);
        return try std.fmt.allocPrint(alloc, "{s} BETWEEN {s} AND {s}", .{ ident, t0, t1 });
    }

    return error.InvalidFilter;
}

fn buildOpOptions(kind: FilterKind, selected_op: []const u8, alloc: std.mem.Allocator) ![]FilterOpOption {
    const specs = switch (kind) {
        .text, .fallback => &[_]struct { []const u8, []const u8 }{
            .{ "contains", "Contiene" },
            .{ "eq", "Igual a" },
            .{ "starts", "Empieza con" },
            .{ "not_empty", "No vacío" },
        },
        .number => &[_]struct { []const u8, []const u8 }{
            .{ "eq", "=" },
            .{ "ne", "!=" },
            .{ "gt", ">" },
            .{ "gte", ">=" },
            .{ "lt", "<" },
            .{ "lte", "<=" },
            .{ "between", "Entre" },
        },
        .boolean => &[_]struct { []const u8, []const u8 }{
            .{ "any", "Cualquiera" },
            .{ "true", "Verdadero" },
            .{ "false", "Falso" },
        },
        .date, .datetime => &[_]struct { []const u8, []const u8 }{
            .{ "on", "En" },
            .{ "before", "Antes de" },
            .{ "after", "Después de" },
            .{ "between", "Entre" },
        },
    };

    var options: std.array_list.AlignedManaged(FilterOpOption, null) = .init(alloc);
    for (specs) |spec| {
        try options.append(.{
            .value = spec[0],
            .label = spec[1],
            .selected = std.mem.eql(u8, selected_op, spec[0]),
        });
    }

    return try options.toOwnedSlice();
}

fn filterSummary(alloc: std.mem.Allocator, col: FilterColumn) ![]const u8 {
    if (col.kind == .boolean) {
        return try alloc.dupe(u8, opSummaryLabel(col.op));
    }
    if (std.mem.eql(u8, col.op, "not_empty")) {
        return try alloc.dupe(u8, "no vacío");
    }
    if (std.mem.eql(u8, col.op, "between")) {
        return try std.fmt.allocPrint(alloc, "entre {s} y {s}", .{ col.v0, col.v1 });
    }
    return try std.fmt.allocPrint(alloc, "{s} {s}", .{ opSummaryLabel(col.op), col.v0 });
}

fn opSummaryLabel(op: []const u8) []const u8 {
    if (std.mem.eql(u8, op, "contains")) return "contiene";
    if (std.mem.eql(u8, op, "eq")) return "igual a";
    if (std.mem.eql(u8, op, "starts")) return "empieza con";
    if (std.mem.eql(u8, op, "not_empty")) return "no vacío";
    if (std.mem.eql(u8, op, "ne")) return "distinto de";
    if (std.mem.eql(u8, op, "gt")) return "mayor que";
    if (std.mem.eql(u8, op, "gte")) return "mayor o igual que";
    if (std.mem.eql(u8, op, "lt")) return "menor que";
    if (std.mem.eql(u8, op, "lte")) return "menor o igual que";
    if (std.mem.eql(u8, op, "between")) return "entre";
    if (std.mem.eql(u8, op, "any")) return "cualquiera";
    if (std.mem.eql(u8, op, "true")) return "verdadero";
    if (std.mem.eql(u8, op, "false")) return "falso";
    if (std.mem.eql(u8, op, "on")) return "en";
    if (std.mem.eql(u8, op, "before")) return "antes de";
    if (std.mem.eql(u8, op, "after")) return "después de";
    return op;
}

fn quoteIdent(alloc: std.mem.Allocator, name: []const u8) ![]const u8 {
    var escaped: std.array_list.AlignedManaged(u8, null) = .init(alloc);
    for (name) |c| {
        if (c == '"') {
            try escaped.appendSlice("\"\"");
        } else {
            try escaped.append(c);
        }
    }
    return try std.fmt.allocPrint(alloc, "\"{s}\"", .{escaped.items});
}

fn escapeSqlString(alloc: std.mem.Allocator, input: []const u8) ![]const u8 {
    var out: std.array_list.AlignedManaged(u8, null) = .init(alloc);
    try out.append('\'');
    for (input) |c| {
        if (c == '\'') {
            try out.appendSlice("''");
        } else {
            try out.append(c);
        }
    }
    try out.append('\'');
    return try out.toOwnedSlice();
}

fn parseNumberLiteral(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    _ = std.fmt.parseFloat(f64, trimmed) catch return error.InvalidNumber;
    return try alloc.dupe(u8, trimmed);
}

fn dateLiteral(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (!isValidDate(trimmed)) return error.InvalidDate;
    const escaped = try escapeSqlString(alloc, trimmed);
    defer alloc.free(escaped);
    return try std.fmt.allocPrint(alloc, "DATE {s}", .{escaped});
}

fn timestampLiteral(alloc: std.mem.Allocator, raw: []const u8) ![]const u8 {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    const sql_ts = try dateTimeInputToSql(alloc, trimmed);
    defer alloc.free(sql_ts);
    const escaped = try escapeSqlString(alloc, sql_ts);
    defer alloc.free(escaped);
    return try std.fmt.allocPrint(alloc, "TIMESTAMP {s}", .{escaped});
}

fn dateTimeInputToSql(alloc: std.mem.Allocator, input: []const u8) ![]const u8 {
    if (!isValidDateTime(input)) return error.InvalidDateTime;
    if (std.mem.indexOfScalar(u8, input, 'T')) |t_pos| {
        const date_part = input[0..t_pos];
        const time_part = input[t_pos + 1 ..];
        if (time_part.len == 5) {
            return try std.fmt.allocPrint(alloc, "{s} {s}:00", .{ date_part, time_part });
        }
        return try std.fmt.allocPrint(alloc, "{s} {s}", .{ date_part, time_part });
    }
    return try alloc.dupe(u8, input);
}

fn isValidNumber(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len == 0) return false;
    _ = std.fmt.parseFloat(f64, trimmed) catch return false;
    return true;
}

fn isValidDate(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (trimmed.len != 10) return false;
    if (trimmed[4] != '-' or trimmed[7] != '-') return false;
    for (trimmed, 0..) |c, i| {
        if (i == 4 or i == 7) continue;
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn isValidDateTime(raw: []const u8) bool {
    const trimmed = std.mem.trim(u8, raw, " \t\r\n");
    if (std.mem.indexOfScalar(u8, trimmed, 'T')) |t_pos| {
        if (t_pos != 10) return false;
        const date_part = trimmed[0..t_pos];
        const time_part = trimmed[t_pos + 1 ..];
        if (time_part.len != 5 and time_part.len != 8) return false;
        if (time_part[2] != ':') return false;
        if (time_part.len == 8 and time_part[5] != ':') return false;
        return isValidDate(date_part) and isValidTime(time_part);
    }
    return isValidDate(trimmed);
}

fn isValidTime(raw: []const u8) bool {
    if (raw.len != 5 and raw.len != 8) return false;
    if (raw[2] != ':') return false;
    if (raw.len == 8 and raw[5] != ':') return false;
    for (raw, 0..) |c, i| {
        if (i == 2 or i == 5) continue;
        if (!std.ascii.isDigit(c)) return false;
    }
    return true;
}
