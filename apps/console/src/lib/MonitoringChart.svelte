<script lang="ts">
	import type { Time } from './api/index.ts';

	export interface MonitoringPoint {
		time: Time;
		cu: number;
		ramGb: number;
	}

	let {
		points,
		height = 250
	}: {
		points: MonitoringPoint[];
		height?: number;
	} = $props();

	const TOP = 16;
	const RIGHT = 16;
	const LEFT = 38;
	const BOTTOM = 28;

	let width = $state(560);
	let at = $state<number | null>(null);

	const count = $derived(points.length);
	const inner = $derived(Math.max(1, width - LEFT - RIGHT));
	const bottom = $derived(height - BOTTOM);
	const plotHeight = $derived(Math.max(1, bottom - TOP));

	const cuMax = $derived(Math.max(0.1, ...points.map((p) => p.cu)) * 1.18);
	const ramMax = $derived(Math.max(1, ...points.map((p) => p.ramGb)) * 1.15);

	const x = (i: number) => (count <= 1 ? LEFT + inner / 2 : LEFT + (i / (count - 1)) * inner);
	const yCu = (v: number) => bottom - (v / cuMax) * plotHeight;
	const yRam = (v: number) => bottom - (v / ramMax) * plotHeight;

	const cuPath = $derived(
		points.map((p, i) => `${i === 0 ? 'M' : 'L'}${x(i).toFixed(1)},${yCu(p.cu).toFixed(1)}`).join('')
	);
	const cuArea = $derived(
		points.length ? `${cuPath}L${x(count - 1).toFixed(1)},${bottom}L${x(0).toFixed(1)},${bottom}Z` : ''
	);
	const ramPath = $derived(
		points.map((p, i) => `${i === 0 ? 'M' : 'L'}${x(i).toFixed(1)},${yRam(p.ramGb).toFixed(1)}`).join('')
	);

	const gridRows = [0, 0.33, 0.66, 1];
	const every = $derived(Math.max(1, Math.ceil(count / Math.max(1, Math.floor(inner / 86)))));

	const MONTHS = 'JAN FEB MAR APR MAY JUN JUL AUG SEP OCT NOV DEC'.split(' ');

	function clockLabel(time: string): string {
		const m = /^\d{4}-\d{2}-\d{2}[ T](\d\d):(\d\d)/.exec(time);
		if (!m) return time;
		const h24 = Number(m[1]);
		const min = m[2];
		const suffix = h24 >= 12 ? 'PM' : 'AM';
		const h12 = h24 % 12 || 12;
		return `${h12}:${min} ${suffix}`;
	}

	function tooltipTime(time: string): string {
		const m = /^(\d{4})-(\d\d)-(\d\d)[ T](\d\d):(\d\d)/.exec(time);
		if (!m) return time;
		const h24 = Number(m[4]);
		const suffix = h24 >= 12 ? 'PM' : 'AM';
		const h12 = h24 % 12 || 12;
		return `${MONTHS[Number(m[2]) - 1]} ${Number(m[3])}, ${m[1]} ${h12}:${m[5]}:00 ${suffix}`;
	}

	function point(event: PointerEvent & { currentTarget: HTMLElement }) {
		if (!count) return;
		const inside = event.clientX - event.currentTarget.getBoundingClientRect().left - LEFT;
		const near = Math.round((inside / inner) * (count - 1));
		at = Math.max(0, Math.min(count - 1, near));
	}

	function onkeydown(event: KeyboardEvent) {
		if (!count) return;
		const now = at ?? count - 1;
		const to = { ArrowLeft: now - 1, ArrowRight: now + 1, Home: 0, End: count - 1 }[event.key];
		if (to === undefined) return;
		event.preventDefault();
		at = Math.max(0, Math.min(count - 1, to));
	}

	const current = $derived(at === null || at >= count ? null : at);
	const activePoint = $derived(current === null ? null : points[current]);
	const spoken = $derived.by(() => {
		if (!count) return 'No monitoring data';
		const p = points[current ?? count - 1];
		return `${tooltipTime(p.time)}: CU Usage ${p.cu.toFixed(2)}, RAM usage ${p.ramGb.toFixed(2)} GB`;
	});
</script>

{#if count}
	<div
		class="plot"
		style:height="{height}px"
		bind:clientWidth={width}
		role="slider"
		tabindex="0"
		aria-label="Compute and RAM usage over the last 24 hours"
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
			<defs>
				<linearGradient id="cu-area" x1="0" y1="0" x2="0" y2="1">
					<stop offset="0%" stop-color="var(--chart-1)" stop-opacity="0.16" />
					<stop offset="100%" stop-color="var(--chart-1)" stop-opacity="0.01" />
				</linearGradient>
			</defs>

			{#each gridRows as ratio (ratio)}
				{const yPos = $derived(bottom - ratio * plotHeight)}
				<line class={{ grid: true, base: ratio === 0 }} x1={LEFT} x2={width - RIGHT} y1={yPos} y2={yPos} />
				{#if ratio > 0}
					<rect class="y-pill" x={6} y={yPos - 3} width="20" height="6" rx="3" />
				{/if}
			{/each}

			{#each points as p, i (p.time)}
				{#if i % every === 0 && (i !== count - 1 || x(i) - LEFT > 24)}
					<text class="x-label" x={x(i)} y={height - 7} text-anchor={i === 0 ? 'start' : 'middle'}>
						{clockLabel(p.time)}
					</text>
				{/if}
			{/each}

			{#if cuArea}
				<path d={cuArea} fill="url(#cu-area)" />
			{/if}
			{#if ramPath}
				<path class="ram-line" d={ramPath} />
			{/if}
			{#if cuPath}
				<path class="cu-line" d={cuPath} />
			{/if}

			{#if current !== null && activePoint}
				<line class="cross" x1={x(current)} x2={x(current)} y1={TOP} y2={bottom} />
				<circle cx={x(current)} cy={yRam(activePoint.ramGb)} r="3.5" fill="var(--chart-2)" />
				<circle cx={x(current)} cy={yCu(activePoint.cu)} r="4" fill="var(--chart-1)" />
			{/if}
		</svg>

		{#if current !== null && activePoint}
			<div
				class="tip"
				style:left={x(current) < width * 0.58 ? `${x(current) + 14}px` : undefined}
				style:right={x(current) < width * 0.58 ? undefined : `${width - x(current) + 14}px`}
				style:top="{Math.max(12, Math.min(height - 96, yCu(activePoint.cu) - 42))}px"
			>
				<p class="tip-time">{tooltipTime(activePoint.time)}</p>
				<div class="tip-row">
					<span class="swatch solid"></span>
					<span class="tip-name">CU Usage</span>
					<span class="tip-val">{activePoint.cu.toFixed(2)}</span>
				</div>
				<div class="tip-row">
					<span class="swatch dotted"></span>
					<span class="tip-name">RAM usage</span>
					<span class="tip-val">{activePoint.ramGb.toFixed(2)} GB</span>
				</div>
			</div>
		{/if}
	</div>
{:else}
	<p class="soft">There is nothing to show.</p>
{/if}

<style>
	.plot {
		position: relative;
		min-width: 0;
		border-radius: 6px;
		touch-action: pan-y;
	}

	svg {
		position: absolute;
		display: block;
		overflow: visible;
	}

	.grid {
		stroke: var(--grid);
	}

	.base {
		stroke: var(--rule);
	}

	.y-pill {
		fill: var(--pill-bg);
	}

	.x-label {
		fill: var(--soft);
		font-size: 11px;
		font-variant-numeric: tabular-nums;
	}

	.cu-line {
		fill: none;
		stroke: var(--chart-1);
		stroke-width: 1.75;
		stroke-linejoin: round;
		stroke-linecap: round;
	}

	.ram-line {
		fill: none;
		stroke: var(--chart-2);
		stroke-width: 1.75;
		stroke-dasharray: 1.5 3.5;
		stroke-linejoin: round;
		stroke-linecap: round;
	}

	.cross {
		stroke: var(--soft);
		stroke-opacity: 0.45;
		stroke-dasharray: 3 3;
	}

	circle {
		stroke: var(--surface);
		stroke-width: 2;
	}

	.tip {
		position: absolute;
		z-index: 2;
		min-width: 12rem;
		padding: 0.65rem 0.85rem;
		border: 1px solid var(--rule);
		border-radius: 8px;
		background: var(--surface);
		box-shadow: 0 6px 20px rgb(0 0 0 / 0.1);
		font-size: 0.75rem;
		white-space: nowrap;
		pointer-events: none;
	}

	.tip-time {
		margin-bottom: 0.4rem;
		color: var(--ink);
		font-size: 0.6875rem;
		font-weight: 600;
		letter-spacing: 0.02em;
	}

	.tip-row {
		display: grid;
		grid-template-columns: auto 1fr auto;
		align-items: center;
		gap: 0.45rem 0.9rem;
		line-height: 1.6;
	}

	.swatch {
		width: 12px;
		height: 0;
	}

	.swatch.solid {
		border-top: 2px solid var(--chart-1);
	}

	.swatch.dotted {
		border-top: 2px dotted var(--chart-2);
	}

	.tip-name {
		color: var(--soft);
	}

	.tip-val {
		color: var(--ink);
		font-weight: 500;
		font-variant-numeric: tabular-nums;
	}
</style>
