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
		const interactive = (variant === 'hero' || variant === 'footer') && !reduced;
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
		let hoverMix = 0;
		let targetHover = 0;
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

		function draw(time = 0) {
			if (!ctx || width <= 0 || height <= 0) return;
			ctx.clearRect(0, 0, width, height);

			const cols = Math.ceil(width / cell);
			const rows = Math.ceil(height / cell);

			const dotAlpha = variant === 'hero' ? 0.34 : variant === 'footer' ? 0.42 : 0.3;
			const plusAlpha = variant === 'footer' ? 0.88 : 0.72;
			const footerActive = variant === 'footer' && hoverMix > 0.006 && pointerX > -1000;
			const hoverRadius = 160;

			ctx.fillStyle = `rgba(${rgb}, ${dotAlpha})`;
			ctx.beginPath();

			const staticPluses: Array<[number, number]> = [];
			const haloPluses: Array<[number, number, number, number]> = [];
			const corePluses: Array<[number, number, number, number]> = [];

			for (let gy = 0; gy < rows; gy++) {
				const py = gy * cell;
				const ny = height > 0 ? py / height : 0;

				for (let gx = 0; gx < cols; gx++) {
					const px = gx * cell;
					const nx = width > 0 ? px / width : 0;

					const h1 = hash2d(gx, gy, 1);
					const h2 = hash2d(gx, gy, 7);

					let influence = 0;
					let dx = 0;
					let dy = 0;
					let dist = 9999;

					if (footerActive) {
						dx = px - pointerX;
						dy = py - pointerY;
						dist = Math.hypot(dx, dy);
						if (dist < hoverRadius) {
							influence = Math.pow(1 - dist / hoverRadius, 1.35) * hoverMix;
						}
					}

					if (variant === 'footer' && wordmark && inWordmark(px, py)) {
						if (influence > 0.02 && h1 < 0.78 + influence * 0.22) {
							const wave = Math.sin(dist * 0.075 - time * 5.4);
							const push = influence * (2.4 + 1.35 * wave);
							const ux = dist > 0.5 ? dx / dist : 0;
							const uy = dist > 0.5 ? dy / dist : 0;
							const cx = px + 0.5 + ux * push;
							const cy = py + 0.5 + uy * push;
							const angle =
								influence * (Math.PI * 0.5 + 0.32 * Math.sin(time * 3.4 + (gx - gy) * 0.24));
							const armLen = 2.45 + influence * 2.1 + Math.max(0, wave) * influence * 0.45;
							if (influence > 0.42) {
								corePluses.push([cx, cy, armLen, angle]);
							} else {
								haloPluses.push([cx, cy, armLen, angle]);
							}
						} else if (h1 < 0.78) {
							staticPluses.push([px, py]);
						} else {
							ctx.rect(px, py, 1.2, 1.2);
						}
						continue;
					}

					const horizon = 1 - waveHeight(nx);
					const bandProgress =
						ny <= horizon
							? (ny / Math.max(0.01, horizon)) * 0.18
							: 0.18 + ((ny - horizon) / Math.max(0.01, 1 - horizon)) * 0.82;

					let pointerBoost = 0;
					if (variant === 'hero' && hoverMix > 0.006 && pointerX > -1000) {
						const hDist = Math.hypot(px - pointerX, py - pointerY);
						const radius = 150;
						if (hDist < radius) {
							pointerBoost = Math.pow(1 - hDist / radius, 1.6) * 0.65 * hoverMix;
						}
					} else if (influence > 0) {
						pointerBoost = influence * 0.55;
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
						if (influence > 0.06) {
							const angle = influence * Math.PI * 0.35;
							const armLen = 2.2 + influence * 1.25;
							haloPluses.push([px + 0.5, py + 0.5, armLen, angle]);
						} else {
							staticPluses.push([px, py]);
						}
					} else if (h1 < dotDensity) {
						ctx.rect(px, py, 1, 1);
					}
				}
			}
			ctx.fill();

			if (staticPluses.length > 0) {
				ctx.fillStyle = `rgba(${rgb}, ${plusAlpha})`;
				ctx.beginPath();
				for (const [px, py] of staticPluses) {
					ctx.rect(px, py, 1, 1);
					ctx.rect(px, py - arm, 1, arm);
					ctx.rect(px, py + 1, 1, arm);
					ctx.rect(px - arm, py, arm, 1);
					ctx.rect(px + 1, py, arm, 1);
				}
				ctx.fill();
			}

			if (haloPluses.length > 0) {
				ctx.strokeStyle = `rgba(${rgb}, 0.92)`;
				ctx.lineWidth = 1.2;
				ctx.lineCap = 'round';
				ctx.beginPath();
				for (const [cx, cy, armLen, angle] of haloPluses) {
					const c = Math.cos(angle) * armLen;
					const s = Math.sin(angle) * armLen;
					ctx.moveTo(cx - c, cy - s);
					ctx.lineTo(cx + c, cy + s);
					ctx.moveTo(cx + s, cy - c);
					ctx.lineTo(cx - s, cy + c);
				}
				ctx.stroke();
			}

			if (corePluses.length > 0) {
				ctx.strokeStyle = 'rgba(20, 88, 235, 1)';
				ctx.lineWidth = 1.6;
				ctx.lineCap = 'round';
				ctx.beginPath();
				for (const [cx, cy, armLen, angle] of corePluses) {
					const c = Math.cos(angle) * armLen;
					const s = Math.sin(angle) * armLen;
					ctx.moveTo(cx - c, cy - s);
					ctx.lineTo(cx + c, cy + s);
					ctx.moveTo(cx + s, cy - c);
					ctx.lineTo(cx - s, cy + c);
				}
				ctx.stroke();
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
			draw(performance.now() * 0.001);
		}

		function step(now: number) {
			rafId = 0;
			if (targetHover > 0) {
				pointerX += (targetX - pointerX) * 0.22;
				pointerY += (targetY - pointerY) * 0.22;
			}
			const rate = targetHover > hoverMix ? 0.2 : 0.08;
			hoverMix += (targetHover - hoverMix) * rate;
			if (hoverMix < 0.005 && targetHover === 0) {
				hoverMix = 0;
			}

			draw(now * 0.001);

			const moving =
				targetHover > 0 &&
				(variant === 'footer' || Math.hypot(targetX - pointerX, targetY - pointerY) > 0.6);
			const settling = hoverMix > 0;
			if (moving || (targetHover === 0 && settling)) {
				rafId = requestAnimationFrame(step);
			}
		}

		function ensureLoop() {
			if (!rafId) {
				rafId = requestAnimationFrame(step);
			}
		}

		function onPointerMove(e: PointerEvent) {
			if (!interactive || !canvas) return;
			const rect = canvas.getBoundingClientRect();
			const pad = variant === 'footer' ? 90 : 60;
			const lx = e.clientX - rect.left;
			const ly = e.clientY - rect.top;
			const inside = lx >= -pad && lx <= rect.width + pad && ly >= -pad && ly <= rect.height + pad;

			if (inside) {
				targetX = lx;
				targetY = ly;
				if (pointerX < -1000 || hoverMix === 0) {
					pointerX = lx;
					pointerY = ly;
				}
				targetHover = 1;
				ensureLoop();
			} else if (targetHover > 0) {
				targetHover = 0;
				ensureLoop();
			}
		}

		function onPointerLeave() {
			if (targetHover > 0) {
				targetHover = 0;
				ensureLoop();
			}
		}

		const ro = new ResizeObserver(resize);
		ro.observe(canvas);
		resize();

		if (interactive) {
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
