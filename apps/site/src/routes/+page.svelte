<script lang="ts">
	import { asset, resolve } from '$app/paths';
	import DepthChart from '#lib/DepthChart.svelte';

	const repo = 'https://github.com/scalake/platform';
	const waitlist = 'https://id.scalake.com/signup';
	const quickstart = resolve('/quickstart');
	const title = 'Scalake: Iceberg tables and SQL, in one binary you run yourself';
	const description =
		'Query Parquet, CSV, JSON and Markdown, keep named Iceberg tables in storage you own, and answer SQL on localhost. Apache 2.0. Pipelines, dashboards and a cluster come next.';
	const canonical = resolve('/') === '/' ? 'https://scalake.com/' : 'https://scalake.github.io/platform/';

	const today = [
		{
			name: 'Ask files with SQL',
			copy: 'Parquet, CSV, JSON and Markdown, in a folder or in S3. Front matter becomes columns.'
		},
		{
			name: 'Name Iceberg tables',
			copy: 'CREATE, INSERT, UPDATE, DELETE and MERGE. VERSION AS OF reads an earlier snapshot. DuckDB can read the same files.'
		},
		{
			name: 'Serve SQL on localhost',
			copy: 'scalake serve answers HTTP. The console catalog and SQL editor call that server. A bind off localhost needs Authdog.'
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
			scalake: 'SQL over files and named tables, in one binary written in Zig'
		},
		{
			job: 'Bring files in',
			when: 'Today',
			databricks: 'Auto Loader, for files in cloud storage',
			scalake: 'A folder or an S3 bucket, queried by name'
		},
		{
			job: 'Store tables',
			when: 'Today',
			databricks: 'Delta Lake',
			scalake: 'Apache Iceberg in a warehouse folder. Delta Lake comes later'
		},
		{
			job: 'Control access',
			when: 'Today',
			databricks: 'Unity Catalog',
			scalake: 'A local identity on localhost. A shared server needs Authdog. Grants come later'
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
			name: 'Iceberg tables',
			state: 'Works from source',
			copy: 'Name a table once. Transactions and time travel, with the files still in your warehouse.'
		},
		{
			name: 'A local server',
			state: 'Works from source',
			copy: 'scalake serve on localhost, and a console whose catalog and SQL editor call it.'
		},
		{
			name: 'A shared server',
			state: 'Next',
			copy: 'Authdog when the server is reachable off localhost, or when a second user is added.'
		},
		{
			name: 'Everything on top',
			state: 'Later',
			copy: 'A cluster, pipelines, dashboards, the Python SDK, governance, machine learning and search.'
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
					Today Scalake is one binary that queries files with SQL, keeps named Iceberg tables in a
					warehouse you own, and answers SQL on localhost. Pipelines, dashboards and a cluster come
					next.
				</p>
				<div class="actions">
					<a class="button" href={quickstart}>Try the quickstart <span aria-hidden="true">→</span></a>
					<a class="button quiet" href={repo}>Follow on GitHub</a>
				</div>
				<p class="status">The laptop lakehouse works from source. The rest of this page says what comes after it.</p>
			</div>
			<div class="chart">
				<DepthChart />
			</div>
		</div>
	</section>

	<section class="sky" id="today">
		<div class="wrap">
			<h2>What works today</h2>
			<p class="intro">
				Build the binary, point it at a folder, and ask in SQL. Then keep the rows as a named Iceberg
				table.
			</p>
			<div class="proof">
				<figure>
					<figcaption>Ask the files</figcaption>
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
 Eva   │    1
 Lin   │    1
(2 rows)</code
						></pre>
				</figure>
			</div>
			<div class="proof">
				<figure>
					<figcaption>Keep a table</figcaption>
					<pre><code
							>scalake sql "
  create table notes as
  select path, status, owner, body
  from 'notes/*.md'
"
scalake sql --format table "
  select owner, count(*) as open
  from notes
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
				<a href={quickstart}>quickstart</a> then asks a folder of notes, names a table, and starts the
				local server.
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
		<div class="wrap">
			<h2>What you use Databricks for</h2>
			<p class="intro">
				Four jobs work today, on one machine. The rest is the lakehouse this project is building, in
				the open.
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
						Files stay in your folder or your bucket. Named tables are Iceberg in a warehouse folder.
						DuckDB can read those tables, with or without Scalake running.
					</p>
				</div>
				<div>
					<h3>One binary</h3>
					<p>
						The program that queries a folder, writes Iceberg, and serves SQL on localhost is the
						program that will form a cluster. No JVM, and no separate database to look after.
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
		<div class="wrap">
			<h2>Named tables in SQL. Python comes later</h2>
			<p class="intro">
				A named table is already a query away. The SDK will build the same query and the engine will
				run it, so both give the same answer. Your own Python functions stay in your own process, next
				to your packages. This interface is still being designed.
			</p>
			<div class="code">
				<figure>
					<figcaption>SQL, today</figcaption>
					<pre><code
							>SELECT owner, count(*) AS open
FROM   notes
WHERE  status = 'open'
GROUP  BY owner
ORDER  BY owner;</code
						></pre>
				</figure>
				<figure>
					<figcaption>Python, later</figcaption>
					<pre><code
							>import scalake as sl

lake = sl.connect("http://127.0.0.1:8080")
notes = lake.table("notes")

(notes.filter(notes.status == "open")
      .group_by("owner")
      .agg(open=notes.owner.count())
      .sort("owner")
      .to_pandas())</code
						></pre>
				</figure>
			</div>
			<p class="note">Until the SDK exists, query files by path or named tables from the shell or the local server.</p>
		</div>
	</section>

	<section class="grid" id="console">
		<div class="wrap">
			<h2>The console</h2>
			<p class="intro">
				Start <code>scalake serve</code>, then <code>moon run console:dev</code>. The catalog and the
				SQL editor read that local server. Dashboards, pipelines and the other activity screens still
				show sample data.
			</p>
			<div class="shots">
				<figure>
					<img src={asset('console/sql-light.webp')} alt="The SQL editor with a query of named notes and the rows it returned" />
					<figcaption>SQL editor, live against the local server</figcaption>
				</figure>
				<figure>
					<img
						src={asset('console/dashboards-light.webp')}
						alt="A dashboard with revenue, orders and returns, and charts by country"
					/>
					<figcaption>Dashboards, still sample data</figcaption>
				</figure>
				<figure>
					<img
						src={asset('console/pipelines-light.webp')}
						alt="The tables of a pipeline as a graph, and how long its updates took"
					/>
					<figcaption>Pipelines, still sample data</figcaption>
				</figure>
			</div>
		</div>
	</section>

	<section id="order">
		<div class="wrap">
			<h2>What comes first</h2>
			<p class="intro">
				Each step is useful before the next one exists. The first three steps work from source now.
			</p>
			<ol>
				{#each order as step, i (step.name)}
					<li class={{ now: step.state === 'Works from source', latest: i === 2 }}>
						<span class="tag">{step.state}</span>
						<h3>{step.name}</h3>
						<p>{step.copy}</p>
					</li>
				{/each}
			</ol>
		</div>
	</section>

	<section class="sky closing">
		<div class="wrap">
			<h2>Start with a query</h2>
			<p>
				Build it, ask a folder, name a table, or tell us what keeps you on your current platform. The
				code is public from the first commit.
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
