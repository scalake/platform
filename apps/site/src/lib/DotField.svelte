<script lang="ts">
	interface Props {
		variant?: 'hero' | 'panel' | 'band' | 'footer';
		wordmark?: string;
	}

	let { variant = 'panel', wordmark = '' }: Props = $props();

	let canvasEl: HTMLCanvasElement | undefined = $state();

	function hash2d(x: number, y: number, seed: number): number {
		let n = Math.imul(x, 0x58894f7) ^ Math.imul(y, 0x2915b14b) ^ Math.imul(seed, 0x10ec5419);
		n = Math.imul(n ^ (n >>> 15), 0x85ebca77);
		n = Math.imul(n ^ (n >>> 13), 0xc2b2ae3d);
		return ((n ^ (n >>> 16)) >>> 0) / 0x100000000;
	}

	$effect(() => {
		const canvas = canvasEl;
		if (!canvas) return;
		const ctx = canvas.getContext('2d', { alpha: true });
		if (!ctx) return;

		const reduced = window.matchMedia('(prefers-reduced-motion: reduce)').matches;
		const cell = 7;
		const arm = 2;
		const rgb = '38, 109, 240';

		let width = 0;
		let height = 0;
		let dpr = 1;
		let maskData: Uint8ClampedArray | null = null;
		let maskW = 0;
		let maskH = 0;

		let pointerX = -9999;
		let pointerY = -9999;
		let targetX = -9999;
		let targetY = -9999;
		let rafId = 0;

		function buildWordmarkMask(w: number, h: number, label: string) {
			if (!label || w <= 0 || h <= 0) {
				maskData = null;
				return;
			}
			const scale = 0.5;
			maskW = Math.max(1, Math.round(w * scale));
			maskH = Math.max(1, Math.round(h * scale));
			const off = document.createElement('canvas');
			off.width = maskW;
			off.height = maskH;
			const octx = off.getContext('2d');
			if (!octx) return;

			octx.clearRect(0, 0, maskW, maskH);
			octx.fillStyle = '#ffffff';
			const fontSize = Math.floor(maskW * 0.195);
			octx.font = `700 ${fontSize}px "Inter Variable", system-ui, -apple-system, sans-serif`;
			octx.textAlign = 'center';
			octx.textBaseline = 'alphabetic';
			octx.fillText(label, maskW * 0.5, maskH * 0.88);
			maskData = octx.getImageData(0, 0, maskW, maskH).data;
		}

		function inWordmark(px: number, py: number): boolean {
			if (!maskData || maskW <= 0 || maskH <= 0 || width <= 0 || height <= 0) return false;
			const mx = Math.floor((px / width) * maskW);
			const my = Math.floor((py / height) * maskH);
			if (mx < 0 || my < 0 || mx >= maskW || my >= maskH) return false;
			return maskData[(my * maskW + mx) * 4 + 3] > 110;
		}

		function waveHeight(nx: number): number {
			const tau = Math.PI * 2;
			const freq = 2.2;
			const w =
				0.55 * Math.sin(nx * freq * tau) +
				0.3 * Math.sin((nx * freq * 2.3 + 0.4) * tau) +
				0.15 * Math.sin((nx * freq * 0.6 + 1.1) * tau);
			const base = variant === 'footer' ? 0.68 : variant === 'hero' ? 0.42 : 0.55;
			return Math.max(0, base + 0.08 * w);
		}

		function draw() {
			if (!ctx || width <= 0 || height <= 0) return;
			ctx.clearRect(0, 0, width, height);

			const cols = Math.ceil(width / cell);
			const rows = Math.ceil(height / cell);

			const dotAlpha = variant === 'hero' ? 0.34 : variant === 'footer' ? 0.42 : 0.3;
			const plusAlpha = variant === 'footer' ? 0.88 : 0.72;

			ctx.fillStyle = `rgba(${rgb}, ${dotAlpha})`;
			ctx.beginPath();

			const plusCells: Array<[number, number, boolean]> = [];

			for (let gy = 0; gy < rows; gy++) {
				const py = gy * cell;
				const ny = height > 0 ? py / height : 0;

				for (let gx = 0; gx < cols; gx++) {
					const px = gx * cell;
					const nx = width > 0 ? px / width : 0;

					const h1 = hash2d(gx, gy, 1);
					const h2 = hash2d(gx, gy, 7);

					if (variant === 'footer' && wordmark) {
						if (inWordmark(px, py)) {
							if (h1 < 0.78) {
								plusCells.push([px, py, true]);
							} else {
								ctx.rect(px, py, 1.2, 1.2);
							}
							continue;
						}
					}

					const horizon = 1 - waveHeight(nx);
					const bandProgress = ny <= horizon ? (ny / Math.max(0.01, horizon)) * 0.18 : 0.18 + ((ny - horizon) / Math.max(0.01, 1 - horizon)) * 0.82;

					let pointerBoost = 0;
					if (variant === 'hero' && pointerX > -1000) {
						const dist = Math.hypot(px - pointerX, py - pointerY);
						const radius = 150;
						if (dist < radius) {
							pointerBoost = Math.pow(1 - dist / radius, 1.6) * 0.65;
						}
					}

					const dotDensity =
						variant === 'band'
							? 0.16 + nx * 0.62
							: Math.min(0.92, bandProgress * (variant === 'hero' ? 0.56 : 0.68) + pointerBoost);
					const plusDensity =
						variant === 'band'
							? 0.04 + nx * 0.2
							: Math.min(0.55, Math.max(0, bandProgress - 0.35) * 0.34 + pointerBoost * 0.75);

					if (h2 < plusDensity) {
						plusCells.push([px, py, false]);
					} else if (h1 < dotDensity) {
						ctx.rect(px, py, 1, 1);
					}
				}
			}
			ctx.fill();

			if (plusCells.length > 0) {
				ctx.fillStyle = `rgba(${rgb}, ${plusAlpha})`;
				ctx.beginPath();
				for (const [px, py, strong] of plusCells) {
					const a = strong ? arm : arm;
					ctx.rect(px, py, 1, 1);
					ctx.rect(px, py - a, 1, a);
					ctx.rect(px, py + 1, 1, a);
					ctx.rect(px - a, py, a, 1);
					ctx.rect(px + 1, py, a, 1);
				}
				ctx.fill();
			}
		}

		function resize() {
			if (!canvas || !ctx) return;
			const rect = canvas.getBoundingClientRect();
			width = Math.max(1, Math.round(rect.width));
			height = Math.max(1, Math.round(rect.height));
			dpr = Math.min(window.devicePixelRatio || 1, 2);
			canvas.width = Math.round(width * dpr);
			canvas.height = Math.round(height * dpr);
			ctx.setTransform(dpr, 0, 0, dpr, 0, 0);
			if (variant === 'footer' && wordmark) {
				buildWordmarkMask(width, height, wordmark);
			}
			draw();
		}

		function step() {
			rafId = 0;
			const dx = targetX - pointerX;
			const dy = targetY - pointerY;
			pointerX += dx * 0.18;
			pointerY += dy * 0.18;
			draw();
			if (Math.hypot(targetX - pointerX, targetY - pointerY) > 0.75) {
				rafId = requestAnimationFrame(step);
			}
		}

		function onPointerMove(e: PointerEvent) {
			if (reduced || variant !== 'hero' || !canvas) return;
			const rect = canvas.getBoundingClientRect();
			targetX = e.clientX - rect.left;
			targetY = e.clientY - rect.top;
			if (pointerX < -1000) {
				pointerX = targetX;
				pointerY = targetY;
			}
			if (!rafId) {
				rafId = requestAnimationFrame(step);
			}
		}

		function onPointerLeave() {
			targetX = -9999;
			targetY = -9999;
			pointerX = -9999;
			pointerY = -9999;
			draw();
		}

		const ro = new ResizeObserver(resize);
		ro.observe(canvas);
		resize();

		if (variant === 'hero' && !reduced) {
			window.addEventListener('pointermove', onPointerMove, { passive: true });
			document.addEventListener('mouseleave', onPointerLeave);
		}

		return () => {
			ro.disconnect();
			if (rafId) cancelAnimationFrame(rafId);
			window.removeEventListener('pointermove', onPointerMove);
			document.removeEventListener('mouseleave', onPointerLeave);
		};
	});
</script>

<canvas bind:this={canvasEl} aria-hidden="true" class="dot-field"></canvas>

<style>
	.dot-field {
		pointer-events: none;
		position: absolute;
		inset: 0;
		width: 100%;
		height: 100%;
		display: block;
	}
</style>
