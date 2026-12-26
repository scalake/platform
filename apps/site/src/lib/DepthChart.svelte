<script lang="ts">
	import { SIZE, bands } from '#lib/chart.ts';
</script>

<svg viewBox="0 0 {SIZE} {SIZE}" role="img" aria-labelledby="chart-title">
	<title id="chart-title">
		The layers of Scalake drawn as a lake depth chart. From the shore to the deepest point:
		{bands.map((band) => band.label).join(', ')}.
	</title>
	{#each bands as band, depth (band.label)}
		<g style="--depth: {depth}; --water: var(--water-{depth})">
			<path class="band" d={band.path} />
			{#each band.hairlines as line (line)}
				<path class="hairline" d={line} />
			{/each}
		</g>
	{/each}
	{#each bands as band, depth (band.label)}
		<text x={band.x} y={band.y} class={{ deep: depth > 2 }} dominant-baseline="central" style="--water: var(--water-{depth})">
			{band.label}
		</text>
	{/each}
</svg>

<style>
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

	.hairline {
		fill: none;
		stroke: var(--contour);
		stroke-width: 0.75;
		opacity: 0.4;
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
