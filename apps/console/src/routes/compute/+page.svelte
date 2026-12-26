<script lang="ts">
	import Chart from '#lib/Chart.svelte';
	import { format, sum } from '#lib/format.ts';
	import Meter from '#lib/Meter.svelte';
	import Stat from '#lib/Stat.svelte';
	import type { PageProps } from './$types';

	let { data }: PageProps = $props();

	const machines = $derived(data.cluster.machines);
	const cpu = $derived(data.cluster.cpu.series.map((s) => s.values[s.values.length - 1] ?? 0));
	const cores = $derived(sum(machines.map((m) => m.cores)));
	const busy = $derived(sum(machines.map((m, i) => (m.cores * cpu[i]) / 100)));
	const total = (key: 'memory' | 'memoryUsed' | 'disk' | 'diskUsed') => sum(machines.map((m) => m[key]));
</script>

<svelte:head><title>Compute · Scalake</title></svelte:head>

<div class="page">
	<h1>Compute</h1>
	<p class="lead">The machines of your cluster, their load, and what runs on them.</p>

	<div class="stats">
		<Stat label="Machines" value={format(machines.length)} note="all reachable" />
		<Stat label="Cores in use" value={format(Math.round(busy))} note="of {cores}" />
		<Stat label="Memory in use" value={format(total('memoryUsed'), 'bytes')} note="of {format(total('memory'), 'bytes')}" />
		<Stat label="Disk in use" value={format(total('diskUsed'), 'bytes')} note="of {format(total('disk'), 'bytes')}" />
	</div>

	<div class="cards">
		<Chart title="Cores in use" unit="%" trend={data.cluster.cpu} />
		<Chart title="Queries running and waiting" trend={data.cluster.load} />
	</div>

	<h2 class="section">Machines</h2>
	<div class="cards">
		{#each machines as machine, i (machine.name)}
			<section class="card">
				<h2>{machine.name} <span class="soft">{machine.cores} cores, {cpu[i]}% in use</span></h2>
				<div class="meters">
					<Meter label="Memory" used={machine.memoryUsed} all={machine.memory} />
					<Meter label="Disk" used={machine.diskUsed} all={machine.disk} />
				</div>
				<p><span class="soft">Runs</span> {machine.running.join(', ')}</p>
			</section>
		{/each}
	</div>
</div>

<style>
	h2 span {
		font-weight: 400;
	}

	.meters {
		display: grid;
		gap: 0.75rem;
		margin-bottom: 0.75rem;
	}
</style>
