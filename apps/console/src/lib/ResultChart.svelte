<script lang="ts">
	import type { Result } from './api/index.ts';
	import Chart from './Chart.svelte';
	import { isNumber } from './ResultGrid.svelte';

	/** Draws one column of numbers against another column. */
	let { result }: { result: Result } = $props();

	const MOST = 200;
	const rows = $derived(result.rows.slice(0, MOST));
	const places = $derived(result.columns.map((column, at) => ({ ...column, at })));
	// The axis starts at zero, so columns with negative numbers cannot be drawn
	const numbers = $derived(
		places.filter((c) => isNumber(c.type) && !/_id$/.test(c.name) && rows.every((row) => Number(row[c.at]) >= 0))
	);

	let value = $state<number>();
	let name = $state<number>();
	const y = $derived(numbers.find((c) => c.at === value) ?? numbers[0]);
	const x = $derived(places.find((c) => c.at === name) ?? places.find((c) => /^(DATE|TIMESTAMP|VARCHAR)/.test(c.type)) ?? places[0]);
	const trend = $derived({
		times: rows.map((row) => String(row[x.at] ?? 'null')),
		series: y ? [{ name: y.name, values: rows.map((row) => (row[y.at] === null ? null : Number(row[y.at]))) }] : []
	});
</script>

<div class="chart">
	{#if y && rows.length}
		<div class="filters">
			<label>
				Values
				<select value={y.at} onchange={(event) => (value = Number(event.currentTarget.value))}>
					{#each numbers as column (column.at)}<option value={column.at}>{column.name}</option>{/each}
				</select>
			</label>
			<label>
				Names
				<select value={x.at} onchange={(event) => (name = Number(event.currentTarget.value))}>
					{#each places as column (column.at)}<option value={column.at}>{column.name}</option>{/each}
				</select>
			</label>
		</div>
		<Chart title="{y.name} by {x.name}" show="columns" {trend} first={x.name} />
		{#if result.rows.length > MOST}<p class="soft">The first {MOST} rows.</p>{/if}
	{:else}
		<p class="soft">These rows have no column of numbers from zero up to draw.</p>
	{/if}
</div>

<style>
	.chart {
		overflow: auto;
		padding: 0 0.9rem 0.9rem;
	}
</style>
