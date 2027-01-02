<script lang="ts">
	interface Props {
		activeStep?: number;
	}

	let { activeStep = 0 }: Props = $props();
</script>

<div class="hero-flow" role="img" aria-label="Files on local disk or S3 flow into the single Scalake Zig binary and branch out to SQL shell queries, named Apache Iceberg tables in your warehouse, and the localhost HTTP server for the web console">
	<svg viewBox="0 0 1040 272" fill="none" xmlns="http://www.w3.org/2000/svg" class="flow-svg">
		<defs>
			<filter id="card-shadow" x="-8%" y="-8%" width="116%" height="124%">
				<feDropShadow dx="0" dy="2" stdDeviation="3" flood-color="#130f0c" flood-opacity="0.05" />
				<feDropShadow dx="0" dy="0" stdDeviation="0.5" flood-color="#130f0c" flood-opacity="0.1" />
			</filter>
			<linearGradient id="beam-in" x1="210" y1="0" x2="386" y2="0" gradientUnits="userSpaceOnUse">
				<stop offset="0%" stop-color="#266df0" stop-opacity="0.25" />
				<stop offset="100%" stop-color="#266df0" stop-opacity="1" />
			</linearGradient>
			<linearGradient id="beam-out" x1="654" y1="0" x2="824" y2="0" gradientUnits="userSpaceOnUse">
				<stop offset="0%" stop-color="#266df0" stop-opacity="1" />
				<stop offset="100%" stop-color="#266df0" stop-opacity="0.3" />
			</linearGradient>
		</defs>

		<!-- Base architectural tracks (left inputs -> center binary) -->
		<path d="M 224 52 C 304 52, 314 118, 386 118" class={['rail', { lit: activeStep === 0 || activeStep === 1 }]} />
		<path d="M 224 136 L 386 136" class={['rail', { lit: activeStep === 0 || activeStep === 1 }]} />
		<path d="M 224 220 C 304 220, 314 154, 386 154" class={['rail', { lit: activeStep === 0 || activeStep === 2 }]} />

		<!-- Base architectural tracks (center binary -> right outputs) -->
		<path d="M 654 118 C 726 118, 736 52, 816 52" class={['rail-out', { lit: activeStep === 0 }]} />
		<path d="M 654 136 L 816 136" class={['rail-out', { lit: activeStep === 1 }]} />
		<path d="M 654 154 C 726 154, 736 220, 816 220" class={['rail-out', { lit: activeStep === 2 }]} />

		<!-- Left Input Nodes -->
		<g filter="url(#card-shadow)">
			<rect x="16" y="24" width="208" height="56" rx="10" fill="#ffffff" stroke={activeStep === 0 ? '#266df0' : '#e6e4e3'} />
			<rect x="28" y="38" width="28" height="28" rx="6" fill="#f8f8f8" stroke="#f0efef" />
			<text x="42" y="56" text-anchor="middle" class="mono-badge">.pq</text>
			<text x="68" y="48" class="node-title">Parquet · CSV · JSON</text>
			<text x="68" y="64" class="node-sub">year=2024/ partition pruning</text>
		</g>

		<g filter="url(#card-shadow)">
			<rect x="16" y="108" width="208" height="56" rx="10" fill="#ffffff" stroke={activeStep === 0 || activeStep === 1 ? '#266df0' : '#e6e4e3'} />
			<rect x="28" y="122" width="28" height="28" rx="6" fill="#f8f8f8" stroke="#f0efef" />
			<text x="42" y="140" text-anchor="middle" class="mono-badge">.md</text>
			<text x="68" y="132" class="node-title">Markdown folders</text>
			<text x="68" y="148" class="node-sub">Front matter as columns</text>
		</g>

		<g filter="url(#card-shadow)">
			<rect x="16" y="192" width="208" height="56" rx="10" fill="#ffffff" stroke={activeStep === 2 ? '#266df0' : '#e6e4e3'} />
			<rect x="28" y="206" width="28" height="28" rx="6" fill="#f8f8f8" stroke="#f0efef" />
			<text x="42" y="224" text-anchor="middle" class="mono-badge">S3</text>
			<text x="68" y="216" class="node-title">Local disk &amp; S3</text>
			<text x="68" y="232" class="node-sub">Memory &amp; --cache-dir</text>
		</g>

		<!-- Center Engine Hub: Single Zig Binary -->
		<g filter="url(#card-shadow)">
			<rect x="386" y="54" width="268" height="164" rx="15" fill="#ffffff" stroke="#130f0c" stroke-width="1.2" />
			<!-- Top bar inside hub -->
			<rect x="398" y="66" width="244" height="34" rx="8" fill="#130f0c" />
			<circle cx="415" cy="83" r="5" fill="#266df0" />
			<text x="428" y="87" class="hub-brand">scalake</text>
			<text x="628" y="87" text-anchor="end" class="hub-tag">ZIG 0.16 · 1 BINARY</text>

			<!-- Internal pipeline stages -->
			<rect x="398" y="110" width="76" height="46" rx="7" fill="#f8f8f8" stroke="#f0efef" />
			<text x="436" y="130" text-anchor="middle" class="stage-name">Parser</text>
			<text x="436" y="145" text-anchor="middle" class="stage-meta">230+ fns</text>

			<rect x="482" y="110" width="76" height="46" rx="7" fill="#f8f8f8" stroke="#f0efef" />
			<text x="520" y="130" text-anchor="middle" class="stage-name">Planner</text>
			<text x="520" y="145" text-anchor="middle" class="stage-meta">Typed SQL</text>

			<rect x="566" y="110" width="76" height="46" rx="7" fill="#eff6ff" stroke="#bfdbfe" />
			<text x="604" y="130" text-anchor="middle" class="stage-name-accent">Arrow</text>
			<text x="604" y="145" text-anchor="middle" class="stage-meta-accent">Columns</text>

			<!-- Bottom verification bar -->
			<rect x="398" y="166" width="244" height="38" rx="7" fill="#f8f8f8" stroke="#f0efef" />
			<circle cx="413" cy="185" r="3.5" fill="#48c651" />
			<text x="424" y="189" class="verify-copy">22/22 TPC-H · 43/43 ClickBench</text>
		</g>

		<!-- Right Output Nodes -->
		<g filter="url(#card-shadow)">
			<rect x="816" y="24" width="208" height="56" rx="10" fill="#ffffff" stroke={activeStep === 0 ? '#266df0' : '#e6e4e3'} />
			<circle cx="836" cy="52" r="5" fill={activeStep === 0 ? '#266df0' : '#d4d4d4'} />
			<text x="850" y="48" class="node-title">scalake sql</text>
			<text x="850" y="64" class="node-sub">Shell · Table · Parquet · CSV</text>
		</g>

		<g filter="url(#card-shadow)">
			<rect x="816" y="108" width="208" height="56" rx="10" fill="#ffffff" stroke={activeStep === 1 ? '#266df0' : '#e6e4e3'} />
			<circle cx="836" cy="136" r="5" fill={activeStep === 1 ? '#266df0' : '#d4d4d4'} />
			<text x="850" y="132" class="node-title">Apache Iceberg</text>
			<text x="850" y="148" class="node-sub">warehouse/ · DuckDB-readable</text>
		</g>

		<g filter="url(#card-shadow)">
			<rect x="816" y="192" width="208" height="56" rx="10" fill="#ffffff" stroke={activeStep === 2 ? '#266df0' : '#e6e4e3'} />
			<circle cx="836" cy="220" r="5" fill={activeStep === 2 ? '#266df0' : '#d4d4d4'} />
			<text x="850" y="216" class="node-title">scalake serve</text>
			<text x="850" y="232" class="node-sub">127.0.0.1:8080 · Web console</text>
		</g>

		<!-- Intersection dots at hub ports -->
		<circle cx="386" cy="118" r="3" fill="#266df0" />
		<circle cx="386" cy="136" r="3" fill="#266df0" />
		<circle cx="386" cy="154" r="3" fill="#266df0" />
		<circle cx="654" cy="118" r="3" fill={activeStep === 0 ? '#266df0' : '#a59f97'} />
		<circle cx="654" cy="136" r="3" fill={activeStep === 1 ? '#266df0' : '#a59f97'} />
		<circle cx="654" cy="154" r="3" fill={activeStep === 2 ? '#266df0' : '#a59f97'} />
	</svg>
</div>

<style>
	.hero-flow {
		width: 100%;
		overflow-x: auto;
		scrollbar-width: none;
	}

	.hero-flow::-webkit-scrollbar {
		display: none;
	}

	.flow-svg {
		display: block;
		width: 100%;
		min-width: 740px;
		height: auto;
	}

	.rail,
	.rail-out {
		stroke: #dedcdc;
		stroke-width: 1.25;
		stroke-dasharray: 4 4;
		transition:
			stroke 300ms ease,
			stroke-width 300ms ease;
	}

	.rail.lit {
		stroke: url(#beam-in);
		stroke-width: 1.75;
		stroke-dasharray: none;
	}

	.rail-out.lit {
		stroke: url(#beam-out);
		stroke-width: 1.75;
		stroke-dasharray: none;
	}

	.mono-badge {
		font-family: var(--font-mono);
		font-size: 10px;
		font-weight: 600;
		fill: #130f0c;
	}

	.node-title {
		font-family: var(--font-sans);
		font-size: 12.5px;
		font-weight: 500;
		fill: #130f0c;
	}

	.node-sub {
		font-family: var(--font-mono);
		font-size: 10.5px;
		fill: #6b6560;
	}

	.hub-brand {
		font-family: var(--font-mono);
		font-size: 13px;
		font-weight: 600;
		fill: #fdfcfc;
	}

	.hub-tag {
		font-family: var(--font-mono);
		font-size: 9.5px;
		letter-spacing: 0.05em;
		fill: #a59f97;
	}

	.stage-name {
		font-family: var(--font-sans);
		font-size: 11.5px;
		font-weight: 500;
		fill: #130f0c;
	}

	.stage-meta {
		font-family: var(--font-mono);
		font-size: 9.5px;
		fill: #6b6560;
	}

	.stage-name-accent {
		font-family: var(--font-sans);
		font-size: 11.5px;
		font-weight: 600;
		fill: #266df0;
	}

	.stage-meta-accent {
		font-family: var(--font-mono);
		font-size: 9.5px;
		fill: #266df0;
	}

	.verify-copy {
		font-family: var(--font-mono);
		font-size: 10.5px;
		fill: #130f0c;
	}
</style>
