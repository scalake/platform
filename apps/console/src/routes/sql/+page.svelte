<script lang="ts">
	import { fullName } from '#lib/api/index.ts';
	import CatalogTree from '#lib/CatalogTree.svelte';
	import { editor } from '#lib/editor.svelte.ts';
	import Icon from '#lib/Icon.svelte';
	import ResultChart from '#lib/ResultChart.svelte';
	import ResultGrid from '#lib/ResultGrid.svelte';

	const tab = $derived(editor.current);

	function onkeydown(event: KeyboardEvent) {
		if ((event.ctrlKey || event.metaKey) && event.key === 'Enter') {
			event.preventDefault();
			tab.run();
		}
	}
</script>

<svelte:head><title>SQL editor · Scalake</title></svelte:head>

<div class="editor">
	<aside aria-label="Tables">
		<CatalogTree onpick={(name) => editor.open(`SELECT * FROM ${fullName(name)} LIMIT 100`)} />
	</aside>

	<div class="work">
		<h1 class="hidden">SQL editor</h1>
		<div class="tabs">
			{#each editor.tabs as item (item)}
				<div class={{ tab: true, current: item === tab }}>
					<button type="button" aria-pressed={item === tab} onclick={() => (editor.current = item)}>
						{item.title}
					</button>
					<button
						class="icon-button"
						type="button"
						aria-label="Close {item.title}"
						onclick={() => editor.close(item)}
					>
						<Icon name="close" />
					</button>
				</div>
			{/each}
			<button class="icon-button" type="button" aria-label="New query" onclick={() => editor.open()}>
				<Icon name="plus" />
			</button>
		</div>

		<div class="bar">
			<button class="button" type="button" disabled={tab.running || !tab.sql.trim()} onclick={() => tab.run()}>
				<Icon name="play" />Run
			</button>
			<span class="soft">Ctrl Enter</span>
		</div>

		<textarea
			aria-label="SQL"
			placeholder="SELECT * FROM sample.sales.orders"
			spellcheck="false"
			autocapitalize="off"
			bind:value={tab.sql}
			{onkeydown}
		></textarea>

		<section class="results" aria-label="Results" aria-live="polite">
			{#if tab.running}
				<p class="message soft">Running</p>
			{:else if tab.error}
				<p class="message error">{tab.error}</p>
			{:else if tab.result}
				<div class="views">
					<button type="button" aria-pressed={tab.view === 'rows'} onclick={() => (tab.view = 'rows')}>Rows</button>
					<button type="button" aria-pressed={tab.view === 'chart'} onclick={() => (tab.view = 'chart')}>Chart</button>
				</div>
				{#if tab.view === 'rows'}
					<ResultGrid result={tab.result} label="Rows" />
				{:else}
					<ResultChart result={tab.result} />
				{/if}
				<p class="count soft">{tab.result.rows.length} {tab.result.rows.length === 1 ? 'row' : 'rows'}</p>
			{:else}
				<p class="message soft">Run a query to see its rows here.</p>
			{/if}
		</section>
	</div>
</div>

<style>
	.editor {
		display: grid;
		grid-template-columns: 15rem minmax(0, 1fr);
		height: 100%;
	}

	aside {
		overflow-y: auto;
		padding: 0.75rem;
		border-right: 1px solid var(--rule);
	}

	.work {
		display: grid;
		grid-template-rows: auto auto minmax(8rem, 2fr) minmax(10rem, 3fr);
		min-height: 0;
	}

	.tabs {
		display: flex;
		align-items: center;
		overflow-x: auto;
		border-bottom: 1px solid var(--rule);
		background: var(--sunken);
	}

	.tab {
		display: flex;
		align-items: center;
		padding-right: 0.25rem;
		border-right: 1px solid var(--rule);
		white-space: nowrap;
	}

	.tab.current {
		background: var(--surface);
		box-shadow: inset 0 2px var(--accent);
	}

	.tab > button:first-child {
		padding: 0.5rem 0.25rem 0.5rem 0.9rem;
		border: 0;
		background: none;
		cursor: pointer;
	}

	.tab .icon-button {
		padding: 0.2rem;
	}

	.tab :global(svg) {
		width: 12px;
		height: 12px;
	}

	.bar {
		display: flex;
		align-items: center;
		gap: 0.75rem;
		padding: 0.6rem 0.9rem;
		border-bottom: 1px solid var(--rule);
		font-size: 0.8125rem;
	}

	textarea {
		padding: 0.9rem;
		border: 0;
		background: var(--surface);
		font: 400 0.875rem/1.6 var(--mono);
		resize: none;
	}

	textarea:focus-visible {
		outline-offset: -2px;
	}

	.results {
		display: flex;
		flex-direction: column;
		min-height: 0;
		border-top: 1px solid var(--rule);
	}

	.views {
		display: flex;
		border-bottom: 1px solid var(--rule);
	}

	.views button {
		padding: 0.4rem 0.9rem;
		border: 0;
		background: none;
		color: var(--soft);
		cursor: pointer;
	}

	.views button[aria-pressed='true'] {
		box-shadow: inset 0 -2px var(--accent);
		color: var(--ink);
		font-weight: 500;
	}

	.message {
		padding: 0.9rem;
	}

	.error {
		color: var(--error);
	}

	.count {
		margin-top: auto;
		padding: 0.4rem 0.9rem;
		border-top: 1px solid var(--rule);
		font-size: 0.8125rem;
	}

	@media (max-width: 800px) {
		.editor {
			grid-template-columns: minmax(0, 1fr);
		}

		aside {
			display: none;
		}
	}
</style>
