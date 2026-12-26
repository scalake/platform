<script lang="ts">
	import { asset, resolve } from '$app/paths';
	import DepthChart from '#lib/DepthChart.svelte';
	import Waves from '#lib/Waves.svelte';

	const repo = 'https://github.com/scalake/platform';
	const waitlist = 'https://id.scalake.com/signup';
	const quickstart = resolve('/quickstart');
	const title = 'Scalake: SQL over your files, then a lakehouse you run yourself';
	const description =
		'Query Parquet, CSV, JSON and Markdown with SQL in one open source binary. Catalog, pipelines and dashboards come next, over open tables in storage you own. Apache 2.0.';
	const canonical = resolve('/') === '/' ? 'https://scalake.com/' : 'https://scalake.github.io/platform/';

	const today = [
		{
			name: 'Ask files with SQL',
			copy: 'Parquet, CSV, JSON and Markdown, in a folder or in S3. Front matter becomes columns.'
		},
		{
			name: 'Shell or script',
			copy: 'History and completion in the terminal, or a query in a script. No JVM and no separate database.'
		},
		{
			name: 'Keep the answer',
			copy: 'Write the rows to Parquet, CSV or JSON. Other tools can read the same files.'
		},
		{
			name: 'Checked answers',
			copy: 'All 22 TPC-H queries return the reference answers. All 43 ClickBench queries give the rows of DuckDB.'
		}
	];

	const jobs = [
		{
			job: 'Query with SQL',
			when: 'Today',
			databricks: 'Databricks SQL, Photon',
			scalake: 'SQL over files, in one binary written in Zig'
		},
		{
			job: 'Bring files in',
			when: 'Today',
			databricks: 'Auto Loader, for files in cloud storage',
			scalake: 'A folder or an S3 bucket, queried by name'
		},
		{
			job: 'Store tables',
			when: 'Next',
			databricks: 'Delta Lake',
			scalake: 'Apache Iceberg, with Delta Lake read and write'
		},
		{
			job: 'Control access',
			when: 'Next',
			databricks: 'Unity Catalog',
			scalake: 'A built-in catalog that other engines reach over Iceberg REST'
		},
		{
			job: 'Run pipelines',
			when: 'Next',
			databricks: 'Lakeflow Jobs and pipelines',
			scalake: 'Jobs and tables defined in SQL or Python'
		},
		{
			job: 'Work from Python',
			when: 'Next',
			databricks: 'Notebooks, PySpark',
			scalake: 'A Python SDK, and PySpark over Spark Connect'
		},
		{
			job: 'Share dashboards',
			when: 'Next',
			databricks: 'AI/BI',
			scalake: 'Dashboards in the console, and your BI tool over standard drivers'
		},
		{
			job: 'Build with AI',
			when: 'Next',
			databricks: 'Mosaic AI, MLflow',
			scalake: 'Vector and text search, model serving, the MLflow API'
		}
	];

	const order = [
		{
			name: 'SQL over files',
			state: 'Works from source',
			copy: 'One binary that queries Parquet, CSV, JSON and Markdown, on your laptop or in S3.'
		},
		{
			name: 'Tables',
			state: 'Next',
			copy: 'Name a table once. Transactions and time travel on Iceberg, with the files still in your storage.'
		},
		{
			name: 'A server',
			state: 'Later',
			copy: 'A shared catalog, permissions, and the web console. The console preview already shows the shape, with sample data.'
		},
		{
			name: 'A cluster',
			state: 'Later',
			copy: 'The same binary on more than one machine, plus streaming, pipelines, and the Python SDK.'
		},
		{
			name: 'Everything on top',
			state: 'Later',
			copy: 'Dashboards for the team, governance, machine learning and search, on the same tables.'
		}
	];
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
	<section class="hero">
		<div class="wrap">
			<div>
				<h1>The lakehouse you run yourself</h1>
				<p class="tagline">Open source <span class="tag">Apache 2.0</span></p>
				<p class="lead">
					Today Scalake is one binary that queries Parquet, CSV, JSON and Markdown with SQL, on your
					laptop or in S3. Catalog, pipelines and dashboards come next, over open tables in storage you
					own.
				</p>
				<div class="actions">
					<a class="button" href={quickstart}>Try the quickstart <span aria-hidden="true">→</span></a>
					<a class="button quiet" href={repo}>Follow on GitHub</a>
				</div>
				<p class="status">The first step works. The rest of this page says what comes after it.</p>
			</div>
			<div class="chart">
				<DepthChart />
			</div>
		</div>
	</section>

	<section class="sky" id="today">
		<Waves fill="var(--sky)" />
		<div class="wrap">
			<h2>What works today</h2>
			<p class="intro">
				Build the binary, point it at a folder, and ask in SQL. This is the query from the quickstart.
			</p>
			<div class="proof">
				<figure>
					<figcaption>Ask</figcaption>
					<pre><code
							>scalake sql --format table "
  select owner, count(*) as open
  from 'notes/*.md'
  where status = 'open'
  group by owner
  order by owner
"</code
						></pre>
				</figure>
				<figure>
					<figcaption>Answer</figcaption>
					<pre><code
							> owner │ open
───────┼──────
 Ada   │    1
 Lin   │    1
(2 rows)</code
						></pre>
				</figure>
			</div>
			<div class="reasons today-grid">
				{#each today as item (item.name)}
					<div>
						<h3>{item.name}</h3>
						<p>{item.copy}</p>
					</div>
				{/each}
			</div>
		</div>
	</section>

	<section class="grid" id="start">
		<div class="wrap">
			<h2>Try it from source</h2>
			<p class="intro">
				There is no release to download yet. These commands build the binary and open the shell. The
				<a href={quickstart}>quickstart</a> then asks a folder of notes.
			</p>
			<figure class="install">
				<figcaption>Build and start</figcaption>
				<pre><code
						>git clone https://github.com/scalake/platform.git
cd platform
bun install
moon run scalake:build
apps/scalake/zig-out/bin/scalake sql</code
					></pre>
			</figure>
			<p class="note">
				You need moon, Bun and Zig 0.16.0. The README lists the pinned versions. A packaged install
				comes with the first release.
			</p>
		</div>
	</section>

	<section class="sky" id="platform">
		<Waves fill="var(--sky)" />
		<div class="wrap">
			<h2>What you use Databricks for</h2>
			<p class="intro">
				Two jobs work today. The rest is the lakehouse this project is building, in the open.
			</p>
			<table>
				<thead>
					<tr>
						<th scope="col">You want to</th>
						<th scope="col">When</th>
						<th scope="col">On Databricks</th>
						<th scope="col">On Scalake</th>
					</tr>
				</thead>
				<tbody>
					{#each jobs as row (row.job)}
						<tr>
							<th scope="row">{row.job}</th>
							<td data-label="When"><span class={{ tag: true, now: row.when === 'Today' }}>{row.when}</span></td>
							<td data-label="Databricks">{row.databricks}</td>
							<td data-label="Scalake">{row.scalake}</td>
						</tr>
					{/each}
				</tbody>
			</table>
		</div>
	</section>

	<section>
		<div class="wrap">
			<h2>Easy to start, and easy to leave</h2>
			<div class="reasons">
				<div>
					<h3>Your storage</h3>
					<p>
						Files stay in your folder or your bucket. Any engine that reads Parquet, CSV, JSON or
						Markdown can read them, with or without Scalake running. Iceberg tables come next, in the
						same storage.
					</p>
				</div>
				<div>
					<h3>One binary</h3>
					<p>
						The program that queries a folder today is the program that will form a cluster. No JVM,
						and no separate database to look after.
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
			<h2>Later: one table, from SQL or Python</h2>
			<p class="intro">
				The SDK will build a query and the engine will run it, so both give the same answer. Your own
				Python functions stay in your own process, next to your packages. This interface is still being
				designed.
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
			<p class="note">Named tables need the catalog. Until then, query files by path.</p>
		</div>
	</section>

	<section class="grid" id="console">
		<div class="wrap">
			<h2>Later: the console</h2>
			<p class="intro">
				The web console is a preview of the server wave. There is no server behind it yet, so every
				number on these screens is sample data.
			</p>
			<div class="shots">
				<figure>
					<img src={asset('console/sql-light.webp')} alt="The SQL editor with a query and a chart of its rows" />
					<figcaption>SQL editor</figcaption>
				</figure>
				<figure>
					<img
						src={asset('console/dashboards-light.webp')}
						alt="A dashboard with revenue, orders and returns, and charts by country"
					/>
					<figcaption>Dashboards</figcaption>
				</figure>
				<figure>
					<img
						src={asset('console/pipelines-light.webp')}
						alt="The tables of a pipeline as a graph, and how long its updates took"
					/>
					<figcaption>Pipelines</figcaption>
				</figure>
			</div>
		</div>
	</section>

	<section id="order">
		<div class="wrap">
			<h2>What comes first</h2>
			<p class="intro">
				Each step is useful before the next one exists. The first step works from source now.
			</p>
			<ol>
				{#each order as step, i (step.name)}
					<li class={{ now: i === 0 }}>
						<span class="tag">{step.state}</span>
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
			<h2>Start with a query</h2>
			<p>
				Build it, ask a folder, or tell us what keeps you on your current platform. The code is public
				from the first commit.
			</p>
			<div class="actions">
				<a class="button" href={quickstart}>Try the quickstart</a>
				<a class="button quiet" href={repo}>Open the repository</a>
				<a class="button quiet" href="mailto:hello@scalake.com">hello@scalake.com</a>
				<a class="button quiet" href={waitlist}>Join the waitlist</a>
			</div>
		</div>
	</section>
</main>
