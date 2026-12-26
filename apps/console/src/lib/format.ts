import type { Unit } from './api/index.ts';

const round = (value: number, digits: number) =>
	value.toLocaleString('en', { maximumFractionDigits: digits });

function scaled(value: number, steps: [number, string][], digits = 1): string {
	const [size, name] = steps.find(([size]) => Math.abs(value) >= size) ?? steps[steps.length - 1];
	const inUnit = value / size;
	return `${round(inUnit, Math.abs(inUnit) >= 100 ? 0 : digits)}${name}`;
}

/** Short, for tiles, axes and tables. */
export function format(value: number, unit: Unit = ''): string {
	switch (unit) {
		case 'bytes':
			return scaled(value, [[1e12, ' TB'], [1e9, ' GB'], [1e6, ' MB'], [1e3, ' kB'], [1, ' B']]);
		case 'ms':
			return Math.abs(value) >= 1000 ? format(value / 1000, 's') : `${round(value, value < 10 ? 1 : 0)} ms`;
		case 's':
			if (value < 60) return `${round(value, value < 10 ? 1 : 0)} s`;
			if (value < 3600) return pair(value, 60, 'min', 's');
			return pair(value / 60, 60, 'h', 'min');
		case '%':
			return `${round(value, 1)}%`;
		default: {
			const text =
				Math.abs(value) < 10_000
					? round(value, Math.abs(value) < 100 ? 2 : 0)
					: scaled(value, [[1e9, 'B'], [1e6, 'M'], [1e3, 'K']]);
			return unit ? `${unit} ${text}` : text;
		}
	}
}

function pair(value: number, size: number, big: string, small: string): string {
	const whole = Math.round(value);
	const rest = whole % size;
	return `${Math.floor(whole / size)} ${big}${rest ? ` ${rest} ${small}` : ''}`;
}

const MONTHS = 'Jan Feb Mar Apr May Jun Jul Aug Sep Oct Nov Dec'.split(' ');

/** Names for the horizontal axis: hours within a day, otherwise days. */
export function axisNames(times: string[]): string[] {
	const parts = times.map((time) => /^\d{4}-(\d\d)-(\d\d)(?:[ T](\d\d:\d\d))?/.exec(time));
	if (!parts.every((p) => p !== null)) {
		return times.map((time) => (time.length > 12 ? `${time.slice(0, 11)}…` : time));
	}
	const days = new Set(parts.map((p) => p[1] + p[2]));
	const hours = days.size <= 2 && parts.every((p) => p[3]);
	return parts.map((p) => (hours ? p[3] : `${Number(p[2])} ${MONTHS[Number(p[1]) - 1]}`));
}

/** Seconds that read well as steps */
const CLOCK = [15, 30, 60, 120, 300, 600, 900, 1800, 3600, 7200, 14_400, 21_600, 43_200, 86_400];

/** Writes all steps of an axis in one style. */
export function axisValues(steps: number[], unit: Unit = ''): string[] {
	const isLong = steps[steps.length - 1] >= 10_000 && (unit === '' || unit === 'CHF');
	return steps.map((step) =>
		isLong && step >= 1000 ? format(step * 1000, unit).replace(/M$/, 'K').replace(/B$/, 'M') : format(step, unit)
	);
}

/** Round numbers from zero to at least `max`. */
export function ticks(max: number, unit: Unit = ''): number[] {
	if (!(max > 0)) return [0, 1];
	const rough = max / 4;
	const power = 10 ** Math.floor(Math.log10(rough));
	const clock = unit === 's' && rough > 10 ? CLOCK.find((s) => s >= rough) : undefined;
	const step = clock ?? [1, 2, 2.5, 5, 10].find((s) => s * power >= rough)! * power;
	const count = Math.ceil(max / step - 1e-9);
	return Array.from({ length: count + 1 }, (_, i) => Number((i * step).toPrecision(12)));
}

export const sum = (values: (number | null)[]) => values.reduce<number>((a, b) => a + (b ?? 0), 0);

/** The value that a share `q` of the others does not exceed. */
export function quantile(values: number[], q: number): number {
	const sorted = values.toSorted((a, b) => a - b);
	return sorted.length ? sorted[Math.min(sorted.length - 1, Math.floor(q * sorted.length))] : 0;
}
