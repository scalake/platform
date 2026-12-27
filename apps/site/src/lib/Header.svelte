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
	Iceberg tables and a local server work from source. There is no packaged release yet.
	<a href={quickstart}>Try the quickstart</a>
</p>

<header>
	<div class="wrap">
		<a class="brand" href={home}>
			<svg viewBox="0 0 32 32" aria-hidden="true">
				<path d="M16.4 2.2c6.6.2 12.2 4.4 13.2 10.6.9 5.6-1.8 11.4-6.8 14.2-4.4 2.5-10.2 2.6-14.4.2C3.6 24.4 1.6 19.2 2.4 14.2 3.3 8.4 8.8 2 16.4 2.2Z" fill="#ceebff" />
				<path d="M17.1 8.15c4.7.15 8 3.25 8.05 7.7.05 4.55-3.55 8.25-8.55 8.3-4.7.05-8.25-3.4-8.3-7.75C8.25 11.9 11.9 8 17.1 8.15Z" fill="#4f9cc0" />
				<path d="M17.55 13.15c2.75.05 4.5 1.85 4.5 4.2 0 2.4-1.85 4.25-4.5 4.25s-4.5-1.85-4.5-4.25c0-2.35 1.75-4.25 4.5-4.2Z" fill="#173f66" />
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
