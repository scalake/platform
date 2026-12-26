<script lang="ts">
	import type { Unit } from './api/index.ts';
	import { format } from './format.ts';

	/** Compares names by one number each. Every number is written out. */
	let {
		rows,
		unit = '',
		max
	}: { rows: { name: string; value: number; href?: string }[]; unit?: Unit; max?: number } = $props();

	const most = $derived(max ?? Math.max(...rows.map((r) => r.value), 1));
</script>

<ul>
	{#each rows as row (row.name)}
		<li>
			<span class="name" title={row.name}>
				{#if row.href}<a href={row.href}>{row.name}</a>{:else}{row.name}{/if}
			</span>
			<span class="track">
				<span class="bar" style:width="{(row.value / most) * 100}%"></span>
				<span class="value">{format(row.value, unit)}</span>
			</span>
		</li>
	{/each}
</ul>

<style>
	ul {
		display: grid;
		gap: 0.3rem;
	}

	li {
		display: grid;
		grid-template-columns: minmax(6rem, 30%) minmax(0, 1fr);
		align-items: center;
		gap: 0.75rem;
	}

	.name {
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}

	.track {
		display: flex;
		align-items: center;
		gap: 0.5rem;
		padding-right: 4.5rem;
	}

	.bar {
		flex: none;
		height: 14px;
		min-width: 1px;
		border-radius: 0 4px 4px 0;
		background: var(--chart-1);
	}

	li:hover .bar {
		filter: brightness(1.12);
	}

	.value {
		margin-right: -4.5rem;
		font-size: 0.8125rem;
		font-variant-numeric: tabular-nums;
		white-space: nowrap;
	}
</style>
