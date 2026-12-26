<script lang="ts">
	import { format } from './format.ts';

	let { label, used, all }: { label: string; used: number; all: number } = $props();

	const share = $derived(used / all);
	const color = $derived(share >= 0.95 ? '--critical' : share >= 0.85 ? '--warning' : '--chart-1');
</script>

<div class="meter">
	<p>
		<span>{label}{share >= 0.85 ? ', nearly full' : ''}</span>
		<span class="soft">{format(used, 'bytes')} of {format(all, 'bytes')}</span>
	</p>
	<div
		class="track"
		role="meter"
		aria-label={label}
		aria-valuenow={Math.round(share * 100)}
		aria-valuemin="0"
		aria-valuemax="100"
		style:--color="var({color})"
	>
		<div class="fill" style:width="{share * 100}%"></div>
	</div>
</div>

<style>
	p {
		display: flex;
		justify-content: space-between;
		gap: 0.5rem;
		margin-bottom: 0.25rem;
		font-size: 0.8125rem;
	}

	.track {
		height: 8px;
		border-radius: 4px;
		background: color-mix(in oklab, var(--color) 20%, var(--surface));
	}

	.fill {
		height: 100%;
		border-radius: 4px;
		background: var(--color);
	}
</style>
