<script lang="ts">
	interface Props {
		activeStep?: number;
	}

	let { activeStep = 0 }: Props = $props();
</script>

<div
	class="hero-flow"
	role="img"
	aria-label="Files on local disk or S3 flow into the single Scalake binary and out to the SQL shell, open Iceberg tables readable by scaupDB, and the local server and web console"
>
	<svg viewBox="0 0 1040 252" fill="none" xmlns="http://www.w3.org/2000/svg" class="flow-svg">
		<defs>
			<filter id="card-shadow" x="-8%" y="-8%" width="116%" height="124%">
				<feDropShadow dx="0" dy="2" stdDeviation="3" flood-color="#130f0c" flood-opacity="0.05" />
				<feDropShadow dx="0" dy="0" stdDeviation="0.5" flood-color="#130f0c" flood-opacity="0.1" />
			</filter>
			<linearGradient id="beam-in" x1="256" y1="0" x2="396" y2="0" gradientUnits="userSpaceOnUse">
				<stop offset="0%" stop-color="#266df0" stop-opacity="0.25" />
				<stop offset="100%" stop-color="#266df0" stop-opacity="1" />
			</linearGradient>
			<linearGradient id="beam-out" x1="644" y1="0" x2="784" y2="0" gradientUnits="userSpaceOnUse">
				<stop offset="0%" stop-color="#266df0" stop-opacity="1" />
				<stop offset="100%" stop-color="#266df0" stop-opacity="0.3" />
			</linearGradient>
		</defs>

		<!-- Column labels -->
		<text x="24" y="18" class="col-heading">YOUR DATA</text>
		<text x="520" y="18" text-anchor="middle" class="col-heading">ENGINE</text>
		<text x="784" y="18" class="col-heading">HOW YOU USE IT</text>

		<!-- Tracks: left inputs -> center binary -->
		<path
			d="M 256 58 C 324 58, 332 116, 396 116"
			class={['rail', { lit: activeStep === 0 || activeStep === 1 }]}
		/>
		<path
			d="M 256 132 L 396 132"
			class={['rail', { lit: activeStep === 0 || activeStep === 1 }]}
		/>
		<path
			d="M 256 206 C 324 206, 332 148, 396 148"
			class={['rail', { lit: activeStep === 0 || activeStep === 2 }]}
		/>

		<!-- Tracks: center binary -> right outputs -->
		<path d="M 644 116 C 708 116, 716 58, 784 58" class={['rail-out', { lit: activeStep === 0 }]} />
		<path d="M 644 132 L 784 132" class={['rail-out', { lit: activeStep === 1 }]} />
		<path
			d="M 644 148 C 708 148, 716 206, 784 206"
			class={['rail-out', { lit: activeStep === 2 }]}
		/>

		<!-- Left Input 1: Data files -->
		<g filter="url(#card-shadow)">
			<rect
				x="24"
				y="30"
				width="232"
				height="56"
				rx="10"
				fill="#ffffff"
				stroke={activeStep === 0 ? '#266df0' : '#e6e4e3'}
			/>
			<rect x="36" y="44" width="28" height="28" rx="7" fill="#f8f8f8" stroke="#f0efef" />
			<rect x="43" y="51" width="14" height="14" rx="2" stroke="#130f0c" stroke-width="1.3" />
			<line x1="43" y1="56" x2="57" y2="56" stroke="#130f0c" stroke-width="1.2" />
			<line x1="50" y1="56" x2="50" y2="65" stroke="#130f0c" stroke-width="1.2" />
			<text x="76" y="53" class="node-title">Parquet, CSV &amp; JSON</text>
			<text x="76" y="70" class="node-sub">Query files in place</text>
		</g>

		<!-- Left Input 2: Markdown folders -->
		<g filter="url(#card-shadow)">
			<rect
				x="24"
				y="104"
				width="232"
				height="56"
				rx="10"
				fill="#ffffff"
				stroke={activeStep === 0 || activeStep === 1 ? '#266df0' : '#e6e4e3'}
			/>
			<rect x="36" y="118" width="28" height="28" rx="7" fill="#f8f8f8" stroke="#f0efef" />
			<rect x="44" y="124" width="12" height="16" rx="2" stroke="#130f0c" stroke-width="1.3" />
			<line x1="47" y1="129" x2="53" y2="129" stroke="#130f0c" stroke-width="1.2" stroke-linecap="round" />
			<line x1="47" y1="133" x2="53" y2="133" stroke="#130f0c" stroke-width="1.2" stroke-linecap="round" />
			<text x="76" y="127" class="node-title">Markdown folders</text>
			<text x="76" y="144" class="node-sub">Notes as table rows</text>
		</g>

		<!-- Left Input 3: Local disk & S3 -->
		<g filter="url(#card-shadow)">
			<rect
				x="24"
				y="178"
				width="232"
				height="56"
				rx="10"
				fill="#ffffff"
				stroke={activeStep === 2 ? '#266df0' : '#e6e4e3'}
			/>
			<rect x="36" y="192" width="28" height="28" rx="7" fill="#f8f8f8" stroke="#f0efef" />
			<ellipse cx="50" cy="202" rx="6.5" ry="3" stroke="#130f0c" stroke-width="1.3" />
			<path d="M43.5 202V209C43.5 210.66 46.41 212 50 212C53.59 212 56.5 210.66 56.5 209V202" stroke="#130f0c" stroke-width="1.3" />
			<text x="76" y="201" class="node-title">Local disk &amp; S3</text>
			<text x="76" y="218" class="node-sub">Your own storage</text>
		</g>

		<!-- Center Hub: Single Scalake Binary -->
		<g filter="url(#card-shadow)">
			<rect
				x="396"
				y="52"
				width="248"
				height="160"
				rx="15"
				fill="#ffffff"
				stroke="#130f0c"
				stroke-width="1.2"
			/>
			<!-- Top bar -->
			<rect x="410" y="66" width="220" height="36" rx="9" fill="#130f0c" />
			<!-- Mini Scalake refracted-iceberg mark -->
			<g transform="translate(419, 73) scale(0.92)">
				<path d="M6.25 10.75L13.25 4.5V10.75H6.25Z" fill="#fdfcfc" />
				<path d="M13.25 4.5L18.25 10.75H13.25V4.5Z" fill="#93c5fd" />
				<path d="M5.75 12.25H10.75V15.15H7.75L5.75 12.25Z" fill="#5b9bff" />
				<path d="M10.75 12.25H17.75L14.95 15.15H10.75V12.25Z" fill="#266df0" />
				<path d="M8.75 16.6H13.55L10.75 19.5L8.75 16.6Z" fill="#266df0" />
			</g>
			<text x="446" y="89" class="hub-brand">scalake</text>
			<text x="616" y="88" text-anchor="end" class="hub-tag">One binary</text>

			<!-- Plain-language capability rows -->
			<rect x="410" y="112" width="220" height="38" rx="8" fill="#f8f8f8" stroke="#f0efef" />
			<circle cx="426" cy="131" r="3.5" fill="#266df0" />
			<text x="438" y="135" class="hub-row">SQL engine</text>
			<text x="616" y="135" text-anchor="end" class="hub-row-sub">No setup</text>

			<rect x="410" y="158" width="220" height="38" rx="8" fill="#eff6ff" stroke="#dbeafe" />
			<circle cx="426" cy="177" r="3.5" fill="#48c651" />
			<text x="438" y="181" class="hub-row">Open tables</text>
			<text x="616" y="181" text-anchor="end" class="hub-row-accent">Zero lock-in</text>
		</g>

		<!-- Right Output 1: SQL shell & exports -->
		<g filter="url(#card-shadow)">
			<rect
				x="784"
				y="30"
				width="232"
				height="56"
				rx="10"
				fill="#ffffff"
				stroke={activeStep === 0 ? '#266df0' : '#e6e4e3'}
			/>
			<circle cx="804" cy="58" r="4.5" fill={activeStep === 0 ? '#266df0' : '#d4d4d4'} />
			<text x="818" y="53" class="node-title">SQL shell &amp; exports</text>
			<text x="818" y="70" class="node-sub">Terminal, Parquet or CSV</text>
		</g>

		<!-- Right Output 2: Iceberg tables -->
		<g filter="url(#card-shadow)">
			<rect
				x="784"
				y="104"
				width="232"
				height="56"
				rx="10"
				fill="#ffffff"
				stroke={activeStep === 1 ? '#266df0' : '#e6e4e3'}
			/>
			<circle cx="804" cy="132" r="4.5" fill={activeStep === 1 ? '#266df0' : '#d4d4d4'} />
			<text x="818" y="127" class="node-title">Iceberg tables</text>
			<text x="818" y="144" class="node-sub">Readable by scaupDB</text>
		</g>

		<!-- Right Output 3: Local server & UI -->
		<g filter="url(#card-shadow)">
			<rect
				x="784"
				y="178"
				width="232"
				height="56"
				rx="10"
				fill="#ffffff"
				stroke={activeStep === 2 ? '#266df0' : '#e6e4e3'}
			/>
			<circle cx="804" cy="206" r="4.5" fill={activeStep === 2 ? '#266df0' : '#d4d4d4'} />
			<text x="818" y="201" class="node-title">Local server &amp; UI</text>
			<text x="818" y="218" class="node-sub">HTTP API &amp; web console</text>
		</g>

		<!-- Hub port markers -->
		<circle cx="396" cy="116" r="3" fill="#266df0" />
		<circle cx="396" cy="132" r="3" fill="#266df0" />
		<circle cx="396" cy="148" r="3" fill="#266df0" />
		<circle cx="644" cy="116" r="3" fill={activeStep === 0 ? '#266df0' : '#a59f97'} />
		<circle cx="644" cy="132" r="3" fill={activeStep === 1 ? '#266df0' : '#a59f97'} />
		<circle cx="644" cy="148" r="3" fill={activeStep === 2 ? '#266df0' : '#a59f97'} />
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
		min-width: 720px;
		height: auto;
	}

	.col-heading {
		font-family: var(--font-mono);
		font-size: 9.5px;
		font-weight: 600;
		letter-spacing: 0.08em;
		fill: #a59f97;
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

	.node-title {
		font-family: var(--font-sans);
		font-size: 13px;
		font-weight: 550;
		fill: #130f0c;
	}

	.node-sub {
		font-family: var(--font-sans);
		font-size: 11.5px;
		fill: #6b6560;
	}

	.hub-brand {
		font-family: var(--font-mono);
		font-size: 13px;
		font-weight: 600;
		fill: #fdfcfc;
	}

	.hub-tag {
		font-family: var(--font-sans);
		font-size: 10.5px;
		font-weight: 500;
		fill: #c7c2bc;
	}

	.hub-row {
		font-family: var(--font-sans);
		font-size: 12px;
		font-weight: 550;
		fill: #130f0c;
	}

	.hub-row-sub {
		font-family: var(--font-sans);
		font-size: 11px;
		fill: #6b6560;
	}

	.hub-row-accent {
		font-family: var(--font-sans);
		font-size: 11px;
		font-weight: 600;
		fill: #266df0;
	}
</style>
