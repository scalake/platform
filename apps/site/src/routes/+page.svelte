<script lang="ts">
	import { resolve } from '$app/paths';
	import DepthChart from '#lib/DepthChart.svelte';
	import Waves from '#lib/Waves.svelte';

	const repo = 'https://github.com/scalake/platform';
	const waitlist = 'https://id.scalake.com/signup';
	const title = 'Scalake, the open source alternative to Databricks';
	const description =
		'A lakehouse you run yourself: SQL, catalog, pipelines and dashboards over open tables in storage you own. In development, Apache 2.0.';

	const jobs = [
		{
			job: 'Query with SQL',
			databricks: 'Databricks SQL, Photon',
			scalake: 'A vectorized engine written in Zig'
		},
		{
			job: 'Store tables',
			databricks: 'Delta Lake',
			scalake: 'Apache Iceberg, with Delta Lake read and write'
		},
		{
			job: 'Control access',
			databricks: 'Unity Catalog',
			scalake: 'A built-in catalog that other engines reach over Iceberg REST'
		},
		{
			job: 'Bring data in',
			databricks: 'Auto Loader, Lakeflow Connect',
			scalake: 'Files, Kafka, and changes from Postgres and MySQL'
		},
		{
			job: 'Run pipelines',
			databricks: 'Lakeflow Jobs and pipelines',
			scalake: 'Jobs and tables defined in SQL or Python'
		},
		{
			job: 'Work from Python',
			databricks: 'Notebooks, PySpark',
			scalake: 'A Python SDK, and PySpark over Spark Connect'
		},
		{
			job: 'Share dashboards',
			databricks: 'AI/BI',
			scalake: 'Dashboards in the console, and your BI tool over standard drivers'
		},
		{
			job: 'Build with AI',
			databricks: 'Mosaic AI, MLflow',
			scalake: 'Vector and text search, model serving, the MLflow API'
		}
	];

	const order = [
		{
			name: 'SQL over files',
			copy: 'One binary that queries Parquet, CSV, JSON and Markdown, on your laptop or in S3.'
		},
		{
			name: 'Tables',
			copy: 'Transactions, time travel and compaction on Iceberg. Delta Lake alongside it.'
		},
		{
			name: 'A server',
			copy: 'A shared catalog, permissions, and a web console for the whole team.'
		},
		{
			name: 'A cluster',
			copy: 'Queries larger than one machine, streaming, pipelines, and the Python SDK.'
		},
		{
			name: 'Everything on top',
			copy: 'Dashboards, governance, machine learning and search.'
		}
	];
</script>

<svelte:head>
	<title>{title}</title>
	<meta name="description" content={description} />
	<meta property="og:title" content={title} />
	<meta property="og:description" content={description} />
	<meta property="og:type" content="website" />
</svelte:head>

<a class="skip" href="#main">Skip to content</a>

<p class="banner">
	In early development. There is nothing to install yet.
	<a href="#order">See what comes first</a>
</p>

<header>
	<div class="wrap">
		<a class="brand" href={resolve('/')}>
			<svg viewBox="0 0 32 32" aria-hidden="true">
				<path d="M16 2c8 0 14 5 14 13S24 30 15 30 2 24 2 16 8 2 16 2Z" fill="#bfe0ee" />
				<path d="M17 8c5 0 8 3 8 8s-4 9-9 9-8-4-8-9 4-8 9-8Z" fill="#4f9cc0" />
				<path d="M17.5 13c3 0 4 2 4 4s-2 4-4 4-4-2-4-4 1-4 4-4Z" fill="#0c4a72" />
			</svg>
			Scalake
		</a>
		<nav aria-label="Main">
			<a href="#platform">Platform</a>
			<a href="#python">SQL and Python</a>
			<a href="#order">Progress</a>
		</nav>
		<a class="source" href={repo}>GitHub</a>
		<a class="button" href={waitlist}>Join the waitlist</a>
	</div>
</header>

<main id="main">
	<section class="hero">
		<div class="wrap">
			<div>
				<h1>The lakehouse you run yourself</h1>
				<p class="tagline">Open source <span class="tag">Apache 2.0</span></p>
				<p class="lead">
					Scalake is an open source alternative to Databricks. SQL, catalog, pipelines and dashboards
					come in one binary, over open tables in storage you own.
				</p>
				<div class="actions">
					<a class="button" href={repo}>Follow on GitHub <span aria-hidden="true">→</span></a>
					<a class="button quiet" href={waitlist}>Join the waitlist</a>
				</div>
				<p class="status">This page describes what we are building.</p>
			</div>
			<div class="chart">
				<DepthChart />
			</div>
		</div>
	</section>

	<section class="sky" id="platform">
		<Waves fill="var(--sky)" />
		<div class="wrap">
			<h2>What you use Databricks for, in the open</h2>
			<table>
				<thead>
					<tr>
						<th scope="col">You want to</th>
						<th scope="col">On Databricks</th>
						<th scope="col">On Scalake, as planned</th>
					</tr>
				</thead>
				<tbody>
					{#each jobs as row (row.job)}
						<tr>
							<th scope="row">{row.job}</th>
							<td data-label="Databricks">{row.databricks}</td>
							<td data-label="Scalake">{row.scalake}</td>
						</tr>
					{/each}
				</tbody>
			</table>
		</div>
	</section>

	<section class="grid">
		<div class="wrap">
			<h2>Easy to start, and easy to leave</h2>
			<div class="reasons">
				<div>
					<h3>Your storage</h3>
					<p>
						Data stays in your bucket, in Iceberg and Parquet. Any engine that reads them can read your
						tables, with or without Scalake running.
					</p>
				</div>
				<div>
					<h3>One binary</h3>
					<p>
						The laptop version and the cluster are the same program. No JVM, and no separate database to
						look after.
					</p>
				</div>
				<div>
					<h3>Apache 2.0</h3>
					<p>
						Use it, change it, and sell what you build on it. The whole platform is in one public
						repository.
					</p>
				</div>
			</div>
		</div>
	</section>

	<section class="yellow" id="python">
		<Waves fill="var(--yellow)" />
		<div class="wrap">
			<h2>One table, from SQL or Python</h2>
			<p class="intro">
				The SDK builds a query and the engine runs it, so both give the same answer. Your own Python
				functions stay in your own process, next to your packages.
			</p>
			<div class="code">
				<figure>
					<figcaption>SQL</figcaption>
					<pre><code
							>SELECT country, sum(amount) AS revenue
FROM   sales.orders
WHERE  ordered_at >= DATE '2026-01-01'
GROUP  BY country
ORDER  BY revenue DESC
LIMIT  10;</code
						></pre>
				</figure>
				<figure>
					<figcaption>Python</figcaption>
					<pre><code
							>import scalake as sl

lake = sl.connect("https://lake.example.com")
orders = lake.table("sales.orders")

(orders.filter(orders.ordered_at >= "2026-01-01")
       .group_by("country")
       .agg(revenue=orders.amount.sum())
       .sort("revenue", descending=True)
       .limit(10)
       .to_pandas())</code
						></pre>
				</figure>
			</div>
			<p class="note">This is the interface we are designing. It may change before the first release.</p>
		</div>
	</section>

	<section id="order">
		<div class="wrap">
			<h2>What comes first</h2>
			<p class="intro">
				Each step is useful before the next one exists. Work is on the first step now.
			</p>
			<ol>
				{#each order as step, i (step.name)}
					<li class={{ now: i === 0 }}>
						<span class="tag">{i === 0 ? 'Step 1, now' : `Step ${i + 1}`}</span>
						<h3>{step.name}</h3>
						<p>{step.copy}</p>
					</li>
				{/each}
			</ol>
		</div>
	</section>

	<section class="sky closing">
		<Waves fill="var(--sky)" />
		<div class="wrap">
			<h2>Build it with us</h2>
			<p>
				The code is public from the first commit. Read it, open an issue, or tell us what keeps you on
				your current platform.
			</p>
			<div class="actions">
				<a class="button" href={repo}>Open the repository</a>
				<a class="button quiet" href="mailto:hello@scalake.com">hello@scalake.com</a>
			</div>
		</div>
	</section>
</main>

<footer>
	<div class="wrap">
		<p>© 2026 Scalake. <a href="{repo}/blob/main/LICENSE">Apache License 2.0</a>.</p>
		<p>
			Databricks is a trademark of Databricks, Inc. Scalake is an independent project and is not
			affiliated with or endorsed by Databricks.
		</p>
	</div>
</footer>
