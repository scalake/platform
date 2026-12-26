<script lang="ts">
	import { resolve } from '$app/paths';
	import { page } from '$app/state';

	const repo = 'https://github.com/scalake/platform';
	const home = resolve('/');
	const quickstart = resolve('/quickstart');
	const onQuickstart = $derived(page.url.pathname.replace(/\/$/, '').endsWith('/quickstart'));
</script>

<a class="skip" href="#main">Skip to content</a>

<p class="banner">
	SQL over files works from source. There is no packaged release yet.
	<a href={quickstart}>Try the quickstart</a>
</p>

<header>
	<div class="wrap">
		<a class="brand" href={home}>
			<svg viewBox="0 0 32 32" aria-hidden="true">
				<path d="M16 2c8 0 14 5 14 13S24 30 15 30 2 24 2 16 8 2 16 2Z" fill="#bfe0ee" />
				<path d="M17 8c5 0 8 3 8 8s-4 9-9 9-8-4-8-9 4-8 9-8Z" fill="#4f9cc0" />
				<path d="M17.5 13c3 0 4 2 4 4s-2 4-4 4-4-2-4-4 1-4 4-4Z" fill="#0c4a72" />
			</svg>
			Scalake
		</a>
		<nav aria-label="Main">
			<a href="{home}#today">Today</a>
			<a href={quickstart} aria-current={onQuickstart ? 'page' : undefined}>Quickstart</a>
			<a href="{home}#platform">Platform</a>
			<a href="{home}#order">Progress</a>
		</nav>
		<a class="source" href={repo}>GitHub</a>
		<a class="button" href={quickstart}>Try it</a>
	</div>
</header>
