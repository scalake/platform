//! What tables there are.

const std = @import("std");
const sql = @import("sql");
const types = @import("types");
const coerce = @import("coerce.zig");
const Allocator = std.mem.Allocator;

pub const Table = struct {
    /// As it is shown
    name: []const u8,
    columns: []const types.DataType.Field,
    /// For who runs the plan: where the rows come from
    source: ?*const anyopaque = null,
    /// If it is a view, which has no columns or source of its own
    view: ?View = null,
};

pub const View = struct {
    /// Null if there is only the text of another engine
    sql: ?[]const u8,
    /// The names of its columns when it was made
    columns: []const []const u8 = &.{},
};

/// `read_csv('a.csv', header = false)`
pub const Request = struct {
    /// Null for a file in FROM: `FROM 'a.csv'`
    name: ?[]const u8,
    arguments: []const Argument,

    pub const Argument = struct { name: ?[]const u8 = null, value: types.Value };
};

pub const Answer = union(enum) { table: Table, refused: []const u8, unknown };

pub const Error = error{CatalogFailed} || Allocator.Error;

pub const Catalog = struct {
    context: *const anyopaque,
    vtable: *const VTable,

    pub const VTable = struct {
        /// Null if there is none. The table lives as long as the arena.
        table: *const fn (context: *const anyopaque, arena: Allocator, path: []const []const u8, version: ?i64) Error!?Table,
        /// Names to offer instead of an unknown one
        names: *const fn (context: *const anyopaque, arena: Allocator) Error![]const []const u8,
        function: *const fn (context: *const anyopaque, arena: Allocator, request: Request) Error!Answer = noFunction,
    };

    pub fn table(c: Catalog, arena: Allocator, path: []const []const u8) Error!?Table {
        return c.vtable.table(c.context, arena, path, null);
    }

    pub fn tableAt(c: Catalog, arena: Allocator, path: []const []const u8, version: ?i64) Error!?Table {
        return c.vtable.table(c.context, arena, path, version);
    }
    pub fn function(c: Catalog, arena: Allocator, request: Request) Error!Answer {
        return c.vtable.function(c.context, arena, request);
    }
    fn noFunction(_: *const anyopaque, _: Allocator, _: Request) Error!Answer {
        return .unknown;
    }
    pub fn names(c: Catalog, arena: Allocator) Error![]const []const u8 {
        return c.vtable.names(c.context, arena);
    }
};

/// Tables that are only described, for tests and tools. All in one schema.
pub const Memory = struct {
    arena: std.heap.ArenaAllocator,
    tables: std.ArrayList(Table) = .empty,

    pub fn init(gpa: Allocator) Memory {
        return .{ .arena = .init(gpa) };
    }

    pub fn deinit(m: *Memory) void {
        m.arena.deinit();
    }

    /// Runs the `CREATE TABLE` statements of a script.
    pub fn run(m: *Memory, script: []const u8) error{ InvalidScript, OutOfMemory }!void {
        const arena = m.arena.allocator();
        const result = try sql.parse(arena, try arena.dupe(u8, script));
        if (result.errors.len > 0) return error.InvalidScript;
        for (result.statements) |s| {
            if (s.kind != .create_table) return error.InvalidScript;
            const c = s.kind.create_table;
            const columns = try arena.alloc(types.DataType.Field, c.columns.len);
            for (columns, c.columns) |*column, from| {
                const t = switch (try coerce.fromSql(arena, from.type)) {
                    .type => |t| t,
                    .unknown => return error.InvalidScript,
                };
                column.* = .{ .name = from.name.text, .type = t, .nullable = !from.not_null };
            }
            try m.tables.append(arena, .{ .name = c.name[c.name.len - 1].text, .columns = columns });
        }
    }

    pub fn catalog(m: *const Memory) Catalog {
        return .{ .context = m, .vtable = &.{ .table = table, .names = names } };
    }

    fn table(context: *const anyopaque, _: Allocator, path: []const []const u8, _: ?i64) Error!?Table {
        const m: *const Memory = @ptrCast(@alignCast(context));
        if (path.len != 1) return null;
        for (m.tables.items) |t| if (std.ascii.eqlIgnoreCase(t.name, path[0])) return t;
        return null;
    }

    fn names(context: *const anyopaque, arena: Allocator) Error![]const []const u8 {
        const m: *const Memory = @ptrCast(@alignCast(context));
        const list = try arena.alloc([]const u8, m.tables.items.len);
        for (list, m.tables.items) |*name, t| name.* = t.name;
        return list;
    }
};
