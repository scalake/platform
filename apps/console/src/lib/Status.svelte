<script lang="ts">
	import type { State } from './api/index.ts';
	import Icon from './Icon.svelte';
	import type { IconName } from './icons.ts';

	let { state }: { state: State } = $props();

	const looks: Record<State, [IconName, string, string]> = {
		succeeded: ['check', 'Succeeded', 'var(--good)'],
		failed: ['close', 'Failed', 'var(--critical)'],
		running: ['play', 'Running', 'var(--accent)'],
		waiting: ['clock', 'Waiting', 'var(--soft)'],
		paused: ['pause', 'Paused', 'var(--soft)']
	};
	const [icon, label, color] = $derived(looks[state]);
</script>

<span class="status"><span style:color><Icon name={icon} /></span>{label}</span>

<style>
	.status {
		display: inline-flex;
		align-items: center;
		gap: 0.35rem;
		vertical-align: bottom;
		white-space: nowrap;
	}

	span > span {
		display: inline-flex;
	}
</style>
