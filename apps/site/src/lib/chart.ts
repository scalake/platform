/** Geometry for the depth chart in the hero: closed contours, each inside the last. */

export const SIZE = 800;

const LEVELS = [
	{ label: 'Console and SDK', radius: 372, now: false },
	{ label: 'SQL engine', radius: 306, now: true },
	{ label: 'Catalog', radius: 242, now: false },
	{ label: 'Open tables', radius: 178, now: false },
	{ label: 'Your storage', radius: 114, now: true }
];

const TAU = Math.PI * 2;

/** Labels sit just left of north, where the shore is widest. */
const LABEL_ANGLE = -1.78;

/** The shoreline is irregular; the bed is nearly round. Contours blend between the two. */
function point(radius: number, angle: number): [number, number] {
	const depth = 1 - radius / LEVELS[0].radius;
	const rough = 1 - depth * 0.75;
	const wobble =
		0.05 * Math.sin(2 * angle + 0.6) +
		0.034 * Math.sin(3 * angle + 2.1) +
		0.02 * Math.sin(5 * angle + 4.4 + depth) +
		0.009 * Math.sin(9 * angle + 1.3);
	const r = radius * (1 + wobble * rough);
	const x = SIZE / 2 + 26 * depth + r * Math.cos(angle);
	const y = SIZE / 2 + 34 * depth + r * Math.sin(angle);
	return [x, y];
}

function contour(radius: number): string {
	const steps = 180;
	const points = Array.from({ length: steps }, (_, i) =>
		point(radius, (i / steps) * TAU)
			.map((n) => n.toFixed(1))
			.join(' ')
	);
	return `M${points.join('L')}Z`;
}

export const bands = LEVELS.map(({ label, radius, now }, i) => {
	const [edge, top] = point(radius, LABEL_ANGLE);
	const next = LEVELS[i + 1];
	// The deepest label has the whole bed to itself, so it sits in the middle
	const x = next ? edge : point(0, 0)[0];
	const bottom = next ? point(next.radius, LABEL_ANGLE)[1] : SIZE / 2 + 26;
	return {
		label,
		now,
		path: contour(radius),
		// Two hairlines between this depth and the next, as on a printed chart
		hairlines: next
			? [1 / 3, 2 / 3].map((t) => contour(radius + (next.radius - radius) * t))
			: [contour(radius * 0.72), contour(radius * 0.4)],
		x: Number(x.toFixed(1)),
		y: Number(((top + bottom) / 2).toFixed(1))
	};
});
