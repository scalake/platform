import * as activity from './activity.ts';
import { ApiError, fullName, type Api, type Table, type Value } from './types.ts';

/** Stands in for a server until there is one. The tables are made up. */

function table(
	schema: string,
	name: string,
	comment: string,
	columns: Record<string, string>,
	rows: Value[][]
): Table {
	const list = Object.entries(columns).map(([name, type]) => ({ name, type }));
	return { catalog: 'sample', schema, table: name, comment, columns: list, sample: { columns: list, rows } };
}

const tables = [
	table(
		'sales',
		'customers',
		'One row for each customer.',
		{ customer_id: 'BIGINT', name: 'VARCHAR', country: 'VARCHAR', signed_up: 'DATE' },
		[
			[1, 'Alder Works', 'CH', '2025-02-11'],
			[2, 'Birch and Sons', 'FR', '2025-03-04'],
			[3, 'Cedar Supply', 'DE', '2025-06-19'],
			[4, 'Dogwood Labs', 'CH', '2025-09-30']
		]
	),
	table(
		'sales',
		'orders',
		'Orders from the shop, one row for each.',
		{
			order_id: 'BIGINT',
			customer_id: 'BIGINT',
			amount: 'DECIMAL(10,2)',
			ordered_at: 'TIMESTAMP',
			note: 'VARCHAR'
		},
		[
			[1001, 1, '120.50', '2026-01-03 09:12:00', null],
			[1002, 3, '89.00', '2026-01-03 14:40:00', 'Gift wrap'],
			[1003, 2, '1040.00', '2026-01-05 08:01:00', null],
			[1004, 1, '15.75', '2026-01-08 17:25:00', null],
			[1005, 4, '310.20', '2026-01-09 11:33:00', 'Leave at the door'],
			[1006, 3, '42.00', '2026-01-12 10:05:00', null]
		]
	),
	table(
		'sales',
		'products',
		'What the shop sells.',
		{ product_id: 'BIGINT', name: 'VARCHAR', price: 'DECIMAL(10,2)', stock: 'INTEGER' },
		[
			[1, 'Desk lamp', '89.00', 140],
			[2, 'Oak shelf', '210.00', 32],
			[3, 'Wool rug', '340.00', 18],
			[4, 'Wall clock', '42.00', 95],
			[5, 'Side table', '129.00', 27]
		]
	),
	table(
		'sales',
		'daily_revenue',
		'Orders and revenue on each day.',
		{ day: 'DATE', orders: 'BIGINT', revenue: 'DECIMAL(12,2)' },
		activity.dailyRevenue
	),
	table(
		'web',
		'daily_visits',
		'Page views on each day, by origin.',
		{ day: 'DATE', search: 'BIGINT', direct: 'BIGINT', newsletter: 'BIGINT' },
		activity.dailyVisits
	),
	table(
		'web',
		'page_views',
		'Visits to the website.',
		{ path: 'VARCHAR', viewed_at: 'TIMESTAMP', duration_ms: 'INTEGER', signed_in: 'BOOLEAN' },
		[
			['/', '2026-01-03 09:00:12', 5210, false],
			['/pricing', '2026-01-03 09:00:31', 18400, false],
			['/orders', '2026-01-03 09:02:05', 9120, true]
		]
	)
];

const SELECT_ALL = /^\s*select\s+\*\s+from\s+(\w+\.\w+\.\w+)(?:\s+limit\s+(\d+))?\s*;?\s*$/i;

export const sample: Api = {
	async catalogs() {
		const schemas = [...new Set(tables.map((t) => t.schema))];
		return [
			{
				name: 'sample',
				schemas: schemas.map((name) => ({
					name,
					tables: tables.filter((t) => t.schema === name).map((t) => t.table)
				}))
			}
		];
	},

	async table(name) {
		return tables.find((t) => fullName(t) === fullName(name)) ?? null;
	},

	// There is no engine here, so anything but a plain read is refused, not guessed.
	async run(sql) {
		const match = SELECT_ALL.exec(sql);
		if (!match) {
			throw new ApiError(
				'The sample data only answers SELECT * FROM catalog.schema.table, with an optional LIMIT. Other SQL needs a Scalake server, which is not built yet.'
			);
		}
		const [, name, limit] = match;
		const found = tables.find((t) => fullName(t) === name.toLowerCase());
		if (!found) throw new ApiError(`There is no table ${name}.`);
		const { columns, rows } = found.sample;
		return { columns, rows: limit === undefined ? rows : rows.slice(0, Number(limit)) };
	},

	async tables() {
		return tables.map(({ sample, columns, ...rest }) => ({
			...rest,
			rows: sample.rows.length,
			columns: columns.length,
			reads: activity.history.filter(({ sql }) => new RegExp(`\\b${fullName(rest)}\\b`).test(sql)).length
		}));
	},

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
