<script lang="ts">
	import type { Step } from './api/index.ts';
	import Status from './Status.svelte';

	/** Steps from left to right, each after those it waits for. */
	let { steps, label }: { steps: Step[]; label: string } = $props();

	const WIDE = 204;
	const HIGH = 62;
	const ACROSS = 48;
	const DOWN = 14;

	const placed = $derived.by(() => {
		const columns = new Map<string, number>();
		const filled: number[] = [];
		return steps.map((step) => {
			const column = Math.max(-1, ...step.after.map((name) => columns.get(name) ?? -1)) + 1;
			columns.set(step.name, column);
			const row = filled[column] ?? 0;
			filled[column] = row + 1;
			return { ...step, x: column * (WIDE + ACROSS), y: row * (HIGH + DOWN) };
		});
	});
	const width = $derived(Math.max(...placed.map((s) => s.x)) + WIDE);
	const height = $derived(Math.max(...placed.map((s) => s.y)) + HIGH);
	const edges = $derived(
		placed.flatMap((to) =>
			placed
				.filter((from) => to.after.includes(from.name))
				.map((from) => {
					const [x1, y1, x2, y2] = [from.x + WIDE, from.y + HIGH / 2, to.x, to.y + HIGH / 2];
					// Turns in the last gap, so that it passes behind no step of its own row
					const turn = x2 - ACROSS / 2;
					return `M${x1},${y1}H${turn - 8}C${turn + 6},${y1} ${turn - 6},${y2} ${turn + 8},${y2}H${x2 - 1}m-5,-4l5,4l-5,4`;
				})
		)
	);
</script>

<!-- A region that scrolls must be reachable with the keyboard -->
<!-- svelte-ignore a11y_no_noninteractive_tabindex -->
<div class="scroll-x" role="region" aria-label={label} tabindex="0">
	<div class="graph" style:width="{width}px" style:height="{height}px">
		<svg {width} {height} aria-hidden="true">
			{#each edges as edge, i (i)}<path d={edge} />{/each}
		</svg>
		<ul>
			{#each placed as step (step.name)}
				<li style:left="{step.x}px" style:top="{step.y}px" style:width="{WIDE}px" style:height="{HIGH}px">
					<b title={step.name}>{step.name}</b>
					<span class="row"><Status state={step.state} /><span class="soft">{step.detail}</span></span>
					{#if step.after.length}<span class="hidden">, after {step.after.join(' and ')}</span>{/if}
				</li>
			{/each}
		</ul>
	</div>
</div>

<style>
	.graph {
		position: relative;
	}

	svg {
		position: absolute;
	}

	path {
		fill: none;
		stroke: var(--soft);
		stroke-width: 1.25;
	}

	li {
		position: absolute;
		display: grid;
		align-content: center;
		gap: 0.15rem;
		padding: 0 0.7rem;
		border: 1px solid var(--rule);
		border-radius: 6px;
		background: var(--sunken);
	}

	b {
		overflow: hidden;
		font-weight: 600;
		text-overflow: ellipsis;
		white-space: nowrap;
	}

	.row {
		display: flex;
		justify-content: space-between;
		gap: 0.4rem;
		overflow: hidden;
		font-size: 0.75rem;
		white-space: nowrap;
	}
</style>
