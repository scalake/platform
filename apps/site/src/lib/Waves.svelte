<script lang="ts">
	/** An outlined water line across the full width, filled with the colour of the section below. */
	let { fill }: { fill: string } = $props();
	const id = $props.id();
</script>

<svg class="waves" aria-hidden="true" width="100%" height="26">
	<pattern {id} width="72" height="26" patternUnits="userSpaceOnUse">
		<path d="M0 4C18 4 18 22 36 22S54 4 72 4V26H0Z" style:fill />
		<path d="M0 4C18 4 18 22 36 22S54 4 72 4" fill="none" stroke="var(--ink)" stroke-width="2" />
	</pattern>
	<rect width="100%" height="26" fill="url(#{id})" />
</svg>

<style>
	svg {
		position: absolute;
		inset: auto 0 100%;
		display: block;
		margin-bottom: -1px;
	}
</style>
