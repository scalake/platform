<script lang="ts">
	import type { Trend, Unit } from './api/index.ts';
	import { axisNames, axisValues, format, ticks } from './format.ts';

	/** Lines, or columns on top of each other, over one axis that starts at zero. */
	let {
		title,
		trend,
		show = 'line',
		unit = '',
		colors = {},
		height = 200,
		first = 'Time'
	}: {
		title: string;
		trend: Trend;
		show?: 'line' | 'columns';
		unit?: Unit;
		/** By name of the series, for those that stand for a state */
		colors?: Record<string, string>;
		height?: number;
		/** Names the first column of the table */
		first?: string;
	} = $props();

	const TOP = 8;
	const RIGHT = 12;
	const BOTTOM = 24;

	let width = $state(480);
	let at = $state<number | null>(null);

	const count = $derived(trend.times.length);
	const series = $derived(
		trend.series.map((s, i) => ({ ...s, color: colors[s.name] ?? `var(--chart-${i + 1})` }))
	);
	const totals = $derived(trend.times.map((_, i) => series.reduce((a, s) => a + (s.values[i] ?? 0), 0)));
	const steps = $derived(
		ticks(Math.max(0, ...(show === 'columns' ? totals : series.flatMap((s) => s.values.map((v) => v ?? 0)))), unit)
	);
	const names = $derived(axisNames(trend.times));

	const labels = $derived(axisValues(steps, unit));
	const left = $derived(12 + 7 * Math.max(...labels.map((l) => l.length)));
	const inner = $derived(Math.max(1, width - left - RIGHT));
	const bottom = $derived(height - BOTTOM);
	const slot = $derived(inner / count);
	const y = (value: number) => bottom - (value / steps[steps.length - 1]) * (bottom - TOP);
	const x = (i: number) =>
		show === 'columns' ? left + (i + 0.5) * slot : count === 1 ? left + inner / 2 : left + (i / (count - 1)) * inner;

	/** Counted from the newest, which is always named */
	const every = $derived(Math.ceil(count / Math.max(1, Math.floor(inner / 72))));
	const isNamed = (i: number) => (count - 1 - i) % every === 0 && (x(i) - left > 12 || show === 'columns');

	function line(values: (number | null)[]): string {
		let path = '';
		let isOpen = false;
		values.forEach((value, i) => {
			if (value !== null) path += `${isOpen ? 'L' : 'M'}${x(i).toFixed(1)},${y(value).toFixed(1)}`;
			isOpen = value !== null;
		});
		return path;
	}

	/** Parts of one column from the bottom up, 2 apart. The last has round corners. */
	function column(i: number): { path: string; color: string }[] {
		const wide = Math.max(1, Math.min(24, slot - Math.max(1.5, slot * 0.3)));
		const from = x(i) - wide / 2;
		const parts = series.filter((s) => (s.values[i] ?? 0) > 0);
		let sum = 0;
		return parts.map((s, p) => {
			const low = y(sum) - (p > 0 ? 2 : 0);
			sum += s.values[i]!;
			const high = Math.min(y(sum), low - 1);
			const r = p === parts.length - 1 ? Math.min(4, wide / 2, low - high) : 0;
			return {
				color: s.color,
				path: `M${from},${low}V${high + r}q0,${-r} ${r},${-r}H${from + wide - r}q${r},0 ${r},${r}V${low}Z`
			};
		});
	}

	function point(event: PointerEvent & { currentTarget: HTMLElement }) {
		const inside = event.clientX - event.currentTarget.getBoundingClientRect().left - left;
		const near = show === 'columns' ? Math.floor(inside / slot) : Math.round((inside / inner) * (count - 1));
		at = Math.max(0, Math.min(count - 1, near));
	}

	function onkeydown(event: KeyboardEvent) {
		const now = at ?? count - 1;
		const to = { ArrowLeft: now - 1, ArrowRight: now + 1, Home: 0, End: count - 1 }[event.key];
		if (to === undefined) return;
		event.preventDefault();
		at = Math.max(0, Math.min(count - 1, to));
	}

	const current = $derived(at === null || at >= count ? null : at);
	const read = (value: number | null) => (value === null ? 'none' : format(value, unit));
	const spoken = $derived.by(() => {
		const i = current ?? count - 1;
		return `${trend.times[i]}: ${series.map((s) => `${s.name} ${read(s.values[i])}`).join(', ')}`;
	});
</script>

<figure class="card">
	<figcaption>{title}</figcaption>
	{#if series.length > 1}
		<ul class="legend">
			{#each series as s (s.name)}
				<li><span class={show} style:background={s.color}></span>{s.name}</li>
			{/each}
		</ul>
	{/if}

	{#if count}
		<div
			class="plot"
			style:height="{height}px"
			bind:clientWidth={width}
			role="slider"
			tabindex="0"
			aria-label={title}
			aria-valuemin="0"
			aria-valuemax={count - 1}
			aria-valuenow={current ?? count - 1}
			aria-valuetext={spoken}
			onpointermove={point}
			onpointerleave={() => (at = null)}
			onfocus={(event) => event.currentTarget.matches(':focus-visible') && (at = count - 1)}
			onblur={() => (at = null)}
			{onkeydown}
		>
			<svg {width} {height} aria-hidden="true">
				{#each steps as step, i (step)}
					<line class={{ grid: true, base: step === 0 }} x1={left} x2={width - RIGHT} y1={y(step)} y2={y(step)} />
					<text x={left - 8} y={y(step) + 4} text-anchor="end">{labels[i]}</text>
				{/each}
				{#each names as name, i (i)}
					{#if isNamed(i)}
						<text x={x(i)} y={height - 6} text-anchor={show === 'line' && i === count - 1 ? 'end' : 'middle'}>{name}</text>
					{/if}
				{/each}
				{#if show === 'columns'}
					{#each trend.times, i (i)}
						<g class={{ faded: current !== null && current !== i }}>
							{#each column(i) as part, p (p)}<path d={part.path} fill={part.color} />{/each}
						</g>
					{/each}
				{:else}
					{#if current !== null}<line class="cross" x1={x(current)} x2={x(current)} y1={TOP} y2={bottom} />{/if}
					{#if series.length === 1 && !series[0].values.includes(null)}
						<path d="{line(series[0].values)}V{bottom}H{x(0)}Z" fill={series[0].color} opacity="0.1" />
					{/if}
					{#each series as s (s.name)}
						<path class="line" d={line(s.values)} stroke={s.color} />
						{#if current !== null && s.values[current] !== null}
							<circle cx={x(current)} cy={y(s.values[current]!)} r="4.5" fill={s.color} />
						{/if}
					{/each}
				{/if}
			</svg>
			{#if current !== null}
				<div
					class="tip"
					style:left={x(current) < width / 2 ? `${x(current) + 12}px` : undefined}
					style:right={x(current) < width / 2 ? undefined : `${width - x(current) + 12}px`}
				>
					<p class="soft">{trend.times[current]}</p>
					{#each series as s (s.name)}
						{#if s.values[current] !== null}
							<p><span class="line" style:background={s.color}></span><b>{read(s.values[current])}</b> {s.name}</p>
						{/if}
					{/each}
					{#if show === 'columns' && series.filter((s) => s.values[current] !== null).length > 1}
						<p class="all"><b>{read(totals[current])}</b> in total</p>
					{/if}
				</div>
			{/if}
		</div>

		<details>
			<summary>Show as table</summary>
			<div class="rows">
				<table class="list">
					<thead>
						<tr>
							<th scope="col">{first}</th>
							{#each series as s (s.name)}<th class="number" scope="col">{s.name}</th>{/each}
						</tr>
					</thead>
					<tbody>
						{#each trend.times as time, i (i)}
							<tr>
								<td>{time}</td>
								{#each series as s (s.name)}<td class="number">{read(s.values[i])}</td>{/each}
							</tr>
						{/each}
					</tbody>
				</table>
			</div>
		</details>
	{:else}
		<p class="soft">There is nothing to show.</p>
	{/if}
</figure>

<style>
	figure {
		margin: 0;
	}

	figcaption {
		margin-bottom: 0.5rem;
		font-weight: 600;
	}

	.legend {
		display: flex;
		flex-wrap: wrap;
		gap: 0.25rem 1rem;
		margin-bottom: 0.5rem;
		color: var(--soft);
		font-size: 0.8125rem;
	}

	li {
		display: flex;
		align-items: center;
		gap: 0.4rem;
	}

	span.columns {
		width: 10px;
		height: 10px;
		border-radius: 2px;
	}

	span.line {
		display: inline-block;
		width: 12px;
		height: 2px;
		vertical-align: middle;
	}

	.plot {
		position: relative;
		min-width: 0;
		border-radius: 4px;
		touch-action: pan-y;
	}

	svg {
		position: absolute;
		display: block;
		overflow: visible;
	}

	text {
		fill: var(--soft);
		font-size: 11px;
		font-variant-numeric: tabular-nums;
	}

	.grid {
		stroke: var(--grid);
	}

	.base,
	.cross {
		stroke: var(--soft);
		stroke-opacity: 0.6;
	}

	path.line {
		fill: none;
		stroke-width: 2;
		stroke-linejoin: round;
		stroke-linecap: round;
	}

	circle {
		stroke: var(--surface);
		stroke-width: 2;
	}

	.faded {
		opacity: 0.45;
	}

	.tip {
		position: absolute;
		top: 0;
		z-index: 1;
		padding: 0.55rem 0.75rem;
		border: 1px solid var(--rule);
		border-radius: 8px;
		background: var(--surface);
		box-shadow: 0 6px 20px rgb(0 0 0 / 0.1);
		font-size: 0.75rem;
		white-space: nowrap;
		pointer-events: none;
	}

	.tip span {
		margin-right: 0.4rem;
	}

	.tip b {
		font-weight: 600;
	}

	.all {
		margin-top: 0.2rem;
		border-top: 1px solid var(--rule);
	}

	details {
		margin-top: 0.5rem;
		font-size: 0.8125rem;
	}

	summary {
		width: fit-content;
		color: var(--soft);
		cursor: pointer;
	}

	.rows {
		overflow: auto;
		max-height: 14rem;
	}
</style>
