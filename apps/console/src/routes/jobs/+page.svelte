<script lang="ts">
	import Chart from '#lib/Chart.svelte';
	import { format, quantile } from '#lib/format.ts';
	import Graph from '#lib/Graph.svelte';
	import { byState, stateColors } from '#lib/runs.ts';
	import Stat from '#lib/Stat.svelte';
	import Status from '#lib/Status.svelte';
	import type { PageProps } from './$types';

	let { data }: PageProps = $props();

	let chosen = $state<string | null>(null);

	const job = $derived(data.jobs.find((j) => j.name === chosen) ?? data.jobs[0]);
	const ended = $derived(job.runs.filter((run) => run.state !== 'running'));
	const good = $derived(ended.filter((run) => run.state === 'succeeded'));
</script>

<svelte:head><title>Jobs · Scalake</title></svelte:head>

<div class="page">
	<h1>Jobs</h1>
	<p class="lead">Work that runs on a schedule. Choose a job to see its steps and runs.</p>

	<div class="scroll-x">
		<table class="list">
			<thead>
				<tr>
					<th scope="col">Name</th><th scope="col">Last run</th><th scope="col">Started</th>
					<th scope="col">Schedule</th><th scope="col">Next run</th><th scope="col">Owner</th>
				</tr>
			</thead>
			<tbody>
				{#each data.jobs as item (item.name)}
					{const last = $derived(item.runs[item.runs.length - 1])}
					<tr class={{ chosen: item === job }}>
						<td>
							<button class="pick" type="button" aria-pressed={item === job} onclick={() => (chosen = item.name)}>
								{item.name}
							</button>
						</td>
						<td><Status state={last.state} /></td>
						<td>{last.started}</td>
						<td>{#if item.next}{item.schedule}{:else}<Status state="paused" />{/if}</td>
						<td>{item.next ?? 'None'}</td>
						<td>{item.owner}</td>
					</tr>
				{/each}
			</tbody>
		</table>
	</div>

	<h2 class="section">{job.name}</h2>
	{#if job.error}<p class="alert">{job.error}</p>{/if}
	<div class="stats">
		<Stat
			label="Runs that succeeded"
			value={format((good.length / ended.length) * 100, '%')}
			note="{good.length} of the last {ended.length}"
		/>
		<Stat label="Median duration" value={format(quantile(good.map((r) => r.seconds), 0.5), 's')} note="of those that succeeded" />
		<Stat label="Longest run" value={format(Math.max(...good.map((r) => r.seconds)), 's')} note="of those that succeeded" />
	</div>
	<section class="card"><h2>Steps of the last run</h2><Graph label="Steps of {job.name}" steps={job.steps} /></section>
	<div class="cards">
		<Chart title="Duration of each run" show="columns" unit="s" trend={byState(job.runs)} colors={stateColors} first="Started" />
	</div>
</div>
