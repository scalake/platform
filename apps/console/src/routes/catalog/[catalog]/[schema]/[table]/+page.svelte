<script lang="ts">
	import { goto } from '$app/navigation';
	import { resolve } from '$app/paths';
	import { fullName } from '#lib/api/index.ts';
	import { editor } from '#lib/editor.svelte.ts';
	import Icon from '#lib/Icon.svelte';
	import ResultGrid from '#lib/ResultGrid.svelte';
	import type { PageProps } from './$types';

	let { data }: PageProps = $props();
	const table = $derived(data.table);

	function query() {
		editor.open(`SELECT * FROM ${fullName(table)} LIMIT 100`);
		goto(resolve('/sql'));
	}
</script>

<svelte:head><title>{table.table} · Scalake</title></svelte:head>

<p class="soft">{table.catalog} / {table.schema}</p>
<div class="title">
	<h1>{table.table}</h1>
	<button class="button" type="button" onclick={query}><Icon name="sql" />Query</button>
</div>
<p>{table.comment}</p>

<h2>Columns</h2>
<table>
	<thead><tr><th scope="col">Name</th><th scope="col">Type</th></tr></thead>
	<tbody>
		{#each table.columns as column (column.name)}
			<tr><td>{column.name}</td><td class="type">{column.type}</td></tr>
		{/each}
	</tbody>
</table>

<h2>Sample rows</h2>
<ResultGrid result={table.sample} label="Sample rows" />

<style>
	.title {
		display: flex;
		align-items: center;
		justify-content: space-between;
		gap: 1rem;
		margin-bottom: 0.25rem;
	}

	h2 {
		margin: 1.75rem 0 0.5rem;
	}

	table {
		width: 100%;
		max-width: 40rem;
	}

	th {
		color: var(--soft);
		font-weight: 500;
	}

	.type {
		font: 400 0.8125rem var(--mono);
	}
</style>
