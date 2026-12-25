<script lang="ts">
	import { onMount } from 'svelte';
	import { resolve } from '$app/paths';
	import { startMotion } from '#lib/motion';

	const capabilities = [
		{
			index: '01',
			title: 'Query the words',
			copy: 'Filter by frontmatter, headings, links, code blocks, or full text. Markdown becomes structured without losing what makes it simple.',
		},
		{
			index: '02',
			title: 'Keep the files',
			copy: 'Your lake stays plain Markdown in S3-compatible storage. No proprietary index, no migration, and no second source of truth.',
		},
		{
			index: '03',
			title: 'Scale the question',
			copy: 'Run the same query over one folder or millions of documents. Scalake handles the scan, pruning, and parallel execution.',
		},
	];

	const resultRows = [
		{ path: 'research/iceberg.md', title: 'Open table formats', score: '0.98' },
		{ path: 'notes/duckdb.md', title: 'Local analytics at scale', score: '0.94' },
		{ path: 'docs/storage.md', title: 'The object store is the lake', score: '0.91' },
	];

	const featuredDocs = [
		{ id: '0042', title: '# The AI Knowledge Database', status: 'published' },
		{ id: '0187', title: '# Query the folder as SQL', status: 'indexed' },
		{ id: '0901', title: '# Keep the files plain', status: 'synced' },
		{ id: '0314', title: '# Scale the question', status: 'scanned' },
	];

	onMount(startMotion);
</script>

<svelte:head>
	<title>Scalake — The AI Knowledge Database</title>
	<meta name="description" content="Scalake is the AI Knowledge Database for Markdown lakes." />
</svelte:head>

<header>
	<a class="brand" href={resolve('/')} aria-label="Scalake home">
		<span class="brand-mark">S</span>
		<span>scalake</span>
	</a>
	<nav aria-label="Primary navigation">
		<a href="#language">Language</a>
		<a href="#principles">Principles</a>
	</nav>
	<a class="header-cta" href="https://id.scalake.com/signup">Join the beta <span>↗</span></a>
</header>

<main>
	<section class="hero">
		<div class="hero-copy">
			<p class="eyebrow"><span></span> Query engine for Markdown</p>
			<h1>the AI Knowledge<br /><em>Database.</em></h1>
			<p class="hero-lead">
				Turn millions of text files into one queryable surface.
				Ask in SQL. Keep everything open.
			</p>
			<div class="hero-actions">
				<a class="button primary" href="mailto:hello@scalake.com">Start querying</a>
				<a class="button secondary" href="#language">See the language ↓</a>
			</div>
		</div>

		<div class="lake" aria-label="Markdown documents forming a queryable lake">
			<div class="lake-label label-source">S3 / MARKDOWN</div>
			<div class="lake-label label-scale">1,204,882 FILES</div>
			<div class="document document-a">
				<span>#</span><i></i><i></i><i></i>
			</div>
			<div class="document document-b">
				<span>##</span><i></i><i></i><i></i>
			</div>
			<div class="document document-c">
				<span>---</span><i></i><i></i><i></i>
			</div>
			<div class="document document-d">
				<span>```</span><i></i><i></i><i></i>
			</div>
			<div class="carousel" data-carousel>
				{#each featuredDocs as doc, index (doc.id)}
					<article
						class={['document', 'document-focus', { 'is-active': index === 0 }]}
						data-slide
						aria-hidden={index === 0 ? 'false' : 'true'}
					>
						<div class="doc-meta">MARKDOWN / {doc.id}</div>
						<strong>{doc.title}</strong>
						<i></i><i></i><i></i><i></i>
						<small>status: {doc.status}</small>
					</article>
				{/each}
			</div>
			<div class="query-node">?</div>
			<div class="lake-grid"></div>
		</div>
	</section>

	<section class="statement" aria-label="Product statement" data-statement>
		<ol class="statement-steps">
			<li class="statement-step" data-step style="--i: 0">
				<span class="step-index">01</span>
				<span class="step-label">
					Markdown in.
					<svg class="step-draw" viewBox="0 0 120 12" preserveAspectRatio="none" aria-hidden="true">
						<path d="M1 7
							C 6 3, 9 10, 14 6
							C 18 3, 19 9, 24 8
							C 31 6, 33 2, 39 5
							C 44 8, 48 11, 54 7
							C 59 3, 63 9, 70 6
							C 76 3, 78 10, 85 8
							C 91 5, 95 2, 101 6
							C 106 9, 111 4, 118 7" pathLength="1"></path>
					</svg>
				</span>
			</li>
			<li class="statement-sep" aria-hidden="true" data-sep style="--i: 1">
				<span></span>
				<em>→</em>
			</li>
			<li class="statement-step" data-step style="--i: 2">
				<span class="step-index">02</span>
				<span class="step-label">
					SQL through.
					<svg class="step-draw" viewBox="0 0 120 12" preserveAspectRatio="none" aria-hidden="true">
						<path d="M2 6
							C 5 10, 11 2, 17 7
							C 21 11, 25 4, 29 5
							C 35 7, 38 11, 44 6
							C 49 2, 52 9, 58 8
							C 65 6, 67 1, 73 5
							C 78 9, 84 11, 90 6
							C 95 2, 98 8, 105 7
							C 110 5, 114 10, 119 6" pathLength="1"></path>
					</svg>
				</span>
			</li>
			<li class="statement-sep" aria-hidden="true" data-sep style="--i: 3">
				<span></span>
				<em>→</em>
			</li>
			<li class="statement-step" data-step style="--i: 4">
				<span class="step-index">03</span>
				<span class="step-label">
					Answers out.
					<svg class="step-draw" viewBox="0 0 120 12" preserveAspectRatio="none" aria-hidden="true">
						<path d="M1 8
							C 7 4, 10 11, 16 5
							C 20 1, 23 9, 28 7
							C 34 4, 40 11, 46 6
							C 50 3, 53 10, 59 9
							C 66 7, 69 2, 75 6
							C 81 11, 86 3, 92 5
							C 97 8, 102 11, 108 6
							C 112 3, 116 9, 119 7" pathLength="1"></path>
					</svg>
				</span>
			</li>
		</ol>
	</section>

	<section class="language" id="language">
		<div class="section-intro">
			<p class="section-label">THE LANGUAGE / 01</p>
			<h2>Ask the lake<br />a precise question.</h2>
			<p>
				Files, frontmatter, and content are exposed as familiar columns.
				One query works locally and at lake scale.
			</p>
		</div>

		<div class="query-window">
			<div class="query-bar">
				<div class="window-dots"><i></i><i></i><i></i></div>
				<span>query.sql</span>
				<kbd>⌘ ↵</kbd>
			</div>
			<pre><code><span class="muted">-- Search every Markdown file in the lake</span>
<span class="keyword">SELECT</span> path, title, score
<span class="keyword">FROM</span> markdown(<span class="string">'s3://knowledge/**/*.md'</span>)
<span class="keyword">WHERE</span> content <span class="operator">MATCHES</span> <span class="string">'open analytics'</span>
<span class="keyword">ORDER BY</span> score <span class="keyword">DESC</span>
<span class="keyword">LIMIT</span> 3;</code></pre>
			<div class="result">
				<div class="result-head">
					<span>path</span><span>title</span><span>score</span>
				</div>
				{#each resultRows as row (row.path)}
					<div class="result-row">
						<span>{row.path}</span><span>{row.title}</span><span>{row.score}</span>
					</div>
				{/each}
			</div>
			<div class="query-status">
				<span><i></i> Query complete</span>
				<span>1.2M files · 184ms</span>
			</div>
		</div>
	</section>

	<section class="scale-strip">
		<div>
			<strong>01</strong>
			<span>query language</span>
		</div>
		<div>
			<strong>∞</strong>
			<span>Markdown files</span>
		</div>
		<div>
			<strong>00</strong>
			<span>format migrations</span>
		</div>
	</section>

	<section class="principles" id="principles">
		<div class="principles-heading">
			<p class="section-label">PRINCIPLES / 02</p>
			<h2>A lake should feel<br />like a folder.</h2>
		</div>
		<div class="capability-list">
			{#each capabilities as capability (capability.index)}
				<article>
					<span>{capability.index}</span>
					<h3>{capability.title}</h3>
					<p>{capability.copy}</p>
				</article>
			{/each}
		</div>
	</section>

	<section class="architecture" data-architecture>
		<div class="architecture-pin" data-architecture-pin>
			<div class="architecture-frame">
				<div class="architecture-copy">
					<p class="section-label">THE STACK / 03</p>
					<h2>Plain files.<br />Serious engine.</h2>
					<p>
						Scalake sits directly above your object store. DuckDB executes the
						query. Iceberg keeps large collections organized. Markdown remains
						the interface humans can read.
					</p>
				</div>
				<div class="stack" aria-label="Scalake architecture" data-stack>
					<article class="stack-layer stack-query is-visible" data-card="0" data-depth="0.25">
						<div class="tile-shine" aria-hidden="true"></div>
						<div class="tile-grain" aria-hidden="true"></div>
						<header class="tile-meta">
							<span>01</span>
							<em>LIVE</em>
						</header>
						<div class="tile-body">
							<strong>QUERY</strong>
							<small>SQL</small>
						</div>
						<div class="tile-lines" aria-hidden="true"><i></i><i></i><i></i></div>
					</article>
					<article class="stack-layer stack-engine" data-card="1" data-depth="0.55">
						<div class="tile-shine" aria-hidden="true"></div>
						<div class="tile-grain" aria-hidden="true"></div>
						<header class="tile-meta">
							<span>02</span>
							<em>CORE</em>
						</header>
						<div class="tile-body">
							<strong>SCALAKE</strong>
							<small>DUCKDB + ICEBERG</small>
						</div>
						<div class="tile-lines" aria-hidden="true"><i></i><i></i><i></i></div>
					</article>
					<article class="stack-layer stack-data" data-card="2" data-depth="0.9">
						<div class="tile-shine" aria-hidden="true"></div>
						<div class="tile-grain" aria-hidden="true"></div>
						<header class="tile-meta">
							<span>03</span>
							<em>STORE</em>
						</header>
						<div class="tile-body">
							<strong>MARKDOWN LAKE</strong>
							<small>S3 + COMPATIBLE</small>
						</div>
						<div class="tile-lines" aria-hidden="true"><i></i><i></i><i></i></div>
					</article>
				</div>
			</div>
		</div>
	</section>

	<section class="closing">
		<p class="eyebrow"><span></span> Private beta</p>
		<h2>Bring the lake.<br /><em>Ask anything.</em></h2>
		<a class="button closing-button" href="mailto:hello@scalake.com">
			Join the beta <span>↗</span>
		</a>
	</section>
</main>

<footer>
	<a class="brand" href={resolve('/')}>
		<span class="brand-mark">S</span>
		<span>scalake</span>
	</a>
	<p>The AI Knowledge Database.</p>
	<div>
		<a href="mailto:hello@scalake.com">hello@scalake.com</a>
		<span>© 2026</span>
	</div>
</footer>
