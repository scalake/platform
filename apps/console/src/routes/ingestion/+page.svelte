<script lang="ts">
	import { resolve } from '$app/paths';
	import Bars from '#lib/Bars.svelte';
	import Chart from '#lib/Chart.svelte';
	import { format, sum } from '#lib/format.ts';
	import Stat from '#lib/Stat.svelte';
	import Status from '#lib/Status.svelte';
	import type { PageProps } from './$types';

	let { data }: PageProps = $props();

	const sources = $derived(data.ingestion.sources);
	const latest = $derived(sources.toSorted((a, b) => b.lag - a.lag)[0]);

	function href(target: string) {
		const [catalog, schema, table] = target.split('.');
		return resolve('/catalog/[catalog]/[schema]/[table]', { catalog, schema, table });
	}
</script>

<svelte:head><title>Data ingestion · Scalake</title></svelte:head>

<div class="page">
	<h1>Data ingestion</h1>
	<p class="lead">Tables filled from files, Kafka, Postgres and MySQL.</p>

	{#each sources.filter((s) => s.error) as source (source.name)}
		<p class="alert"><b>{source.name}</b>: {source.error}</p>
	{/each}
	<div class="stats">
		<Stat label="Rows added" value={format(sum(sources.map((s) => s.rows)))} note="last 24 hours" />
		<Stat label="Sources" value={format(sources.length)} note="{sources.filter((s) => s.state === 'failed').length} failed" />
		<Stat label="Furthest behind" value={format(latest.lag, 's')} note={latest.name} />
	</div>

	<div class="scroll-x">
		<table class="list">
			<thead>
				<tr>
					<th scope="col">Source</th><th scope="col">Kind</th><th scope="col">State</th><th scope="col">Fills</th>
					<th class="number" scope="col">Behind by</th><th class="number" scope="col">Rows, 24 h</th>
				</tr>
			</thead>
			<tbody>
				{#each sources as source (source.name)}
					<tr>
						<td>{source.name}</td>
						<td>{source.kind}</td>
						<td><Status state={source.state} /></td>
						<td><a href={href(source.target)}>{source.target}</a></td>
						<td class="number">{format(source.lag, 's')}</td>
						<td class="number">{source.rows.toLocaleString('en')}</td>
					</tr>
				{/each}
			</tbody>
		</table>
	</div>

	<div class="cards">
		<Chart title="Rows added in each hour" show="columns" trend={data.ingestion.rows} />
		<section class="card">
			<h2>Rows added by source, last 24 hours</h2>
			<Bars rows={sources.map((s) => ({ name: s.name, value: s.rows })).toSorted((a, b) => b.value - a.value)} />
		</section>
	</div>

	<!-- One axis each: seconds would vanish beside hours -->
	<h2 class="section">How far each table is behind</h2>
	<div class="cards small">
		{#each data.ingestion.lag.series as series, i (series.name)}
			<Chart
				title={series.name}
				unit="s"
				height={130}
				trend={{ times: data.ingestion.lag.times, series: [series] }}
				colors={{ [series.name]: `var(--chart-${i + 1})` }}
			/>
		{/each}
	</div>
</div>

<style>
	.small {
		grid-template-columns: repeat(auto-fit, minmax(min(100%, 18rem), 1fr));
	}

	b {
		font-weight: 600;
	}
</style>
