<script lang="ts">
	import { resolve } from '$app/paths';
	import type { WorkspaceItem } from '#lib/api/index.ts';
	import Chart from '#lib/Chart.svelte';
	import Icon from '#lib/Icon.svelte';
	import Split from '#lib/Split.svelte';
	import type { PageProps } from './$types';

	let { data }: PageProps = $props();

	let folder = $state<string | null>(null);

	const items = $derived(data.workspace.items);
	const folders = $derived([...new Set(items.map((item) => item.folder))].toSorted());
	const shown = $derived(
		items
			.filter((item) => folder === null || item.folder === folder)
			.toSorted((a, b) => b.changed.localeCompare(a.changed))
	);
	const kinds = { query: 'Query', dashboard: 'Dashboard', notebook: 'Notebook' };
	const icons = { query: 'queries', dashboard: 'dashboards', notebook: 'notebook' } as const;
	// In the order of the chart beside it, so that the colours agree
	const parts = $derived(
		(['query', 'dashboard', 'notebook'] as const).map((kind) => ({
			name: { query: 'Queries', dashboard: 'Dashboards', notebook: 'Notebooks' }[kind],
			value: items.filter((item) => item.kind === kind).length
		}))
	);
	const href = ({ kind }: WorkspaceItem) =>
		kind === 'query' ? resolve('/queries') : kind === 'dashboard' ? resolve('/dashboards') : null;
</script>

<svelte:head><title>Workspace · Scalake</title></svelte:head>

<div class="page">
	<h1>Workspace</h1>
	<p class="lead">Folders for your queries, notebooks and dashboards, shared with your team.</p>

	<ul class="folders">
		<li>
			<button type="button" aria-pressed={folder === null} onclick={() => (folder = null)}>
				<Icon name="folder" />All folders <span class="soft">{items.length}</span>
			</button>
		</li>
		{#each folders as name (name)}
			<li>
				<button type="button" aria-pressed={folder === name} onclick={() => (folder = name)}>
					<Icon name="folder" />{name}
					<span class="soft">{items.filter((item) => item.folder === name).length}</span>
				</button>
			</li>
		{/each}
	</ul>

	<div class="scroll-x">
		<table class="list">
			<thead>
				<tr>
					<th scope="col">Name</th><th scope="col">Kind</th><th scope="col">Folder</th>
					<th scope="col">Owner</th><th scope="col">Changed</th>
				</tr>
			</thead>
			<tbody>
				{#each shown as item (`${item.kind} ${item.folder} ${item.name}`)}
					{const to = $derived(href(item))}
					<tr>
						<td>
							<span class="name">
								<Icon name={icons[item.kind]} />
								{#if to}<a href={to}>{item.name}</a>{:else}{item.name}{/if}
							</span>
						</td>
						<td>{kinds[item.kind]}</td>
						<td>{item.folder}</td>
						<td>{item.owner}</td>
						<td>{item.changed}</td>
					</tr>
				{/each}
			</tbody>
		</table>
	</div>

	<div class="cards">
		<Chart title="Changes on each day" show="columns" trend={data.workspace.changes} first="Day" />
		<section class="card"><h2>What is in it</h2><Split label="Items by kind" {parts} /></section>
	</div>
</div>

<style>
	.folders {
		display: flex;
		flex-wrap: wrap;
		gap: 0.5rem;
		margin-bottom: 1rem;
	}

	button {
		display: flex;
		align-items: center;
		gap: 0.5rem;
		padding: 0.45rem 0.8rem;
		border: 1px solid var(--rule);
		border-radius: 6px;
		background: none;
		cursor: pointer;
	}

	button:hover {
		background: var(--hover);
	}

	button[aria-pressed='true'] {
		border-color: var(--accent);
		background: var(--selected);
	}

	.name {
		display: flex;
		align-items: center;
		gap: 0.5rem;
	}
</style>
