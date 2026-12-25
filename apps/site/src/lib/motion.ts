/** Drives the landing page animations. Runs once, on the client, after mount. */
export function startMotion(): void {
	const reduceMotion = window.matchMedia('(prefers-reduced-motion: reduce)').matches;

	const carousel = document.querySelector('[data-carousel]');
	if (carousel instanceof HTMLElement) {
		const slides = [...carousel.querySelectorAll('[data-slide]')];
		let index = 0;

		const paint = () => {
			const prev = (index - 1 + slides.length) % slides.length;
			const next = (index + 1) % slides.length;

			slides.forEach((slide, i) => {
				slide.classList.remove('is-active', 'is-prev', 'is-next');
				slide.setAttribute('aria-hidden', i === index ? 'false' : 'true');

				if (i === index) slide.classList.add('is-active');
				else if (i === prev) slide.classList.add('is-prev');
				else if (i === next) slide.classList.add('is-next');
			});
		};

		paint();

		if (!reduceMotion && slides.length > 1) {
			window.setInterval(() => {
				index = (index + 1) % slides.length;
				paint();
			}, 3200);
		}
	}

	const statement = document.querySelector('[data-statement]');
	if (statement instanceof HTMLElement) {
		const steps = [...statement.querySelectorAll('[data-step], [data-sep]')];

		const paintFlow = (activeIndex: number) => {
			steps.forEach((el, i) => {
				el.classList.toggle('is-lit', i === activeIndex);
				el.classList.toggle('is-done', i < activeIndex);
			});
		};

		const reveal = () => {
			statement.classList.add('is-inview');
			if (reduceMotion) {
				steps.forEach((el) => el.classList.add('is-done'));
				return;
			}

			window.setTimeout(() => {
				statement.classList.add('is-flowing');
				let lit = 0;

				const tick = () => {
					if (lit >= steps.length) {
						paintFlow(steps.length);
						window.setTimeout(() => {
							paintFlow(-1);
							lit = 0;
							window.setTimeout(tick, 500);
						}, 1000);
						return;
					}

					paintFlow(lit);
					lit += 1;
					window.setTimeout(tick, 820);
				};

				tick();
			}, 480);
		};

		if (reduceMotion) {
			reveal();
		} else if ('IntersectionObserver' in window) {
			const observer = new IntersectionObserver(
				(entries) => {
					if (entries.some((entry) => entry.isIntersecting)) {
						reveal();
						observer.disconnect();
					}
				},
				{ threshold: 0.55 },
			);
			observer.observe(statement);
		} else {
			reveal();
		}
	}

	const architecture = document.querySelector('[data-architecture]');
	const architecturePin = document.querySelector('[data-architecture-pin]');
	const stack = document.querySelector('[data-stack]');
	if (
		architecture instanceof HTMLElement &&
		architecturePin instanceof HTMLElement &&
		stack instanceof HTMLElement
	) {
		const layers = [...stack.querySelectorAll('.stack-layer')];
		const copy = architecture.querySelector('.architecture-copy');
		const CARD_STEP = 0.3; // 30% of viewport scroll advances one card
		let raf = 0;

		const clamp = (value: number, min: number, max: number) => Math.max(min, Math.min(max, value));

		const paint = () => {
			raf = 0;
			const rect = architecturePin.getBoundingClientRect();
			const viewH = window.innerHeight || 1;
			const scrollable = Math.max(1, architecturePin.offsetHeight - viewH);
			const scrolled = clamp(-rect.top, 0, scrollable);
			const progress = scrolled / scrollable;
			const stepPx = viewH * CARD_STEP;

			// Query → Scalake (keeps Query) → Markdown Lake
			// One card advance per 30% of viewport scrolled while pinned
			const visibleCount = reduceMotion
				? layers.length
				: Math.min(layers.length, Math.floor(scrolled / stepPx) + 1);

			layers.forEach((layer, index) => {
				if (!(layer instanceof HTMLElement)) return;
				const visible = index < visibleCount;
				const depth = Number(layer.dataset.depth || 0.4);
				const shift = progress - 0.5;
				const px = reduceMotion ? 0 : shift * depth * 36;
				const py = reduceMotion ? 0 : shift * depth * -64;

				layer.classList.toggle('is-visible', visible);
				layer.setAttribute('aria-hidden', visible ? 'false' : 'true');
				layer.style.setProperty('--px', `${px.toFixed(2)}px`);
				layer.style.setProperty('--py', `${py.toFixed(2)}px`);
			});

			if (copy instanceof HTMLElement && !reduceMotion) {
				copy.style.transform = `translate3d(0, ${(progress * -18).toFixed(2)}px, 0)`;
			}
		};

		const requestPaint = () => {
			if (raf) return;
			raf = window.requestAnimationFrame(paint);
		};

		if (reduceMotion) {
			layers.forEach((layer) => {
				if (!(layer instanceof HTMLElement)) return;
				layer.classList.add('is-visible');
				layer.setAttribute('aria-hidden', 'false');
				layer.style.setProperty('--px', '0px');
				layer.style.setProperty('--py', '0px');
			});
		} else {
			window.addEventListener('scroll', requestPaint, { passive: true });
			window.addEventListener('resize', requestPaint);
			requestPaint();
		}
	}
}
