<script lang="ts">
	import '../app.css';
	import { afterNavigate } from '$app/navigation';
	import { resolve } from '$app/paths';
	import { page } from '$app/state';
	import { isSample } from '#lib/api/index.ts';
	import { editor } from '#lib/editor.svelte.ts';
	import Icon from '#lib/Icon.svelte';
	import { address, groups } from '#lib/nav.ts';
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
		const isDark = getComputedStyle(root).colorScheme === 'dark' ||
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
			<img src={resolve('/') + 'favicon.svg'} alt="" width="22" height="22" />Scalake
		</a>
		<div class="search"><Search /></div>
		{#if isSample}
			<span class="sample" title="There is no server yet. The tables are made up.">Sample data</span>
		{/if}
		<button class="icon-button" type="button" aria-label="Switch between light and dark" onclick={switchTheme}>
			<Icon name="theme" />
		</button>
	</header>

	<nav aria-label="Main">
		<a class="button new" href={resolve('/sql')} onclick={() => editor.open()}><Icon name="plus" />New query</a>
		<a class="link" href={resolve('/')} aria-current={page.url.pathname === resolve('/') ? 'page' : undefined}>
			<Icon name="home" />Home
		</a>
		{#each groups as group, i (i)}
			{#if group.label}<p class="group">{group.label}</p>{/if}
			<ul>
				{#each group.sections as section (section.slug)}
					{const href = $derived(address(section))}
					<li>
						<a
							class={{ link: true, planned: section.plan }}
							{href}
							aria-current={isCurrent(href) ? 'page' : undefined}
						>
							<Icon name={section.icon} />{section.label}
							{#if section.plan}<span class="hidden">, planned</span>{/if}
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
		grid-template: auto minmax(0, 1fr) / 13.5rem minmax(0, 1fr);
		height: 100dvh;
	}

	header {
		grid-column: 1 / -1;
		display: flex;
		align-items: center;
		gap: 0.75rem;
		padding: 0.5rem 0.75rem;
	}

	.brand {
		display: flex;
		align-items: center;
		gap: 0.5rem;
		color: var(--ink);
		font-size: 1.05rem;
		font-weight: 700;
		letter-spacing: -0.02em;
		text-decoration: none;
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

	nav {
		overflow-y: auto;
		padding: 0.25rem 0.75rem 1rem;
		background: var(--ground);
	}

	.new {
		margin-bottom: 0.75rem;
	}

	.group {
		margin: 1rem 0 0.25rem;
		padding-left: 0.5rem;
		color: var(--soft);
		font-size: 0.75rem;
		font-weight: 500;
	}

	.link {
		display: flex;
		align-items: center;
		gap: 0.6rem;
		padding: 0.35rem 0.5rem;
		border-radius: 4px;
		color: inherit;
		text-decoration: none;
	}

	.link:hover {
		background: var(--hover);
	}

	.planned {
		color: var(--soft);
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
		border-top-left-radius: 8px;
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

		nav {
			display: none;
		}

		.toggled nav {
			display: block;
			position: absolute;
			inset: 3.25rem auto 0 0;
			z-index: 1;
			width: 15rem;
			border: 1px solid var(--rule);
			border-left: 0;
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
