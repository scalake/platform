<script lang="ts">
	import { resolve } from '$app/paths';
	import { api } from '#lib/api/index.ts';
	import Icon from '#lib/Icon.svelte';

	const catalogs = api.catalogs();
</script>

<svelte:head><title>Home · Scalake</title></svelte:head>

<div class="page">
	<h1>Home</h1>
	<ul class="starts">
		<li>
			<a href={resolve('/sql')}><Icon name="sql" /><span><b>Write a query</b>Open the SQL editor.</span></a>
		</li>
		<li>
			<a href={resolve('/catalog')}>
				<Icon name="catalog" /><span><b>Browse the catalog</b>Find a table and look at its rows.</span>
			</a>
		</li>
	</ul>

	<h2>Tables</h2>
	{#await catalogs then list}
		<table>
			<thead><tr><th scope="col">Name</th><th scope="col">Schema</th></tr></thead>
			<tbody>
				{#each list as catalog (catalog.name)}
					{#each catalog.schemas as schema (schema.name)}
						{#each schema.tables as table (table)}
							<tr>
								<td>
									<a
										href={resolve('/catalog/[catalog]/[schema]/[table]', {
											catalog: catalog.name,
											schema: schema.name,
											table
										})}>{table}</a
									>
								</td>
								<td>{catalog.name}.{schema.name}</td>
							</tr>
						{/each}
					{/each}
				{/each}
			</tbody>
		</table>
	{:catch error}
		<p role="alert">{error.message}</p>
	{/await}
</div>

<style>
	.starts {
		display: grid;
		grid-template-columns: repeat(auto-fit, minmax(15rem, 1fr));
		gap: 1rem;
		max-width: 44rem;
		margin: 1.25rem 0 2rem;
	}

	.starts a {
		display: flex;
		gap: 0.75rem;
		padding: 1rem;
		border: 1px solid var(--rule);
		border-radius: 6px;
		color: inherit;
		text-decoration: none;
	}

	.starts a:hover {
		border-color: var(--accent);
	}

	b {
		display: block;
		font-weight: 600;
	}

	table {
		width: 100%;
		margin-top: 0.5rem;
	}

	th {
		color: var(--soft);
		font-weight: 500;
	}
</style>
