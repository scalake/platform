<script lang="ts">
	import { resolve } from '$app/paths';
	import Bars from '#lib/Bars.svelte';
	import Chart from '#lib/Chart.svelte';
	import { format, sum } from '#lib/format.ts';
	import Stat from '#lib/Stat.svelte';
	import type { PageProps } from './$types';

	let { data }: PageProps = $props();

	let chosen = $state('');

	const model = $derived(data.models.find((m) => m.name === chosen) ?? data.models[0]);
	const stages = { serving: 'Serving', testing: 'Testing', retired: 'Retired' };
	const served = $derived(model.versions.find((v) => v.stage === 'serving'));
</script>

<svelte:head><title>Models · Scalake</title></svelte:head>

<div class="page">
	<h1>Models</h1>
	<p class="lead">Registered models, their versions, and the ones being served.</p>

	<div class="scroll-x">
		<table class="list">
			<thead>
				<tr>
					<th scope="col">Name</th><th scope="col">Comment</th><th scope="col">Owner</th>
					<th class="number" scope="col">Versions</th><th scope="col">Serving</th>
				</tr>
			</thead>
			<tbody>
				{#each data.models as item (item.name)}
					{const version = $derived(item.versions.find((v) => v.stage === 'serving'))}
					<tr class={{ chosen: item === model }}>
						<td>
							<button class="pick" type="button" aria-pressed={item === model} onclick={() => (chosen = item.name)}>
								{item.name}
							</button>
						</td>
						<td>{item.comment}</td>
						<td>{item.owner}</td>
						<td class="number">{item.versions.length}</td>
						<td>{version ? `Version ${version.version}` : 'Not served'}</td>
					</tr>
				{/each}
			</tbody>
		</table>
	</div>

	<h2 class="section">{model.name}</h2>
	{#if model.serving && served}
		{const latency = $derived(model.serving.latency.series.map((s) => s.values[s.values.length - 1] ?? 0))}
		<div class="stats">
			<Stat label="Requests" value={format(sum(model.serving.requests.series[0].values))} note="last 24 hours" />
			<Stat label="Median answer" value={format(latency[0], 'ms')} note="in the last hour" />
			<Stat label="Accuracy" value={format(served.accuracy, '%')} note="version {served.version}" />
		</div>
		<div class="cards">
			<Chart title="Requests in each hour" trend={model.serving.requests} />
			<Chart title="Time to answer" unit="ms" trend={model.serving.latency} />
		</div>
	{:else}
		<p class="lead">No version of this model is served.</p>
	{/if}

	<div class="cards">
		<section class="card">
			<h2>Versions</h2>
			<div class="scroll-x">
				<table class="list">
					<thead>
						<tr>
							<th class="number" scope="col">Version</th><th scope="col">Stage</th>
							<th scope="col">From run</th><th scope="col">Created</th>
						</tr>
					</thead>
					<tbody>
						{#each model.versions as version (version.version)}
							<tr>
								<td class="number">{version.version}</td>
								<td>{stages[version.stage]}</td>
								<td><a href={resolve('/experiments')}>{version.run}</a></td>
								<td>{version.created}</td>
							</tr>
						{/each}
					</tbody>
				</table>
			</div>
		</section>
		<section class="card">
			<h2>Accuracy by version</h2>
			<Bars unit="%" max={100} rows={model.versions.map((v) => ({ name: `Version ${v.version}`, value: v.accuracy }))} />
		</section>
	</div>
</div>
