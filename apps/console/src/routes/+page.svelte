<script lang="ts">
	import { resolve } from '$app/paths';
	import Chart from '#lib/Chart.svelte';
	import { format } from '#lib/format.ts';
	import Icon from '#lib/Icon.svelte';
	import MonitoringChart, { type MonitoringPoint } from '#lib/MonitoringChart.svelte';
	import { branches, projectState } from '#lib/project.svelte.ts';
	import { perHour } from '#lib/queries.ts';
	import { stateColors } from '#lib/runs.ts';
	import type { PageProps } from './$types';

	let { data }: PageProps = $props();

	let computeChoice = $state('Primary');
	let showAllBranches = $state(false);
	let refreshCount = $state(0);
	let copied = $state(false);
	let connectDialog: HTMLDialogElement;

	const computeOptions = $derived(['Primary', ...data.cluster.machines.map((m) => m.name)]);

	const monitoringPoints: MonitoringPoint[] = $derived.by(() => {
		const times = data.cluster.cpu.times;
		const machineIndex = data.cluster.machines.findIndex((m) => m.name === computeChoice);
		const branchScale = projectState.branchName === 'production' ? 1 : 0.45;
		const refreshBump = (refreshCount % 3) * 0.02;

		return times.map((time, i) => {
			const cpuValues =
				machineIndex >= 0
					? [data.cluster.cpu.series[machineIndex]?.values[i] ?? 0]
					: data.cluster.cpu.series.map((s) => s.values[i] ?? 0);
			const avgCpu = cpuValues.reduce((a, b) => a + b, 0) / Math.max(1, cpuValues.length);
			const loadVal = (data.cluster.load.series[0]?.values[i] ?? 0) * 0.03;
			const cu = Number((Math.max(0.04, (avgCpu / 100) * 0.85 * branchScale + loadVal + refreshBump)).toFixed(2));

			const baseRam =
				machineIndex >= 0
					? data.cluster.machines[machineIndex].memoryUsed / 1e9
					: data.cluster.machines.reduce((a, m) => a + m.memoryUsed, 0) / 1e9 / 12;
			const ramGb = Number(
				Math.max(0.8, baseRam * (0.45 + 0.55 * (avgCpu / 100)) * branchScale + refreshBump * 4).toFixed(2)
			);

			return { time, cu, ramGb };
		});
	});

	const displayedBranches = $derived(
		showAllBranches ? branches : branches.filter((b) => b.name === projectState.branchName)
	);

	const problems = $derived([
		...data.jobs
			.filter((job) => job.error)
			.map((job) => ({ name: job.name, error: job.error, href: resolve('/jobs') })),
		...data.ingestion.sources
			.filter((source) => source.error)
			.map((source) => ({ name: source.name, error: source.error, href: resolve('/ingestion') }))
	]);

	const perHourTrend = $derived(perHour(data.history));

	const connectionUrl = 'http://127.0.0.1:8080';

	async function copyConnection() {
		try {
			await navigator.clipboard.writeText(connectionUrl);
			copied = true;
			setTimeout(() => (copied = false), 1800);
		} catch {
			copied = false;
		}
	}
</script>

<svelte:head><title>Project Dashboard · Scalake</title></svelte:head>

<div class="page dashboard">
	<div class="title-row">
		<h1>Project Dashboard</h1>
		<button class="button" type="button" onclick={() => connectDialog.showModal()}>
			<Icon name="connect" />Connect
		</button>
	</div>

	<div class="top-grid">
		<section class="card monitoring">
			<h2>Monitoring</h2>
			<div class="controls">
				<div class="control">
					<label for="branch-select">Branch</label>
					<div class="select-box">
						<select id="branch-select" bind:value={projectState.branchName}>
							{#each branches as b (b.name)}
								<option value={b.name}>{b.name}</option>
							{/each}
						</select>
						{#if projectState.branch.isDefault}
							<span class="pill">Default</span>
						{/if}
						<span class="select-arrow" aria-hidden="true"><Icon name="chevronDown" /></span>
					</div>
				</div>

				<div class="control">
					<label for="compute-select">Compute</label>
					<div class="select-box">
						<select id="compute-select" bind:value={computeChoice}>
							{#each computeOptions as name (name)}
								<option value={name}>{name}</option>
							{/each}
						</select>
						<span class="status-pill"><span class="dot"></span>Active</span>
						<span class="select-arrow" aria-hidden="true"><Icon name="chevronDown" /></span>
					</div>
				</div>

				<button class="button quiet refresh" type="button" onclick={() => (refreshCount += 1)}>
					<Icon name="refresh" />Refresh
				</button>
			</div>

			<div class="chart-wrap">
				<MonitoringChart points={monitoringPoints} height={265} />
			</div>
		</section>

		<div class="side-cards">
			<section class="card branches-card">
				<div class="card-head">
					<h2>{displayedBranches.length} {displayedBranches.length === 1 ? 'Branch' : 'Branches'}</h2>
					<button class="text-link" type="button" onclick={() => (showAllBranches = !showAllBranches)}>
						{showAllBranches ? 'Show current' : 'View all'}
					</button>
				</div>
				<div class="scroll-x">
					<table class="branch-table">
						<thead>
							<tr>
								<th scope="col">Name</th>
								<th scope="col">Primary compute</th>
								<th scope="col" class="right">Created by</th>
							</tr>
						</thead>
						<tbody>
							{#each displayedBranches as branch (branch.name)}
								<tr>
									<td>
										<button
											class="branch-pick"
											type="button"
											onclick={() => (projectState.branchName = branch.name)}
										>
											<Icon name="branch" />
											<span>{branch.name}</span>
											{#if branch.isDefault}
												<span class="pill">Default</span>
											{/if}
										</button>
									</td>
									<td>
										<span class="compute-cell">
											<a href={resolve('/compute')}>{branch.compute}</a>
											<span class="status-pill"><span class="dot"></span>{branch.status}</span>
										</span>
									</td>
									<td class="right">
										<span class="creator" style:background={branch.avatarColor} title="Created by {branch.createdBy}">
											{branch.createdBy}
										</span>
									</td>
								</tr>
							{/each}
						</tbody>
					</table>
				</div>
			</section>

			<section class="card settings-card">
				<div class="card-head">
					<h2>Project settings</h2>
					<a class="text-link" href={resolve('/compute')}>Manage</a>
				</div>
				<dl class="settings-list">
					<div>
						<dt>Region</dt>
						<dd>{projectState.project.region}</dd>
					</div>
					<div>
						<dt>Default compute size</dt>
						<dd>{projectState.project.defaultCompute}</dd>
					</div>
					<div>
						<dt>History retention</dt>
						<dd>{projectState.project.retention}</dd>
					</div>
					<div>
						<dt>Engine version</dt>
						<dd>{projectState.project.engineVersion}</dd>
					</div>
				</dl>
			</section>
		</div>
	</div>

	{#if problems.length}
		<div class="alerts">
			{#each problems as problem (problem.name)}
				<p class="alert"><a href={problem.href}>{problem.name}</a>: {problem.error}</p>
			{/each}
		</div>
	{/if}

	<div class="cards secondary">
		<Chart title="Queries in each hour" show="columns" trend={perHourTrend} colors={stateColors} />
		<section class="card">
			<div class="card-head">
				<h2>Tables</h2>
				<a class="text-link" href={resolve('/catalog')}>Browse catalog</a>
			</div>
			{#if data.tables.length}
				<div class="scroll-x">
					<table class="list">
						<thead>
							<tr>
								<th scope="col">Name</th>
								<th scope="col">Schema</th>
								<th class="number" scope="col">Queries, 24 h</th>
							</tr>
						</thead>
						<tbody>
							{#each data.tables as { catalog, schema, table, reads } (`${schema}.${table}`)}
								<tr>
									<td>
										<a href={resolve('/catalog/[catalog]/[schema]/[table]', { catalog, schema, table })}>
											{table}
										</a>
									</td>
									<td class="soft">{catalog}.{schema}</td>
									<td class="number">{format(reads)}</td>
								</tr>
							{/each}
						</tbody>
					</table>
				</div>
			{:else}
				<p class="soft empty-note">
					Start <code>scalake serve</code> to browse live warehouse tables, or open the
					<a href={resolve('/sql')}>SQL Editor</a> and <a href={resolve('/dashboards')}>Dashboards</a>.
				</p>
			{/if}
		</section>
	</div>
</div>

<dialog bind:this={connectDialog} aria-label="Connect to Scalake" closedby="any">
	<div class="dialog-head">
		<h2>Connect to {projectState.project.name}</h2>
		<button class="icon-button" type="button" aria-label="Close" onclick={() => connectDialog.close()}>
			<Icon name="close" />
		</button>
	</div>
	<p class="soft">Query Iceberg tables and files on branch <strong>{projectState.branchName}</strong> over HTTP or the CLI.</p>
	<div class="connect-box">
		<span class="connect-label">Local server endpoint</span>
		<div class="connect-row">
			<code>{connectionUrl}</code>
			<button class="button quiet" type="button" onclick={copyConnection}>
				{copied ? 'Copied' : 'Copy'}
			</button>
		</div>
	</div>
	<div class="connect-box">
		<span class="connect-label">Start server &amp; open SQL shell</span>
		<pre><code>scalake serve
scalake sql</code></pre>
	</div>
	<div class="dialog-actions">
		<a class="button" href={resolve('/sql')} onclick={() => connectDialog.close()}>Open SQL Editor</a>
	</div>
</dialog>

<style>
	.dashboard {
		max-width: 82rem;
	}

	.title-row {
		display: flex;
		align-items: center;
		justify-content: space-between;
		gap: 1rem;
		margin-bottom: 1.25rem;
	}

	h1 {
		font-size: 1.5rem;
		font-weight: 500;
		letter-spacing: -0.02em;
	}

	.top-grid {
		display: grid;
		grid-template-columns: minmax(0, 1.55fr) minmax(20rem, 1fr);
		gap: 1.125rem;
		align-items: stretch;
	}

	.monitoring {
		display: flex;
		flex-direction: column;
	}

	.monitoring h2 {
		margin-bottom: 0.9rem;
	}

	.controls {
		display: flex;
		flex-wrap: wrap;
		align-items: end;
		gap: 0.75rem;
		margin-bottom: 1rem;
	}

	.control {
		display: grid;
		gap: 0.3rem;
	}

	.control label {
		color: var(--soft);
		font-size: 0.75rem;
		font-weight: 500;
	}

	.select-box {
		position: relative;
		display: inline-flex;
		align-items: center;
		gap: 0.45rem;
		min-width: 11.5rem;
		padding: 0.35rem 1.8rem 0.35rem 0.65rem;
		border: 1px solid var(--rule);
		border-radius: 6px;
		background: var(--surface);
	}

	.select-box:focus-within {
		outline: 2px solid var(--accent);
		outline-offset: 1px;
	}

	.select-box select {
		appearance: none;
		border: 0;
		padding: 0;
		background: transparent;
		font-size: 0.8125rem;
		font-weight: 500;
		cursor: pointer;
	}

	.select-box select:focus-visible {
		outline: none;
	}

	.select-arrow {
		position: absolute;
		right: 0.5rem;
		display: inline-flex;
		color: var(--soft);
		pointer-events: none;
	}

	.refresh {
		height: 2.1rem;
	}

	.chart-wrap {
		margin-top: auto;
		padding-top: 0.5rem;
	}

	.side-cards {
		display: flex;
		flex-direction: column;
		gap: 1.125rem;
		min-width: 0;
	}

	.card-head {
		display: flex;
		align-items: center;
		justify-content: space-between;
		gap: 0.75rem;
		margin-bottom: 0.75rem;
	}

	.card-head h2 {
		margin: 0;
		font-size: 0.9375rem;
	}

	.text-link {
		padding: 0;
		border: 0;
		background: none;
		color: var(--accent);
		font-size: 0.8125rem;
		font-weight: 500;
		text-decoration: none;
		cursor: pointer;
	}

	.text-link:hover {
		text-decoration: underline;
	}

	.pill {
		display: inline-flex;
		align-items: center;
		padding: 0.08rem 0.42rem;
		border-radius: 4px;
		background: var(--pill-bg);
		color: var(--pill-ink);
		font-size: 0.7rem;
		font-weight: 500;
		line-height: 1.4;
	}

	.status-pill {
		display: inline-flex;
		align-items: center;
		gap: 0.3rem;
		padding: 0.08rem 0.5rem;
		border-radius: 999px;
		background: var(--good-bg);
		color: var(--good-ink);
		font-size: 0.72rem;
		font-weight: 500;
		line-height: 1.4;
		white-space: nowrap;
	}

	.dot {
		width: 6px;
		height: 6px;
		border-radius: 999px;
		background: var(--good);
	}

	.branch-table {
		width: 100%;
		white-space: nowrap;
		font-size: 0.8125rem;
	}

	.branch-table th {
		padding: 0.35rem 0.5rem 0.5rem 0;
		color: var(--soft);
		font-size: 0.75rem;
		font-weight: 500;
		border-bottom: 1px solid var(--rule);
	}

	.branch-table td {
		padding: 0.65rem 0.5rem 0.35rem 0;
		border-bottom: 0;
	}

	.branch-table tr + tr td {
		border-top: 1px solid var(--rule);
	}

	.branch-table .right {
		text-align: right;
		padding-right: 0;
	}

	.branch-pick {
		display: inline-flex;
		align-items: center;
		gap: 0.4rem;
		padding: 0;
		border: 0;
		background: none;
		color: var(--ink);
		font-weight: 500;
		cursor: pointer;
	}

	.branch-pick:hover {
		color: var(--accent);
	}

	.compute-cell {
		display: inline-flex;
		align-items: center;
		gap: 0.45rem;
	}

	.compute-cell a {
		font-weight: 500;
		text-decoration: none;
	}

	.compute-cell a:hover {
		text-decoration: underline;
	}

	.creator {
		display: inline-flex;
		align-items: center;
		justify-content: center;
		width: 1.6rem;
		height: 1.6rem;
		border-radius: 999px;
		color: #ffffff;
		font-size: 0.75rem;
		font-weight: 600;
	}

	.settings-list {
		margin: 0;
	}

	.settings-list > div {
		display: flex;
		align-items: center;
		justify-content: space-between;
		gap: 1rem;
		padding: 0.65rem 0;
		border-top: 1px solid var(--rule);
		font-size: 0.8125rem;
	}

	.settings-list > div:first-child {
		border-top: 0;
		padding-top: 0.25rem;
	}

	.settings-list > div:last-child {
		padding-bottom: 0.15rem;
	}

	dt {
		color: var(--soft);
	}

	dd {
		margin: 0;
		color: var(--ink);
		font-weight: 500;
		text-align: right;
	}

	.alerts {
		margin-top: 1.125rem;
	}

	.secondary {
		margin-top: 1.125rem;
	}

	.empty-note {
		font-size: 0.8125rem;
		line-height: 1.6;
	}

	.empty-note code {
		padding: 0.1rem 0.35rem;
		border-radius: 4px;
		background: var(--sunken);
		font-family: var(--mono);
		font-size: 0.75rem;
	}

	dialog {
		width: min(92vw, 30rem);
		padding: 1.25rem;
		border: 1px solid var(--rule);
		border-radius: 10px;
		background: var(--surface);
		color: var(--ink);
		box-shadow: 0 12px 32px rgb(0 0 0 / 0.16);
	}

	dialog::backdrop {
		background: rgb(0 0 0 / 0.4);
	}

	.dialog-head {
		display: flex;
		align-items: center;
		justify-content: space-between;
		margin-bottom: 0.5rem;
	}

	.dialog-head h2 {
		font-size: 1rem;
	}

	.connect-box {
		margin-top: 0.9rem;
	}

	.connect-label {
		display: block;
		margin-bottom: 0.3rem;
		color: var(--soft);
		font-size: 0.75rem;
		font-weight: 500;
	}

	.connect-row {
		display: flex;
		align-items: center;
		justify-content: space-between;
		gap: 0.5rem;
		padding: 0.4rem 0.5rem 0.4rem 0.75rem;
		border: 1px solid var(--rule);
		border-radius: 6px;
		background: var(--sunken);
	}

	.connect-row code,
	pre {
		font-family: var(--mono);
		font-size: 0.8125rem;
	}

	pre {
		margin: 0;
		padding: 0.65rem 0.75rem;
		border: 1px solid var(--rule);
		border-radius: 6px;
		background: var(--sunken);
		overflow-x: auto;
	}

	.dialog-actions {
		display: flex;
		justify-content: flex-end;
		margin-top: 1.1rem;
	}

	@media (max-width: 1050px) {
		.top-grid {
			grid-template-columns: minmax(0, 1fr);
		}
	}
</style>
