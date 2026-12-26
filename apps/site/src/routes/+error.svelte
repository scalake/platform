<script lang="ts">
	import { resolve } from '$app/paths';
	import { page } from '$app/state';
</script>

<svelte:head>
	<title>{page.status} · Scalake</title>
</svelte:head>

<main class="missing" id="main">
	<div class="wrap">
		<h1>{page.status === 404 ? 'There is nothing at this address' : 'Something went wrong'}</h1>
		<p><a href={resolve('/')}>Go to the home page</a></p>
	</div>
</main>
