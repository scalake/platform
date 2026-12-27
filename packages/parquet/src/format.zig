//! The parts of Parquet's metadata that are used here, as declared in
//! https://github.com/apache/parquet-format/blob/master/src/main/thrift/parquet.thrift

pub const Type = enum(i32) { boolean, int32, int64, int96, float, double, byte_array, fixed_len_byte_array, _ };

pub const ConvertedType = enum(i32) {
    utf8,
    map,
    map_key_value,
    list,
    @"enum",
    decimal,
    date,
    time_millis,
    time_micros,
    timestamp_millis,
    timestamp_micros,
    uint_8,
    uint_16,
    uint_32,
    uint_64,
    int_8,
    int_16,
    int_32,
    int_64,
    json,
    bson,
    interval,
    _,
};

pub const Repetition = enum(i32) { required, optional, repeated, _ };

pub const Encoding = enum(i32) {
    plain = 0,
    plain_dictionary = 2,
    rle = 3,
    bit_packed = 4,
    delta_binary_packed = 5,
    delta_length_byte_array = 6,
    delta_byte_array = 7,
    rle_dictionary = 8,
    byte_stream_split = 9,
    alp = 10,
    _,
};

pub const Codec = enum(i32) { uncompressed, snappy, gzip, lzo, brotli, lz4, zstd, lz4_raw, _ };

pub const PageType = enum(i32) { data_page, index_page, dictionary_page, data_page_v2, _ };

pub const Empty = struct {
    pub const ids = .{};
};

pub const Decimal = struct {
    scale: i32,
    precision: i32,
    pub const ids = .{ 1, 2 };
};

/// A Thrift union is a struct with one field set, or none if it is not known.
pub const TimeUnit = struct {
    millis: ?Empty = null,
    micros: ?Empty = null,
    nanos: ?Empty = null,
    pub const ids = .{ 1, 2, 3 };
};

pub const Time = struct {
    is_adjusted_to_utc: bool,
    unit: TimeUnit,
    pub const ids = .{ 1, 2 };
};

pub const Integer = struct {
    bit_width: i8,
    is_signed: bool,
    pub const ids = .{ 1, 2 };
};

pub const LogicalType = struct {
    string: ?Empty = null,
    map: ?Empty = null,
    list: ?Empty = null,
    @"enum": ?Empty = null,
    decimal: ?Decimal = null,
    date: ?Empty = null,
    time: ?Time = null,
    timestamp: ?Time = null,
    integer: ?Integer = null,
    json: ?Empty = null,
    float16: ?Empty = null,
    variant: ?Empty = null,
    finite_vector: ?Empty = null,
    pub const ids = .{ 1, 2, 3, 4, 5, 6, 7, 8, 10, 12, 15, 16, 20 };
};

pub const SchemaElement = struct {
    type: ?Type = null,
    type_length: ?i32 = null,
    repetition: ?Repetition = null,
    name: []const u8,
    num_children: ?i32 = null,
    converted_type: ?ConvertedType = null,
    scale: ?i32 = null,
    precision: ?i32 = null,
    /// Iceberg and some other writers put the column id here.
    field_id: ?i32 = null,
    logical_type: ?LogicalType = null,
    pub const ids = .{ 1, 2, 3, 4, 5, 6, 7, 8, 9, 10 };
};

pub const DataPageHeader = struct {
    num_values: i32,
    encoding: Encoding,
    definition_level_encoding: Encoding,
    repetition_level_encoding: Encoding,
    pub const ids = .{ 1, 2, 3, 4 };
};

pub const DictionaryPageHeader = struct {
    num_values: i32,
    encoding: Encoding,
    pub const ids = .{ 1, 2 };
};

pub const DataPageHeaderV2 = struct {
    num_values: i32,
    num_nulls: i32,
    num_rows: i32,
    encoding: Encoding,
    definition_levels_byte_length: i32,
    repetition_levels_byte_length: i32,
    is_compressed: bool = true,
    pub const ids = .{ 1, 2, 3, 4, 5, 6, 7 };
};

pub const PageHeader = struct {
    type: PageType,
    uncompressed_page_size: i32,
    compressed_page_size: i32,
    crc: ?i32 = null,
    data_page_header: ?DataPageHeader = null,
    dictionary_page_header: ?DictionaryPageHeader = null,
    data_page_header_v2: ?DataPageHeaderV2 = null,
    pub const ids = .{ 1, 2, 3, 4, 5, 7, 8 };
};

pub const Statistics = struct {
    null_count: ?i64 = null,
    max_value: ?[]const u8 = null,
    min_value: ?[]const u8 = null,
    is_max_value_exact: ?bool = null,
    is_min_value_exact: ?bool = null,
    nan_count: ?i64 = null,
    pub const ids = .{ 3, 5, 6, 7, 8, 9 };
};

pub const PageEncodingStats = struct {
    page_type: PageType,
    encoding: Encoding,
    count: i32,
    pub const ids = .{ 1, 2, 3 };
};

pub const ColumnMetaData = struct {
    type: Type,
    encodings: ?[]const Encoding = null,
    path_in_schema: ?[]const []const u8 = null,
    codec: Codec,
    num_values: i64,
    total_uncompressed_size: i64 = 0,
    total_compressed_size: i64,
    data_page_offset: i64,
    dictionary_page_offset: ?i64 = null,
    statistics: ?Statistics = null,
    encoding_stats: ?[]const PageEncodingStats = null,
    bloom_filter_offset: ?i64 = null,
    bloom_filter_length: ?i32 = null,
    pub const ids = .{ 1, 2, 3, 4, 5, 6, 7, 9, 11, 12, 13, 14, 15 };
};

pub const ColumnChunk = struct {
    file_path: ?[]const u8 = null,
    file_offset: i64 = 0,
    meta_data: ?ColumnMetaData = null,
    offset_index_offset: ?i64 = null,
    offset_index_length: ?i32 = null,
    column_index_offset: ?i64 = null,
    column_index_length: ?i32 = null,
    crypto_metadata: ?Empty = null,
    pub const ids = .{ 1, 2, 3, 4, 5, 6, 7, 8 };
};

pub const RowGroup = struct {
    columns: []const ColumnChunk,
    total_byte_size: i64 = 0,
    num_rows: i64,
    file_offset: ?i64 = null,
    total_compressed_size: ?i64 = null,
    pub const ids = .{ 1, 2, 3, 5, 6 };
};

/// How the bounds of a column are compared. There is one member for the order
/// that goes by the logical type.
pub const ColumnOrder = struct {
    type_order: ?Empty = null,
    pub const ids = .{1};
};

pub const FileMetaData = struct {
    version: i32 = 2,
    schema: []const SchemaElement,
    num_rows: i64,
    row_groups: []const RowGroup,
    created_by: ?[]const u8 = null,
    column_orders: ?[]const ColumnOrder = null,
    pub const ids = .{ 1, 2, 3, 4, 6, 7 };
};

pub const PageLocation = struct {
    offset: i64,
    compressed_page_size: i32,
    first_row_index: i64,
    pub const ids = .{ 1, 2, 3 };
};

pub const OffsetIndex = struct {
    page_locations: []const PageLocation,
    pub const ids = .{1};
};

pub const BoundaryOrder = enum(i32) { unordered, ascending, descending, _ };

pub const ColumnIndex = struct {
    null_pages: []const bool,
    min_values: []const []const u8,
    max_values: []const []const u8,
    boundary_order: BoundaryOrder,
    null_counts: ?[]const i64 = null,
    nan_counts: ?[]const i64 = null,
    pub const ids = .{ 1, 2, 3, 4, 5, 8 };
};

/// The only algorithm, hash and compression there are.
pub const BloomFilterHeader = struct {
    num_bytes: i32,
    algorithm: First = .{ .first = .{} },
    hash: First = .{ .first = .{} },
    compression: First = .{ .first = .{} },
    pub const ids = .{ 1, 2, 3, 4 };

    pub const First = struct {
        first: ?Empty = null,
        pub const ids = .{1};
    };
};
