import * as activity from './activity.ts';
import { ApiError, type Api, type Catalog, type Result, type Table, type TableName, type TableSummary, type Value } from './types.ts';

const base = import.meta.env.PUBLIC_SCALAKE_URL || 'http://127.0.0.1:8080';

let token: Promise<string> | null = null;

async function sessionToken(): Promise<string> {
	token ??= fetch(`${base}/v1/local-session`).then(async (response) => {
		if (!response.ok) throw new ApiError(await errorText(response));
		const body = (await response.json()) as { token: string };
		return body.token;
	});
	return token;
}

async function headers(): Promise<HeadersInit> {
	return { authorization: `Bearer ${await sessionToken()}` };
}

async function get<T>(path: string): Promise<T> {
	const response = await fetch(`${base}${path}`, { headers: await headers() });
	if (!response.ok) throw new ApiError(await errorText(response));
	return response.json() as Promise<T>;
}

async function errorText(response: Response): Promise<string> {
	try {
		const body = (await response.json()) as { error?: string };
		return body.error ?? response.statusText;
	} catch {
		return response.statusText;
	}
}

function tableName(name: TableName): string {
	return name.table;
}

export const live: Api = {
	catalogs: () => get<Catalog[]>('/v1/catalogs'),

	async table(name) {
		const response = await fetch(`${base}/v1/tables/${encodeURIComponent(tableName(name))}`, { headers: await headers() });
		if (response.status === 404) return null;
		if (!response.ok) throw new ApiError(await errorText(response));
		const table = (await response.json()) as Table;
		const sample = await live.run(`SELECT * FROM ${tableName(name)} LIMIT 20`);
		return { ...table, sample };
	},

	async run(sql) {
		const response = await fetch(`${base}/v1/sql`, { method: 'POST', headers: await headers(), body: sql });
		if (!response.ok) throw new ApiError(await errorText(response));
		const result = (await response.json()) as Result;
		return {
			columns: result.columns,
			rows: result.rows.map((row) => row.map(asValue))
		};
	},

	tables: () => get<TableSummary[]>('/v1/tables'),

	workspace: async () => activity.workspace,
	jobs: async () => activity.jobs,
	cluster: async () => activity.cluster,
	queries: async () => activity.queries,
	dashboards: async () => activity.dashboards,
	history: async () => activity.history,
	ingestion: async () => activity.ingestion,
	pipelines: async () => activity.pipelines,
	experiments: async () => activity.experiments,
	models: async () => activity.models
};

function asValue(value: Value): Value {
	return value;
}
