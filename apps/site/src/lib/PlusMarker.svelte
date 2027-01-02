<script lang="ts">
	interface Props {
		position?: 'top-left' | 'top-right' | 'bottom-left' | 'bottom-right';
	}

	let { position = 'top-left' }: Props = $props();
</script>

<svg
	aria-hidden="true"
	focusable="false"
	viewBox="0 0 15 15"
	class="plus-marker {position}"
>
	<line
		x1="7.5"
		y1="0"
		x2="7.5"
		y2="7.5"
		stroke-width="2"
		vector-effect="non-scaling-stroke"
		class="plus-arm-above"
	/>
	<line
		x1="7.5"
		y1="7.5"
		x2="7.5"
		y2="15"
		stroke-width="2"
		vector-effect="non-scaling-stroke"
		class="plus-arm-below"
	/>
	<line
		x1="0"
		y1="7.5"
		x2="7.5"
		y2="7.5"
		stroke-width="2"
		vector-effect="non-scaling-stroke"
		class="plus-arm-outer"
	/>
	<line
		x1="7.5"
		y1="7.5"
		x2="15"
		y2="7.5"
		stroke-width="2"
		vector-effect="non-scaling-stroke"
		class="plus-arm-inner"
	/>
	<path
		d="M7.5 3V12M3 7.5H12"
		stroke="currentColor"
		stroke-width="1"
		vector-effect="non-scaling-stroke"
	/>
</svg>
