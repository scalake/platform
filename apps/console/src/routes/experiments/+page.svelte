<script lang="ts">
	import Bars from '#lib/Bars.svelte';
	import Chart from '#lib/Chart.svelte';
	import { format } from '#lib/format.ts';
	import Stat from '#lib/Stat.svelte';
	import type { PageProps } from './$types';

	let { data }: PageProps = $props();

	let chosen = $state('');
	let hidden = $state<string[]>([]);

	const experiment = $derived(data.experiments.find((e) => e.name === chosen) ?? data.experiments[0]);
	const best = $derived(experiment.runs.toSorted((a, b) => b.accuracy - a.accuracy)[0]);
	const params = $derived([...new Set(experiment.runs.flatMap((run) => Object.keys(run.params)))]);
	// A run keeps its colour when others are hidden
	const colors = $derived(Object.fromEntries(experiment.runs.map((run, i) => [run.name, `var(--chart-${i + 1})`])));
	const shown = $derived(experiment.runs.filter((run) => !hidden.includes(run.name)));
	const loss = $derived({
		times: (shown[0]?.loss ?? []).map((_, i) => `${i + 1}`),
		series: shown.map((run) => ({ name: run.name, values: run.loss }))
	});

	const toggle = (name: string) =>
		(hidden = hidden.includes(name) ? hidden.filter((other) => other !== name) : [...hidden, name]);
</script>

<svelte:head><title>Experiments · Scalake</title></svelte:head>

<div class="page">
	<h1>Experiments</h1>
	<p class="lead">Training runs and their results. {experiment.comment}</p>

	<div class="filters">
		<label>
			Experiment
			<select value={experiment.name} onchange={(event) => (chosen = event.currentTarget.value)}>
				{#each data.experiments as { name } (name)}<option>{name}</option>{/each}
			</select>
		</label>
	</div>

	<div class="stats">
		<Stat label="Runs" value={format(experiment.runs.length)} />
		<Stat label="Best accuracy" value={format(best.accuracy, '%')} note={best.name} />
		<Stat label="Time to train it" value={format(best.seconds, 's')} note={best.name} />
	</div>

	<div class="scroll-x">
		<table class="list">
			<thead>
				<tr>
					<th scope="col">Run</th><th scope="col">Started</th>
					{#each params as name (name)}<th class="number" scope="col">{name}</th>{/each}
					<th class="number" scope="col">Duration</th><th class="number" scope="col">Accuracy</th>
				</tr>
			</thead>
			<tbody>
				{#each experiment.runs as run (run.name)}
					<tr>
						<td>
							<label>
								<input type="checkbox" checked={!hidden.includes(run.name)} onchange={() => toggle(run.name)} />
								<span class="key" style:background={colors[run.name]}></span>{run.name}
							</label>
						</td>
						<td>{run.started}</td>
						{#each params as name (name)}<td class="number">{run.params[name]}</td>{/each}
						<td class="number">{format(run.seconds, 's')}</td>
						<td class="number">{format(run.accuracy, '%')}</td>
					</tr>
				{/each}
			</tbody>
		</table>
	</div>

	<div class="cards">
		<Chart title="Loss after each epoch, of the runs ticked above" trend={loss} {colors} first="Epoch" height={240} />
		<section class="card">
			<h2>Accuracy</h2>
			<Bars
				unit="%"
				max={100}
				rows={experiment.runs.map((r) => ({ name: r.name, value: r.accuracy })).toSorted((a, b) => b.value - a.value)}
			/>
		</section>
	</div>
</div>

<style>
	td label {
		display: flex;
		align-items: center;
		gap: 0.5rem;
		cursor: pointer;
	}

	input {
		margin: 0;
		accent-color: var(--accent);
	}

	.key {
		width: 12px;
		height: 3px;
	}
</style>
