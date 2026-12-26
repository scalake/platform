<script lang="ts">
	import { goto } from '$app/navigation';
	import { resolve } from '$app/paths';
	import Chart from '#lib/Chart.svelte';
	import { editor } from '#lib/editor.svelte.ts';
	import { format, quantile, sum } from '#lib/format.ts';
	import Icon from '#lib/Icon.svelte';
	import { duration, perHour } from '#lib/queries.ts';
	import { stateColors } from '#lib/runs.ts';
	import Split from '#lib/Split.svelte';
	import Stat from '#lib/Stat.svelte';
	import Status from '#lib/Status.svelte';
	import type { PageProps } from './$types';

	let { data }: PageProps = $props();

	const MOST = 50;
	let user = $state('');
	let outcome = $state('');
	let chosen = $state<number | null>(null);

	const users = $derived([...new Set(data.history.map((q) => q.user))].toSorted());
	const shown = $derived(data.history.filter((q) => (!user || q.user === user) && (!outcome || q.state === outcome)));
	const query = $derived(shown.find((q) => q.id === chosen) ?? shown[0]);
	const stages = $derived(
		(data.history[0]?.stages ?? []).map(({ name }, i) => ({ name, value: sum(shown.map((q) => q.stages[i].ms)) }))
	);

	// The hours stay the same whatever the filters say
	const trend = $derived.by(() => {
		const { times } = perHour(data.history);
		const found = perHour(shown);
		const at = (time: string) => found.times.indexOf(time);
		return {
			times,
			series: ['Succeeded', 'Failed'].map((name, s) => ({
				name,
				values: times.map((time) => (at(time) < 0 ? 0 : found.series[s].values[at(time)]))
			}))
		};
	});

	function open() {
		editor.open(query.sql);
		goto(resolve('/sql'));
	}
</script>

<svelte:head><title>Query history · Scalake</title></svelte:head>

<div class="page">
	<h1>Query history</h1>
	<p class="lead">Every query of the last 24 hours, who ran it, and where its time went.</p>

	<div class="filters">
		<label>
			Ran by
			<select bind:value={user}>
				<option value="">Everyone</option>
				{#each users as name (name)}<option>{name}</option>{/each}
			</select>
		</label>
		<label>
			Outcome
			<select bind:value={outcome}>
				<option value="">All</option>
				<option value="succeeded">Succeeded</option>
				<option value="failed">Failed</option>
			</select>
		</label>
	</div>

	<div class="stats">
		<Stat label="Queries" value={format(shown.length)} note="{shown.filter((q) => q.state === 'failed').length} failed" />
		<Stat label="Median duration" value={format(quantile(shown.map(duration), 0.5), 'ms')} />
		<Stat label="Slowest 5% take over" value={format(quantile(shown.map(duration), 0.95), 'ms')} />
		<Stat label="Read" value={format(sum(shown.map((q) => q.bytes)), 'bytes')} />
	</div>
	<div class="cards">
		<Chart title="Queries in each hour" show="columns" {trend} colors={stateColors} />
		<section class="card"><h2>Where the time went, all together</h2><Split label="Time by stage" unit="ms" parts={stages} /></section>
	</div>

	{#if query}
		<section class="card">
			<div class="title">
				<h2>Query {query.id}</h2>
				<button class="button" type="button" onclick={open}><Icon name="sql" />Open in the editor</button>
			</div>
			<pre>{query.sql}</pre>
			{#if query.error}<p class="alert">{query.error}</p>{/if}
			<Split label="Time by stage" unit="ms" parts={query.stages.map(({ name, ms }) => ({ name, value: ms }))} />
		</section>
	{/if}

	<div class="scroll-x">
		<table class="list">
			<thead>
				<tr>
					<th scope="col">Query</th><th scope="col">SQL</th><th scope="col">Outcome</th><th scope="col">Started</th>
					<th scope="col">Ran by</th><th class="number" scope="col">Duration</th>
					<th class="number" scope="col">Read</th><th class="number" scope="col">Rows</th>
				</tr>
			</thead>
			<tbody>
				{#each shown.slice(0, MOST) as item (item.id)}
					<tr class={{ chosen: item === query }}>
						<td>
							<button class="pick" type="button" aria-pressed={item === query} onclick={() => (chosen = item.id)}>
								{item.id}
							</button>
						</td>
						<td class="sql">{item.sql}</td>
						<td><Status state={item.state} /></td>
						<td>{item.started}</td>
						<td>{item.user}</td>
						<td class="number">{format(duration(item), 'ms')}</td>
						<td class="number">{format(item.bytes, 'bytes')}</td>
						<td class="number">{item.rows.toLocaleString('en')}</td>
					</tr>
				{:else}
					<tr><td colspan="8">No query matches.</td></tr>
				{/each}
			</tbody>
		</table>
	</div>
	{#if shown.length > MOST}<p class="soft more">The newest {MOST} of {shown.length}.</p>{/if}
</div>

<style>
	.title {
		display: flex;
		align-items: center;
		justify-content: space-between;
		gap: 1rem;
	}

	pre {
		overflow-x: auto;
		margin: 0.75rem 0;
		padding: 0.8rem;
		border-radius: 6px;
		background: var(--sunken);
		font: 400 0.8125rem/1.6 var(--mono);
	}

	.scroll-x {
		margin-top: 1rem;
	}

	.sql {
		overflow: hidden;
		max-width: 22rem;
		font: 400 0.8125rem var(--mono);
		text-overflow: ellipsis;
	}

	.more {
		margin-top: 0.75rem;
	}
</style>
