<script lang="ts">
	/** One number. `delta` is a change in percent, against what `against` names. */
	let {
		label,
		value,
		note,
		delta,
		against,
		lessIsBetter = false,
		trend
	}: {
		label: string;
		value: string;
		note?: string;
		delta?: number;
		against?: string;
		lessIsBetter?: boolean;
		trend?: number[];
	} = $props();

	const line = $derived.by(() => {
		if (!trend || trend.length < 2) return '';
		const max = Math.max(...trend, 1);
		return trend.map((v, i) => `${(i / (trend.length - 1)) * 100},${26 - (v / max) * 24}`).join(' ');
	});
	const rounded = $derived(delta === undefined ? 0 : Math.round(delta * 10) / 10);
	const tone = $derived(rounded === 0 ? '' : rounded > 0 !== lessIsBetter ? 'better' : 'worse');
</script>

<div class="card">
	<p class="label">{label}</p>
	<p class="value">{value}</p>
	{#if delta !== undefined}
		<p class="note">
			<span class={tone}>{rounded > 0 ? '↑' : rounded < 0 ? '↓' : ''} {Math.abs(rounded)}%</span>
			{against}
		</p>
	{:else if note}
		<p class="note">{note}</p>
	{/if}
	{#if line}
		<svg viewBox="0 0 100 28" preserveAspectRatio="none" aria-hidden="true"><polyline points={line} /></svg>
	{/if}
</div>

<style>
	.label,
	.note {
		color: var(--soft);
		font-size: 0.8125rem;
	}

	.value {
		font-size: 1.625rem;
		font-weight: 600;
		line-height: 1.3;
		letter-spacing: -0.02em;
	}

	.better {
		color: light-dark(#006c10, #53c556);
	}

	.worse {
		color: var(--error);
	}

	svg {
		display: block;
		width: 100%;
		height: 28px;
		margin-top: 0.5rem;
		overflow: visible;
	}

	polyline {
		fill: none;
		stroke: var(--chart-1);
		stroke-width: 1.5;
		stroke-linejoin: round;
		vector-effect: non-scaling-stroke;
	}
</style>
