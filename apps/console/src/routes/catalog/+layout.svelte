<script lang="ts">
	import CatalogTree from '#lib/CatalogTree.svelte';
	import type { LayoutProps } from './$types';

	let { children }: LayoutProps = $props();
</script>

<div class="catalog">
	<aside aria-label="Tables"><CatalogTree /></aside>
	<div class="page">{@render children()}</div>
</div>

<style>
	.catalog {
		display: grid;
		grid-template-columns: 15rem minmax(0, 1fr);
		min-height: 100%;
	}

	aside {
		padding: 0.75rem;
		border-right: 1px solid var(--rule);
	}

	@media (max-width: 800px) {
		.catalog {
			grid-template-columns: minmax(0, 1fr);
			align-content: start;
		}

		aside {
			border-right: 0;
			border-bottom: 1px solid var(--rule);
		}
	}
</style>
