<script lang="ts">
	import Bars from '#lib/Bars.svelte';
	import Chart from '#lib/Chart.svelte';
	import Graph from '#lib/Graph.svelte';
	import { byState, stateColors } from '#lib/runs.ts';
	import Status from '#lib/Status.svelte';
	import type { PageProps } from './$types';

	let { data }: PageProps = $props();

	let chosen = $state('');

	const pipeline = $derived(data.pipelines.find((p) => p.name === chosen) ?? data.pipelines[0]);
	const last = $derived(pipeline.runs[pipeline.runs.length - 1]);
	const broken = $derived(
		pipeline.checks.filter((c) => c.broken).map((c) => ({ name: `${c.table}: ${c.rule}`, value: c.broken }))
	);
</script>

<svelte:head><title>Pipelines · Scalake</title></svelte:head>

<div class="page">
	<h1>Pipelines</h1>
	<p class="lead">Tables defined in SQL or Python, updated in the right order.</p>

	<div class="filters">
		<label>
			Pipeline
			<select value={pipeline.name} onchange={(event) => (chosen = event.currentTarget.value)}>
				{#each data.pipelines as { name } (name)}<option>{name}</option>{/each}
			</select>
		</label>
	</div>
	<p class="now"><Status state={last.state} /> <span class="soft">Started {last.started} · Owned by {pipeline.owner}</span></p>

	<section class="card">
		<h2>Tables</h2>
		<Graph label="Tables of {pipeline.name}" steps={pipeline.steps} />
	</section>

	<div class="cards">
		<Chart title="Duration of each update" show="columns" unit="s" trend={byState(pipeline.runs)} colors={stateColors} first="Started" />
		<section class="card">
			<h2>Rows that broke a rule</h2>
			<Bars rows={broken} />
		</section>
	</div>

	<h2 class="section">Rules</h2>
	<div class="scroll-x">
		<table class="list">
			<thead>
				<tr>
					<th scope="col">Table</th><th scope="col">Rule</th>
					<th class="number" scope="col">Rows</th><th class="number" scope="col">Broke it</th>
				</tr>
			</thead>
			<tbody>
				{#each pipeline.checks as check (`${check.table} ${check.rule}`)}
					<tr>
						<td>{check.table}</td>
						<td><code>{check.rule}</code></td>
						<td class="number">{check.rows.toLocaleString('en')}</td>
						<td class="number">{check.broken.toLocaleString('en')}</td>
					</tr>
				{/each}
			</tbody>
		</table>
	</div>
</div>

<style>
	.now {
		margin-bottom: 1rem;
	}

	code {
		font: 400 0.8125rem var(--mono);
	}
</style>
