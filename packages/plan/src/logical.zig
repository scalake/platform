//! Logical plans: what a query computes, with every name resolved and every
//! cast written out.

const std = @import("std");
const types = @import("types");
const sql = @import("sql");
const functions = @import("functions.zig");
pub const DataType = types.DataType;

/// Unique in a plan. A column keeps it through all nodes that hand it on.
pub const Id = u32;

pub const Column = struct {
    id: Id,
    name: []const u8,
    type: DataType,
    nullable: bool = true,
};

pub const Expr = struct {
    type: DataType,
    nullable: bool = true,
    span: sql.Span,
    /// A literal without a type of its own: it takes the one that is needed
    is_literal: bool = false,
    kind: Kind,

    pub const Kind = union(enum) {
        constant: types.Value,
        column: Column,
        cast: struct { operand: *const Expr, is_try: bool },
        call: struct { function: *const functions.Function, arguments: []const Expr },
        @"and": []const Expr,
        @"or": []const Expr,
        not: *const Expr,
        is_null: *const Expr,
        /// `=` and `<>` that take null for a value
        distinct: struct { left: *const Expr, right: *const Expr, negated: bool },
        in: struct { operand: *const Expr, items: []const Expr },
        case: struct { branches: []const Branch, otherwise: *const Expr },
        @"struct": []const Expr,
        list: []const Expr,
        map: []const Pair,
        field: struct { operand: *const Expr, index: usize },
        each: Each,
        subquery: Subquery,
    };
    pub const Branch = struct { when: Expr, then: Expr };
    pub const Pair = struct { key: Expr, value: Expr };

    /// Computes `body` for the elements of a list
    pub const Each = struct {
        op: enum { transform, filter, reduce, aggregate },
        /// Of `aggregate`: `body` is a struct of its arguments
        function: ?*const functions.Function = null,
        list: *const Expr,
        /// Columns that only `body` has: the element, and its number from 1 on. Of
        /// `reduce` the result so far, and the element.
        parameters: []const Column,
        body: *const Expr,
        /// What `reduce` starts with. Without it that is the first element.
        initial: ?*const Expr = null,
    };

    pub const Subquery = struct {
        plan: *const Node,
        /// Columns of the plan that are compared or returned
        columns: []const Column,
        /// Columns of the queries around it
        outer: []const Id,
        kind: union(enum) {
            scalar,
            exists,
            /// `operands op ANY (plan)`, IN is `=`
            any: struct { op: *const functions.Function, operands: []const Expr },
            all: struct { op: *const functions.Function, operands: []const Expr },
        },
    };

    pub fn isNull(e: Expr) bool {
        return e.kind == .constant and e.kind.constant == .null;
    }
};

pub const Order = struct { expr: Expr, descending: bool, nulls_first: bool };

/// An expression with the column it makes
pub const Named = struct { column: Column, expr: Expr };

pub const Aggregate = struct {
    column: Column,
    function: *const functions.Function,
    arguments: []const Expr,
    distinct: bool = false,
    order_by: []const Order = &.{},
    filter: ?Expr = null,
};

pub const WindowCall = struct {
    column: Column,
    function: *const functions.Function,
    arguments: []const Expr,
    distinct: bool = false,
    ignore_nulls: bool = false,
    filter: ?Expr = null,
    partition_by: []const Expr,
    order_by: []const Order,
    frame: Frame,

    pub const Frame = struct {
        unit: enum { rows, range, groups },
        start: Bound,
        end: Bound,
        exclude: enum { none, current, group, ties } = .none,
        range: ?Range = null,
    };
    /// RANGE with a distance: the frame has the rows whose `key` is from `start`
    /// to `end`. All are of one type.
    pub const Range = struct { key: Expr, start: ?Expr, end: ?Expr };
    pub const Bound = union(enum) { unbounded_preceding, preceding: Expr, current, following: Expr, unbounded_following };
};

/// What a scan did. Threads may count at the same time.
pub const Counts = struct {
    const Counter = std.atomic.Value(u64);

    /// How often it was started
    runs: Counter = .init(0),
    /// Files that were opened, and their bytes
    files: Counter = .init(0),
    size: Counter = .init(0),
    /// Not opened, as no row in them can be wanted
    files_skipped: Counter = .init(0),
    /// Asked of the files, with footers and indexes. S3 may send more, as one
    /// request also takes what is between two pieces that are close.
    fetched: Counter = .init(0),
    /// Those of them that a cache had
    cached: Counter = .init(0),
    /// Row groups that it came to
    groups: Counter = .init(0),
    groups_skipped: Counter = .init(0),
    /// Left out as a bloom filter does not have a value
    groups_filtered: Counter = .init(0),
    /// Of groups with a page index that were not skipped
    rows: Counter = .init(0),
    rows_skipped: Counter = .init(0),
    /// Fetched, without footers
    bytes: Counter = .init(0),
    /// Rows that it gave
    given: Counter = .init(0),

    pub fn add(c: ?*Counts, comptime what: std.meta.FieldEnum(Counts), n: u64) void {
        if (c) |counts| _ = @field(counts, @tagName(what)).fetchAdd(n, .monotonic);
    }
};

pub const Node = union(enum) {
    /// One row without columns
    one,
    scan: Scan,
    values: struct { columns: []const Column, rows: []const []const Expr },
    filter: struct { input: *const Node, predicate: Expr, sieves: []const Sieve = &.{} },
    project: struct { input: *const Node, items: []const Named },
    aggregate: struct {
        input: *const Node,
        keys: []const Named,
        /// Each lists the keys that are grouped by. The others are null there.
        sets: []const []const usize,
        calls: []const Aggregate,
    },
    window: struct { input: *const Node, calls: []const WindowCall },
    /// A row for each element of the lists side by side, with the columns of its
    /// row. The shorter lists end with nulls.
    unnest: struct {
        input: *const Node,
        items: []const Named,
        /// The number of the element from 1 on
        ordinal: ?Column = null,
    },
    join: struct {
        left: *const Node,
        right: *const Node,
        kind: JoinKind,
        condition: ?Expr,
        /// The right side has columns of the left one in its expressions
        lateral: bool = false,
        /// The columns of both sides that are read above. Null for all.
        needed: ?[]const Column = null,
        /// Those that get the keys of the right side. `column` is the left key.
        sieves: []const Sieve = &.{},
    },
    sort: struct { input: *const Node, by: []const Order },
    limit: struct { input: *const Node, limit: ?u64, offset: u64 },
    /// One row for each value of `on`, or of `columns` if there are none
    distinct: struct { input: *const Node, on: []const Expr, columns: []const Column },
    set: struct { op: enum { @"union", intersect, except }, all: bool, columns: []const Column, inputs: []const Input },
    /// Computes `plan` once for all `cte` nodes with this index in `input`
    with: struct { index: usize, name: []const u8, plan: *const Node, columns: []const Column, input: *const Node },
    cte: struct { index: usize, name: []const u8, columns: []const Column },
    /// WITH RECURSIVE: the rows of `first`, then those of `step` over and over,
    /// where the `cte` nodes with this index are the rows that came last. Without
    /// `all` only new rows count.
    recursive: struct { index: usize, name: []const u8, all: bool, columns: []const Column, first: Input, step: Input },

    /// The columns of a branch, in the order of the result
    pub const Input = struct { node: *const Node, columns: []const Column };
    /// `single` is a `left` that fails if a row finds two
    pub const JoinKind = enum { inner, left, right, full, cross, semi, anti, single };
    /// Only the rows whose value a join above finds among its keys are of use. It
    /// fills `keys` before it asks for them.
    pub const Sieve = struct { column: Column, passes_null: bool, keys: *anyopaque };
    /// Only what the query uses
    pub const Scan = struct {
        table: []const u8,
        alias: ?[]const u8,
        columns: []const Column,
        /// Where each of them is in the table
        positions: []const usize,
        source: ?*const anyopaque,
        /// Only rows that meet all of them are of use. The filter above still asks
        /// them, so the source may give others too.
        conditions: []const Expr = &.{},
        sieves: []const Sieve = &.{},
        /// Only the smallest and the largest value of each column are of use. The
        /// source may leave out all other rows, or put values of several into one.
        only_ends: bool = false,
        /// For EXPLAIN ANALYZE
        counts: ?*Counts = null,
    };
};

pub const Plan = struct {
    root: *const Node,
    columns: []const Column,
    /// Ids and indexes of `with` from here on are free
    next_id: Id,
    next_cte: usize,
};

/// Adds the columns that an expression has. Subqueries are not looked into.
pub fn columnsOf(arena: std.mem.Allocator, e: Expr, out: *std.ArrayList(Id)) std.mem.Allocator.Error!void {
    switch (e.kind) {
        .constant, .subquery => {},
        .column => |c| if (std.mem.indexOfScalar(Id, out.items, c.id) == null) try out.append(arena, c.id),
        .cast => |c| try columnsOf(arena, c.operand.*, out),
        .call => |c| for (c.arguments) |a| try columnsOf(arena, a, out),
        .@"and", .@"or", .@"struct", .list => |items| for (items) |i| try columnsOf(arena, i, out),
        .not, .is_null => |x| try columnsOf(arena, x.*, out),
        .distinct => |d| {
            try columnsOf(arena, d.left.*, out);
            try columnsOf(arena, d.right.*, out);
        },
        .in => |i| {
            try columnsOf(arena, i.operand.*, out);
            for (i.items) |x| try columnsOf(arena, x, out);
        },
        .case => |c| {
            for (c.branches) |b| {
                try columnsOf(arena, b.when, out);
                try columnsOf(arena, b.then, out);
            }
            try columnsOf(arena, c.otherwise.*, out);
        },
        .map => |pairs| for (pairs) |p| {
            try columnsOf(arena, p.key, out);
            try columnsOf(arena, p.value, out);
        },
        .field => |f| try columnsOf(arena, f.operand.*, out),
        .each => |x| {
            try columnsOf(arena, x.list.*, out);
            if (x.initial) |i| try columnsOf(arena, i.*, out);
            var inner: std.ArrayList(Id) = .empty;
            defer inner.deinit(arena);
            try columnsOf(arena, x.body.*, &inner);
            next: for (inner.items) |id| {
                for (x.parameters) |p| if (p.id == id) continue :next;
                if (std.mem.indexOfScalar(Id, out.items, id) == null) try out.append(arena, id);
            }
        },
    }
}
