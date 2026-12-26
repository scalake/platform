<script lang="ts">
	import { resolve } from '$app/paths';

	const repo = 'https://github.com/scalake/platform';
	const title = 'Quickstart · Scalake';
	const description =
		'Build Scalake from source and ask a folder of Markdown files with SQL. There is no packaged release yet.';
	const canonical =
		resolve('/') === '/'
			? 'https://scalake.com/quickstart'
			: 'https://scalake.github.io/platform/quickstart';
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

<main id="main" class="guide">
	<section>
		<div class="wrap">
			<p class="tag">Works from source</p>
			<h1>Ask a folder of notes</h1>
			<p class="lead">
				Build the binary, write three Markdown files, and query them with SQL. After the build, the
				questions take about a minute.
			</p>
			<p class="status">
				There is no release to download yet. The
				<a href="{repo}/blob/main/docs/quickstart.md">quickstart in the repository</a> is the same walkthrough.
			</p>

			<ol class="steps">
				<li>
					<h2>Build</h2>
					<p>You need moon, Bun and Zig 0.16.0. The README lists the pinned versions.</p>
					<figure>
						<figcaption>From a clone</figcaption>
						<pre><code
								>git clone https://github.com/scalake/platform.git
cd platform
bun install
moon run scalake:build</code
							></pre>
					</figure>
				</li>
				<li>
					<h2>Take some notes</h2>
					<p>Any folder of Markdown works. Fields at the top of the files become columns.</p>
					<figure>
						<figcaption>Three files</figcaption>
						<pre><code
								>mkdir -p notes
printf -- '---\nstatus: open\nowner: Ada\n---\n# Pricing\nThree plans.\n' &gt; notes/pricing.md
printf -- '---\nstatus: done\nowner: Ada\n---\n# Launch\nShip it.\n' &gt; notes/launch.md
printf -- '---\nstatus: open\nowner: Lin\n---\n# Hiring\nTwo people.\n' &gt; notes/hiring.md</code
							></pre>
					</figure>
				</li>
				<li>
					<h2>Ask</h2>
					<p>Point the query at the folder. The front matter is already columns.</p>
					<figure>
						<figcaption>Open notes by owner</figcaption>
						<pre><code
								>apps/scalake/zig-out/bin/scalake sql --format table \
  "select owner, count(*) as open from 'notes/*.md' where status = 'open' group by owner order by owner"</code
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
					<p>The text of the files is there, too.</p>
					<figure>
						<figcaption>Search the body</figcaption>
						<pre><code
								>apps/scalake/zig-out/bin/scalake sql --format table \
  "select path from 'notes/*.md' where body like '%plans%'"</code
							></pre>
					</figure>
					<figure>
						<figcaption>Answer</figcaption>
						<pre><code
								> path
──────────────────
 notes/pricing.md
(1 row)</code
							></pre>
					</figure>
				</li>
				<li>
					<h2>Go on</h2>
					<ul>
						<li>
							<code>scalake sql</code> without a query opens a shell. <code>.help</code> says what it can
							do.
						</li>
						<li><code>'folder/*.parquet'</code>, <code>'data.csv'</code> and <code>'events.json'</code> work the same way.</li>
						<li>
							<code>scalake sql -o open.parquet "select ..."</code> writes the rows to a file.
						</li>
					</ul>
					<figure>
						<figcaption>Write the open notes</figcaption>
						<pre><code
								>apps/scalake/zig-out/bin/scalake sql -o open.parquet \
  "select owner from 'notes/*.md' where status = 'open' order by owner"
apps/scalake/zig-out/bin/scalake sql --format table "select * from 'open.parquet'"</code
							></pre>
					</figure>
					<figure>
						<figcaption>Answer</figcaption>
						<pre><code
								> owner
───────
 Ada
 Lin
(2 rows)</code
							></pre>
					</figure>
				</li>
			</ol>

			<div class="actions">
				<a class="button" href={resolve('/')}>Back to the offer</a>
				<a class="button quiet" href="{repo}/blob/main/README.md#build-from-source">Build notes in the README</a>
			</div>
		</div>
	</section>
</main>
