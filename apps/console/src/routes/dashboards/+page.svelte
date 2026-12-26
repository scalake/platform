<script lang="ts">
	import type { Measure } from '#lib/api/index.ts';
	import Bars from '#lib/Bars.svelte';
	import Chart from '#lib/Chart.svelte';
	import { format, sum } from '#lib/format.ts';
	import Stat from '#lib/Stat.svelte';
	import type { PageProps } from './$types';

	let { data }: PageProps = $props();

	let chosen = $state('');
	let range = $state(30);

	const dashboard = $derived(data.dashboards.find((d) => d.name === chosen) ?? data.dashboards[0]);
	const days = $derived(dashboard.days.slice(-range));
	const tiles = $derived(
		dashboard.tiles.map((tile) => ({ ...tile, of: dashboard.measures.find((m) => m.name === tile.measure)! }))
	);
	const recent = ({ series }: Measure) => series.map((s) => ({ ...s, values: s.values.slice(-range) }));

	/** Of all series together, now and in as many days before */
	function compare({ total, series }: Measure) {
		const daily = dashboard.days.map((_, i) => sum(series.map((s) => s.values[i])));
		const over = (values: number[]) => (total === 'sum' ? sum(values) : sum(values) / values.length);
		const now = daily.slice(-range);
		const value = over(now);
		return { value, delta: (value / over(daily.slice(-2 * range, -range)) - 1) * 100, trend: now };
	}

	const isLessBetter = (name: string) => ['returns', 'load'].includes(name);
</script>

<svelte:head><title>Dashboards · Scalake</title></svelte:head>

<div class="page">
	<h1>{dashboard.name}</h1>
	<p class="lead">{dashboard.comment} Owned by {dashboard.owner}. {days[0]} to {days[days.length - 1]}.</p>

	<div class="filters">
		<label>
			Days
			<select bind:value={range}>
				{#each [7, 30, 90] as count (count)}<option value={count}>Last {count} days</option>{/each}
			</select>
		</label>
		<label>
			Dashboard
			<select value={dashboard.name} onchange={(event) => (chosen = event.currentTarget.value)}>
				{#each data.dashboards as { name } (name)}<option>{name}</option>{/each}
			</select>
		</label>
	</div>

	<div class="stats">
		{#each tiles.filter((t) => t.show === 'number') as { title, of } (title)}
			{const { value, delta, trend } = $derived(compare(of))}
			<Stat
				label={title}
				value={format(value, of.unit)}
				{delta}
				{trend}
				against="against the {range} days before"
				lessIsBetter={isLessBetter(of.name)}
			/>
		{/each}
	</div>
	<div class="cards">
		{#each tiles as { title, show, of } (title)}
			{#if show === 'bars'}
				<section class="card">
					<h2>{title}</h2>
					<Bars
						unit={of.unit}
						rows={recent(of)
							.map((s) => ({ name: s.name, value: sum(s.values) }))
							.toSorted((a, b) => b.value - a.value)}
					/>
				</section>
			{:else if show !== 'number'}
				<Chart {title} {show} unit={of.unit} trend={{ times: days, series: recent(of) }} first="Day" />
			{/if}
		{/each}
	</div>
</div>
