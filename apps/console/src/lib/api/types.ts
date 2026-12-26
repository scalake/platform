/** What the console needs from a server. Pages use this and nothing else. */
export interface Api {
	catalogs(): Promise<Catalog[]>;
	/** Null when there is no such table, or the user may not see it. */
	table(name: TableName): Promise<Table | null>;
	/** Rejects with an ApiError when the statement is refused. */
	run(sql: string): Promise<Result>;

	tables(): Promise<TableSummary[]>;
	workspace(): Promise<Workspace>;
	jobs(): Promise<Job[]>;
	cluster(): Promise<Cluster>;
	queries(): Promise<SavedQuery[]>;
	dashboards(): Promise<Dashboard[]>;
	/** The queries of the last 24 hours, newest first. */
	history(): Promise<QueryRecord[]>;
	ingestion(): Promise<Ingestion>;
	pipelines(): Promise<Pipeline[]>;
	experiments(): Promise<Experiment[]>;
	models(): Promise<Model[]>;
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

/** Times are written as `2026-01-12 10:30`, days as `2026-01-12`. */
export type Time = string;

export type State = 'succeeded' | 'failed' | 'running' | 'waiting' | 'paused';

export type Unit = '' | 'CHF' | 'ms' | 's' | '%' | 'bytes';

/** One value for each time of the trend it belongs to. */
export interface Series {
	name: string;
	values: (number | null)[];
}

export interface Trend {
	times: Time[];
	series: Series[];
}

export interface TableSummary extends TableName {
	comment: string;
	rows: number;
	columns: number;
	/** Queries that read it in the last 24 hours */
	reads: number;
}

export interface WorkspaceItem {
	folder: string;
	name: string;
	kind: 'query' | 'dashboard' | 'notebook';
	owner: string;
	changed: Time;
}

export interface Workspace {
	items: WorkspaceItem[];
	/** Changes on each day, by kind */
	changes: Trend;
}

/** A step of a job, or a table of a pipeline. `after` names those it waits for. */
export interface Step {
	name: string;
	after: string[];
	state: State;
	detail: string;
}

export interface Run {
	started: Time;
	seconds: number;
	state: State;
}

export interface Job {
	name: string;
	owner: string;
	schedule: string;
	/** Null when it is paused */
	next: Time | null;
	steps: Step[];
	/** Oldest first */
	runs: Run[];
	error: string | null;
}

export interface Machine {
	name: string;
	cores: number;
	memory: number;
	memoryUsed: number;
	disk: number;
	diskUsed: number;
	running: string[];
}

export interface Cluster {
	machines: Machine[];
	/** Percent of the cores in use, one series for each machine */
	cpu: Trend;
	/** Queries running and waiting */
	load: Trend;
}

export interface SavedQuery {
	name: string;
	comment: string;
	folder: string;
	owner: string;
	changed: Time;
	sql: string;
	/** On each day */
	runs: Trend;
}

export interface Measure {
	name: string;
	unit: Unit;
	/** How days are put together */
	total: 'sum' | 'mean';
	series: Series[];
}

export interface Tile {
	title: string;
	show: 'number' | 'line' | 'columns' | 'bars';
	measure: string;
}

export interface Dashboard {
	name: string;
	owner: string;
	comment: string;
	days: Time[];
	measures: Measure[];
	tiles: Tile[];
}

export interface QueryRecord {
	id: number;
	sql: string;
	user: string;
	started: Time;
	state: State;
	error: string | null;
	rows: number;
	bytes: number;
	stages: { name: string; ms: number }[];
}

export interface Source {
	name: string;
	kind: 'Files' | 'Kafka' | 'Postgres' | 'MySQL';
	target: string;
	state: State;
	/** How far the table is behind the source, in seconds */
	lag: number;
	/** Rows added in the last 24 hours */
	rows: number;
	error: string | null;
}

export interface Ingestion {
	sources: Source[];
	rows: Trend;
	lag: Trend;
}

export interface Pipeline {
	name: string;
	owner: string;
	steps: Step[];
	runs: Run[];
	checks: { table: string; rule: string; rows: number; broken: number }[];
}

export interface TrainingRun {
	name: string;
	started: Time;
	seconds: number;
	params: Record<string, string | number>;
	/** Percent right on data that it was not trained on */
	accuracy: number;
	/** After each epoch */
	loss: number[];
}

export interface Experiment {
	name: string;
	comment: string;
	runs: TrainingRun[];
}

export interface Model {
	name: string;
	comment: string;
	owner: string;
	versions: {
		version: number;
		created: Time;
		stage: 'serving' | 'testing' | 'retired';
		run: string;
		accuracy: number;
	}[];
	/** Null when no version is served */
	serving: { requests: Trend; latency: Trend } | null;
}

export class ApiError extends Error {
	override name = 'ApiError';
}

export const fullName = ({ catalog, schema, table }: TableName) => `${catalog}.${schema}.${table}`;
