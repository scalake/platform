<script lang="ts">
	import { asset, resolve } from '$app/paths';
	import { page } from '$app/state';
	import DotField from '#lib/DotField.svelte';
	import HeroFlow from '#lib/HeroFlow.svelte';
	import PlusMarker from '#lib/PlusMarker.svelte';

	const repo = 'https://github.com/scalake/platform';
	const waitlist = 'https://id.scalake.com/signup';
	const quickstart = resolve('/quickstart');

	const title = 'Scalake: Iceberg tables and SQL, in one binary you run yourself';
	const description =
		'Query Parquet, CSV, JSON and Markdown, keep named Iceberg tables in storage you own, and answer SQL on localhost. Apache 2.0. Pipelines, dashboards and a cluster come next.';
	const canonical = $derived(
		page.url.pathname.startsWith('/platform')
			? 'https://scalake.github.io/platform/'
			: 'https://scalake.com/'
	);

	/* Hero flow ticker */
	const heroSteps = [
		{
			label: '01 · Ask files in place',
			text: 'Query Parquet, CSV, JSON, and Markdown folders on local disk or S3 without importing first.'
		},
		{
			label: '02 · Name Iceberg tables',
			text: 'Write transactional Apache Iceberg tables under warehouse/ that DuckDB and PyIceberg read directly.'
		},
		{
			label: '03 · Serve SQL on localhost',
			text: 'Start scalake serve on 127.0.0.1:8080 for scripts, the catalog, and the Svelte 5 SQL editor.'
		}
	];

	let activeStep = $state(0);
	let heroPaused = $state(false);

	$effect(() => {
		if (heroPaused) return;
		if (window.matchMedia('(prefers-reduced-motion: reduce)').matches) return;
		const timer = window.setInterval(() => {
			activeStep = (activeStep + 1) % heroSteps.length;
		}, 4200);
		return () => window.clearInterval(timer);
	});

	/* Clipboard helper */
	let copiedId = $state<string | null>(null);
	let copyTimer: number | undefined;

	async function copyText(id: string, text: string) {
		try {
			await navigator.clipboard.writeText(text);
			copiedId = id;
			if (copyTimer) window.clearTimeout(copyTimer);
			copyTimer = window.setTimeout(() => {
				copiedId = null;
			}, 1800);
		} catch {
			copiedId = null;
		}
	}

	/* Verification marquee items */
	const proofSuites = [
		{ metric: '22 / 22', label: 'TPC-H reference queries' },
		{ metric: '43 / 43', label: 'ClickBench rows vs DuckDB' },
		{ metric: '4,160', label: 'Recorded DuckDB type casts' },
		{ metric: '14 / 14', label: 'DuckDB Iceberg interop' },
		{ metric: '13 / 13', label: 'PyIceberg interop' },
		{ metric: '230+', label: 'SQL functions & RE2 regex' },
		{ metric: '83 zones', label: 'IANA tzdata timestamps' },
		{ metric: 'Apache-2.0', label: 'Open-source license' }
	];

	/* Feature Split 1: Direct file query interactive examples */
	const fileExamples = [
		{
			id: 'md',
			badge: 'Markdown',
			path: "'notes/*.md'",
			sql: `SELECT owner, count(*) AS open\nFROM 'notes/*.md'\nWHERE status = 'open'\nGROUP BY owner\nORDER BY owner;`,
			columns: ['owner', 'open'],
			rows: [
				['Eva', '1'],
				['Lin', '1']
			],
			footer: '2 rows · YAML front matter projected as typed columns'
		},
		{
			id: 'parquet',
			badge: 'Parquet',
			path: "'events/year=2024/month=*/*.parquet'",
			sql: `SELECT month, count(*) AS events\nFROM 'events/year=2024/month=*/*.parquet'\nWHERE month >= 5\nGROUP BY month\nORDER BY month;`,
			columns: ['month', 'events'],
			rows: [
				['5', '148,920'],
				['6', '162,405']
			],
			footer: '2 rows · Partition folders month=1..4 pruned before scan'
		},
		{
			id: 's3',
			badge: 'S3 + CSV',
			path: "'s3://lake/orders/*.csv'",
			sql: `SELECT region, round(sum(total), 2) AS revenue\nFROM 's3://lake/orders/*.csv'\nGROUP BY region\nORDER BY revenue DESC;`,
			columns: ['region', 'revenue'],
			rows: [
				['eu-west', '84,120.50'],
				['us-east', '79,440.00']
			],
			footer: '2 rows · Cached in memory and optionally on disk via --cache-dir'
		}
	];
	let selectedFileIdx = $state(0);
	const currentFileExample = $derived(fileExamples[selectedFileIdx]);

	/* Feature Split 2: Iceberg snapshot explorer */
	const snapshots = [
		{
			version: 'v3',
			op: 'MERGE INTO notes',
			summary: '1 updated · 1 inserted · 2 Parquet files active',
			sql: 'SELECT owner, status FROM notes VERSION AS OF 3 ORDER BY owner;',
			rows: [
				['Eva', 'done'],
				['Jun', 'open'],
				['Lin', 'open']
			]
		},
		{
			version: 'v2',
			op: 'UPDATE notes SET status = ...',
			summary: 'Position delete + data manifest written atomically',
			sql: 'SELECT owner, status FROM notes VERSION AS OF 2 ORDER BY owner;',
			rows: [
				['Eva', 'done'],
				['Lin', 'open']
			]
		},
		{
			version: 'v1',
			op: 'CREATE TABLE notes AS SELECT ...',
			summary: 'Initial snapshot under warehouse/notes/metadata/',
			sql: 'SELECT owner, status FROM notes VERSION AS OF 1 ORDER BY owner;',
			rows: [
				['Eva', 'open'],
				['Lin', 'open']
			]
		}
	];
	let selectedSnapIdx = $state(0);
	const currentSnapshot = $derived(snapshots[selectedSnapIdx]);

	/* Feature Split 3: Console preview tabs using real screenshots */
	const consoleScreens = [
		{
			id: 'sql',
			label: 'SQL editor',
			state: 'Live',
			live: true,
			src: asset('console/sql-light.webp'),
			alt: 'The Scalake SQL editor querying a named Iceberg table against scalake serve on localhost',
			caption: 'Catalog and SQL editor call scalake serve live on 127.0.0.1:8080.'
		},
		{
			id: 'dashboards',
			label: 'Dashboards',
			state: 'Sample data',
			live: false,
			src: asset('console/dashboards-light.webp'),
			alt: 'Console dashboard screen displaying revenue, orders, and country charts from seeded sample data',
			caption: 'Dashboard layout in Svelte 5 — currently wired to deterministic sample data.'
		},
		{
			id: 'pipelines',
			label: 'Pipelines',
			state: 'Sample data',
			live: false,
			src: asset('console/pipelines-light.webp'),
			alt: 'Console pipelines DAG view showing table dependencies and run durations from sample data',
			caption: 'Pipeline graph UI in Svelte 5 — execution engine comes in an upcoming wave.'
		}
	];
	let selectedScreenIdx = $state(0);
	const currentScreen = $derived(consoleScreens[selectedScreenIdx]);

	/* Developers section: structured syntax-highlighted tabs */
	type TokenKind = 'plain' | 'kw' | 'str' | 'num' | 'fn' | 'attr' | 'cm';
	interface Token {
		k: TokenKind;
		t: string;
	}

	const devTabs: Array<{
		id: string;
		label: string;
		cmdLabel: string;
		cmd: string;
		raw: string;
		lines: Token[][];
	}> = [
		{
			id: 'sql',
			label: 'SQL',
			cmdLabel: 'shell',
			cmd: 'apps/scalake/zig-out/bin/scalake sql',
			raw: `-- Query Markdown front matter and join with Parquet
WITH open_notes AS (
  SELECT owner, path, status
  FROM 'notes/*.md'
  WHERE status = 'open'
)
SELECT
  n.owner,
  count(*) AS open_items,
  row_number() OVER (ORDER BY count(*) DESC) AS rnk
FROM open_notes AS n
GROUP BY n.owner
ORDER BY rnk;`,
			lines: [
				[{ k: 'cm', t: '-- Query Markdown front matter with CTEs and window frames' }],
				[
					{ k: 'kw', t: 'WITH' },
					{ k: 'plain', t: ' open_notes ' },
					{ k: 'kw', t: 'AS' },
					{ k: 'plain', t: ' (' }
				],
				[
					{ k: 'plain', t: '  ' },
					{ k: 'kw', t: 'SELECT' },
					{ k: 'plain', t: ' owner, path, status' }
				],
				[
					{ k: 'plain', t: '  ' },
					{ k: 'kw', t: 'FROM' },
					{ k: 'plain', t: ' ' },
					{ k: 'str', t: "'notes/*.md'" }
				],
				[
					{ k: 'plain', t: '  ' },
					{ k: 'kw', t: 'WHERE' },
					{ k: 'plain', t: ' status = ' },
					{ k: 'str', t: "'open'" }
				],
				[{ k: 'plain', t: ')' }],
				[{ k: 'kw', t: 'SELECT' }],
				[{ k: 'plain', t: '  n.owner,' }],
				[
					{ k: 'plain', t: '  ' },
					{ k: 'fn', t: 'count' },
					{ k: 'plain', t: '(*) ' },
					{ k: 'kw', t: 'AS' },
					{ k: 'plain', t: ' open_items,' }
				],
				[
					{ k: 'plain', t: '  ' },
					{ k: 'fn', t: 'row_number' },
					{ k: 'plain', t: '() ' },
					{ k: 'kw', t: 'OVER' },
					{ k: 'plain', t: ' (' },
					{ k: 'kw', t: 'ORDER BY' },
					{ k: 'plain', t: ' ' },
					{ k: 'fn', t: 'count' },
					{ k: 'plain', t: '(*) ' },
					{ k: 'kw', t: 'DESC' },
					{ k: 'plain', t: ') ' },
					{ k: 'kw', t: 'AS' },
					{ k: 'plain', t: ' rnk' }
				],
				[
					{ k: 'kw', t: 'FROM' },
					{ k: 'plain', t: ' open_notes ' },
					{ k: 'kw', t: 'AS' },
					{ k: 'plain', t: ' n' }
				],
				[
					{ k: 'kw', t: 'GROUP BY' },
					{ k: 'plain', t: ' n.owner' }
				],
				[
					{ k: 'kw', t: 'ORDER BY' },
					{ k: 'plain', t: ' rnk;' }
				]
			]
		},
		{
			id: 'cli',
			label: 'CLI',
			cmdLabel: 'build',
			cmd: 'moon run scalake:build',
			raw: `# Build from source (requires moon, Bun, Zig 0.16.0)
git clone https://github.com/scalake/platform.git
cd platform && bun install
moon run scalake:build

# Query files directly or write out Parquet
apps/scalake/zig-out/bin/scalake sql --format table \\
  "SELECT owner, count(*) FROM 'notes/*.md' GROUP BY owner"

apps/scalake/zig-out/bin/scalake sql -o open.parquet \\
  --memory-limit 512MB \\
  "SELECT * FROM 'notes/*.md' WHERE status = 'open'"`,
			lines: [
				[{ k: 'cm', t: '# Build from source (requires moon, Bun, Zig 0.16.0)' }],
				[
					{ k: 'fn', t: 'git' },
					{ k: 'plain', t: ' clone ' },
					{ k: 'str', t: 'https://github.com/scalake/platform.git' }
				],
				[
					{ k: 'fn', t: 'cd' },
					{ k: 'plain', t: ' platform && ' },
					{ k: 'fn', t: 'bun' },
					{ k: 'plain', t: ' install' }
				],
				[
					{ k: 'fn', t: 'moon' },
					{ k: 'plain', t: ' run scalake:build' }
				],
				[{ k: 'plain', t: '' }],
				[{ k: 'cm', t: '# Query files directly or write out Parquet' }],
				[
					{ k: 'fn', t: 'apps/scalake/zig-out/bin/scalake' },
					{ k: 'plain', t: ' sql ' },
					{ k: 'attr', t: '--format' },
					{ k: 'plain', t: ' table \\' }
				],
				[
					{ k: 'plain', t: '  ' },
					{ k: 'str', t: '"SELECT owner, count(*) FROM \'notes/*.md\' GROUP BY owner"' }
				],
				[{ k: 'plain', t: '' }],
				[
					{ k: 'fn', t: 'apps/scalake/zig-out/bin/scalake' },
					{ k: 'plain', t: ' sql ' },
					{ k: 'attr', t: '-o' },
					{ k: 'plain', t: ' open.parquet \\' }
				],
				[
					{ k: 'plain', t: '  ' },
					{ k: 'attr', t: '--memory-limit' },
					{ k: 'plain', t: ' ' },
					{ k: 'num', t: '512MB' },
					{ k: 'plain', t: ' \\' }
				],
				[
					{ k: 'plain', t: '  ' },
					{ k: 'str', t: '"SELECT * FROM \'notes/*.md\' WHERE status = \'open\'"' }
				]
			]
		},
		{
			id: 'iceberg',
			label: 'Iceberg',
			cmdLabel: 'warehouse',
			cmd: 'apps/scalake/zig-out/bin/scalake sql "SHOW TABLES"',
			raw: `-- Create a transactional Apache Iceberg table under warehouse/
CREATE TABLE notes AS
SELECT path, status, owner, body FROM 'notes/*.md';

-- Mutate rows and compact small Parquet files
UPDATE notes SET status = 'done' WHERE owner = 'Eva';
OPTIMIZE notes;

-- Read an earlier snapshot (also readable directly by DuckDB)
SELECT owner, status
FROM notes VERSION AS OF 1
ORDER BY owner;`,
			lines: [
				[{ k: 'cm', t: '-- Create a transactional Apache Iceberg table under warehouse/' }],
				[
					{ k: 'kw', t: 'CREATE TABLE' },
					{ k: 'plain', t: ' notes ' },
					{ k: 'kw', t: 'AS' }
				],
				[
					{ k: 'kw', t: 'SELECT' },
					{ k: 'plain', t: ' path, status, owner, body ' },
					{ k: 'kw', t: 'FROM' },
					{ k: 'plain', t: ' ' },
					{ k: 'str', t: "'notes/*.md'" },
					{ k: 'plain', t: ';' }
				],
				[{ k: 'plain', t: '' }],
				[{ k: 'cm', t: '-- Mutate rows and compact small Parquet files' }],
				[
					{ k: 'kw', t: 'UPDATE' },
					{ k: 'plain', t: ' notes ' },
					{ k: 'kw', t: 'SET' },
					{ k: 'plain', t: ' status = ' },
					{ k: 'str', t: "'done'" },
					{ k: 'plain', t: ' ' },
					{ k: 'kw', t: 'WHERE' },
					{ k: 'plain', t: ' owner = ' },
					{ k: 'str', t: "'Eva'" },
					{ k: 'plain', t: ';' }
				],
				[
					{ k: 'kw', t: 'OPTIMIZE' },
					{ k: 'plain', t: ' notes;' }
				],
				[{ k: 'plain', t: '' }],
				[{ k: 'cm', t: '-- Read an earlier snapshot (also readable directly by DuckDB)' }],
				[
					{ k: 'kw', t: 'SELECT' },
					{ k: 'plain', t: ' owner, status' }
				],
				[
					{ k: 'kw', t: 'FROM' },
					{ k: 'plain', t: ' notes ' },
					{ k: 'kw', t: 'VERSION AS OF' },
					{ k: 'plain', t: ' ' },
					{ k: 'num', t: '1' }
				],
				[
					{ k: 'kw', t: 'ORDER BY' },
					{ k: 'plain', t: ' owner;' }
				]
			]
		},
		{
			id: 'http',
			label: 'HTTP API',
			cmdLabel: 'serve',
			cmd: 'apps/scalake/zig-out/bin/scalake serve',
			raw: `// Call scalake serve on 127.0.0.1:8080 (anonymous requests denied)
const base = 'http://127.0.0.1:8080';
const session = await fetch(\`\${base}/v1/local-session\`);
const { token } = await session.json();

const res = await fetch(\`\${base}/v1/sql\`, {
  method: 'POST',
  headers: { authorization: \`Bearer \${token}\` },
  body: "SELECT owner, count(*) AS open FROM notes WHERE status = 'open' GROUP BY owner"
});
const { columns, rows } = await res.json();`,
			lines: [
				[{ k: 'cm', t: '// Call scalake serve on 127.0.0.1:8080 (anonymous requests denied)' }],
				[
					{ k: 'kw', t: 'const' },
					{ k: 'plain', t: ' base = ' },
					{ k: 'str', t: "'http://127.0.0.1:8080'" },
					{ k: 'plain', t: ';' }
				],
				[
					{ k: 'kw', t: 'const' },
					{ k: 'plain', t: ' session = ' },
					{ k: 'kw', t: 'await' },
					{ k: 'plain', t: ' ' },
					{ k: 'fn', t: 'fetch' },
					{ k: 'plain', t: '(' },
					{ k: 'str', t: '`${base}/v1/local-session`' },
					{ k: 'plain', t: ');' }
				],
				[
					{ k: 'kw', t: 'const' },
					{ k: 'plain', t: ' { token } = ' },
					{ k: 'kw', t: 'await' },
					{ k: 'plain', t: ' session.' },
					{ k: 'fn', t: 'json' },
					{ k: 'plain', t: '();' }
				],
				[{ k: 'plain', t: '' }],
				[
					{ k: 'kw', t: 'const' },
					{ k: 'plain', t: ' res = ' },
					{ k: 'kw', t: 'await' },
					{ k: 'plain', t: ' ' },
					{ k: 'fn', t: 'fetch' },
					{ k: 'plain', t: '(' },
					{ k: 'str', t: '`${base}/v1/sql`' },
					{ k: 'plain', t: ', {' }
				],
				[
					{ k: 'plain', t: '  ' },
					{ k: 'attr', t: 'method' },
					{ k: 'plain', t: ': ' },
					{ k: 'str', t: "'POST'" },
					{ k: 'plain', t: ',' }
				],
				[
					{ k: 'plain', t: '  ' },
					{ k: 'attr', t: 'headers' },
					{ k: 'plain', t: ': { ' },
					{ k: 'attr', t: 'authorization' },
					{ k: 'plain', t: ': ' },
					{ k: 'str', t: '`Bearer ${token}`' },
					{ k: 'plain', t: ' },' }
				],
				[
					{ k: 'plain', t: '  ' },
					{ k: 'attr', t: 'body' },
					{ k: 'plain', t: ': ' },
					{ k: 'str', t: '"SELECT owner, count(*) AS open FROM notes GROUP BY owner"' }
				],
				[{ k: 'plain', t: '});' }],
				[
					{ k: 'kw', t: 'const' },
					{ k: 'plain', t: ' { columns, rows } = ' },
					{ k: 'kw', t: 'await' },
					{ k: 'plain', t: ' res.' },
					{ k: 'fn', t: 'json' },
					{ k: 'plain', t: '();' }
				]
			]
		}
	];
	let selectedDevTab = $state(0);
	const currentDevTab = $derived(devTabs[selectedDevTab]);

	/* Platform & Roadmap carousel cards */
	const platformCards = [
		{
			status: 'Works from source',
			live: true,
			replaces: 'Databricks SQL · Photon',
			title: 'SQL Engine & File Reader',
			copy: 'Query Parquet, CSV, JSON, and Markdown on disk or S3. 230+ SQL functions, joins, window frames, WITH RECURSIVE, and disk spill under --memory-limit.',
			detail: '22/22 TPC-H · 43/43 ClickBench'
		},
		{
			status: 'Works from source',
			live: true,
			replaces: 'Delta Lake · Auto Loader',
			title: 'Apache Iceberg Warehouse',
			copy: 'Transactional CREATE, INSERT, UPDATE, DELETE, MERGE, OPTIMIZE, ALTER TABLE, and VERSION AS OF time travel in folders you own. Delta Lake comes later.',
			detail: 'Readable by DuckDB & PyIceberg'
		},
		{
			status: 'Works from source',
			live: true,
			replaces: 'SQL Editor · Catalog Explorer',
			title: 'Local HTTP Server & Console',
			copy: 'scalake serve answers authenticated SQL and table metadata on 127.0.0.1:8080 for scripts and the Svelte 5 web console.',
			detail: 'POST /v1/sql · GET /v1/tables'
		},
		{
			status: 'Planned',
			live: false,
			replaces: 'Unity Catalog',
			title: 'Shared Server & Governance',
			copy: 'Authdog identity when bound off localhost or shared with a second user, followed by fine-grained table and catalog grants across every protocol.',
			detail: 'Wave: Shared server & grants'
		},
		{
			status: 'Planned',
			live: false,
			replaces: 'Lakeflow Jobs · AI/BI',
			title: 'Pipelines & Live Dashboards',
			copy: 'Tables and scheduled jobs defined in SQL or Python with lineage graphs, live console dashboards, and standard BI tool drivers.',
			detail: 'Wave: Pipelines & dashboards'
		},
		{
			status: 'Planned',
			live: false,
			replaces: 'PySpark · Compute · Mosaic AI',
			title: 'Python SDK, Cluster & Search',
			copy: 'A Python SDK and Spark Connect client running in your own process, the same Zig binary forming a multi-node cluster, plus vector and text search.',
			detail: 'Wave: Python SDK & cluster'
		}
	];

	let carouselEl: HTMLDivElement | undefined = $state();

	function scrollCarousel(direction: -1 | 1) {
		if (!carouselEl) return;
		carouselEl.scrollBy({ left: direction * 374, behavior: 'smooth' });
	}

	const rulerTicks = Array.from({ length: 185 }, (_, tick) => {
		const major = tick % 10 === 0;
		return {
			tick,
			x: tick * 6,
			major,
			medium: !major && tick % 5 === 0
		};
	});

	/* Vertical capability wheel items */
	const wheelCapabilities = [
		{ tag: 'SQL', text: 'FROM-first syntax, DESCRIBE, SUMMARIZE & SHOW TABLES' },
		{ tag: 'Files', text: 'Parquet, CSV, JSON & Markdown front-matter columns' },
		{ tag: 'Pruning', text: 'Hive folder partition pruning (year=2024/month=5)' },
		{ tag: 'Storage', text: 'Local disk & S3 with memory + --cache-dir caching' },
		{ tag: 'Joins', text: 'INNER, LEFT, RIGHT, FULL, CROSS, SEMI & ANTI joins' },
		{ tag: 'Grouping', text: 'GROUPING SETS, ROLLUP, CUBE & DISTINCT FILTER' },
		{ tag: 'Windows', text: 'Window functions across ROWS, RANGE & GROUPS frames' },
		{ tag: 'CTEs', text: 'Subqueries & WITH RECURSIVE common table expressions' },
		{ tag: 'Memory', text: 'Bounded memory with --memory-limit external disk spill' },
		{ tag: 'Iceberg', text: 'CREATE, INSERT, UPDATE, DELETE, MERGE & OPTIMIZE' },
		{ tag: 'Evolution', text: 'ALTER TABLE schema changes & VERSION AS OF snapshots' },
		{ tag: 'Interop', text: 'Apache Arrow memory layout & RE2 regular expressions' }
	];

	/* FAQ Accordion */
	const faqs = [
		{
			q: 'What works today versus what is still planned?',
			a: 'Today, from source, one binary queries Parquet, CSV, JSON, and Markdown files on local disk or S3, manages transactional Apache Iceberg tables under warehouse/, and serves authenticated SQL on localhost for scripts and the Svelte 5 catalog and SQL editor. Shared multi-user servers with Authdog, pipelines, live dashboards, the Python SDK, governance grants, and multi-node clustering are planned next.'
		},
		{
			q: 'Is there a prebuilt binary release I can download?',
			a: 'Not yet. Until the first packaged release ships, you clone the repository and build with moon, Bun, and Zig 0.16.0 (pinned in .prototools). Once built, apps/scalake/zig-out/bin/scalake is a single standalone executable.'
		},
		{
			q: 'Can DuckDB, PyIceberg, or other engines read the tables Scalake writes?',
			a: 'Yes. Named tables are standard Apache Iceberg in a warehouse folder you own, backed by Parquet data files and Avro/JSON metadata. Every commit runs interoperability suites verifying that DuckDB and PyIceberg read Scalake tables directly—leaving Scalake never requires an export.'
		},
		{
			q: 'Why write the platform in Zig and Svelte instead of Java or Python?',
			a: 'Zig compiles engine, storage, catalog, CLI, and server into one binary with explicit memory control and no JVM or garbage-collector pauses. Svelte 5 keeps every browser interface fast and compact. Python will be supported through a client SDK running in your own process alongside your own packages—the platform never embeds Python.'
		},
		{
			q: 'How does Scalake check that SQL answers are right?',
			a: 'Correctness comes before speed. Every operator is tested against an independent oracle: all 22 TPC-H queries match reference answers, all 43 ClickBench queries match DuckDB, and 4,160 type casts are verified against recorded DuckDB outputs. Unsupported SQL features are refused with an explicit error rather than approximated silently.'
		},
		{
			q: 'How does authentication work when running scalake serve?',
			a: 'Access is denied by default. On 127.0.0.1:8080, anonymous requests are rejected; local clients such as the console fetch a bearer token from /v1/local-session first. Binding scalake serve off localhost requires Authdog.'
		}
	];

	let openFaqIdx = $state<number | null>(0);

	function toggleFaq(idx: number) {
		openFaqIdx = openFaqIdx === idx ? null : idx;
	}
</script>

<svelte:head>
	<title>{title}</title>
	<meta name="description" content={description} />
	<link rel="canonical" href={canonical} />
	<meta property="og:title" content={title} />
	<meta property="og:description" content={description} />
	<meta property="og:type" content="website" />
	<meta property="og:url" content={canonical} />
</svelte:head>

<main id="main">
	<!-- 1. HERO SECTION -->
	<section class="hero-section">
		<div class="frame-gutter">
			<div class="frame-box hero-box">
				<div class="hero-canvas-layer" aria-hidden="true">
					<DotField variant="hero" />
				</div>

				<div class="hero-content">
					<div class="eyebrow-row">
						<span class="eyebrow-pill">
							<span class="eyebrow-dot" aria-hidden="true"></span>
							<span>Apache-2.0 · Zig 0.16 &amp; Svelte 5</span>
						</span>
						<span class="eyebrow-note">Open-source alternative to Databricks</span>
					</div>

					<h1 class="heading-h1 hero-title">The lakehouse you run yourself</h1>

					<p class="hero-subtitle">
						Today Scalake is one binary that queries Parquet, CSV, JSON, and Markdown with SQL,
						keeps named Apache Iceberg tables in a warehouse you own, and serves SQL on localhost.
						Pipelines, dashboards, and a cluster come next.
					</p>

					<div class="hero-cta-row">
						<div class="hero-buttons">
							<a class="btn btn-primary btn-lg" href={quickstart}>
								<span>Try quickstart</span>
								<span aria-hidden="true">→</span>
							</a>
							<a class="btn btn-secondary btn-lg" href={repo}>Follow on GitHub</a>
						</div>

						<div class="hero-cmd-wrap">
							<div class="cmd-bar">
								<span class="cmd-badge">source</span>
								<code class="cmd-code">moon run scalake:build</code>
								<button
									type="button"
									class={['cmd-copy', { copied: copiedId === 'hero-cmd' }]}
									aria-label="Copy build command"
									onclick={() => copyText('hero-cmd', 'moon run scalake:build')}
								>
									{#if copiedId === 'hero-cmd'}
										<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
											<path d="M3.5 8.5L6.5 11.5L12.5 4.5" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" />
										</svg>
									{:else}
										<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
											<rect x="5.5" y="5.5" width="8" height="8" rx="1.5" stroke="currentColor" stroke-width="1.3" />
											<path d="M10.5 5.5V3.5C10.5 2.95 10.05 2.5 9.5 2.5H3.5C2.95 2.5 2.5 2.95 2.5 3.5V9.5C2.5 10.05 2.95 10.5 3.5 10.5H5.5" stroke="currentColor" stroke-width="1.3" />
										</svg>
									{/if}
								</button>
							</div>
						</div>
					</div>
				</div>

				<!-- Architectural Flow Diagram + Step Ticker -->
				<div
					class="hero-diagram-card"
					role="group"
					aria-label="Scalake architecture flow"
					onmouseenter={() => (heroPaused = true)}
					onmouseleave={() => (heroPaused = false)}
				>
					<HeroFlow {activeStep} />

					<div class="hero-ticker">
						<div class="ticker-copy">
							<span class="ticker-step-tag">{heroSteps[activeStep].label}</span>
							<p>{heroSteps[activeStep].text}</p>
						</div>
						<div class="ticker-dots" role="tablist" aria-label="Architecture steps">
							{#each heroSteps as step, idx (step.label)}
								<button
									type="button"
									role="tab"
									aria-selected={activeStep === idx}
									aria-label={step.label}
									class={['ticker-dot', { active: activeStep === idx }]}
									onclick={() => {
										activeStep = idx;
										heroPaused = true;
									}}
								></button>
							{/each}
						</div>
					</div>
				</div>
			</div>
		</div>
	</section>

	<!-- 2. PROOF / VERIFICATION MARQUEE STRIP -->
	<section class="section-rule" aria-label="Verified test suites">
		<div class="frame-gutter">
			<div class="frame-box proof-box">
				<PlusMarker position="top-left" />
				<PlusMarker position="top-right" />

				<p class="proof-headline">
					Checked against reference engines and published answer sets on every commit
				</p>

				<div class="proof-marquee">
					<div class="proof-marquee-track">
						{#each [0, 1] as pass (pass)}
							<ul class="proof-list" aria-hidden={pass === 1 ? 'true' : undefined}>
								{#each proofSuites as item (`${pass}-${item.label}`)}
									<li class="proof-pill">
										<span class="proof-metric">{item.metric}</span>
										<span class="proof-label">{item.label}</span>
									</li>
								{/each}
							</ul>
						{/each}
					</div>
				</div>
			</div>
		</div>
	</section>

	<!-- 3A. FEATURE SPLIT 1: QUERY FILES DIRECTLY -->
	<section id="today" class="section-rule">
		<div class="frame-gutter">
			<div class="frame-box split-box">
				<PlusMarker position="top-left" />
				<PlusMarker position="top-right" />

				<div class="split-grid">
					<div class="split-copy">
						<span class="section-eyebrow">01 · SQL over files</span>
						<h2 class="heading-h2">Query files directly where they already sit</h2>
						<p class="split-lead">
							Point SQL straight at Parquet, CSV, JSON, or a folder of Markdown notes on local disk
							or S3. There is no background daemon to start and no import step before your first
							answer.
						</p>
						<ul class="check-list">
							<li>
								<span class="check-icon" aria-hidden="true">✓</span>
								<span>YAML front matter in Markdown folders becomes typed columns alongside <code>path</code> and <code>body</code>.</span>
							</li>
							<li>
								<span class="check-icon" aria-hidden="true">✓</span>
								<span>Hive-style directories such as <code>year=2024/month=5</code> prune untouched files automatically.</span>
							</li>
							<li>
								<span class="check-icon" aria-hidden="true">✓</span>
								<span>S3 reads stay cached in memory and with <code>--cache-dir</code> on disk, re-fetching only when objects change.</span>
							</li>
						</ul>
					</div>

					<div class="surface-card">
						<div class="card-toolbar">
							<span class="card-toolbar-title">scalake sql --format table</span>
							<div class="pill-tabs" role="tablist" aria-label="File format examples">
								{#each fileExamples as ex, idx (ex.id)}
									<button
										type="button"
										role="tab"
										aria-selected={selectedFileIdx === idx}
										class={['pill-tab', { active: selectedFileIdx === idx }]}
										onclick={() => (selectedFileIdx = idx)}
									>
										{ex.badge}
									</button>
								{/each}
							</div>
						</div>

						<pre class="mini-sql"><code>{currentFileExample.sql}</code></pre>

						<div class="result-grid-wrap">
							<table class="result-table">
								<thead>
									<tr>
										{#each currentFileExample.columns as col (col)}
											<th scope="col">{col}</th>
										{/each}
									</tr>
								</thead>
								<tbody>
									{#each currentFileExample.rows as row, rIdx (rIdx)}
										<tr>
											{#each row as cell, cIdx (cIdx)}
												<td>{cell}</td>
											{/each}
										</tr>
									{/each}
								</tbody>
							</table>
						</div>

						<div class="card-footnote">
							<span class="live-dot" aria-hidden="true"></span>
							<span>{currentFileExample.footer}</span>
						</div>
					</div>
				</div>
			</div>
		</div>
	</section>

	<!-- 3B. FEATURE SPLIT 2: APACHE ICEBERG TABLES -->
	<section id="iceberg" class="section-rule">
		<div class="frame-gutter">
			<div class="frame-box split-box">
				<PlusMarker position="top-left" />
				<PlusMarker position="top-right" />

				<div class="split-grid reverse-desktop">
					<div class="surface-card">
						<div class="card-toolbar">
							<span class="card-toolbar-title">warehouse/notes/</span>
							<div class="pill-tabs" role="tablist" aria-label="Iceberg table snapshots">
								{#each snapshots as snap, idx (snap.version)}
									<button
										type="button"
										role="tab"
										aria-selected={selectedSnapIdx === idx}
										class={['pill-tab', { active: selectedSnapIdx === idx }]}
										onclick={() => (selectedSnapIdx = idx)}
									>
										{snap.version}
									</button>
								{/each}
							</div>
						</div>

						<div class="snapshot-banner">
							<div class="snapshot-op">
								<span class="snap-badge">{currentSnapshot.version}</span>
								<code>{currentSnapshot.op}</code>
							</div>
							<p class="snapshot-summary">{currentSnapshot.summary}</p>
						</div>

						<pre class="mini-sql"><code>{currentSnapshot.sql}</code></pre>

						<div class="result-grid-wrap">
							<table class="result-table">
								<thead>
									<tr>
										<th scope="col">owner</th>
										<th scope="col">status</th>
									</tr>
								</thead>
								<tbody>
									{#each currentSnapshot.rows as row (row[0])}
										<tr>
											<td>{row[0]}</td>
											<td><span class={['state-chip', { done: row[1] === 'done' }]}>{row[1]}</span></td>
										</tr>
									{/each}
								</tbody>
							</table>
						</div>

						<div class="card-footnote">
							<span class="interop-badge">Interop verified</span>
							<span>14/14 DuckDB · 13/13 PyIceberg read the same folder</span>
						</div>
					</div>

					<div class="split-copy">
						<span class="section-eyebrow">02 · Open table format</span>
						<h2 class="heading-h2">Keep named Apache Iceberg tables in storage you own</h2>
						<p class="split-lead">
							Name a query once and Scalake writes standard Apache Iceberg under
							<code>warehouse/</code>. Your tables outlive the process, and other engines can read
							them without Scalake running.
						</p>
						<ul class="check-list">
							<li>
								<span class="check-icon" aria-hidden="true">✓</span>
								<span>Full row-level DML: <code>CREATE TABLE</code>, <code>INSERT</code>, <code>UPDATE</code>, <code>DELETE</code>, and <code>MERGE</code>.</span>
							</li>
							<li>
								<span class="check-icon" aria-hidden="true">✓</span>
								<span><code>VERSION AS OF</code> queries earlier snapshots; <code>OPTIMIZE</code> compacts small files safely.</span>
							</li>
							<li>
								<span class="check-icon" aria-hidden="true">✓</span>
								<span><code>ALTER TABLE</code> adds, renames, and drops columns while keeping historical versions readable.</span>
							</li>
						</ul>
					</div>
				</div>
			</div>
		</div>
	</section>

	<!-- 3C. FEATURE SPLIT 3: LOCALHOST SERVER & SVELTE 5 CONSOLE -->
	<section id="console" class="section-rule">
		<div class="frame-gutter">
			<div class="frame-box split-box">
				<PlusMarker position="top-left" />
				<PlusMarker position="top-right" />

				<div class="split-grid">
					<div class="split-copy">
						<span class="section-eyebrow">03 · Local HTTP &amp; Svelte 5 console</span>
						<h2 class="heading-h2">Serve SQL on localhost for your scripts and console</h2>
						<p class="split-lead">
							<code>scalake serve</code> runs the exact same engine over HTTP on
							<code>127.0.0.1:8080</code>. Start <code>moon run console:dev</code> to browse your
							Iceberg catalog and run queries in the browser.
						</p>
						<ul class="check-list">
							<li>
								<span class="check-icon" aria-hidden="true">✓</span>
								<span>Anonymous callers are denied; local tools exchange a session token on <code>/v1/local-session</code>.</span>
							</li>
							<li>
								<span class="check-icon" aria-hidden="true">✓</span>
								<span>The console catalog and SQL editor query your live warehouse; binding off localhost requires Authdog.</span>
							</li>
							<li>
								<span class="check-icon" aria-hidden="true">✓</span>
								<span>Dashboards and pipeline screens are built in Svelte 5 and currently show deterministic sample data.</span>
							</li>
						</ul>
					</div>

					<div class="surface-card console-card">
						<div class="card-toolbar">
							<div class="window-dots" aria-hidden="true">
								<span></span><span></span><span></span>
							</div>
							<div class="pill-tabs" role="tablist" aria-label="Console screens">
								{#each consoleScreens as scr, idx (scr.id)}
									<button
										type="button"
										role="tab"
										aria-selected={selectedScreenIdx === idx}
										class={['pill-tab', { active: selectedScreenIdx === idx }]}
										onclick={() => (selectedScreenIdx = idx)}
									>
										{scr.label}
									</button>
								{/each}
							</div>
						</div>

						<figure class="console-figure">
							<img
								src={currentScreen.src}
								alt={currentScreen.alt}
								loading="lazy"
								class="console-img"
							/>
							<figcaption class="console-caption">
								<span class={['console-state-pill', { live: currentScreen.live }]}>
									{currentScreen.state}
								</span>
								<span>{currentScreen.caption}</span>
							</figcaption>
						</figure>
					</div>
				</div>
			</div>
		</div>
	</section>

	<!-- 4. DEVELOPERS SECTION -->
	<section id="developers" class="section-rule">
		<div class="frame-gutter">
			<div class="frame-box dev-box">
				<PlusMarker position="top-left" />
				<PlusMarker position="top-right" />

				<div class="dev-grid">
					<div class="dev-copy">
						<span class="section-eyebrow">Developers</span>
						<h2 class="heading-h2">One Zig binary from shell to HTTP</h2>
						<p class="split-lead">
							Use the interactive shell with history and completion, pipe Parquet or CSV in scripts,
							or post SQL to <code>127.0.0.1:8080</code>. When the Python SDK lands, your Python
							functions will stay in your own process—Scalake never embeds a Python runtime.
						</p>

						<div class="dev-actions">
							<a class="btn btn-primary" href={quickstart}>
								<span>Walk through quickstart</span>
								<span aria-hidden="true">→</span>
							</a>
							<a class="btn btn-secondary" href="{repo}/blob/main/README.md#build-from-source">
								Build notes
							</a>
						</div>

						<!-- Frosted floating verification card -->
						<div class="verification-card frost-sm">
							<p class="verification-title">Engine guarantees</p>
							<ul>
								<li>
									<span class="v-check" aria-hidden="true">✓</span>
									<span><strong>Correct before fast:</strong> every operator checked against an independent oracle.</span>
								</li>
								<li>
									<span class="v-check" aria-hidden="true">✓</span>
									<span><strong>Explicit refusals:</strong> unsupported SQL is named clearly, never approximated silently.</span>
								</li>
								<li>
									<span class="v-check" aria-hidden="true">✓</span>
									<span><strong>No JVM or external catalog DB:</strong> one compiled binary starts on a laptop.</span>
								</li>
							</ul>
						</div>
					</div>

					<div class="code-window">
						<div class="code-window-header">
							<div class="pill-tabs" role="tablist" aria-label="Developer code examples">
								{#each devTabs as tab, idx (tab.id)}
									<button
										type="button"
										role="tab"
										aria-selected={selectedDevTab === idx}
										class={['pill-tab', { active: selectedDevTab === idx }]}
										onclick={() => (selectedDevTab = idx)}
									>
										{tab.label}
									</button>
								{/each}
							</div>

							<button
								type="button"
								class={['copy-snippet-btn', { copied: copiedId === 'dev-code' }]}
								onclick={() => copyText('dev-code', currentDevTab.raw)}
							>
								{copiedId === 'dev-code' ? 'Copied' : 'Copy snippet'}
							</button>
						</div>

						<div class="code-cmd-strip">
							<div class="cmd-bar flat">
								<span class="cmd-badge">{currentDevTab.cmdLabel}</span>
								<code class="cmd-code">{currentDevTab.cmd}</code>
								<button
									type="button"
									class={['cmd-copy', { copied: copiedId === 'dev-cmd' }]}
									aria-label="Copy command"
									onclick={() => copyText('dev-cmd', currentDevTab.cmd)}
								>
									{#if copiedId === 'dev-cmd'}
										<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
											<path d="M3.5 8.5L6.5 11.5L12.5 4.5" stroke="currentColor" stroke-width="1.6" stroke-linecap="round" stroke-linejoin="round" />
										</svg>
									{:else}
										<svg width="14" height="14" viewBox="0 0 16 16" fill="none" aria-hidden="true">
											<rect x="5.5" y="5.5" width="8" height="8" rx="1.5" stroke="currentColor" stroke-width="1.3" />
											<path d="M10.5 5.5V3.5C10.5 2.95 10.05 2.5 9.5 2.5H3.5C2.95 2.5 2.5 2.95 2.5 3.5V9.5C2.5 10.05 2.95 10.5 3.5 10.5H5.5" stroke="currentColor" stroke-width="1.3" />
										</svg>
									{/if}
								</button>
							</div>
						</div>

						<div class="code-body" role="region" aria-label="{currentDevTab.label} code sample">
							<ol class="code-lines">
								{#each currentDevTab.lines as line, lineIdx (lineIdx)}
									<li>
										<span class="line-no" aria-hidden="true">{lineIdx + 1}</span>
										<code class="line-content">
											{#if line.length === 0}
												&#8203;
											{:else}
												{#each line as tok, tIdx (tIdx)}
													<span
														class={{
															'tok-kw': tok.k === 'kw',
															'tok-str': tok.k === 'str',
															'tok-num': tok.k === 'num',
															'tok-fn': tok.k === 'fn',
															'tok-attr': tok.k === 'attr',
															'tok-cm': tok.k === 'cm'
														}}>{tok.t}</span
													>
												{/each}
											{/if}
										</code>
									</li>
								{/each}
							</ol>
						</div>
					</div>
				</div>
			</div>
		</div>
	</section>

	<!-- 5. ARCHITECTURAL RULER + PLATFORM & ROADMAP CAROUSEL -->
	<section id="platform" class="section-rule">
		<div class="frame-gutter">
			<div class="frame-box flush ruler-frame">
				<PlusMarker position="top-left" />
				<PlusMarker position="top-right" />

				<svg
					viewBox="0 0 1104 44"
					fill="none"
					aria-hidden="true"
					class="ruler-svg"
					preserveAspectRatio="none"
				>
					{#each rulerTicks as item (item.tick)}
						<line
							x1={item.x}
							y1="0"
							x2={item.x}
							y2={item.major ? 22 : item.medium ? 14 : 9}
							stroke={item.major ? '#d0d5dd' : '#e4e7ec'}
							stroke-width="1"
						/>
						{#if item.major && item.tick > 0 && item.tick < 180}
							<text x={item.x + 4} y="34" class="ruler-label">W{String(item.tick / 10).padStart(2, '0')}</text>
						{/if}
					{/each}
				</svg>
			</div>
		</div>

		<div class="frame-gutter">
			<div class="frame-box platform-box">
				<div class="platform-header">
					<div>
						<span class="section-eyebrow">What you use Databricks for</span>
						<h2 class="heading-h2">Works on one machine today. Grows into a cluster next.</h2>
						<p class="platform-sub">
							Each step is useful on its own before the next one exists. The first three ship from
							source today; the next three are being built in the open.
						</p>
					</div>

					<div class="carousel-controls">
						<button
							type="button"
							class="carousel-btn"
							aria-label="Scroll platform cards left"
							onclick={() => scrollCarousel(-1)}
						>
							<svg width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden="true">
								<path d="M10 3.5L5.5 8L10 12.5" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" />
							</svg>
						</button>
						<button
							type="button"
							class="carousel-btn"
							aria-label="Scroll platform cards right"
							onclick={() => scrollCarousel(1)}
						>
							<svg width="16" height="16" viewBox="0 0 16 16" fill="none" aria-hidden="true">
								<path d="M6 3.5L10.5 8L6 12.5" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" stroke-linejoin="round" />
							</svg>
						</button>
					</div>
				</div>

				<div bind:this={carouselEl} class="platform-carousel no-scrollbar">
					{#each platformCards as card (card.title)}
						<article class="platform-card">
							<div class="p-card-top">
								<span class={['p-status-pill', { live: card.live }]}>
									<span class="p-status-dot" aria-hidden="true"></span>
									<span>{card.status}</span>
								</span>
								<span class="p-replaces">On Databricks: {card.replaces}</span>
							</div>

							<h3 class="heading-h5 p-card-title">{card.title}</h3>
							<p class="p-card-copy">{card.copy}</p>

							<div class="p-card-footer">
								<code>{card.detail}</code>
							</div>
						</article>
					{/each}
				</div>
			</div>
		</div>
	</section>

	<!-- 6. OPEN SOURCE & VERTICAL CAPABILITIES WHEEL + HOSTED BANNER -->
	<section id="open-source" class="section-rule">
		<div class="frame-gutter">
			<div class="frame-box oss-box">
				<PlusMarker position="top-left" />
				<PlusMarker position="top-right" />

				<div class="oss-grid">
					<div class="license-card">
						<span class="section-eyebrow">Easy to start, easy to leave</span>
						<div class="license-title-row">
							<h2 class="heading-h2">Apache 2.0</h2>
							<span class="license-tag">Self-hosted</span>
						</div>
						<p class="license-lead">
							Use it, modify it, and ship products on top of it. The entire engine, Iceberg table
							layer, HTTP server, and Svelte 5 console live in one public repository.
						</p>

						<ul class="check-list">
							<li>
								<span class="check-icon" aria-hidden="true">✓</span>
								<span>Files remain in open Parquet, CSV, JSON, Markdown, and Apache Iceberg.</span>
							</li>
							<li>
								<span class="check-icon" aria-hidden="true">✓</span>
								<span>DuckDB and PyIceberg read your warehouse whether Scalake is running or not.</span>
							</li>
							<li>
								<span class="check-icon" aria-hidden="true">✓</span>
								<span>Pinned toolchain in <code>.prototools</code>: moon, Bun, and Zig 0.16.0.</span>
							</li>
							<li>
								<span class="check-icon" aria-hidden="true">✓</span>
								<span>Zero telemetry, zero proprietary table lock-in, zero required cloud services.</span>
							</li>
						</ul>

						<div class="license-actions">
							<a class="btn btn-primary btn-lg" href={quickstart}>
								<span>Try the quickstart</span>
								<span aria-hidden="true">→</span>
							</a>
							<a class="btn btn-secondary btn-lg" href={repo}>Open repository</a>
						</div>
					</div>

					<div class="wheel-card">
						<div class="wheel-header">
							<span class="wheel-title">Included in the single binary today</span>
							<span class="wheel-count">230+ SQL fns</span>
						</div>

						<div class="feature-wheel">
							<div class="feature-wheel-track">
								{#each [0, 1] as pass (pass)}
									<ul class="wheel-list" aria-hidden={pass === 1 ? 'true' : undefined}>
										{#each wheelCapabilities as cap (`${pass}-${cap.tag}`)}
											<li class="wheel-row">
												<span class="wheel-tag">{cap.tag}</span>
												<span class="wheel-text">{cap.text}</span>
											</li>
										{/each}
									</ul>
								{/each}
							</div>
						</div>
					</div>
				</div>

				<!-- Hosted / Waitlist split banner -->
				<div class="hosted-banner">
					<div class="hosted-canvas" aria-hidden="true">
						<DotField variant="band" />
					</div>
					<div class="hosted-copy">
						<h3 class="heading-h5">Want Scalake hosted for you, or migrating off Databricks?</h3>
						<p>
							Tell us what keeps you on your current platform, or join the waitlist for managed
							Scalake when shared clusters arrive.
						</p>
					</div>
					<div class="hosted-actions">
						<a class="btn btn-primary" href={waitlist}>Join the waitlist</a>
						<a class="btn btn-secondary" href="mailto:hello@scalake.com">hello@scalake.com</a>
					</div>
				</div>
			</div>
		</div>
	</section>

	<!-- 7. FAQ ACCORDION -->
	<section id="faq" class="section-rule">
		<div class="frame-gutter">
			<div class="frame-box faq-box">
				<div class="faq-markers-top">
					<PlusMarker position="top-left" />
					<PlusMarker position="top-right" />
				</div>

				<div class="faq-grid">
					<div class="faq-intro">
						<span class="section-eyebrow">FAQ</span>
						<h2 class="heading-h2">Straight answers about where Scalake stands</h2>
						<p class="split-lead">
							Every claim on this page is backed by a test in the repository. Have a workload we
							should test next? Write to
							<a class="inline-link" href="mailto:hello@scalake.com">hello@scalake.com</a>.
						</p>
					</div>

					<div class="faq-list">
						{#each faqs as item, idx (item.q)}
							<div class="faq-item">
								<h3>
									<button
										type="button"
										class="faq-trigger"
										aria-expanded={openFaqIdx === idx}
										aria-controls="faq-panel-{idx}"
										id="faq-btn-{idx}"
										onclick={() => toggleFaq(idx)}
									>
										<span>{item.q}</span>
										<span class={['faq-plus', { rotated: openFaqIdx === idx }]} aria-hidden="true">
											<svg width="15" height="15" viewBox="0 0 15 15" fill="none">
												<path d="M7.5 2.5V12.5M2.5 7.5H12.5" stroke="currentColor" stroke-width="1.4" stroke-linecap="round" />
											</svg>
										</span>
									</button>
								</h3>
								{#if openFaqIdx === idx}
									<div
										id="faq-panel-{idx}"
										role="region"
										aria-labelledby="faq-btn-{idx}"
										class="faq-answer"
									>
										<p>{item.a}</p>
									</div>
								{/if}
							</div>
						{/each}
					</div>
				</div>
			</div>
		</div>
	</section>
</main>

<style>
	/* Shared section typography */
	.section-eyebrow {
		display: inline-block;
		font-family: var(--font-mono);
		font-size: 0.75rem;
		font-weight: 500;
		letter-spacing: 0.01em;
		color: var(--color-blue);
		margin-bottom: 0.75rem;
	}

	/* 1. Hero */
	.hero-box {
		position: relative;
		overflow: visible;
		padding-top: 3.25rem;
		padding-bottom: 3.5rem;
	}

	@media (min-width: 1024px) {
		.hero-box {
			padding-top: 4.5rem;
			padding-bottom: 4.25rem;
		}
	}

	.hero-canvas-layer {
		position: absolute;
		inset: 0;
		overflow: hidden;
		pointer-events: none;
		opacity: 0.85;
		-webkit-mask-image: linear-gradient(to bottom, transparent 8%, #000 58%);
		mask-image: linear-gradient(to bottom, transparent 8%, #000 58%);
	}

	.hero-content {
		position: relative;
		z-index: 1;
		max-width: 46rem;
	}

	.eyebrow-row {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		gap: 0.625rem;
		margin-bottom: 1.25rem;
	}

	.eyebrow-pill {
		display: inline-flex;
		align-items: center;
		gap: 0.45rem;
		height: 1.75rem;
		padding-inline: 0.75rem;
		border-radius: var(--radius-pill);
		background: var(--color-pure);
		box-shadow: var(--shadow-ring);
		font-family: var(--font-mono);
		font-size: 0.75rem;
		color: var(--color-ink);
	}

	.eyebrow-dot {
		width: 6px;
		height: 6px;
		border-radius: 50%;
		background: var(--color-blue);
	}

	.eyebrow-note {
		font-size: 0.8125rem;
		color: var(--muted-foreground);
	}

	.hero-title {
		margin-bottom: 1.25rem;
	}

	.hero-subtitle {
		font-size: var(--text-body-lg);
		line-height: 1.55;
		color: var(--muted-foreground);
		max-width: 60ch;
	}

	.hero-cta-row {
		margin-top: 2rem;
		display: flex;
		flex-direction: column;
		gap: 0.875rem;
	}

	@media (min-width: 768px) {
		.hero-cta-row {
			flex-direction: row;
			flex-wrap: wrap;
			align-items: center;
		}
	}

	.hero-buttons {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		gap: 0.625rem;
	}

	.hero-cmd-wrap {
		width: 100%;
		max-width: 20rem;
	}

	.hero-cmd-wrap .cmd-bar {
		height: 2.75rem;
		border-radius: var(--radius-field);
		padding-inline: 0.45rem;
	}

	.hero-diagram-card {
		position: relative;
		z-index: 1;
		margin-top: 2.75rem;
		border-radius: var(--radius-card);
		background: rgba(255, 255, 255, 0.92);
		box-shadow: var(--shadow-panel);
		padding: 1.25rem 1.25rem 1rem;
		backdrop-filter: blur(6px);
	}

	.hero-ticker {
		margin-top: 0.875rem;
		padding-top: 0.875rem;
		border-top: 1px solid var(--line);
		display: flex;
		flex-direction: column;
		gap: 0.75rem;
	}

	@media (min-width: 768px) {
		.hero-ticker {
			flex-direction: row;
			align-items: center;
			justify-content: space-between;
		}
	}

	.ticker-copy {
		display: flex;
		flex-wrap: wrap;
		align-items: baseline;
		gap: 0.5rem 0.75rem;
	}

	.ticker-step-tag {
		font-family: var(--font-mono);
		font-size: 0.75rem;
		font-weight: 500;
		color: var(--color-blue);
	}

	.ticker-copy p {
		font-size: var(--text-body);
		color: var(--muted-foreground);
	}

	.ticker-dots {
		display: inline-flex;
		align-items: center;
		gap: 0.4rem;
		flex-shrink: 0;
	}

	.ticker-dot {
		width: 8px;
		height: 8px;
		border-radius: var(--radius-pill);
		background: var(--line-strong);
		transition:
			width 220ms var(--ease-flow),
			background-color 220ms var(--ease-out);
	}

	.ticker-dot.active {
		width: 24px;
		background: var(--color-blue);
	}

	/* 2. Proof Strip */
	.proof-box {
		padding-block: 2rem;
	}

	.proof-headline {
		text-align: center;
		font-size: 0.8125rem;
		color: var(--muted-foreground);
		margin-bottom: 1.25rem;
	}

	.proof-list {
		display: flex;
		align-items: center;
		gap: 0.75rem;
		padding-right: 0.75rem;
	}

	.proof-pill {
		display: inline-flex;
		align-items: center;
		gap: 0.5rem;
		padding: 0.45rem 0.875rem;
		border-radius: var(--radius-pill);
		border: 1px solid var(--line);
		background: var(--color-pure);
		white-space: nowrap;
	}

	.proof-metric {
		font-family: var(--font-mono);
		font-size: 0.78rem;
		font-weight: 600;
		color: var(--color-blue);
	}

	.proof-label {
		font-size: 0.8125rem;
		color: var(--color-ink);
	}

	/* 3. Alternating Feature Splits */
	.split-box {
		padding-block: 3.75rem;
	}

	@media (min-width: 1024px) {
		.split-box {
			padding-block: 5rem;
		}
	}

	.split-grid {
		display: grid;
		gap: 2.25rem;
		align-items: center;
	}

	@media (min-width: 960px) {
		.split-grid {
			grid-template-columns: minmax(0, 1fr) minmax(0, 1.08fr);
			gap: 3.5rem;
		}

		.split-grid.reverse-desktop {
			grid-template-columns: minmax(0, 1.08fr) minmax(0, 1fr);
		}
	}

	@media (max-width: 959px) {
		.split-grid.reverse-desktop .split-copy {
			order: -1;
		}
	}

	.split-lead {
		margin-top: 1rem;
		font-size: 0.9375rem;
		line-height: 1.6;
		color: var(--muted-foreground);
	}

	.split-lead code,
	.check-list code {
		font-size: 0.82rem;
		padding: 0.1rem 0.35rem;
		border-radius: 4px;
		background: var(--color-offwhite);
		border: 1px solid var(--line);
		color: var(--color-ink);
	}

	.check-list {
		margin-top: 1.5rem;
		display: flex;
		flex-direction: column;
		gap: 0.75rem;
	}

	.check-list li {
		display: flex;
		align-items: flex-start;
		gap: 0.65rem;
		font-size: var(--text-body);
		line-height: 1.5;
		color: var(--color-ink);
	}

	.check-icon {
		display: inline-grid;
		width: 1.15rem;
		height: 1.15rem;
		margin-top: 0.1rem;
		flex-shrink: 0;
		place-items: center;
		border-radius: 50%;
		background: rgba(38, 109, 240, 0.1);
		color: var(--color-blue);
		font-size: 0.7rem;
		font-weight: 700;
	}

	/* Cards inside splits */
	.surface-card {
		border-radius: var(--radius-card);
		background: var(--color-pure);
		box-shadow: var(--shadow-panel);
		overflow: hidden;
	}

	.card-toolbar {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		justify-content: space-between;
		gap: 0.5rem;
		padding: 0.75rem 1rem;
		border-bottom: 1px solid var(--line);
		background: var(--color-offwhite);
	}

	.card-toolbar-title {
		font-family: var(--font-mono);
		font-size: 0.75rem;
		color: var(--muted-foreground);
	}

	.pill-tabs {
		display: inline-flex;
		flex-wrap: wrap;
		gap: 0.25rem;
		padding: 0.2rem;
		border-radius: var(--radius-control);
		background: var(--color-grey);
	}

	.pill-tab {
		padding: 0.28rem 0.65rem;
		border-radius: 6px;
		font-size: 0.75rem;
		font-weight: 500;
		color: var(--color-nav-label);
		transition:
			background-color 150ms var(--ease-out),
			color 150ms var(--ease-out),
			box-shadow 150ms var(--ease-out);
	}

	.pill-tab.active {
		background: var(--color-pure);
		color: var(--color-ink);
		box-shadow: var(--shadow-btn);
	}

	.mini-sql {
		padding: 1rem 1.125rem;
		font-size: 0.8rem;
		line-height: 1.55;
		color: var(--color-ink);
		background: var(--color-pure);
		border-bottom: 1px solid var(--line);
		overflow-x: auto;
	}

	.result-grid-wrap {
		padding: 0.875rem 1.125rem;
		background: var(--color-pure);
	}

	.result-table {
		width: 100%;
		border-collapse: collapse;
		font-family: var(--font-mono);
		font-size: 0.78rem;
	}

	.result-table th {
		text-align: left;
		padding: 0.4rem 0.6rem;
		font-weight: 600;
		color: var(--muted-foreground);
		border-bottom: 1px solid var(--line);
		background: var(--color-offwhite);
	}

	.result-table td {
		padding: 0.45rem 0.6rem;
		color: var(--color-ink);
		border-bottom: 1px solid var(--line);
	}

	.result-table tbody tr:last-child td {
		border-bottom: 0;
	}

	.card-footnote {
		display: flex;
		align-items: center;
		gap: 0.5rem;
		padding: 0.65rem 1.125rem;
		border-top: 1px solid var(--line);
		background: var(--color-offwhite);
		font-size: 0.75rem;
		color: var(--muted-foreground);
	}

	.live-dot {
		width: 6px;
		height: 6px;
		border-radius: 50%;
		background: var(--color-green);
		flex-shrink: 0;
	}

	.snapshot-banner {
		padding: 0.85rem 1.125rem;
		border-bottom: 1px solid var(--line);
		background: #fafcff;
	}

	.snapshot-op {
		display: flex;
		align-items: center;
		gap: 0.5rem;
		font-size: 0.8rem;
	}

	.snap-badge {
		display: inline-flex;
		align-items: center;
		padding: 0.1rem 0.45rem;
		border-radius: var(--radius-pill);
		background: var(--color-blue);
		color: var(--color-pure);
		font-family: var(--font-mono);
		font-size: 0.7rem;
		font-weight: 600;
	}

	.snapshot-summary {
		margin-top: 0.3rem;
		font-size: 0.75rem;
		color: var(--muted-foreground);
	}

	.state-chip {
		display: inline-block;
		padding: 0.1rem 0.45rem;
		border-radius: var(--radius-pill);
		background: #eff6ff;
		color: var(--color-blue);
		font-size: 0.72rem;
	}

	.state-chip.done {
		background: #ecfdf3;
		color: #15803d;
	}

	.interop-badge {
		display: inline-flex;
		padding: 0.12rem 0.45rem;
		border-radius: var(--radius-pill);
		background: rgba(38, 109, 240, 0.12);
		color: var(--color-blue);
		font-family: var(--font-mono);
		font-size: 0.68rem;
		font-weight: 600;
		flex-shrink: 0;
	}

	/* Console card */
	.window-dots {
		display: inline-flex;
		gap: 5px;
	}

	.window-dots span {
		width: 8px;
		height: 8px;
		border-radius: 50%;
		background: var(--line-strong);
	}

	.console-figure {
		display: flex;
		flex-direction: column;
	}

	.console-img {
		display: block;
		width: 100%;
		height: auto;
		background: var(--color-offwhite);
	}

	.console-caption {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		gap: 0.5rem;
		padding: 0.7rem 1rem;
		border-top: 1px solid var(--line);
		background: var(--color-offwhite);
		font-size: 0.75rem;
		color: var(--muted-foreground);
	}

	.console-state-pill {
		display: inline-flex;
		padding: 0.12rem 0.5rem;
		border-radius: var(--radius-pill);
		background: var(--color-grey);
		color: var(--color-nav-label);
		font-family: var(--font-mono);
		font-size: 0.68rem;
		font-weight: 600;
	}

	.console-state-pill.live {
		background: #ecfdf3;
		color: #15803d;
	}

	/* 4. Developers Section */
	.dev-box {
		padding-block: 4rem;
	}

	@media (min-width: 1024px) {
		.dev-box {
			padding-block: 5.25rem;
		}
	}

	.dev-grid {
		display: grid;
		gap: 2.5rem;
		align-items: start;
	}

	@media (min-width: 960px) {
		.dev-grid {
			grid-template-columns: minmax(0, 0.92fr) minmax(0, 1.08fr);
			gap: 3rem;
		}
	}

	.dev-actions {
		margin-top: 1.5rem;
		display: flex;
		flex-wrap: wrap;
		gap: 0.625rem;
	}

	.verification-card {
		margin-top: 2rem;
		padding: 1.125rem 1.25rem;
		border-radius: var(--radius-menu);
		background: var(--color-timeline-bg);
		border: 1px solid var(--color-timeline-border);
	}

	.verification-title {
		font-family: var(--font-mono);
		font-size: 0.74rem;
		font-weight: 600;
		color: var(--color-ink);
		margin-bottom: 0.75rem;
	}

	.verification-card ul {
		display: flex;
		flex-direction: column;
		gap: 0.6rem;
	}

	.verification-card li {
		display: flex;
		align-items: flex-start;
		gap: 0.55rem;
		font-size: 0.8125rem;
		line-height: 1.45;
		color: var(--color-ink);
	}

	.verification-card strong {
		font-weight: 560;
	}

	.v-check {
		color: var(--color-blue);
		font-weight: 700;
		flex-shrink: 0;
	}

	.code-window {
		border-radius: var(--radius-card);
		background: var(--color-pure);
		box-shadow: var(--shadow-panel);
		overflow: hidden;
	}

	.code-window-header {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		justify-content: space-between;
		gap: 0.5rem;
		padding: 0.75rem 1rem;
		border-bottom: 1px solid var(--line);
		background: var(--color-pure);
	}

	.copy-snippet-btn {
		height: 1.75rem;
		padding-inline: 0.65rem;
		border-radius: 6px;
		border: 1px solid var(--line);
		background: var(--color-offwhite);
		font-family: var(--font-mono);
		font-size: 0.72rem;
		color: var(--color-nav-label);
		transition:
			background-color 150ms var(--ease-out),
			color 150ms var(--ease-out);
	}

	.copy-snippet-btn:hover {
		background: var(--color-grey);
		color: var(--color-ink);
	}

	.copy-snippet-btn.copied {
		color: var(--color-blue);
		border-color: var(--color-blue);
	}

	.code-cmd-strip {
		padding: 0.65rem 1rem;
		border-bottom: 1px solid var(--line);
		background: var(--color-pure);
	}

	.code-body {
		padding: 1rem 0;
		overflow-x: auto;
		background: var(--color-pure);
	}

	.code-lines {
		display: flex;
		flex-direction: column;
		min-width: max-content;
	}

	.code-lines li {
		display: flex;
		align-items: baseline;
		padding-right: 1.25rem;
		font-size: var(--text-code);
		line-height: 1.65;
	}

	.code-lines li:hover {
		background: var(--color-offwhite);
	}

	.line-no {
		width: 3rem;
		padding-right: 0.875rem;
		text-align: right;
		flex-shrink: 0;
		user-select: none;
		font-family: var(--font-mono);
		font-size: 0.74rem;
		color: var(--color-taupe);
	}

	.line-content {
		white-space: pre;
		color: var(--color-ink);
	}

	/* 5. Ruler + Platform Carousel */
	.ruler-frame {
		border-bottom: 1px solid var(--line);
	}

	.ruler-svg {
		display: block;
		width: 100%;
		height: 44px;
	}

	.ruler-label {
		font-family: var(--font-mono);
		font-size: 9px;
		fill: var(--color-taupe);
	}

	.platform-box {
		padding-block: 3.5rem 4.25rem;
	}

	.platform-header {
		display: flex;
		flex-direction: column;
		gap: 1.5rem;
		margin-bottom: 2.25rem;
	}

	@media (min-width: 860px) {
		.platform-header {
			flex-direction: row;
			align-items: flex-end;
			justify-content: space-between;
		}
	}

	.platform-sub {
		margin-top: 0.75rem;
		max-width: 58ch;
		font-size: 0.9375rem;
		line-height: 1.55;
		color: var(--muted-foreground);
	}

	.carousel-controls {
		display: inline-flex;
		gap: 0.5rem;
		flex-shrink: 0;
	}

	.carousel-btn {
		display: grid;
		width: 2.375rem;
		height: 2.375rem;
		place-items: center;
		border-radius: var(--radius-pill);
		background: var(--color-pure);
		box-shadow: var(--shadow-ring);
		color: var(--color-ink);
		transition: background-color 150ms var(--ease-out);
	}

	.carousel-btn:hover {
		background: var(--color-offwhite);
	}

	.platform-carousel {
		display: grid;
		grid-auto-flow: column;
		grid-auto-columns: min(354px, 84vw);
		gap: 1.25rem;
		overflow-x: auto;
		scroll-snap-type: x mandatory;
		padding-bottom: 0.25rem;
	}

	.platform-card {
		scroll-snap-align: start;
		display: flex;
		flex-direction: column;
		padding: 1.5rem;
		border-radius: var(--radius-card);
		border: 1px solid var(--line);
		background: var(--color-offwhite);
		min-height: 268px;
	}

	.p-card-top {
		display: flex;
		flex-direction: column;
		align-items: flex-start;
		gap: 0.5rem;
		margin-bottom: 1.125rem;
	}

	.p-status-pill {
		display: inline-flex;
		align-items: center;
		gap: 0.4rem;
		padding: 0.2rem 0.6rem;
		border-radius: var(--radius-pill);
		background: var(--color-pure);
		border: 1px solid var(--line);
		font-family: var(--font-mono);
		font-size: 0.72rem;
		color: var(--muted-foreground);
	}

	.p-status-pill.live {
		color: var(--color-ink);
		border-color: #cdebd2;
		background: #f5fcf6;
	}

	.p-status-dot {
		width: 6px;
		height: 6px;
		border-radius: 50%;
		background: var(--color-taupe);
	}

	.p-status-pill.live .p-status-dot {
		background: var(--color-green);
	}

	.p-replaces {
		font-family: var(--font-mono);
		font-size: 0.72rem;
		color: var(--muted-foreground);
	}

	.p-card-title {
		margin-bottom: 0.625rem;
	}

	.p-card-copy {
		font-size: var(--text-body);
		line-height: 1.55;
		color: var(--muted-foreground);
		margin-bottom: 1.25rem;
	}

	.p-card-footer {
		margin-top: auto;
		padding-top: 0.875rem;
		border-top: 1px solid var(--line);
		font-size: 0.74rem;
		color: var(--color-ink);
	}

	/* 6. Open Source & Vertical Capabilities Wheel */
	.oss-box {
		padding-block: 4rem;
	}

	@media (min-width: 1024px) {
		.oss-box {
			padding-block: 5.25rem;
		}
	}

	.oss-grid {
		display: grid;
		gap: 2rem;
		align-items: stretch;
	}

	@media (min-width: 960px) {
		.oss-grid {
			grid-template-columns: minmax(0, 1.1fr) minmax(0, 448px);
			gap: 2.5rem;
		}
	}

	.license-card {
		display: flex;
		flex-direction: column;
		padding: 2rem;
		border-radius: var(--radius-card);
		background: var(--color-pure);
		box-shadow: var(--shadow-card);
	}

	.license-title-row {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		gap: 0.75rem;
	}

	.license-tag {
		padding: 0.25rem 0.65rem;
		border-radius: var(--radius-pill);
		background: #eff6ff;
		color: var(--color-blue);
		font-family: var(--font-mono);
		font-size: 0.75rem;
		font-weight: 500;
	}

	.license-lead {
		margin-top: 0.875rem;
		font-size: 0.9375rem;
		line-height: 1.55;
		color: var(--muted-foreground);
	}

	.license-actions {
		margin-top: 2rem;
		display: flex;
		flex-wrap: wrap;
		gap: 0.625rem;
	}

	.wheel-card {
		display: flex;
		flex-direction: column;
		height: 448px;
		border-radius: var(--radius-card);
		border: 1px solid var(--line);
		background: var(--color-offwhite);
		overflow: hidden;
	}

	.wheel-header {
		display: flex;
		align-items: center;
		justify-content: space-between;
		gap: 0.5rem;
		padding: 0.9rem 1.25rem;
		border-bottom: 1px solid var(--line);
		background: var(--color-pure);
	}

	.wheel-title {
		font-size: 0.8125rem;
		font-weight: 550;
		color: var(--color-ink);
	}

	.wheel-count {
		font-family: var(--font-mono);
		font-size: 0.72rem;
		color: var(--color-blue);
	}

	.wheel-card .feature-wheel {
		flex: 1;
		overflow: hidden;
		padding-inline: 1rem;
	}

	@media (prefers-reduced-motion: reduce) {
		.wheel-card .feature-wheel {
			overflow-y: auto;
		}
	}

	.wheel-list {
		display: flex;
		flex-direction: column;
		gap: 0.55rem;
		padding-block: 0.55rem;
	}

	.wheel-row {
		display: flex;
		align-items: center;
		gap: 0.65rem;
		padding: 0.6rem 0.75rem;
		border-radius: var(--radius-field);
		background: var(--color-pure);
		border: 1px solid var(--line);
	}

	.wheel-tag {
		flex-shrink: 0;
		min-width: 4.4rem;
		text-align: center;
		padding: 0.15rem 0.45rem;
		border-radius: 6px;
		background: var(--color-offwhite);
		font-family: var(--font-mono);
		font-size: 0.68rem;
		font-weight: 600;
		color: var(--color-blue);
	}

	.wheel-text {
		font-size: 0.8125rem;
		color: var(--color-ink);
	}

	.hosted-banner {
		position: relative;
		overflow: hidden;
		margin-top: 2rem;
		padding: 1.75rem 2rem;
		border-radius: var(--radius-card);
		border: 1px solid var(--line);
		background: var(--color-offwhite);
		display: flex;
		flex-direction: column;
		gap: 1.25rem;
	}

	@media (min-width: 860px) {
		.hosted-banner {
			flex-direction: row;
			align-items: center;
			justify-content: space-between;
		}
	}

	.hosted-canvas {
		position: absolute;
		inset: 0;
		opacity: 0.45;
		pointer-events: none;
		-webkit-mask-image: linear-gradient(90deg, transparent 35%, #000 100%);
		mask-image: linear-gradient(90deg, transparent 35%, #000 100%);
	}

	.hosted-copy {
		position: relative;
		z-index: 1;
		max-width: 54ch;
	}

	.hosted-copy p {
		margin-top: 0.4rem;
		font-size: var(--text-body);
		color: var(--muted-foreground);
	}

	.hosted-actions {
		position: relative;
		z-index: 1;
		display: flex;
		flex-wrap: wrap;
		gap: 0.625rem;
		flex-shrink: 0;
	}

	/* 7. FAQ Accordion */
	.faq-markers-top {
		--plus-bg-above: var(--color-paper);
		--plus-bg-below: var(--color-offwhite);
	}

	.faq-box {
		background: var(--color-offwhite);
		padding-block: 4rem 4.75rem;
	}

	.faq-grid {
		display: grid;
		gap: 2.5rem;
		align-items: start;
	}

	@media (min-width: 960px) {
		.faq-grid {
			grid-template-columns: minmax(0, 420px) minmax(0, 1fr);
			gap: 4rem;
		}
	}

	.inline-link {
		color: var(--color-ink);
		text-decoration: underline;
		text-underline-offset: 3px;
		text-decoration-color: var(--line-strong);
	}

	.inline-link:hover {
		text-decoration-color: var(--color-blue);
	}

	.faq-list {
		display: flex;
		flex-direction: column;
		border-radius: var(--radius-card);
		background: var(--color-pure);
		box-shadow: var(--shadow-card);
		overflow: hidden;
	}

	.faq-item {
		border-bottom: 1px solid var(--line);
	}

	.faq-item:last-child {
		border-bottom: 0;
	}

	.faq-trigger {
		width: 100%;
		display: flex;
		align-items: center;
		justify-content: space-between;
		gap: 1rem;
		padding: 1.25rem 1.375rem;
		text-align: left;
		font-family: var(--font-sans);
		font-size: 0.9375rem;
		font-weight: 500;
		letter-spacing: -0.01em;
		color: var(--color-ink);
		transition: background-color 150ms var(--ease-out);
	}

	.faq-trigger:hover {
		background: var(--color-offwhite);
	}

	.faq-plus {
		display: inline-grid;
		width: 1.5rem;
		height: 1.5rem;
		flex-shrink: 0;
		place-items: center;
		border-radius: 50%;
		background: var(--color-offwhite);
		color: var(--color-ink);
		transition:
			transform 200ms var(--ease-flow),
			background-color 150ms var(--ease-out),
			color 150ms var(--ease-out);
	}

	.faq-plus.rotated {
		transform: rotate(45deg);
		background: var(--color-blue);
		color: var(--color-pure);
	}

	.faq-answer {
		padding: 0 1.375rem 1.375rem;
	}

	.faq-answer p {
		font-size: var(--text-body);
		line-height: 1.6;
		color: var(--muted-foreground);
	}
</style>
