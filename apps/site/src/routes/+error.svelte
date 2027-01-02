<script lang="ts">
	import { resolve } from '$app/paths';
	import { page } from '$app/state';
	import DotField from '#lib/DotField.svelte';
</script>

<svelte:head>
	<title>{page.status} · Scalake</title>
</svelte:head>

<main id="main" class="error-main">
	<div class="frame-gutter">
		<div class="frame-box error-box">
			<div class="error-canvas" aria-hidden="true">
				<DotField variant="panel" />
			</div>

			<div class="error-card">
				<span class="error-code">{page.status}</span>
				<h1 class="heading-h2">
					{page.status === 404 ? 'There is nothing at this address' : 'Something went wrong'}
				</h1>
				<p class="error-copy">
					{page.status === 404
						? 'The page you asked for may have moved or does not exist.'
						: 'An unexpected error occurred while loading this page.'}
				</p>
				<div class="error-actions">
					<a class="btn btn-primary" href={resolve('/')}>Go to home page</a>
					<a class="btn btn-secondary" href={resolve('/quickstart')}>Try quickstart</a>
				</div>
			</div>
		</div>
	</div>
</main>

<style>
	.error-main {
		flex: 1;
		display: flex;
		flex-direction: column;
	}

	.error-box {
		flex: 1;
		position: relative;
		overflow: hidden;
		display: grid;
		place-items: center;
		padding-block: 5rem;
	}

	.error-canvas {
		position: absolute;
		inset: 0;
		opacity: 0.55;
		pointer-events: none;
		-webkit-mask-image: linear-gradient(to bottom, transparent 10%, #000 75%);
		mask-image: linear-gradient(to bottom, transparent 10%, #000 75%);
	}

	.error-card {
		position: relative;
		z-index: 1;
		max-width: 30rem;
		padding: 2.25rem;
		border-radius: var(--radius-card);
		background: rgba(255, 255, 255, 0.94);
		box-shadow: var(--shadow-panel);
		backdrop-filter: blur(8px);
		display: flex;
		flex-direction: column;
		align-items: flex-start;
		gap: 0.875rem;
	}

	.error-code {
		display: inline-flex;
		padding: 0.2rem 0.6rem;
		border-radius: var(--radius-pill);
		background: #eff6ff;
		color: var(--color-blue);
		font-family: var(--font-mono);
		font-size: 0.78rem;
		font-weight: 600;
	}

	.error-copy {
		font-size: 0.9375rem;
		line-height: 1.55;
		color: var(--muted-foreground);
	}

	.error-actions {
		margin-top: 0.5rem;
		display: flex;
		flex-wrap: wrap;
		gap: 0.625rem;
	}
</style>
