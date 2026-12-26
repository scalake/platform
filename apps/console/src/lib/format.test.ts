import { expect, test } from 'bun:test';
import { axisNames, axisValues, format, quantile, ticks } from './format.ts';

test('numbers are short and carry their unit', () => {
	expect(format(1284)).toBe('1,284');
	expect(format(12_900)).toBe('12.9K');
	expect(format(4_200_000, 'CHF')).toBe('CHF 4.2M');
	expect(format(1_500_000_000, 'bytes')).toBe('1.5 GB');
	expect(format(420, 'ms')).toBe('420 ms');
	expect(format(59_990, 'ms')).toBe('60 s');
	expect(format(134, 's')).toBe('2 min 14 s');
	expect(format(3600, 's')).toBe('1 h');
	expect(format(0, 'bytes')).toBe('0 B');
});

test('an axis starts at zero, reaches the largest value and has few steps', () => {
	for (const max of [0.03, 1, 7, 99, 100, 101, 4321, 9e6]) {
		const found = ticks(max);
		expect(found[0]).toBe(0);
		expect(found.at(-1)!).toBeGreaterThanOrEqual(max);
		expect(found.length).toBeLessThanOrEqual(6);
	}
	expect(ticks(0)).toEqual([0, 1]);
	expect(ticks(400, 's')).toEqual([0, 120, 240, 360, 480]);
	expect(ticks(114, 's')).toEqual([0, 30, 60, 90, 120]);
});

test('an axis is written in one style', () => {
	expect(axisValues([0, 5000, 10_000], 'CHF')).toEqual(['CHF 0', 'CHF 5K', 'CHF 10K']);
	expect(axisValues([0, 2500, 5000])).toEqual(['0', '2,500', '5,000']);
	expect(axisValues([0, 500_000, 1_000_000])).toEqual(['0', '500K', '1M']);
});

test('times are named by hour within a day, and by day otherwise', () => {
	expect(axisNames(['2026-01-12 09:00', '2026-01-12 10:00'])).toEqual(['09:00', '10:00']);
	expect(axisNames(['2026-01-02', '2026-01-12'])).toEqual(['2 Jan', '12 Jan']);
	expect(axisNames(['CH', 'A very long name'])).toEqual(['CH', 'A very long…']);
});

test('quantiles', () => {
	expect(quantile([], 0.5)).toBe(0);
	expect(quantile([3, 1, 2], 0.5)).toBe(2);
	expect(quantile([1, 2, 3, 4], 0.95)).toBe(4);
});
