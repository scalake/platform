<script lang="ts">
	import { resolve } from '$app/paths';
	import { page } from '$app/state';
	import { api, fullName, type TableName } from './api/index.ts';
	import Icon from './Icon.svelte';

	/** With `onpick`, a table is a button that calls it. Without, a link to its page. */
	let { onpick }: { onpick?: (name: TableName) => void } = $props();

	let filter = $state('');
	const catalogs = api.catalogs();
	const matches = (name: TableName) => fullName(name).includes(filter.trim().toLowerCase());
</script>

<div class="tree">
	<input type="search" placeholder="Filter tables" aria-label="Filter tables" bind:value={filter} />
	{#await catalogs then list}
		{#each list as catalog (catalog.name)}
			<details open>
				<summary><Icon name="chevron" /><Icon name="catalog" />{catalog.name}</summary>
				{#each catalog.schemas as schema (schema.name)}
					{const tables = $derived(
						schema.tables
							.map((table) => ({ catalog: catalog.name, schema: schema.name, table }))
							.filter(matches)
					)}
					{#if tables.length}
						<details open>
							<summary><Icon name="chevron" /><Icon name="folder" />{schema.name}</summary>
							<ul>
								{#each tables as name (name.table)}
									{const href = $derived(resolve('/catalog/[catalog]/[schema]/[table]', { ...name }))}
									<li>
										{#if onpick}
											<button type="button" onclick={() => onpick(name)}>
												<Icon name="table" />{name.table}
											</button>
										{:else}
											<a {href} aria-current={page.url.pathname === href ? 'page' : undefined}>
												<Icon name="table" />{name.table}
											</a>
										{/if}
									</li>
								{/each}
							</ul>
						</details>
					{/if}
				{/each}
			</details>
		{/each}
	{:catch error}
		<p role="alert">{error.message}</p>
	{/await}
</div>

<style>
	input {
		width: 100%;
		margin-bottom: 0.5rem;
	}

	details details {
		padding-left: 1rem;
	}

	summary,
	a,
	button {
		display: flex;
		align-items: center;
		gap: 0.4rem;
		width: 100%;
		padding: 0.3rem 0.4rem;
		border: 0;
		border-radius: 4px;
		background: none;
		color: inherit;
		text-align: left;
		text-decoration: none;
		cursor: pointer;
	}

	summary {
		list-style: none;
	}

	summary::-webkit-details-marker {
		display: none;
	}

	details[open] > summary > :global(svg:first-child) {
		transform: rotate(90deg);
	}

	ul {
		padding-left: 2.4rem;
	}

	summary:hover,
	a:hover,
	button:hover {
		background: var(--hover);
	}

	a[aria-current] {
		background: var(--selected);
		color: var(--accent);
	}
</style>
