<script lang="ts">
	import { SIZE, bands } from '#lib/chart.ts';
</script>

<figure class="chart-figure">
	<svg viewBox="0 0 {SIZE} {SIZE}" role="img" aria-labelledby="chart-title">
		<title id="chart-title">
			The layers of Scalake drawn as a lake depth chart. From the shore to the deepest point:
			{bands.map((band) => `${band.label}${band.now ? ', working today' : ', planned'}`).join('; ')}.
			The Python SDK, a cluster, dashboards and search come later.
		</title>
		{#each bands as band, depth (band.label)}
			<g class={{ later: !band.now }} style="--depth: {depth}; --water: var(--water-{depth})">
				<path class="band" d={band.path} />
				{#each band.hairlines as line (line)}
					<path class="hairline" d={line} />
				{/each}
			</g>
		{/each}
		{#each bands as band, depth (band.label)}
			<text
				x={band.x}
				y={band.y}
				class={{ deep: depth > 2, later: !band.now }}
				dominant-baseline="central"
				style="--water: var(--water-{depth})"
			>
				{band.label}
			</text>
		{/each}
	</svg>
	<figcaption>
		<span><i class="now"></i> Working today</span>
		{#if bands.some((band) => !band.now)}
			<span><i class="later"></i> Planned</span>
		{/if}
	</figcaption>
</figure>

<style>
	.chart-figure {
		margin: 0;
	}

	svg {
		display: block;
		width: 100%;
		height: auto;
		overflow: visible;
	}

	.band {
		fill: var(--water);
		stroke: var(--contour);
		stroke-width: 2;
	}

	.later .band {
		stroke-dasharray: 10 8;
	}

	.hairline {
		fill: none;
		stroke: var(--contour);
		stroke-width: 0.75;
		opacity: 0.4;
	}

	.later .hairline {
		opacity: 0.22;
	}

	text {
		fill: var(--on-shallow);
		stroke: var(--water);
		stroke-width: 7;
		stroke-linejoin: round;
		paint-order: stroke;
		font-family: var(--mono);
		font-size: 23px;
		font-weight: 500;
		text-transform: uppercase;
		text-anchor: middle;
	}

	text.deep {
		fill: var(--on-deep);
	}

	text.later {
		opacity: 0.72;
	}

	figcaption {
		display: flex;
		flex-wrap: wrap;
		gap: 0.75rem 1.25rem;
		margin-top: 0.9rem;
		font: 400 0.8rem/1.4 var(--mono);
		text-transform: uppercase;
	}

	figcaption span {
		display: inline-flex;
		align-items: center;
		gap: 0.45rem;
	}

	figcaption i {
		display: inline-block;
		width: 1.4rem;
		border-top: 2px solid var(--ink);
	}

	figcaption i.later {
		border-top-style: dashed;
	}

	@media (max-width: 480px) {
		text {
			font-size: 25px;
		}
	}

	@media (prefers-reduced-motion: no-preference) {
		g {
			transform-origin: center;
			animation: fill-in 700ms calc(var(--depth) * 110ms) cubic-bezier(0.2, 0.7, 0.2, 1) backwards;
		}

		text {
			animation: appear 400ms 800ms backwards;
		}
	}

	@keyframes fill-in {
		from {
			opacity: 0;
			transform: scale(0.94);
		}
	}

	@keyframes appear {
		from {
			opacity: 0;
		}
	}
</style>
