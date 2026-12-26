/** What the console needs from a server. Pages use this and nothing else. */
export interface Api {
	catalogs(): Promise<Catalog[]>;
	/** Null when there is no such table, or the user may not see it. */
	table(name: TableName): Promise<Table | null>;
	/** Rejects with an ApiError when the statement is refused. */
	run(sql: string): Promise<Result>;
}

export interface Catalog {
	name: string;
	schemas: { name: string; tables: string[] }[];
}

export interface TableName {
	catalog: string;
	schema: string;
	table: string;
}

export interface Column {
	name: string;
	type: string;
}

/** Numbers that JavaScript cannot hold exactly arrive as strings. */
export type Value = string | number | boolean | null;

export interface Result {
	columns: Column[];
	rows: Value[][];
}

export interface Table extends TableName {
	comment: string;
	columns: Column[];
	sample: Result;
}

export class ApiError extends Error {
	override name = 'ApiError';
}

export const fullName = ({ catalog, schema, table }: TableName) => `${catalog}.${schema}.${table}`;
