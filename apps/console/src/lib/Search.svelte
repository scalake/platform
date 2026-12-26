<script lang="ts">
	import { goto } from '$app/navigation';
	import { resolve } from '$app/paths';
	import { api } from './api/index.ts';
	import Icon from './Icon.svelte';
	import type { IconName } from './icons.ts';
	import { address, sections } from './nav.ts';

	type Item = { label: string; href: string; icon: IconName };

	let dialog: HTMLDialogElement;
	let query = $state('');
	let tables = $state<Item[]>([]);

	const pages: Item[] = sections.map((section) => ({
		label: section.label,
		icon: section.icon,
		href: address(section)
	}));
	const found = $derived(
		[...pages, ...tables].filter((item) => item.label.toLowerCase().includes(query.trim().toLowerCase()))
	);

	async function open() {
		if (dialog.open) return;
		query = '';
		dialog.showModal();
		const catalogs = await api.catalogs();
		tables = catalogs.flatMap((catalog) =>
			catalog.schemas.flatMap((schema) =>
				schema.tables.map((table) => ({
					label: `${catalog.name}.${schema.name}.${table}`,
					icon: 'table' as const,
					href: resolve('/catalog/[catalog]/[schema]/[table]', {
						catalog: catalog.name,
						schema: schema.name,
						table
					})
				}))
			)
		);
	}

	function onkeydown(event: KeyboardEvent) {
		if ((event.ctrlKey || event.metaKey) && event.key.toLowerCase() === 'k') {
			event.preventDefault();
			open();
		}
	}

	function onsubmit(event: SubmitEvent) {
		event.preventDefault();
		if (!found.length) return;
		dialog.close();
		goto(found[0].href);
	}
</script>

<svelte:window {onkeydown} />

<button class="open" type="button" onclick={open}>
	<Icon name="search" /><span>Search pages and tables</span><kbd>Ctrl K</kbd>
</button>

<dialog bind:this={dialog} aria-label="Search" closedby="any">
	<form {onsubmit}>
		<input type="search" placeholder="Search pages and tables" aria-label="Search" bind:value={query} />
	</form>
	<ul>
		{#each found as item (item.href)}
			<li>
				<a href={item.href} onclick={() => dialog.close()}><Icon name={item.icon} />{item.label}</a>
			</li>
		{:else}
			<li class="none">Nothing matches.</li>
		{/each}
	</ul>
</dialog>

<style>
	.open {
		display: flex;
		align-items: center;
		gap: 0.5rem;
		width: min(100%, 34rem);
		padding: 0.4rem 0.7rem;
		border: 1px solid var(--rule);
		border-radius: 6px;
		background: var(--surface);
		color: var(--soft);
		cursor: pointer;
	}

	.open span {
		overflow: hidden;
		text-overflow: ellipsis;
		white-space: nowrap;
	}

	kbd {
		margin-left: auto;
		font: 400 0.75rem var(--mono);
		white-space: nowrap;
	}

	dialog {
		width: min(92vw, 36rem);
		margin-top: 12vh;
		padding: 0.75rem;
		border: 1px solid var(--rule);
		border-radius: 8px;
		background: var(--surface);
		color: var(--ink);
	}

	dialog::backdrop {
		background: rgb(0 0 0 / 0.4);
	}

	input {
		width: 100%;
	}

	ul {
		max-height: 50vh;
		margin-top: 0.5rem;
		overflow-y: auto;
	}

	a,
	.none {
		display: flex;
		align-items: center;
		gap: 0.6rem;
		padding: 0.45rem 0.5rem;
		border-radius: 4px;
		color: inherit;
		text-decoration: none;
	}

	a:hover {
		background: var(--hover);
	}
</style>
