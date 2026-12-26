<script lang="ts">
	import { goto } from '$app/navigation';
	import { resolve } from '$app/paths';
	import Bars from '#lib/Bars.svelte';
	import Chart from '#lib/Chart.svelte';
	import { editor } from '#lib/editor.svelte.ts';
	import { sum } from '#lib/format.ts';
	import Icon from '#lib/Icon.svelte';
	import type { PageProps } from './$types';

	let { data }: PageProps = $props();

	let chosen = $state('');
	let filter = $state('');

	const shown = $derived(
		data.queries.filter((q) => `${q.folder} ${q.name} ${q.sql}`.toLowerCase().includes(filter.trim().toLowerCase()))
	);
	const query = $derived(data.queries.find((q) => q.name === chosen) ?? data.queries[0]);
	const runs = $derived(
		data.queries
			.map((q) => ({ name: q.name, value: sum(q.runs.series[0].values) }))
			.toSorted((a, b) => b.value - a.value)
	);

	function open() {
		editor.open(query.sql);
		goto(resolve('/sql'));
	}
</script>

<svelte:head><title>Queries · Scalake</title></svelte:head>

<div class="page">
	<h1>Queries</h1>
	<p class="lead">Saved queries. Choose one to see what it does.</p>

	<div class="filters">
		<label>Filter<input type="search" placeholder="Name, folder or SQL" bind:value={filter} /></label>
	</div>
	<div class="scroll-x">
		<table class="list">
			<thead>
				<tr>
					<th scope="col">Name</th><th scope="col">Comment</th><th scope="col">Folder</th>
					<th scope="col">Owner</th><th scope="col">Changed</th>
				</tr>
			</thead>
			<tbody>
				{#each shown as item (item.name)}
					<tr class={{ chosen: item === query }}>
						<td>
							<button class="pick" type="button" aria-pressed={item === query} onclick={() => (chosen = item.name)}>
								{item.name}
							</button>
						</td>
						<td>{item.comment}</td>
						<td>{item.folder}</td>
						<td>{item.owner}</td>
						<td>{item.changed}</td>
					</tr>
				{:else}
					<tr><td colspan="5">No query matches.</td></tr>
				{/each}
			</tbody>
		</table>
	</div>

	<div class="title">
		<h2>{query.name}</h2>
		<button class="button" type="button" onclick={open}><Icon name="sql" />Open in the editor</button>
	</div>
	<pre>{query.sql}</pre>
	<div class="cards">
		<Chart title="Runs of {query.name} on each day" show="columns" trend={query.runs} first="Day" />
		<section class="card"><h2>Runs of every query, last 14 days</h2><Bars rows={runs} /></section>
	</div>
</div>

<style>
	.title {
		display: flex;
		align-items: center;
		justify-content: space-between;
		gap: 1rem;
		margin: 1.75rem 0 0.5rem;
	}

	pre {
		overflow-x: auto;
		margin: 0;
		padding: 0.8rem;
		border-radius: 6px;
		background: var(--sunken);
		font: 400 0.8125rem/1.6 var(--mono);
	}
</style>
