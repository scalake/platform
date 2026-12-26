<script lang="ts">
	import { resolve } from '$app/paths';
	import type { TableSummary } from '#lib/api/index.ts';
	import Bars from '#lib/Bars.svelte';
	import type { PageProps } from './$types';

	let { data }: PageProps = $props();

	const href = ({ catalog, schema, table }: TableSummary) =>
		resolve('/catalog/[catalog]/[schema]/[table]', { catalog, schema, table });
	const ranked = (key: 'rows' | 'reads') =>
		data.tables
			.map((t) => ({ name: `${t.schema}.${t.table}`, value: t[key], href: href(t) }))
			.toSorted((a, b) => b.value - a.value);
</script>

<svelte:head><title>Catalog · Scalake</title></svelte:head>

<h1>Catalog</h1>
<p class="lead">Choose a table to see its columns and rows.</p>

<div class="cards">
	<section class="card"><h2>Queries that read it, last 24 hours</h2><Bars rows={ranked('reads')} /></section>
	<section class="card"><h2>Rows</h2><Bars rows={ranked('rows')} /></section>
</div>

<div class="scroll-x">
	<table class="list">
		<thead>
			<tr>
				<th scope="col">Table</th><th scope="col">Comment</th>
				<th class="number" scope="col">Columns</th><th class="number" scope="col">Rows</th>
			</tr>
		</thead>
		<tbody>
			{#each data.tables as table (`${table.schema}.${table.table}`)}
				<tr>
					<td><a href={href(table)}>{table.schema}.{table.table}</a></td>
					<td>{table.comment}</td>
					<td class="number">{table.columns}</td>
					<td class="number">{table.rows}</td>
				</tr>
			{/each}
		</tbody>
	</table>
</div>
