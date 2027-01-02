<script lang="ts">
	import { resolve } from '$app/paths';
	import { page } from '$app/state';
	import PlusMarker from '#lib/PlusMarker.svelte';

	interface Props {
		showAnnouncement?: boolean;
		onDismiss?: () => void;
	}

	let { showAnnouncement = true, onDismiss }: Props = $props();

	const repo = 'https://github.com/scalake/platform';
	const home = $derived(resolve('/'));
	const quickstart = $derived(resolve('/quickstart'));
	const onQuickstart = $derived(page.url.pathname.replace(/\/$/, '').endsWith('/quickstart'));

	let scrolled = $state(false);
	let menuOpen = $state(false);

	$effect(() => {
		function onScroll() {
			scrolled = window.scrollY > 10;
		}
		onScroll();
		window.addEventListener('scroll', onScroll, { passive: true });
		return () => window.removeEventListener('scroll', onScroll);
	});

	function closeMenu() {
		menuOpen = false;
	}
</script>

<a class="skip-link" href="#main">Skip to content</a>

{#if showAnnouncement}
	<div class="announcement-bar" role="region" aria-label="Project status">
		<div class="announcement-inner">
			<span class="announcement-pill">From source</span>
			<p class="announcement-copy">
				<span>Iceberg tables and a local server work from source. No packaged release yet.</span>
				<a class="announcement-link" href={quickstart}>
					Try quickstart <span aria-hidden="true">→</span>
				</a>
			</p>
			<button
				type="button"
				class="announcement-dismiss"
				aria-label="Dismiss announcement"
				onclick={() => onDismiss?.()}
			>
				<svg width="14" height="14" viewBox="0 0 14 14" fill="none" aria-hidden="true">
					<path
						d="M3.5 3.5L10.5 10.5M10.5 3.5L3.5 10.5"
						stroke="currentColor"
						stroke-width="1.5"
						stroke-linecap="round"
					/>
				</svg>
			</button>
		</div>
		<div class="announcement-edge-wrap" aria-hidden="true">
			<span class="announcement-edge"></span>
		</div>
	</div>
{/if}

<header class={['site-header', { scrolled, 'frost-md': scrolled }]}>
	<div class="frame-gutter">
		<div class="frame-box header-box">
			<a class="brand" href={home} onclick={closeMenu}>
				<span class="brand-mark" aria-hidden="true">
					<svg width="24" height="24" viewBox="0 0 24 24" fill="none">
						<rect x="1.5" y="1.5" width="21" height="21" rx="6" fill="#130f0c" />
						<path
							d="M7 9.25L12 6.5L17 9.25L12 12L7 9.25Z"
							fill="#266df0"
						/>
						<path
							d="M7 13L12 15.75L17 13"
							stroke="#fdfcfc"
							stroke-width="1.6"
							stroke-linecap="round"
							stroke-linejoin="round"
						/>
						<path
							d="M7 16.25L12 19L17 16.25"
							stroke="#d4f1ff"
							stroke-width="1.6"
							stroke-linecap="round"
							stroke-linejoin="round"
						/>
					</svg>
				</span>
				<span class="brand-name">Scalake</span>
			</a>

			<nav class="desktop-nav" aria-label="Main">
				<a href="{home}#today">Today</a>
				<a href="{home}#developers">Developers</a>
				<a href="{home}#platform">Platform</a>
				<a href="{home}#open-source">Open Source</a>
				<a href="{home}#faq">FAQ</a>
				<a
					href={quickstart}
					class={{ active: onQuickstart }}
					aria-current={onQuickstart ? 'page' : undefined}
				>
					Quickstart
				</a>
			</nav>

			<div class="header-actions">
				<a class="btn btn-secondary github-btn" href={repo}>
					<svg width="15" height="15" viewBox="0 0 16 16" fill="currentColor" aria-hidden="true">
						<path
							d="M8 0C3.58 0 0 3.58 0 8a8 8 0 0 0 5.47 7.59c.4.07.55-.17.55-.38 0-.19-.01-.82-.01-1.49-2.01.37-2.53-.49-2.69-.94-.09-.23-.48-.94-.82-1.13-.28-.15-.68-.52-.01-.53.63-.01 1.08.58 1.23.82.72 1.21 1.87.87 2.33.66.07-.52.28-.87.51-1.07-1.78-.2-3.64-.89-3.64-3.95 0-.87.31-1.59.82-2.15-.08-.2-.36-1.02.08-2.12 0 0 .67-.21 2.2.82a7.63 7.63 0 0 1 4 0c1.53-1.04 2.2-.82 2.2-.82.44 1.1.16 1.92.08 2.12.51.56.82 1.27.82 2.15 0 3.07-1.87 3.75-3.65 3.95.29.25.54.73.54 1.48 0 1.07-.01 1.93-.01 2.2 0 .21.15.46.55.38A8.01 8.01 0 0 0 16 8c0-4.42-3.58-8-8-8Z"
						/>
					</svg>
					<span>GitHub</span>
				</a>
				<a class="btn btn-primary" href={quickstart}>Try quickstart</a>
			</div>

			<button
				type="button"
				class="mobile-toggle"
				aria-label={menuOpen ? 'Close navigation menu' : 'Open navigation menu'}
				aria-expanded={menuOpen}
				aria-controls="mobile-nav"
				onclick={() => (menuOpen = !menuOpen)}
			>
				{#if menuOpen}
					<svg width="18" height="18" viewBox="0 0 18 18" fill="none" aria-hidden="true">
						<path d="M4.5 4.5L13.5 13.5M13.5 4.5L4.5 13.5" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" />
					</svg>
				{:else}
					<svg width="18" height="18" viewBox="0 0 18 18" fill="none" aria-hidden="true">
						<path d="M3 5.5H15M3 9H15M3 12.5H15" stroke="currentColor" stroke-width="1.5" stroke-linecap="round" />
					</svg>
				{/if}
			</button>

			<PlusMarker position="bottom-left" />
			<PlusMarker position="bottom-right" />
		</div>
	</div>

	{#if menuOpen}
		<div id="mobile-nav" class="mobile-drawer">
			<div class="frame-gutter">
				<div class="frame-box mobile-drawer-box">
					<nav class="mobile-nav-links" aria-label="Mobile">
						<a href="{home}#today" onclick={closeMenu}>Today</a>
						<a href="{home}#developers" onclick={closeMenu}>Developers</a>
						<a href="{home}#platform" onclick={closeMenu}>Platform</a>
						<a href="{home}#open-source" onclick={closeMenu}>Open Source</a>
						<a href="{home}#faq" onclick={closeMenu}>FAQ</a>
						<a
							href={quickstart}
							aria-current={onQuickstart ? 'page' : undefined}
							onclick={closeMenu}
						>
							Quickstart
						</a>
					</nav>
					<div class="mobile-actions">
						<a class="btn btn-secondary" href={repo} onclick={closeMenu}>GitHub</a>
						<a class="btn btn-primary" href={quickstart} onclick={closeMenu}>Try quickstart</a>
					</div>
				</div>
			</div>
		</div>
	{/if}
</header>

<style>
	.announcement-pill {
		display: inline-flex;
		flex-shrink: 0;
		align-items: center;
		height: 1.375rem;
		padding-inline: 0.625rem;
		border-radius: var(--radius-pill);
		background: var(--color-pure);
		color: var(--color-blue);
		font-size: 0.75rem;
		font-weight: 500;
		letter-spacing: -0.01em;
	}

	.announcement-link {
		display: inline-flex;
		flex-shrink: 0;
		align-items: center;
		gap: 0.25rem;
		font-weight: 500;
		text-decoration: underline;
		text-underline-offset: 3px;
		text-decoration-color: rgba(255, 255, 255, 0.55);
	}

	.announcement-link:hover {
		text-decoration-color: #ffffff;
	}

	@media (max-width: 639px) {
		.announcement-pill {
			display: none;
		}
	}

	.site-header {
		position: sticky;
		top: var(--announcement-h, 0px);
		z-index: 50;
		border-bottom: 1px solid var(--line);
		background: var(--color-paper);
		transition:
			background-color 180ms var(--ease-out),
			border-color 180ms var(--ease-out);
	}

	.site-header.scrolled {
		background: rgba(253, 252, 252, 0.84);
	}

	.header-box {
		display: flex;
		height: 83px;
		align-items: center;
		justify-content: space-between;
		gap: 1.25rem;
	}

	.brand {
		display: inline-flex;
		align-items: center;
		gap: 0.625rem;
		flex-shrink: 0;
	}

	.brand-mark {
		display: inline-flex;
		align-items: center;
		justify-content: center;
	}

	.brand-name {
		font-size: 1.0625rem;
		font-weight: 560;
		letter-spacing: -0.025em;
		color: var(--color-ink);
	}

	.desktop-nav {
		display: none;
		align-items: center;
		gap: 0.25rem;
	}

	@media (min-width: 900px) {
		.desktop-nav {
			display: flex;
		}
	}

	.desktop-nav a {
		display: inline-flex;
		height: 2rem;
		align-items: center;
		padding-inline: 0.75rem;
		border-radius: var(--radius-control);
		font-size: var(--text-ui);
		color: var(--color-nav-label);
		transition:
			color 150ms var(--ease-out),
			background-color 150ms var(--ease-out);
	}

	.desktop-nav a:hover,
	.desktop-nav a.active {
		color: var(--color-ink);
		background: var(--color-offwhite);
	}

	.header-actions {
		display: none;
		align-items: center;
		gap: 0.5rem;
		flex-shrink: 0;
	}

	@media (min-width: 900px) {
		.header-actions {
			display: flex;
		}
	}

	.mobile-toggle {
		display: grid;
		width: 2.25rem;
		height: 2.25rem;
		place-items: center;
		border-radius: var(--radius-control);
		border: 1px solid var(--line);
		background: var(--color-pure);
		color: var(--color-ink);
	}

	@media (min-width: 900px) {
		.mobile-toggle {
			display: none;
		}
	}

	.mobile-drawer {
		border-top: 1px solid var(--line);
		background: var(--color-paper);
	}

	@media (min-width: 900px) {
		.mobile-drawer {
			display: none;
		}
	}

	.mobile-drawer-box {
		padding-block: 1rem 1.25rem;
		display: flex;
		flex-direction: column;
		gap: 1rem;
	}

	.mobile-nav-links {
		display: grid;
		gap: 0.25rem;
	}

	.mobile-nav-links a {
		display: flex;
		align-items: center;
		height: 2.375rem;
		padding-inline: 0.625rem;
		border-radius: var(--radius-control);
		font-size: 0.9375rem;
		color: var(--color-ink);
	}

	.mobile-nav-links a:hover {
		background: var(--color-offwhite);
	}

	.mobile-actions {
		display: grid;
		grid-template-columns: 1fr 1fr;
		gap: 0.5rem;
	}
</style>
