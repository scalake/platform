import type {
	Cluster, Dashboard, Experiment, Ingestion, Job, Model, Pipeline, QueryRecord, Run, SavedQuery,
	Series, State, Step, Workspace, WorkspaceItem
} from './types.ts';

/** What happens on a made-up platform. The same on every visit, up to one moment. */
const NOW = Date.UTC(2026, 0, 12, 10, 30);
const MINUTE = 60_000;
const HOUR = 60 * MINUTE;
const DAY = 24 * HOUR;

const time = (at: number) => new Date(at).toISOString().slice(0, 16).replace('T', ' ');
const day = (at: number) => time(at).slice(0, 10);
const days = (count: number) => Array.from({ length: count }, (_, i) => day(NOW - (count - 1 - i) * DAY));
const hours = Array.from({ length: 24 }, (_, i) => time(NOW - 30 * MINUTE - (23 - i) * HOUR));

/** Numbers from 0 to 1 that only depend on the seed (mulberry32). */
function dice(seed: number) {
	return () => {
		seed = (seed + 0x6d2b79f5) | 0;
		let t = Math.imul(seed ^ (seed >>> 15), 1 | seed);
		t = (t + Math.imul(t ^ (t >>> 7), 61 | t)) ^ t;
		return ((t ^ (t >>> 14)) >>> 0) / 4294967296;
	};
}

/** Busy in the working hours, quiet at night */
const busy = (at: string) => {
	const hour = Number(at.slice(11, 13));
	return 0.15 + 0.85 * Math.exp(-(((hour - 13) / 4.5) ** 2));
};

function perHour(seed: number, name: string, base: number, spread = 0.2, shape = busy): Series {
	const next = dice(seed);
	return { name, values: hours.map((at) => Math.round(base * shape(at) * (1 - spread + 2 * spread * next()))) };
}

const steady = () => 1;

function perDay(seed: number, name: string, dates: string[], base: number, weekend: number, growth = 0.3): Series {
	const next = dice(seed);
	return {
		name,
		values: dates.map((date, i) => {
			const isWeekend = [0, 6].includes(new Date(date).getUTCDay());
			const trend = 1 + (growth * i) / dates.length;
			return Math.round(base * trend * (isWeekend ? weekend : 1) * (0.85 + 0.3 * next()));
		})
	};
}

// Dashboards

const HALF_YEAR = days(180);
const daily = (seed: number, name: string, base: number, weekend: number, growth?: number) =>
	perDay(seed, name, HALF_YEAR, base, weekend, growth);

const orders = [daily(11, 'CH', 42, 0.6), daily(12, 'DE', 31, 0.7), daily(13, 'FR', 19, 0.8)];
const revenue = orders.map(({ name, values }, i) => {
	const next = dice(20 + i);
	return { name, values: values.map((n) => Math.round((n ?? 0) * (72 + 30 * next()))) };
});
const views = [
	daily(31, 'Search', 2100, 0.7, 0.5),
	daily(32, 'Direct', 1300, 0.6, 0.1),
	daily(33, 'Newsletter', 420, 0.3, 0.2)
];

export const dashboards: Dashboard[] = [
	{
		name: 'Shop',
		owner: 'Ana',
		comment: 'Orders and revenue by country.',
		days: HALF_YEAR,
		measures: [
			{ name: 'revenue', unit: 'CHF', total: 'sum', series: revenue },
			{ name: 'orders', unit: '', total: 'sum', series: orders },
			{ name: 'returns', unit: '', total: 'sum', series: [daily(14, 'Returns', 4, 0.7, 0)] },
			{
				name: 'products',
				unit: 'CHF',
				total: 'sum',
				series: ['Desk lamp', 'Oak shelf', 'Wool rug', 'Wall clock', 'Side table'].map((name, i) =>
					daily(40 + i, name, [1900, 1500, 1150, 640, 380][i], 0.7)
				)
			}
		],
		tiles: [
			{ title: 'Revenue', show: 'number', measure: 'revenue' },
			{ title: 'Orders', show: 'number', measure: 'orders' },
			{ title: 'Returns', show: 'number', measure: 'returns' },
			{ title: 'Revenue by country', show: 'columns', measure: 'revenue' },
			{ title: 'Orders by country', show: 'line', measure: 'orders' },
			{ title: 'Best sellers', show: 'bars', measure: 'products' },
			{ title: 'Returns on each day', show: 'columns', measure: 'returns' }
		]
	},
	{
		name: 'Website',
		owner: 'Mei',
		comment: 'Visits, where they come from, and how fast the pages are.',
		days: HALF_YEAR,
		measures: [
			{ name: 'views', unit: '', total: 'sum', series: views },
			{ name: 'signups', unit: '', total: 'sum', series: [daily(34, 'Sign-ups', 26, 0.4, 0.6)] },
			{ name: 'load', unit: 'ms', total: 'mean', series: [daily(35, 'Load time', 640, 1, -0.3)] },
			{
				name: 'pages',
				unit: '',
				total: 'sum',
				series: ['/', '/pricing', '/orders', '/docs', '/about'].map((name, i) =>
					daily(50 + i, name, [1500, 960, 720, 410, 120][i], 0.6)
				)
			}
		],
		tiles: [
			{ title: 'Page views', show: 'number', measure: 'views' },
			{ title: 'Sign-ups', show: 'number', measure: 'signups' },
			{ title: 'Mean load time', show: 'number', measure: 'load' },
			{ title: 'Page views by origin', show: 'line', measure: 'views' },
			{ title: 'Load time', show: 'line', measure: 'load' },
			{ title: 'Most visited pages', show: 'bars', measure: 'pages' },
			{ title: 'Sign-ups on each day', show: 'columns', measure: 'signups' }
		]
	}
];

const lastDays = (count: number, series: Series[]) =>
	HALF_YEAR.slice(-count).map((date, i) => ({
		date,
		values: series.map((s) => s.values[HALF_YEAR.length - count + i] ?? 0)
	}));

const total = (values: number[]) => values.reduce((a, b) => a + b, 0);

/** Rows of the tables `daily_revenue` and `daily_visits`: the dashboards read the same numbers. */
export const dailyRevenue = lastDays(90, orders).map(({ date, values }, i) => [
	date,
	total(values),
	`${total(lastDays(90, revenue)[i].values)}.00`
]);
export const dailyVisits = lastDays(90, views).map(({ date, values }) => [date, ...values]);

// Queries

const FORTNIGHT = days(14);

const query = (
	seed: number,
	folder: string,
	name: string,
	comment: string,
	owner: string,
	changedDaysAgo: number,
	runs: number,
	sql: string
): SavedQuery => ({
	folder,
	name,
	comment,
	owner,
	changed: time(NOW - changedDaysAgo * DAY - seed * 7 * MINUTE),
	sql,
	runs: { times: FORTNIGHT, series: [perDay(seed, 'Runs', FORTNIGHT, runs, 0.3)] }
});

export const queries: SavedQuery[] = [
	query(61, 'Sales', 'Latest orders', 'Every order, for a quick look.', 'Ana', 1, 24, 'SELECT * FROM sample.sales.orders'),
	query(62, 'Sales', 'Daily revenue', 'Orders and revenue on each day.', 'Ana', 3, 41, 'SELECT * FROM sample.sales.daily_revenue'),
	query(63, 'Sales', 'Revenue by country', 'Joins orders to customers.', 'Jonas', 6, 18,
		'SELECT c.country, sum(o.amount) AS revenue\nFROM sample.sales.orders o\nJOIN sample.sales.customers c ON c.customer_id = o.customer_id\nGROUP BY c.country'),
	query(64, 'Sales', 'Customers without an order', 'For the next newsletter.', 'Jonas', 12, 3,
		'SELECT c.name\nFROM sample.sales.customers c\nANTI JOIN sample.sales.orders o ON o.customer_id = c.customer_id'),
	query(65, 'Web', 'Daily visits', 'Page views by origin.', 'Mei', 2, 33, 'SELECT * FROM sample.web.daily_visits'),
	query(66, 'Web', 'Slow pages', 'Pages that people wait for.', 'Mei', 8, 9,
		'SELECT path, median(duration_ms) AS wait\nFROM sample.web.page_views\nGROUP BY path\nHAVING median(duration_ms) > 5000'),
	query(67, 'Finance', 'Stock value', 'What the products in stock are worth.', 'Omar', 20, 5,
		'SELECT sum(price * stock) AS value\nFROM sample.sales.products')
];

/** How many rows each of the queries above gives */
const ANSWERS = [6, 90, 3, 0, 90, 3, 1];

function makeHistory(): QueryRecord[] {
	const next = dice(7);
	const people = ['Ana', 'Jonas', 'Mei', 'Omar', 'Nightly orders'];
	const failures: [string, string][] = [
		['SELECT amuont FROM sample.sales.orders', 'There is no column amuont. Did you mean amount?'],
		['SELECT amount / 0 FROM sample.sales.orders', 'Division by zero.'],
		['SELECT * FROM sample.sales.daily_revenue r, sample.web.page_views v', 'The query needs more than its memory limit of 4 GB.']
	];
	const records: Omit<QueryRecord, 'id'>[] = [];
	for (const at of hours) {
		const count = Math.round(14 * busy(at) * (0.7 + 0.6 * next()));
		for (let i = 0; i < count; i++) {
			const failed = next() < 0.06;
			const pick = Math.floor(next() ** 1.4 * queries.length);
			const [sql, error] = failed ? failures[pick % failures.length] : [queries[pick].sql, null];
			const size = 10 ** (6 + 3.5 * next());
			const reading = size / 2e6;
			const stages = [
				{ name: 'Waiting', ms: next() < 0.3 ? 400 * next() : 2 },
				{ name: 'Planning', ms: 3 + 20 * next() },
				{ name: 'Reading', ms: reading * (0.6 + 0.8 * next()) },
				{ name: 'Computing', ms: reading * (0.2 + 1.2 * next()) },
				{ name: 'Sending', ms: 2 + 60 * next() }
			];
			const wrongText = failed && error?.startsWith('There is no');
			records.push({
				sql,
				error,
				user: people[Math.floor(next() * people.length)],
				started: time(Date.parse(`${at.replace(' ', 'T')}:00Z`) + Math.floor(next() * 30) * MINUTE),
				state: failed ? 'failed' : 'succeeded',
				rows: failed ? 0 : ANSWERS[pick],
				bytes: wrongText ? 0 : Math.round(size),
				stages: stages.map(({ name, ms }, s) => ({ name, ms: wrongText && s > 1 ? 0 : Math.round(ms) }))
			});
		}
	}
	return records
		.sort((a, b) => a.started.localeCompare(b.started))
		.map((record, i) => ({ id: 4100 + i, ...record }))
		.reverse();
}

export const history = makeHistory();

// Workspace

const items: WorkspaceItem[] = [
	...queries.map(({ folder, name, owner, changed }) => ({ folder, name, owner, changed, kind: 'query' as const })),
	...dashboards.map(({ name, owner }, i) => ({
		folder: ['Sales', 'Web'][i],
		name,
		owner,
		changed: time(NOW - (i + 1) * 31 * HOUR),
		kind: 'dashboard' as const
	})),
	...[
		['Research', 'Churn, first look', 'Omar', 26],
		['Research', 'Seasons in orders', 'Omar', 98],
		['Research', 'Which words sell', 'Mei', 170],
		['Sales', 'Clean up addresses', 'Jonas', 5]
	].map(([folder, name, owner, ago]) => ({
		folder: String(folder),
		name: String(name),
		owner: String(owner),
		changed: time(NOW - Number(ago) * HOUR),
		kind: 'notebook' as const
	}))
];

const MONTH = days(30);

export const workspace: Workspace = {
	items,
	changes: {
		times: MONTH,
		series: [
			perDay(71, 'Queries', MONTH, 9, 0.15),
			perDay(72, 'Dashboards', MONTH, 4, 0.1),
			perDay(73, 'Notebooks', MONTH, 6, 0.3)
		]
	}
};

// Jobs and pipelines

/** The last run is the newest. `failed` counts back from it. */
function runs(seed: number, count: number, every: number, newest: number, seconds: number, failed: number[], last?: State): Run[] {
	const next = dice(seed);
	return Array.from({ length: count }, (_, i) => {
		const back = count - 1 - i;
		const state = back === 0 && last ? last : failed.includes(back) ? 'failed' : 'succeeded';
		const share = state === 'succeeded' ? 1 : 0.4;
		return {
			started: time(newest - back * every),
			seconds: Math.round(seconds * share * (0.8 + 0.4 * next())),
			state
		};
	});
}

const step = (name: string, after: string[], detail: string, state: State = 'succeeded'): Step => ({ name, after, state, detail });
const today = (hour: number, minute = 0) => Date.UTC(2026, 0, 12, hour, minute);

export const jobs: Job[] = [
	{
		name: 'Nightly orders',
		owner: 'Ana',
		schedule: 'Every day at 02:00',
		next: time(today(26)),
		steps: [
			step('Copy orders', [], '1 min 12 s'),
			step('Copy customers', [], '24 s'),
			step('Check amounts', ['Copy orders'], '8 s'),
			step('Daily revenue', ['Check amounts', 'Copy customers'], '2 min 3 s'),
			step('Send summary', ['Daily revenue'], '2 s')
		],
		runs: runs(81, 30, DAY, today(2), 230, [9, 21]),
		error: null
	},
	{
		name: 'Website visits',
		owner: 'Mei',
		schedule: 'Every hour',
		next: time(today(11)),
		steps: [
			step('Read events', [], '41 s so far', 'running'),
			step('Remove robots', ['Read events'], 'Waits', 'waiting'),
			step('Daily visits', ['Remove robots'], 'Waits', 'waiting')
		],
		runs: runs(82, 30, HOUR, today(10, 29), 150, [14], 'running'),
		error: null
	},
	{
		name: 'Stock import',
		owner: 'Omar',
		schedule: 'Every 6 hours',
		next: time(today(12)),
		steps: [
			step('Fetch file', [], 'Failed after 31 s', 'failed'),
			step('Load products', ['Fetch file'], 'Did not start', 'waiting'),
			step('Stock value', ['Load products'], 'Did not start', 'waiting')
		],
		runs: runs(83, 30, 6 * HOUR, today(6), 80, [0, 1, 17]),
		error: 'Fetch file: the server of the supplier did not answer within 30 s.'
	},
	{
		name: 'Train churn model',
		owner: 'Omar',
		schedule: 'Every Monday at 04:00',
		next: time(today(4) + 7 * DAY),
		steps: [
			step('Prepare rows', [], '3 min 40 s'),
			step('Train', ['Prepare rows'], '21 min 5 s'),
			step('Compare', ['Train'], '50 s')
		],
		runs: runs(84, 12, 7 * DAY, today(4), 1540, [5]),
		error: null
	},
	{
		name: 'Archive logs',
		owner: 'Jonas',
		schedule: 'Paused',
		next: null,
		steps: [step('Compress', [], '4 min 2 s'), step('Move', ['Compress'], '1 min 9 s')],
		runs: runs(85, 14, DAY, today(3) - 20 * DAY, 310, []),
		error: null
	}
];

export const pipelines: Pipeline[] = [
	{
		name: 'Shop',
		owner: 'Ana',
		steps: [
			step('raw_orders', [], '48,210 rows'),
			step('raw_customers', [], '6,480 rows'),
			step('raw_products', [], '312 rows'),
			step('orders', ['raw_orders'], '48,198 rows'),
			step('customers', ['raw_customers'], '6,480 rows'),
			step('order_lines', ['orders', 'raw_products'], '121,904 rows'),
			step('daily_revenue', ['orders', 'customers'], '180 rows'),
			step('best_sellers', ['order_lines'], '50 rows')
		],
		runs: runs(91, 24, HOUR, today(10), 95, [13]),
		checks: [
			{ table: 'orders', rule: 'amount > 0', rows: 48_210, broken: 12 },
			{ table: 'orders', rule: 'customer_id IS NOT NULL', rows: 48_210, broken: 0 },
			{ table: 'customers', rule: 'length(country) = 2', rows: 6_480, broken: 0 },
			{ table: 'order_lines', rule: 'quantity BETWEEN 1 AND 100', rows: 121_904, broken: 3 }
		]
	},
	{
		name: 'Website',
		owner: 'Mei',
		steps: [
			step('raw_events', [], '1.2M rows'),
			step('robots', [], '940 rows'),
			step('page_views', ['raw_events', 'robots'], 'Running', 'running'),
			step('sessions', ['page_views'], 'Waits', 'waiting'),
			step('daily_visits', ['page_views'], 'Waits', 'waiting')
		],
		runs: runs(92, 24, HOUR, today(10, 28), 160, [6, 7], 'running'),
		checks: [
			{ table: 'page_views', rule: 'duration_ms >= 0', rows: 1_204_350, broken: 41 },
			{ table: 'page_views', rule: "path LIKE '/%'", rows: 1_204_350, broken: 0 },
			{ table: 'sessions', rule: 'pages > 0', rows: 188_020, broken: 0 }
		]
	}
];

// Compute

export const cluster: Cluster = {
	machines: [
		{ name: 'node-1', cores: 16, memory: 64e9, memoryUsed: 41e9, disk: 960e9, diskUsed: 402e9, running: ['Website visits', 'A query of Jonas'] },
		{ name: 'node-2', cores: 16, memory: 64e9, memoryUsed: 58.5e9, disk: 960e9, diskUsed: 388e9, running: ['Website pipeline'] },
		{ name: 'node-3', cores: 8, memory: 32e9, memoryUsed: 9.4e9, disk: 480e9, diskUsed: 431e9, running: ['Model churn'] }
	],
	cpu: {
		times: hours,
		series: [perHour(101, 'node-1', 74), perHour(102, 'node-2', 82, 0.15), perHour(103, 'node-3', 34, 0.3, steady)]
	},
	load: { times: hours, series: [perHour(104, 'Running', 11), perHour(105, 'Waiting', 4, 0.6)] }
};

// Ingestion

const added = [
	perHour(111, 'Shop database', 5200),
	perHour(112, 'Website events', 61_000),
	perHour(113, 'Partner files', 9_000, 0.5, steady),
	perHour(114, 'Billing', 2_400)
];
// The billing database cannot be reached since 07:00
const LOST = 3;
added[3].values.fill(0, -LOST);

const inDay = (series: Series) => total(series.values.map((v) => v ?? 0));

export const ingestion: Ingestion = {
	sources: [
		{ name: 'Shop database', kind: 'Postgres', target: 'sample.sales.orders', state: 'running', lag: 4, rows: inDay(added[0]), error: null },
		{ name: 'Website events', kind: 'Kafka', target: 'sample.web.page_views', state: 'running', lag: 2, rows: inDay(added[1]), error: null },
		{ name: 'Partner files', kind: 'Files', target: 'sample.sales.products', state: 'running', lag: 540, rows: inDay(added[2]), error: null },
		{ name: 'Billing', kind: 'MySQL', target: 'sample.sales.customers', state: 'failed', lag: 12_600, rows: inDay(added[3]), error: 'The database refused the password. No rows since 07:00.' }
	],
	rows: { times: hours, series: added },
	lag: {
		times: hours,
		series: [
			perHour(115, 'Shop database', 6, 0.4),
			perHour(116, 'Website events', 3, 0.3),
			perHour(117, 'Partner files', 560, 0.3, steady),
			{ name: 'Billing', values: hours.map((_, i) => (i < 24 - LOST ? 8 : (i - 24 + LOST) * 3600 + 5400)) }
		]
	}
};

// Experiments and models

function training(seed: number, name: string, daysAgo: number, rate: number, depth: number, end: number, speed: number, accuracy: number) {
	const next = dice(seed);
	return {
		name,
		started: time(NOW - daysAgo * DAY - seed * MINUTE),
		seconds: Math.round(300 + depth * 160 + 60 * next()),
		params: { 'learning rate': rate, depth, 'batch size': 256 },
		accuracy,
		loss: Array.from({ length: 30 }, (_, i) =>
			Number((end + (0.69 - end) * Math.exp(-i * speed) + 0.012 * (next() - 0.5)).toFixed(4))
		)
	};
}

export const experiments: Experiment[] = [
	{
		name: 'Churn',
		comment: 'Which customers will not order again.',
		runs: [
			training(121, 'brave-otter', 9, 0.001, 4, 0.41, 0.07, 81.4),
			training(122, 'calm-heron', 8, 0.003, 4, 0.36, 0.13, 84.9),
			training(123, 'eager-finch', 6, 0.003, 6, 0.31, 0.15, 87.2),
			training(124, 'quiet-lynx', 5, 0.01, 6, 0.38, 0.4, 83.1),
			training(125, 'swift-hare', 1, 0.003, 8, 0.29, 0.16, 88.6)
		]
	},
	{
		name: 'Demand',
		comment: 'Whether a product sells out within a week.',
		runs: [
			training(131, 'amber-crane', 14, 0.001, 3, 0.47, 0.08, 76.8),
			training(132, 'plain-stork', 11, 0.002, 5, 0.42, 0.12, 79.5),
			training(133, 'round-badger', 4, 0.004, 5, 0.4, 0.2, 80.9)
		]
	}
];

const fromRun = (version: number, stage: 'serving' | 'testing' | 'retired', experiment: number, run: number) => {
	const { name, accuracy, started } = experiments[experiment].runs[run];
	return { version, stage, run: name, accuracy, created: started };
};

const served = (seed: number, requests: number, middle: number): Model['serving'] => ({
	requests: { times: hours, series: [perHour(seed, 'Requests', requests)] },
	latency: {
		times: hours,
		series: [perHour(seed + 1, 'Median', middle, 0.1, steady), perHour(seed + 2, 'Slowest 5%', middle * 3.4, 0.25, steady)]
	}
});

export const models: Model[] = [
	{
		name: 'churn',
		comment: 'Which customers will not order again.',
		owner: 'Omar',
		versions: [
			fromRun(4, 'testing', 0, 4),
			fromRun(3, 'serving', 0, 2),
			fromRun(2, 'retired', 0, 1),
			fromRun(1, 'retired', 0, 0)
		],
		serving: served(141, 5400, 12)
	},
	{
		name: 'demand',
		comment: 'Whether a product sells out within a week.',
		owner: 'Mei',
		versions: [fromRun(2, 'serving', 1, 2), fromRun(1, 'retired', 1, 1)],
		serving: served(145, 1300, 21)
	},
	{
		name: 'demand-small',
		comment: 'A smaller one, for the tills.',
		owner: 'Mei',
		versions: [fromRun(1, 'testing', 1, 0)],
		serving: null
	}
];

