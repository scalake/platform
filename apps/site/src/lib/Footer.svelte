<script lang="ts">
	import { resolve } from '$app/paths';
	import DotField from '#lib/DotField.svelte';
	import PlusMarker from '#lib/PlusMarker.svelte';

	const repo = 'https://github.com/scalake/platform';
	const waitlist = 'https://id.scalake.com/signup';
	const home = $derived(resolve('/'));
	const quickstart = $derived(resolve('/quickstart'));
</script>

<footer class="site-footer section-rule">
	<div class="frame-gutter">
		<div class="frame-box footer-box">
			<PlusMarker position="top-left" />
			<PlusMarker position="top-right" />

			<div class="footer-top">
				<div class="footer-brand-col">
					<a class="brand" href={home}>
						<span class="brand-mark" aria-hidden="true">
							<svg width="24" height="24" viewBox="0 0 24 24" fill="none">
								<rect x="1.5" y="1.5" width="21" height="21" rx="6" fill="#130f0c" />
								<path d="M7 9.25L12 6.5L17 9.25L12 12L7 9.25Z" fill="#266df0" />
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
					<p class="footer-tagline">
						The open-source lakehouse you run yourself. One Zig binary, Apache Iceberg tables in
						storage you own, and a Svelte 5 console.
					</p>
					<div class="footer-meta-pill">
						<span class="status-dot" aria-hidden="true"></span>
						<span>Apache-2.0 · Zig 0.16 · Svelte 5</span>
					</div>
				</div>

				<div class="footer-cols">
					<div class="footer-col">
						<h3 class="footer-heading">Platform</h3>
						<ul>
							<li><a href="{home}#today">What works today</a></li>
							<li><a href="{home}#iceberg">Iceberg tables</a></li>
							<li><a href="{home}#console">Local server &amp; console</a></li>
							<li><a href="{home}#platform">Roadmap</a></li>
						</ul>
					</div>

					<div class="footer-col">
						<h3 class="footer-heading">Developers</h3>
						<ul>
							<li><a href={quickstart}>Quickstart</a></li>
							<li><a href="{home}#developers">SQL &amp; CLI examples</a></li>
							<li><a href="{repo}/blob/main/README.md#build-from-source">Build from source</a></li>
							<li><a href="{home}#faq">FAQ</a></li>
						</ul>
					</div>

					<div class="footer-col">
						<h3 class="footer-heading">Open Source</h3>
						<ul>
							<li><a href={repo}>GitHub repository</a></li>
							<li><a href="{repo}/blob/main/LICENSE">Apache License 2.0</a></li>
							<li><a href="{repo}/blob/main/CONTRIBUTING.md">Contributing</a></li>
							<li><a href="{repo}/issues">Issues</a></li>
						</ul>
					</div>

					<div class="footer-col">
						<h3 class="footer-heading">Connect</h3>
						<ul>
							<li><a href={waitlist}>Hosted waitlist</a></li>
							<li><a href="mailto:hello@scalake.com">hello@scalake.com</a></li>
						</ul>
					</div>
				</div>
			</div>

			<div class="footer-legal">
				<p>
					© 2026 Scalake. Released under the
					<a href="{repo}/blob/main/LICENSE">Apache License 2.0</a>.
				</p>
				<p class="trademark">
					Databricks is a trademark of Databricks, Inc. Scalake is an independent project and is
					not affiliated with or endorsed by Databricks.
				</p>
			</div>
		</div>
	</div>

	<div class="frame-gutter">
		<div class="frame-box flush watermark-frame">
			<div class="watermark-stage" aria-hidden="true">
				<DotField variant="footer" wordmark="SCALAKE" />
			</div>
		</div>
	</div>
</footer>

<style>
	.site-footer {
		margin-top: auto;
		background: var(--color-paper);
	}

	.footer-box {
		padding-top: 3.5rem;
		padding-bottom: 2rem;
	}

	.footer-top {
		display: grid;
		gap: 2.5rem;
	}

	@media (min-width: 900px) {
		.footer-top {
			grid-template-columns: minmax(0, 300px) 1fr;
			gap: 3.5rem;
		}
	}

	.footer-brand-col {
		display: flex;
		flex-direction: column;
		align-items: flex-start;
		gap: 0.875rem;
	}

	.brand {
		display: inline-flex;
		align-items: center;
		gap: 0.625rem;
	}

	.brand-mark {
		display: inline-flex;
	}

	.brand-name {
		font-size: 1.0625rem;
		font-weight: 560;
		letter-spacing: -0.025em;
		color: var(--color-ink);
	}

	.footer-tagline {
		font-size: var(--text-body);
		line-height: 1.55;
		color: var(--muted-foreground);
		max-width: 28ch;
	}

	.footer-meta-pill {
		display: inline-flex;
		align-items: center;
		gap: 0.5rem;
		padding: 0.3rem 0.65rem;
		border-radius: var(--radius-pill);
		border: 1px solid var(--line);
		background: var(--color-pure);
		font-family: var(--font-mono);
		font-size: 0.72rem;
		color: var(--color-ink);
	}

	.status-dot {
		width: 6px;
		height: 6px;
		border-radius: 50%;
		background: var(--color-green);
	}

	.footer-cols {
		display: grid;
		grid-template-columns: repeat(2, minmax(0, 1fr));
		gap: 2rem 1.5rem;
	}

	@media (min-width: 640px) {
		.footer-cols {
			grid-template-columns: repeat(4, minmax(0, 1fr));
		}
	}

	.footer-heading {
		font-family: var(--font-sans);
		font-size: 0.8125rem;
		font-weight: 550;
		letter-spacing: -0.01em;
		color: var(--color-ink);
		margin-bottom: 0.875rem;
	}

	.footer-col ul {
		display: flex;
		flex-direction: column;
		gap: 0.55rem;
	}

	.footer-col a {
		font-size: var(--text-body);
		color: var(--muted-foreground);
		transition: color 150ms var(--ease-out);
	}

	.footer-col a:hover {
		color: var(--color-ink);
	}

	.footer-legal {
		margin-top: 3rem;
		padding-top: 1.5rem;
		border-top: 1px solid var(--line);
		display: flex;
		flex-direction: column;
		gap: 0.5rem;
		font-size: var(--text-note);
		color: var(--muted-foreground);
	}

	@media (min-width: 900px) {
		.footer-legal {
			flex-direction: row;
			justify-content: space-between;
			align-items: baseline;
			gap: 2rem;
		}
	}

	.footer-legal a {
		color: var(--color-ink);
		text-decoration: underline;
		text-underline-offset: 2px;
		text-decoration-color: var(--line-strong);
	}

	.footer-legal a:hover {
		text-decoration-color: var(--color-ink);
	}

	.trademark {
		max-width: 62ch;
	}

	.watermark-frame {
		overflow: hidden;
	}

	.watermark-stage {
		position: relative;
		width: 100%;
		aspect-ratio: 2880 / 920;
		min-height: 150px;
		-webkit-mask-image: linear-gradient(to bottom, transparent 0%, #000 34%);
		mask-image: linear-gradient(to bottom, transparent 0%, #000 34%);
	}
</style>
