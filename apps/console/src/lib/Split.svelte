<script lang="ts">
	import type { Unit } from './api/index.ts';
	import { format, sum } from './format.ts';

	/** One whole and its parts, at most six. */
	let { parts, unit = '', label }: { parts: { name: string; value: number }[]; unit?: Unit; label: string } = $props();

	const all = $derived(sum(parts.map((p) => p.value)) || 1);
</script>

<div class="split">
	<div class="bar" aria-hidden="true">
		{#each parts as part, i (part.name)}
			{#if part.value > 0}
				<span
					title="{part.name}: {format(part.value, unit)}"
					style:flex-grow={part.value}
					style:background="var(--chart-{i + 1})"
				></span>
			{/if}
		{/each}
	</div>
	<ul aria-label={label}>
		{#each parts as part, i (part.name)}
			<li>
				<span class="key" style:background="var(--chart-{i + 1})"></span>
				<span class="soft">{part.name}</span>
				{format(part.value, unit)}
				<span class="soft">({Math.round((part.value / all) * 100)}%)</span>
			</li>
		{/each}
	</ul>
</div>

<style>
	.bar {
		display: flex;
		gap: 2px;
		height: 8px;
		overflow: hidden;
		border-radius: 4px;
	}

	.bar span {
		flex: 0 0 0;
		min-width: 2px;
	}

	ul {
		display: flex;
		flex-wrap: wrap;
		gap: 0.25rem 1.25rem;
		margin-top: 0.6rem;
		font-size: 0.8125rem;
	}

	.key {
		display: inline-block;
		width: 8px;
		height: 8px;
		border-radius: 2px;
	}
</style>
