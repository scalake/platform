<script lang="ts">
	import { resolve } from '$app/paths';
	import { page } from '$app/state';
	import DotField from '#lib/DotField.svelte';
	import PlusMarker from '#lib/PlusMarker.svelte';

	const repo = 'https://github.com/scalake/platform';
	const home = resolve('/');
	const title = 'Quickstart · Scalake';
	const description =
		'Build Scalake from source, ask a folder of Markdown files with SQL, keep a named Iceberg table, and serve SQL on localhost. There is no packaged release yet.';
	const canonical = $derived(
		page.url.pathname.startsWith('/platform')
			? 'https://scalake.github.io/platform/quickstart'
			: 'https://scalake.com/quickstart'
	);

	let copiedId = $state<string | null>(null);
	let copyTimer: number | undefined;

	async function copyBlock(id: string, text: string) {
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

	const cmdStep1 = `git clone https://github.com/scalake/platform.git
cd platform
bun install
moon run scalake:build`;

	const cmdStep2 = `mkdir -p notes
printf -- '---\\nstatus: open\\nowner: Eva\\n---\\n# Pricing\\nThree plans.\\n' > notes/pricing.md
printf -- '---\\nstatus: done\\nowner: Eva\\n---\\n# Launch\\nShip it.\\n' > notes/launch.md
printf -- '---\\nstatus: open\\nowner: Lin\\n---\\n# Hiring\\nTwo people.\\n' > notes/hiring.md`;

	const cmdStep3a = `apps/scalake/zig-out/bin/scalake sql --format table \\
  "select owner, count(*) as open from 'notes/*.md' where status = 'open' group by owner order by owner"`;

	const outStep3a = ` owner │ open
───────┼──────
 Eva   │    1
 Lin   │    1
(2 rows)`;

	const cmdStep3b = `apps/scalake/zig-out/bin/scalake sql --format table \\
  "select path from 'notes/*.md' where body like '%plans%'"`;

	const outStep3b = ` path
──────────────────
 notes/pricing.md
(1 row)`;

	const cmdStep4 = `apps/scalake/zig-out/bin/scalake sql \\
  "create table notes as select path, status, owner, body from 'notes/*.md'"
apps/scalake/zig-out/bin/scalake sql --format table \\
  "select owner, count(*) as open from notes where status = 'open' group by owner order by owner"`;

	const outStep4 = ` owner │ open
───────┼──────
 Eva   │    1
 Lin   │    1
(2 rows)`;

	const cmdStep5a = `apps/scalake/zig-out/bin/scalake serve`;

	const cmdStep5b = `curl -s http://127.0.0.1:8080/health
moon run console:dev`;

	const outStep5b = `{"ok":true}`;

	const cmdStep6 = `apps/scalake/zig-out/bin/scalake sql -o open.parquet \\
  "select owner from 'notes/*.md' where status = 'open' order by owner"
apps/scalake/zig-out/bin/scalake sql --format table "select * from 'open.parquet'"`;

	const outStep6 = ` owner
───────
 Eva
 Lin
(2 rows)`;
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
	<!-- Guide Hero -->
	<section class="guide-hero">
		<div class="frame-gutter">
			<div class="frame-box guide-hero-box">
				<div class="guide-hero-canvas" aria-hidden="true">
					<DotField variant="band" />
				</div>

				<div class="guide-hero-content">
					<div class="guide-breadcrumbs">
						<a href={home}>Scalake</a>
						<span aria-hidden="true">/</span>
						<span>Quickstart</span>
					</div>

					<div class="guide-pill-row">
						<span class="source-pill">
							<span class="source-dot" aria-hidden="true"></span>
							<span>Works from source</span>
						</span>
						<span class="source-note">No packaged binary release yet</span>
					</div>

					<h1 class="heading-h1 guide-title">Ask a folder, then keep a table</h1>
					<p class="guide-lead">
						Build the single Zig binary, write three Markdown files, query them with SQL, persist a
						named Apache Iceberg table, and start the localhost HTTP server. After the build, the
						walkthrough takes a few minutes.
					</p>
					<p class="guide-meta">
						The <a href="{repo}/blob/main/docs/quickstart.md">quickstart in the repository</a>
						follows the exact same steps.
					</p>
				</div>
			</div>
		</div>
	</section>

	<!-- Steps Grid -->
	<section class="section-rule">
		<div class="frame-gutter">
			<div class="frame-box steps-frame-box">
				<PlusMarker position="top-left" />
				<PlusMarker position="top-right" />

				<div class="guide-layout">
					<!-- Sticky TOC on Desktop -->
					<aside class="guide-toc" aria-label="Walkthrough steps">
						<p class="toc-heading">On this page</p>
						<ol>
							<li><a href="#step-1">01 · Build from source</a></li>
							<li><a href="#step-2">02 · Take some notes</a></li>
							<li><a href="#step-3">03 · Ask with SQL</a></li>
							<li><a href="#step-4">04 · Keep an Iceberg table</a></li>
							<li><a href="#step-5">05 · Serve on localhost</a></li>
							<li><a href="#step-6">06 · Go on</a></li>
						</ol>
					</aside>

					<!-- 6 Walkthrough Steps -->
					<ol class="steps-list">
						<!-- Step 1 -->
						<li id="step-1" class="step-card">
							<div class="step-head">
								<span class="step-num">01</span>
								<h2 class="heading-h3">Build</h2>
							</div>
							<p class="step-copy">
								You need <strong>moon</strong>, <strong>Bun</strong>, and
								<strong>Zig 0.16.0</strong>. <code>.prototools</code> in the root of the repository
								pins the exact versions.
							</p>

							<figure class="code-figure">
								<figcaption class="figure-bar">
									<span class="fig-label">From a clone</span>
									<button
										type="button"
										class={['copy-btn', { copied: copiedId === 's1' }]}
										onclick={() => copyBlock('s1', cmdStep1)}
									>
										{copiedId === 's1' ? 'Copied' : 'Copy'}
									</button>
								</figcaption>
								<pre><code>{cmdStep1}</code></pre>
							</figure>
						</li>

						<!-- Step 2 -->
						<li id="step-2" class="step-card">
							<div class="step-head">
								<span class="step-num">02</span>
								<h2 class="heading-h3">Take some notes</h2>
							</div>
							<p class="step-copy">
								Any folder of Markdown works. YAML fields at the top of the files become typed
								columns alongside <code>path</code> and <code>body</code>.
							</p>

							<figure class="code-figure">
								<figcaption class="figure-bar">
									<span class="fig-label">Three files</span>
									<button
										type="button"
										class={['copy-btn', { copied: copiedId === 's2' }]}
										onclick={() => copyBlock('s2', cmdStep2)}
									>
										{copiedId === 's2' ? 'Copied' : 'Copy'}
									</button>
								</figcaption>
								<pre><code>{cmdStep2}</code></pre>
							</figure>
						</li>

						<!-- Step 3 -->
						<li id="step-3" class="step-card">
							<div class="step-head">
								<span class="step-num">03</span>
								<h2 class="heading-h3">Ask</h2>
							</div>
							<p class="step-copy">
								Point the query directly at the folder. The front matter is already projected as
								columns.
							</p>

							<figure class="code-figure">
								<figcaption class="figure-bar">
									<span class="fig-label">Open notes by owner</span>
									<button
										type="button"
										class={['copy-btn', { copied: copiedId === 's3a' }]}
										onclick={() => copyBlock('s3a', cmdStep3a)}
									>
										{copiedId === 's3a' ? 'Copied' : 'Copy'}
									</button>
								</figcaption>
								<pre><code>{cmdStep3a}</code></pre>
							</figure>

							<figure class="code-figure output">
								<figcaption class="figure-bar">
									<span class="fig-label">Answer</span>
								</figcaption>
								<pre><code>{outStep3a}</code></pre>
							</figure>

							<p class="step-copy">The body text of the Markdown files is queryable too.</p>

							<figure class="code-figure">
								<figcaption class="figure-bar">
									<span class="fig-label">Search the body</span>
									<button
										type="button"
										class={['copy-btn', { copied: copiedId === 's3b' }]}
										onclick={() => copyBlock('s3b', cmdStep3b)}
									>
										{copiedId === 's3b' ? 'Copied' : 'Copy'}
									</button>
								</figcaption>
								<pre><code>{cmdStep3b}</code></pre>
							</figure>

							<figure class="code-figure output">
								<figcaption class="figure-bar">
									<span class="fig-label">Answer</span>
								</figcaption>
								<pre><code>{outStep3b}</code></pre>
							</figure>
						</li>

						<!-- Step 4 -->
						<li id="step-4" class="step-card">
							<div class="step-head">
								<span class="step-num">04</span>
								<h2 class="heading-h3">Keep a table</h2>
							</div>
							<p class="step-copy">
								Name the rows once. Scalake writes standard Apache Iceberg under
								<code>warehouse/</code>, and the table persists after the process exits. scaupDB and
								PyIceberg can read the exact same folder.
							</p>

							<figure class="code-figure">
								<figcaption class="figure-bar">
									<span class="fig-label">A named table from the files</span>
									<button
										type="button"
										class={['copy-btn', { copied: copiedId === 's4' }]}
										onclick={() => copyBlock('s4', cmdStep4)}
									>
										{copiedId === 's4' ? 'Copied' : 'Copy'}
									</button>
								</figcaption>
								<pre><code>{cmdStep4}</code></pre>
							</figure>

							<figure class="code-figure output">
								<figcaption class="figure-bar">
									<span class="fig-label">Answer</span>
								</figcaption>
								<pre><code>{outStep4}</code></pre>
							</figure>
						</li>

						<!-- Step 5 -->
						<li id="step-5" class="step-card">
							<div class="step-head">
								<span class="step-num">05</span>
								<h2 class="heading-h3">Serve SQL on localhost</h2>
							</div>
							<p class="step-copy">
								<code>scalake serve</code> answers HTTP on <code>127.0.0.1:8080</code>. Anonymous
								SQL requests are denied; the Svelte 5 console catalog and SQL editor fetch a local
								session token and then call the server.
							</p>

							<figure class="code-figure">
								<figcaption class="figure-bar">
									<span class="fig-label">Start the server</span>
									<button
										type="button"
										class={['copy-btn', { copied: copiedId === 's5a' }]}
										onclick={() => copyBlock('s5a', cmdStep5a)}
									>
										{copiedId === 's5a' ? 'Copied' : 'Copy'}
									</button>
								</figcaption>
								<pre><code>{cmdStep5a}</code></pre>
							</figure>

							<figure class="code-figure">
								<figcaption class="figure-bar">
									<span class="fig-label">In another terminal</span>
									<button
										type="button"
										class={['copy-btn', { copied: copiedId === 's5b' }]}
										onclick={() => copyBlock('s5b', cmdStep5b)}
									>
										{copiedId === 's5b' ? 'Copied' : 'Copy'}
									</button>
								</figcaption>
								<pre><code>{cmdStep5b}</code></pre>
							</figure>

							<figure class="code-figure output">
								<figcaption class="figure-bar">
									<span class="fig-label">Health check response</span>
								</figcaption>
								<pre><code>{outStep5b}</code></pre>
							</figure>

							<p class="step-note">
								The console opens on <code>localhost:5174</code>. Binding off localhost requires
								Authdog.
							</p>
						</li>

						<!-- Step 6 -->
						<li id="step-6" class="step-card">
							<div class="step-head">
								<span class="step-num">06</span>
								<h2 class="heading-h3">Go on</h2>
							</div>

							<ul class="bullet-list">
								<li>
									<code>scalake sql</code> without a query opens an interactive shell.
									<code>.help</code> lists available commands.
								</li>
								<li>
									<code>'folder/*.parquet'</code>, <code>'data.csv'</code>, and
									<code>'events.json'</code> can be queried the exact same way.
								</li>
								<li>
									<code>scalake sql -o open.parquet "select ..."</code> writes query output directly
									to a Parquet, CSV, or JSON file.
								</li>
								<li>
									<code>INSERT</code>, <code>UPDATE</code>, <code>DELETE</code>,
									<code>MERGE</code>, and <code>VERSION AS OF</code> work on named Iceberg tables.
								</li>
								<li>
									<code>OPTIMIZE</code> compacts small Parquet files, <code>ALTER TABLE</code>
									evolves columns safely, and <code>CREATE VIEW</code> saves named queries.
								</li>
							</ul>

							<figure class="code-figure">
								<figcaption class="figure-bar">
									<span class="fig-label">Write open notes to Parquet and read them back</span>
									<button
										type="button"
										class={['copy-btn', { copied: copiedId === 's6' }]}
										onclick={() => copyBlock('s6', cmdStep6)}
									>
										{copiedId === 's6' ? 'Copied' : 'Copy'}
									</button>
								</figcaption>
								<pre><code>{cmdStep6}</code></pre>
							</figure>

							<figure class="code-figure output">
								<figcaption class="figure-bar">
									<span class="fig-label">Answer</span>
								</figcaption>
								<pre><code>{outStep6}</code></pre>
							</figure>
						</li>
					</ol>
				</div>

				<div class="guide-footer-actions">
					<a class="btn btn-primary btn-lg" href={home}>
						<span aria-hidden="true">←</span>
						<span>Back to overview</span>
					</a>
					<a class="btn btn-secondary btn-lg" href="{repo}/blob/main/README.md#build-from-source">
						Build notes in README
					</a>
				</div>
			</div>
		</div>
	</section>
</main>

<style>
	.guide-hero-box {
		position: relative;
		overflow: hidden;
		padding-block: 3rem 3.25rem;
	}

	@media (min-width: 1024px) {
		.guide-hero-box {
			padding-block: 4rem 4.25rem;
		}
	}

	.guide-hero-canvas {
		position: absolute;
		inset: 0;
		opacity: 0.45;
		pointer-events: none;
		-webkit-mask-image: linear-gradient(90deg, transparent 25%, #000 100%);
		mask-image: linear-gradient(90deg, transparent 25%, #000 100%);
	}

	.guide-hero-content {
		position: relative;
		z-index: 1;
		max-width: 44rem;
	}

	.guide-breadcrumbs {
		display: inline-flex;
		align-items: center;
		gap: 0.45rem;
		font-family: var(--font-mono);
		font-size: 0.75rem;
		color: var(--muted-foreground);
		margin-bottom: 1.25rem;
	}

	.guide-breadcrumbs a:hover {
		color: var(--color-ink);
	}

	.guide-pill-row {
		display: flex;
		flex-wrap: wrap;
		align-items: center;
		gap: 0.625rem;
		margin-bottom: 1rem;
	}

	.source-pill {
		display: inline-flex;
		align-items: center;
		gap: 0.4rem;
		height: 1.65rem;
		padding-inline: 0.65rem;
		border-radius: var(--radius-pill);
		background: var(--color-pure);
		box-shadow: var(--shadow-ring);
		font-family: var(--font-mono);
		font-size: 0.73rem;
		color: var(--color-ink);
	}

	.source-dot {
		width: 6px;
		height: 6px;
		border-radius: 50%;
		background: var(--color-green);
	}

	.source-note {
		font-size: 0.8125rem;
		color: var(--muted-foreground);
	}

	.guide-title {
		margin-bottom: 1rem;
	}

	.guide-lead {
		font-size: var(--text-body-lg);
		line-height: 1.55;
		color: var(--muted-foreground);
	}

	.guide-meta {
		margin-top: 0.875rem;
		font-size: 0.8125rem;
		color: var(--muted-foreground);
	}

	.guide-meta a {
		color: var(--color-ink);
		text-decoration: underline;
		text-underline-offset: 3px;
		text-decoration-color: var(--line-strong);
	}

	.guide-meta a:hover {
		text-decoration-color: var(--color-blue);
	}

	.steps-frame-box {
		padding-block: 3.25rem 4.25rem;
	}

	.guide-layout {
		display: grid;
		gap: 2.5rem;
		align-items: start;
	}

	@media (min-width: 960px) {
		.guide-layout {
			grid-template-columns: 220px minmax(0, 1fr);
			gap: 3rem;
		}
	}

	.guide-toc {
		display: none;
	}

	@media (min-width: 960px) {
		.guide-toc {
			display: block;
			position: sticky;
			top: calc(83px + var(--announcement-h, 0px) + 1.5rem);
			padding: 1.125rem;
			border-radius: var(--radius-menu);
			border: 1px solid var(--line);
			background: var(--color-offwhite);
		}
	}

	.toc-heading {
		font-family: var(--font-mono);
		font-size: 0.72rem;
		font-weight: 600;
		color: var(--color-ink);
		margin-bottom: 0.75rem;
	}

	.guide-toc ol {
		display: flex;
		flex-direction: column;
		gap: 0.45rem;
	}

	.guide-toc a {
		display: block;
		font-size: 0.8125rem;
		color: var(--muted-foreground);
		padding: 0.25rem 0.4rem;
		border-radius: 6px;
		transition:
			color 150ms var(--ease-out),
			background-color 150ms var(--ease-out);
	}

	.guide-toc a:hover {
		color: var(--color-ink);
		background: var(--color-pure);
	}

	.steps-list {
		display: flex;
		flex-direction: column;
		gap: 2rem;
	}

	.step-card {
		padding: 1.75rem;
		border-radius: var(--radius-card);
		background: var(--color-pure);
		box-shadow: var(--shadow-card);
		display: flex;
		flex-direction: column;
		gap: 1rem;
	}

	.step-head {
		display: flex;
		align-items: center;
		gap: 0.75rem;
	}

	.step-num {
		display: inline-grid;
		width: 2rem;
		height: 2rem;
		place-items: center;
		border-radius: var(--radius-control);
		background: #eff6ff;
		color: var(--color-blue);
		font-family: var(--font-mono);
		font-size: 0.78rem;
		font-weight: 600;
		flex-shrink: 0;
	}

	.step-copy {
		font-size: 0.9375rem;
		line-height: 1.6;
		color: var(--muted-foreground);
	}

	.step-copy strong {
		color: var(--color-ink);
		font-weight: 550;
	}

	.step-copy code,
	.step-note code,
	.bullet-list code {
		font-size: 0.8125rem;
		padding: 0.1rem 0.35rem;
		border-radius: 4px;
		background: var(--color-offwhite);
		border: 1px solid var(--line);
		color: var(--color-ink);
	}

	.step-note {
		font-size: 0.8125rem;
		color: var(--muted-foreground);
	}

	.bullet-list {
		display: flex;
		flex-direction: column;
		gap: 0.6rem;
		padding-left: 0.25rem;
	}

	.bullet-list li {
		position: relative;
		padding-left: 1.1rem;
		font-size: var(--text-body);
		line-height: 1.55;
		color: var(--color-ink);
	}

	.bullet-list li::before {
		content: '';
		position: absolute;
		left: 0;
		top: 0.52rem;
		width: 5px;
		height: 5px;
		border-radius: 50%;
		background: var(--color-blue);
	}

	.code-figure {
		border-radius: var(--radius-field);
		border: 1px solid var(--line);
		background: var(--color-pure);
		overflow: hidden;
	}

	.code-figure.output {
		background: var(--color-offwhite);
	}

	.figure-bar {
		display: flex;
		align-items: center;
		justify-content: space-between;
		gap: 0.5rem;
		padding: 0.5rem 0.875rem;
		border-bottom: 1px solid var(--line);
		background: var(--color-offwhite);
	}

	.fig-label {
		font-family: var(--font-mono);
		font-size: 0.72rem;
		color: var(--muted-foreground);
	}

	.copy-btn {
		height: 1.5rem;
		padding-inline: 0.55rem;
		border-radius: 5px;
		border: 1px solid var(--line);
		background: var(--color-pure);
		font-family: var(--font-mono);
		font-size: 0.7rem;
		color: var(--color-nav-label);
		transition:
			background-color 150ms var(--ease-out),
			color 150ms var(--ease-out);
	}

	.copy-btn:hover {
		background: var(--color-grey);
		color: var(--color-ink);
	}

	.copy-btn.copied {
		color: var(--color-blue);
		border-color: var(--color-blue);
	}

	.code-figure pre {
		padding: 0.875rem 1rem;
		overflow-x: auto;
		font-size: 0.8125rem;
		line-height: 1.55;
		color: var(--color-ink);
	}

	.guide-footer-actions {
		margin-top: 2.75rem;
		padding-top: 2rem;
		border-top: 1px solid var(--line);
		display: flex;
		flex-wrap: wrap;
		gap: 0.75rem;
	}
</style>
