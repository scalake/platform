<script lang="ts">
	import '../app.css';
	import { afterNavigate } from '$app/navigation';
	import { resolve } from '$app/paths';
	import { page } from '$app/state';
	import { isSample } from '#lib/api/index.ts';
	import Icon from '#lib/Icon.svelte';
	import { address, groups } from '#lib/nav.ts';
	import { branches, projects, projectState } from '#lib/project.svelte.ts';
	import Search from '#lib/Search.svelte';
	import type { LayoutProps } from './$types';

	let { children }: LayoutProps = $props();

	/** Hides the sidebar on a wide screen, and shows it on a narrow one. */
	let toggled = $state(false);
	const narrow = matchMedia('(max-width: 800px)');

	afterNavigate(() => {
		if (narrow.matches) toggled = false;
	});

	const isCurrent = (href: string) => page.url.pathname === href || page.url.pathname.startsWith(`${href}/`);

	function switchTheme() {
		const root = document.documentElement;
		const isDark =
			getComputedStyle(root).colorScheme === 'dark' ||
			(!root.dataset.theme && matchMedia('(prefers-color-scheme: dark)').matches);
		root.dataset.theme = isDark ? 'light' : 'dark';
		try {
			localStorage.setItem('theme', root.dataset.theme);
		} catch {
			// Storage can be blocked. The choice then lasts until the page is closed.
		}
	}
</script>

<div class={{ shell: true, toggled }}>
	<header>
		<button
			class="icon-button"
			type="button"
			aria-label="Toggle the sidebar"
			onclick={() => (toggled = !toggled)}
		>
			<Icon name="menu" />
		</button>
		<a class="brand" href={resolve('/')}>
			<img src={resolve('/') + 'favicon.svg'} alt="" width="20" height="20" />
			<span>Scalake</span>
		</a>
		<span class="divider" aria-hidden="true"></span>
		<span class="product">
			<span class="product-mark" aria-hidden="true"></span>
			Lakehouse
		</span>
		<div class="search"><Search /></div>
		{#if isSample}
			<span class="sample" title="There is no server yet. Everything shown is made up.">Sample data</span>
		{/if}
		<button class="icon-button" type="button" aria-label="Switch between light and dark" onclick={switchTheme}>
			<Icon name="theme" />
		</button>
		<span class="avatar" title="Workspace member" aria-hidden="true"></span>
	</header>

	<nav aria-label="Main">
		{#each groups as group, i (i)}
			{#if group.label}<p class="group">{group.label}</p>{/if}

			{#if group.switcher === 'project'}
				<div class="switcher">
					<Icon name="project" />
					<select aria-label="Project" bind:value={projectState.projectId}>
						{#each projects as p (p.id)}
							<option value={p.id}>{p.name}</option>
						{/each}
					</select>
					<span class="chevrons" aria-hidden="true"><Icon name="chevrons" /></span>
				</div>
			{:else if group.switcher === 'branch'}
				<div class="switcher">
					<Icon name="branch" />
					<select aria-label="Branch" bind:value={projectState.branchName}>
						{#each branches as b (b.name)}
							<option value={b.name}>{b.name}</option>
						{/each}
					</select>
					<span class="chevrons" aria-hidden="true"><Icon name="chevrons" /></span>
				</div>
			{/if}

			<ul>
				{#if i === 0}
					<li>
						<a class="link" href={resolve('/')} aria-current={page.url.pathname === resolve('/') ? 'page' : undefined}>
							<Icon name="dashboards" />Dashboard
						</a>
					</li>
				{/if}
				{#each group.sections as section (section.slug)}
					{const href = $derived(address(section))}
					<li>
						<a class="link" {href} aria-current={isCurrent(href) ? 'page' : undefined}>
							<Icon name={section.icon} />{section.label}
						</a>
					</li>
				{/each}
			</ul>
		{/each}
	</nav>

	<main>{@render children()}</main>
</div>

<style>
	.shell {
		display: grid;
		grid-template: auto minmax(0, 1fr) / 14.5rem minmax(0, 1fr);
		height: 100dvh;
		background: var(--surface);
	}

	header {
		grid-column: 1 / -1;
		display: flex;
		align-items: center;
		gap: 0.65rem;
		height: 3.125rem;
		padding: 0 0.85rem;
		background: var(--surface);
	}

	.brand {
		display: flex;
		align-items: center;
		gap: 0.45rem;
		color: var(--ink);
		font-size: 1rem;
		font-weight: 700;
		letter-spacing: -0.02em;
		text-decoration: none;
	}

	.divider {
		width: 1px;
		height: 1rem;
		background: var(--rule);
		margin: 0 0.15rem;
	}

	.product {
		display: inline-flex;
		align-items: center;
		gap: 0.4rem;
		color: var(--ink);
		font-size: 0.875rem;
		font-weight: 500;
	}

	.product-mark {
		width: 0.875rem;
		height: 0.875rem;
		border-radius: 3px;
		background: linear-gradient(180deg, #ff5f46 0%, #ff5f46 38%, #f8c4b4 38%, #f8c4b4 68%, #f1f5f9 68%);
		border: 1px solid rgb(0 0 0 / 0.08);
	}

	.search {
		flex: 1;
		display: flex;
		justify-content: center;
		min-width: 0;
	}

	.sample {
		padding: 0.1rem 0.5rem;
		border-radius: 3px;
		background: var(--notice);
		color: #2b2b2b;
		font-size: 0.75rem;
		font-weight: 500;
		white-space: nowrap;
	}

	.avatar {
		width: 1.75rem;
		height: 1.75rem;
		border-radius: 999px;
		background: var(--sunken);
		border: 1px solid var(--rule);
		flex: none;
	}

	nav {
		overflow-y: auto;
		padding: 0.65rem 0.85rem 1.25rem;
		background: var(--surface);
	}

	.group {
		margin: 1rem 0 0.4rem;
		padding-left: 0.25rem;
		color: var(--soft);
		font-size: 0.6875rem;
		font-weight: 600;
		letter-spacing: 0.05em;
		text-transform: uppercase;
	}

	.group:first-child {
		margin-top: 0.25rem;
	}

	.switcher {
		position: relative;
		display: flex;
		align-items: center;
		gap: 0.45rem;
		margin-bottom: 0.55rem;
		padding: 0.35rem 0.55rem;
		border: 1px solid var(--rule);
		border-radius: 6px;
		background: var(--surface);
		color: var(--ink);
	}

	.switcher:hover {
		background: var(--hover);
	}

	.switcher:focus-within {
		outline: 2px solid var(--accent);
		outline-offset: 1px;
	}

	.switcher select {
		appearance: none;
		flex: 1;
		min-width: 0;
		padding: 0.1rem 1.2rem 0.1rem 0;
		border: 0;
		background: transparent;
		font-size: 0.8125rem;
		font-weight: 500;
		cursor: pointer;
	}

	.switcher select:focus-visible {
		outline: none;
	}

	.chevrons {
		position: absolute;
		right: 0.5rem;
		display: inline-flex;
		color: var(--soft);
		pointer-events: none;
	}

	.link {
		display: flex;
		align-items: center;
		gap: 0.55rem;
		padding: 0.38rem 0.55rem;
		border-radius: 6px;
		color: var(--ink);
		font-size: 0.8125rem;
		text-decoration: none;
	}

	.link:hover {
		background: var(--hover);
	}

	.link[aria-current] {
		background: var(--selected);
		color: var(--accent);
		font-weight: 500;
	}

	main {
		overflow: auto;
		min-width: 0;
		border: 1px solid var(--rule);
		border-width: 1px 0 0 1px;
		border-top-left-radius: 10px;
		background: var(--surface);
	}

	.toggled {
		grid-template-columns: 0 minmax(0, 1fr);
	}

	.toggled nav {
		display: none;
	}

	@media (max-width: 800px) {
		.shell {
			position: relative;
			grid-template-columns: minmax(0, 1fr);
		}

		.product,
		.divider {
			display: none;
		}

		nav {
			display: none;
		}

		.toggled nav {
			display: block;
			position: absolute;
			inset: 3.125rem auto 0 0;
			z-index: 2;
			width: 15.5rem;
			border-right: 1px solid var(--rule);
			border-top: 1px solid var(--rule);
		}

		main {
			border-left: 0;
			border-radius: 0;
		}

		.search :global(kbd) {
			display: none;
		}
	}
</style>
