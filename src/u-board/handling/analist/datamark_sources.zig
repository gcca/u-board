const std = @import("std");

const uboard = @import("u-board");

const duckdb = @cImport({
    @cInclude("duckdb.h");
});

const duckdb_path = "data/dmark.db";
const table_row_limit: u64 = 750;

pub const DatamarkSourceListItem = struct {
    name: []const u8,
    description: []const u8,
    url_name: []const u8,
};

pub const DatamarkSourceColumn = struct {
    name: []const u8,
};

pub const DatamarkSourceCell = struct {
    value: []const u8,
};

pub const DatamarkSourceRow = struct {
    cells: []const DatamarkSourceCell,
};

pub const DatamarkSourceTable = struct {
    name: []const u8,
    has_error: bool,
    error_message: []const u8,
    columns: []const DatamarkSourceColumn,
    rows: []const DatamarkSourceRow,
    has_rows: bool,
    row_count_label: []const u8,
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

pub fn loadTable(allocator: std.mem.Allocator, db: *uboard.core.db.c.sqlite3, name: []const u8) !DatamarkSourceTable {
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

    var sql_writer: std.Io.Writer.Allocating = .init(allocator);
    defer sql_writer.deinit();

    try sql_writer.writer.writeAll("SELECT * FROM ");
    try writeSqlIdentifier(&sql_writer.writer, name);
    try sql_writer.writer.print(" LIMIT {d}", .{table_row_limit});

    const sql_z = try allocator.dupeZ(u8, sql_writer.written());
    defer allocator.free(sql_z);

    var result: duckdb.duckdb_result = undefined;
    if (duckdb.duckdb_query(conn, sql_z.ptr, &result) == duckdb.DuckDBError) {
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
        if (duckdb.duckdb_column_name(&result, column)) |column_name| {
            try columns.append(.{ .name = try allocator.dupe(u8, std.mem.span(column_name)) });
        } else {
            try columns.append(.{ .name = try allocator.dupe(u8, "") });
        }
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

    return .{
        .name = try allocator.dupe(u8, name),
        .has_error = false,
        .error_message = "",
        .columns = try columns.toOwnedSlice(),
        .rows = try rows.toOwnedSlice(),
        .has_rows = row_count > 0,
        .row_count_label = row_count_label,
    };
}

fn errorTable(allocator: std.mem.Allocator, name: []const u8, message: []const u8) !DatamarkSourceTable {
    return .{
        .name = try allocator.dupe(u8, name),
        .has_error = true,
        .error_message = message,
        .columns = &.{},
        .rows = &.{},
        .has_rows = false,
        .row_count_label = "",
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

fn writeSqlIdentifier(writer: *std.Io.Writer, identifier: []const u8) !void {
    try writer.writeByte('"');
    for (identifier) |byte| {
        if (byte == '"') try writer.writeByte('"');
        try writer.writeByte(byte);
    }
    try writer.writeByte('"');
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
