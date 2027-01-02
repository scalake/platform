<script lang="ts">
	import '../app.css';
	import Footer from '#lib/Footer.svelte';
	import Header from '#lib/Header.svelte';
	import type { LayoutProps } from './$types';

	let { children }: LayoutProps = $props();
	let showAnnouncement = $state(true);
</script>

<div class={['site-shell', { 'has-announcement': showAnnouncement }]}>
	<Header {showAnnouncement} onDismiss={() => (showAnnouncement = false)} />
	{@render children()}
	<Footer />
</div>
