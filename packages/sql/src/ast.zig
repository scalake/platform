//! What a statement says, before any name is looked up.

const Span = @import("token.zig").Span;

/// Names compare without case, quoted or not.
pub const Name = struct { text: []const u8, quoted: bool = false, span: Span };
/// `catalog.schema.table`
pub const Path = []const Name;

pub const DataType = struct {
    span: Span,
    kind: Kind,

    pub const Kind = union(enum) {
        /// In lower case: `decimal`, `timestamp with time zone`
        named: struct { name: []const u8, arguments: []const []const u8 = &.{} },
        array: struct { element: *const DataType, size: ?[]const u8 = null },
        @"struct": []const Field,
        map: struct { key: *const DataType, value: *const DataType },
    };
    pub const Field = struct { name: Name, type: DataType };
};

pub const Unary = enum { @"-", @"+", @"~" };
pub const Binary = enum { @"=", @"<>", @"<", @"<=", @">", @">=", @"+", @"-", @"*", @"/", @"//", @"%", @"^", @"||", @"|", @"&", @"<<", @">>", @"~", @"!~", @"->", @"->>" };

pub const Expr = struct {
    span: Span,
    kind: Kind,

    pub const Kind = union(enum) {
        null,
        /// Only as a value to store: `VALUES (DEFAULT)`, `SET a = DEFAULT`
        default,
        boolean: bool,
        /// Decimal or 0x digits
        integer: []const u8,
        decimal: []const u8,
        float: []const u8,
        string: []const u8,
        blob: []const u8,
        /// `?` is empty, others a number or name
        parameter: []const u8,
        /// `DATE '2024-01-01'`
        typed: struct { type: DataType, text: []const u8 },
        /// Without a unit the value says it: `'1 day'`
        interval: struct { value: *const Expr, unit: ?Unit },
        column: Path,
        star: Star,
        unary: struct { op: Unary, operand: *const Expr },
        binary: struct { op: Binary, left: *const Expr, right: *const Expr },
        /// At least two
        @"and": []const Expr,
        @"or": []const Expr,
        not: *const Expr,
        is: struct { operand: *const Expr, what: enum { null, true, false, unknown }, negated: bool },
        is_distinct: struct { left: *const Expr, right: *const Expr, negated: bool },
        between: struct { operand: *const Expr, low: *const Expr, high: *const Expr, negated: bool },
        in_list: struct { operand: *const Expr, items: []const Expr, negated: bool },
        in_query: struct { operand: *const Expr, query: *const Query, negated: bool },
        /// `a = ANY (SELECT …)`
        quantified: struct { op: Binary, operand: *const Expr, all: bool, query: *const Query },
        like: struct { operand: *const Expr, pattern: *const Expr, escape: ?*const Expr, kind: LikeKind, negated: bool },
        case: struct { operand: ?*const Expr, branches: []const Branch, otherwise: ?*const Expr },
        cast: struct { operand: *const Expr, type: DataType, is_try: bool },
        extract: struct { field: []const u8, operand: *const Expr },
        call: Call,
        exists: *const Query,
        query: *const Query,
        array: []const Expr,
        row: []const Expr,
        @"struct": []const Entry,
        map: []const Pair,
        subscript: struct { operand: *const Expr, index: *const Expr },
        slice: struct { operand: *const Expr, from: ?*const Expr, to: ?*const Expr },
        /// Of something other than a column: `f(x).a`
        field: struct { operand: *const Expr, name: Name },
        collate: struct { operand: *const Expr, collation: Path },
        lambda: struct { parameters: []const Name, body: *const Expr },
    };

    pub const LikeKind = enum { like, ilike, similar, glob };
    pub const Branch = struct { when: Expr, then: Expr };
    pub const Entry = struct { name: Name, value: Expr };
    pub const Pair = struct { key: Expr, value: Expr };
    pub const Star = struct {
        of: Path = &.{},
        exclude: []const Name = &.{},
        replace: []const Entry = &.{},
        rename: []const Rename = &.{},
        /// `* LIKE 'a%'`: only columns with such a name
        like: ?struct { pattern: []const u8, kind: LikeKind, negated: bool } = null,
        pub const Rename = struct { from: Name, to: Name };
    };
};

pub const Unit = enum { year, quarter, month, week, day, hour, minute, second, millisecond, microsecond };

pub const Call = struct {
    name: Path,
    arguments: []const Argument = &.{},
    distinct: bool = false,
    order_by: []const Order = &.{},
    within_group: []const Order = &.{},
    nulls: ?enum { ignore, respect } = null,
    filter: ?*const Expr = null,
    over: ?Over = null,

    /// `unpack`: `*COLUMNS(…)`, which stands for several
    pub const Argument = struct { name: ?Name = null, value: Expr, unpack: bool = false };
    pub const Over = union(enum) { name: Name, window: Window };
};

pub const Order = struct {
    expr: Expr,
    descending: ?bool = null,
    nulls_first: ?bool = null,
};

pub const Window = struct {
    base: ?Name = null,
    partition_by: []const Expr = &.{},
    order_by: []const Order = &.{},
    frame: ?Frame = null,

    pub const Frame = struct {
        unit: enum { rows, range, groups },
        start: Bound,
        end: ?Bound,
        exclude: ?enum { current, group, ties, others } = null,
    };
    pub const Bound = union(enum) {
        unbounded_preceding,
        preceding: *const Expr,
        current,
        following: *const Expr,
        unbounded_following,
    };
};

pub const Query = struct {
    span: Span,
    recursive: bool = false,
    with: []const With = &.{},
    body: Body,
    order_by: OrderBy = .{ .items = &.{} },
    limit: ?*const Expr = null,
    /// `LIMIT 10%`
    is_percent: bool = false,
    offset: ?*const Expr = null,

    pub const With = struct { name: Name, columns: []const Name, materialized: ?bool, query: *const Query };
    pub const OrderBy = union(enum) { items: []const Order, all: struct { descending: ?bool = null, nulls_first: ?bool = null } };
    pub const Body = union(enum) {
        select: *const Select,
        values: []const []const Expr,
        set: Set,
        /// In parentheses
        query: *const Query,
        /// The columns of a query
        describe: *const Query,
        /// Numbers about each column of a query
        summarize: *const Query,
        show_tables,
    };
    /// From left to right, at least two
    pub const Set = struct { op: enum { @"union", intersect, except }, all: bool, by_name: bool, items: []const Body };
};

pub const Select = struct {
    distinct: ?[]const Expr = null,
    items: []const Item,
    from: []const Table = &.{},
    /// Of all that FROM gives
    sample: ?Sample = null,
    where: ?*const Expr = null,
    group_by: Grouping = .{ .items = &.{} },
    having: ?*const Expr = null,
    windows: []const NamedWindow = &.{},
    qualify: ?*const Expr = null,

    pub const Item = struct { expr: Expr, alias: ?Name = null };
    pub const NamedWindow = struct { name: Name, window: Window };
    pub const Grouping = union(enum) { all, items: []const Group };
    pub const Group = union(enum) {
        expr: Expr,
        rollup: []const Expr,
        cube: []const Expr,
        sets: []const Group,
        /// `()`
        empty,
    };
};

/// `10%`, `BERNOULLI (10 PERCENT)`, `100 ROWS`
pub const Sample = struct {
    span: Span,
    count: []const u8,
    is_percent: bool,
    method: ?enum { bernoulli, system, reservoir } = null,
};

pub const Table = struct {
    span: Span,
    kind: Kind,
    alias: ?Name = null,
    columns: []const Name = &.{},
    lateral: bool = false,
    /// A function WITH ORDINALITY
    ordinality: bool = false,
    sample: ?Sample = null,
    /// `VERSION AS OF` a snapshot id
    version: ?*const Expr = null,

    pub const Kind = union(enum) {
        name: Path,
        /// `FROM 'a.parquet'`
        file: []const u8,
        function: Call,
        query: *const Query,
        join: *const Join,
    };
};

pub const Join = struct {
    left: Table,
    right: Table,
    kind: enum { inner, left, right, full, cross, semi, anti, positional },
    condition: union(enum) { none, natural, on: Expr, using: []const Name },
};

pub const Statement = struct {
    span: Span,
    kind: Kind,

    pub const Kind = union(enum) {
        query: *const Query,
        explain: struct { analyze: bool, statement: *const Statement },
        create_table: CreateTable,
        create_view: struct { name: Path, columns: []const Name, replace: bool, temporary: bool, if_not_exists: bool, query: *const Query },
        create_schema: struct { name: Path, if_not_exists: bool },
        drop: struct { what: enum { table, view, schema }, names: []const Path, if_exists: bool, cascade: ?bool },
        alter_table: struct { name: Path, if_exists: bool, change: Change },
        insert: struct { table: Path, overwrite: bool, columns: []const Name, source: ?*const Query },
        update: struct { table: Path, alias: ?Name, set: []const Assignment, from: []const Table, where: ?*const Expr },
        delete: struct { table: Path, alias: ?Name, using: []const Table, where: ?*const Expr },
        merge: Merge,
        truncate: Path,
        optimize: struct { table: Path, where: ?*const Expr = null },
    };
};

pub const CreateTable = struct {
    name: Path,
    replace: bool,
    temporary: bool,
    if_not_exists: bool,
    columns: []const Column = &.{},
    constraints: []const Constraint = &.{},
    /// `USING iceberg`
    format: ?Name = null,
    partitioned_by: []const Expr = &.{},
    comment: ?[]const u8 = null,
    query: ?*const Query = null,

    pub const Column = struct {
        name: Name,
        type: DataType,
        not_null: bool = false,
        default: ?*const Expr = null,
        generated: ?*const Expr = null,
        comment: ?[]const u8 = null,
        constraints: []const Constraint = &.{},
    };
    pub const Constraint = struct {
        name: ?Name = null,
        kind: union(enum) {
            /// Without columns if it stands at a column
            primary_key: []const Name,
            unique: []const Name,
            check: Expr,
            foreign_key: struct { columns: []const Name, table: Path, references: []const Name },
        },
    };
};

pub const Change = union(enum) {
    add_column: struct { column: CreateTable.Column, if_not_exists: bool },
    drop_column: struct { name: Name, if_exists: bool },
    rename_column: struct { from: Name, to: Name },
    rename: Name,
    set_type: struct { column: Name, type: DataType },
    set_default: struct { column: Name, value: Expr },
    drop_default: Name,
    set_not_null: Name,
    drop_not_null: Name,
    expire_snapshots: struct {
        older_than: ?*const Expr = null,
        retain_last: ?*const Expr = null,
    },
};

pub const Assignment = struct { column: Path, value: Expr };

pub const Merge = struct {
    table: Path,
    alias: ?Name,
    source: Table,
    on: Expr,
    clauses: []const Clause,

    pub const Clause = struct {
        when: enum { matched, not_matched, not_matched_by_source },
        condition: ?Expr,
        action: union(enum) {
            nothing,
            delete,
            /// None for `UPDATE SET *`
            update: []const Assignment,
            /// Without values for `INSERT *`
            insert: struct { columns: []const Name, values: ?[]const Expr },
        },
    };
};
