<script lang="ts">
	import { resolve } from '$app/paths';
	import Chart from '#lib/Chart.svelte';
	import { format, quantile } from '#lib/format.ts';
	import Icon from '#lib/Icon.svelte';
	import { duration, perHour } from '#lib/queries.ts';
	import { stateColors } from '#lib/runs.ts';
	import Stat from '#lib/Stat.svelte';
	import type { PageProps } from './$types';

	let { data }: PageProps = $props();

	const failed = $derived(data.history.filter((q) => q.state === 'failed').length);
	const problems = $derived([
		...data.jobs
			.filter((job) => job.error)
			.map((job) => ({ name: job.name, error: job.error, href: resolve('/jobs') })),
		...data.ingestion.sources
			.filter((source) => source.error)
			.map((source) => ({ name: source.name, error: source.error, href: resolve('/ingestion') }))
	]);
	const perHourTrend = $derived(perHour(data.history));
</script>

<svelte:head><title>Home · Scalake</title></svelte:head>

<div class="page">
	<h1>Home</h1>
	<ul class="starts">
		<li>
			<a href={resolve('/sql')}><Icon name="sql" /><span><b>Write a query</b>Open the SQL editor.</span></a>
		</li>
		<li>
			<a href={resolve('/catalog')}>
				<Icon name="catalog" /><span><b>Browse the catalog</b>Find a table and look at its rows.</span>
			</a>
		</li>
		<li>
			<a href={resolve('/dashboards')}>
				<Icon name="dashboards" /><span><b>See the dashboards</b>Sales and visits at a glance.</span>
			</a>
		</li>
	</ul>

	<div class="stats">
		<Stat label="Queries" value={format(data.history.length)} note="last 24 hours, {failed} failed" />
		<Stat label="Median duration" value={format(quantile(data.history.map(duration), 0.5), 'ms')} note="last 24 hours" />
		<Stat label="Jobs" value={format(data.jobs.length)} note="{data.jobs.filter((j) => j.error).length} failed last time" />
		<Stat label="Tables" value={format(data.tables.length)} note="in the catalog" />
	</div>

	{#if problems.length}
		<h2 class="section">Needs attention</h2>
		{#each problems as problem (problem.name)}
			<p class="alert"><a href={problem.href}>{problem.name}</a>: {problem.error}</p>
		{/each}
	{/if}

	<div class="cards">
		<Chart title="Queries in each hour" show="columns" trend={perHourTrend} colors={stateColors} />
		<section class="card">
			<h2>Tables</h2>
			<div class="scroll-x">
				<table class="list">
					<thead>
						<tr><th scope="col">Name</th><th scope="col">Schema</th><th class="number" scope="col">Queries, 24 h</th></tr>
					</thead>
					<tbody>
						{#each data.tables as { catalog, schema, table, reads } (`${schema}.${table}`)}
							<tr>
								<td><a href={resolve('/catalog/[catalog]/[schema]/[table]', { catalog, schema, table })}>{table}</a></td>
								<td>{catalog}.{schema}</td>
								<td class="number">{reads}</td>
							</tr>
						{/each}
					</tbody>
				</table>
			</div>
		</section>
	</div>
</div>

<style>
	.starts {
		display: grid;
		grid-template-columns: repeat(auto-fit, minmax(15rem, 1fr));
		gap: 1rem;
		margin: 1.25rem 0;
	}

	.starts a {
		display: flex;
		gap: 0.75rem;
		padding: 1rem;
		border: 1px solid var(--rule);
		border-radius: 6px;
		color: inherit;
		text-decoration: none;
	}

	.starts a:hover {
		border-color: var(--accent);
	}

	b {
		display: block;
		font-weight: 600;
	}
</style>
