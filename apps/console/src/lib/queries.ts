import { sum } from './format.ts';
import type { QueryRecord, Trend } from './api/index.ts';

export const duration = (record: QueryRecord) => sum(record.stages.map((stage) => stage.ms));

/** How many ended in which way, in each of the 24 hours up to the newest. */
export function perHour(history: QueryRecord[]): Trend {
	if (!history.length) return { times: [], series: [] };
	const hour = (at: number) => new Date(at).toISOString().slice(0, 13).replace('T', ' ');
	const newest = Date.parse(`${history[0].started.slice(0, 13).replace(' ', 'T')}:00Z`);
	const hours = Array.from({ length: 24 }, (_, i) => hour(newest - (23 - i) * 3_600_000));
	const count = (state: QueryRecord['state']) =>
		hours.map((h) => history.filter((q) => q.state === state && q.started.startsWith(h)).length);
	return {
		times: hours.map((h) => `${h}:00`),
		series: [
			{ name: 'Succeeded', values: count('succeeded') },
			{ name: 'Failed', values: count('failed') }
		]
	};
}
