<script lang="ts">
	import type { PageProps } from './$types';

	let { data }: PageProps = $props();
</script>

<svelte:head><title>{data.section.label} · Scalake</title></svelte:head>

<div class="page">
	<h1>{data.section.label}</h1>
	<p>{data.section.plan}</p>
	<p class="soft">This is planned and not built yet.</p>
</div>
