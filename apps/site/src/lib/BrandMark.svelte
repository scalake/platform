<script lang="ts">
	interface Props {
		size?: number;
	}

	let { size = 26 }: Props = $props();
</script>

<svg width={size} height={size} viewBox="0 0 24 24" fill="none" aria-hidden="true">
	<rect x="1.5" y="1.5" width="21" height="21" rx="6" fill="#130f0c" />
	<!-- Above-water faceted iceberg peak -->
	<path d="M6.25 10.75L13.25 4.5V10.75H6.25Z" fill="#fdfcfc" />
	<path d="M13.25 4.5L18.25 10.75H13.25V4.5Z" fill="#93c5fd" />
	<!-- Refracted submerged lake strata & keel -->
	<path d="M5.75 12.25H10.75V15.15H7.75L5.75 12.25Z" fill="#5b9bff" />
	<path d="M10.75 12.25H17.75L14.95 15.15H10.75V12.25Z" fill="#266df0" />
	<path d="M8.75 16.6H13.55L10.75 19.5L8.75 16.6Z" fill="#266df0" />
</svg>
