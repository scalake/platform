<script lang="ts">
	import { resolve } from '$app/paths';
	import { page } from '$app/state';
</script>

<svelte:head><title>{page.status} · Scalake</title></svelte:head>

<div class="page">
	<h1>{page.status === 404 ? 'There is nothing at this address' : 'Something went wrong'}</h1>
	<p class="soft">{page.error?.message}</p>
	<p><a href={resolve('/')}>Go to the home page</a></p>
</div>
