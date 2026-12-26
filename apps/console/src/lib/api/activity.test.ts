import { expect, test } from 'bun:test';
import { sample } from './sample.ts';
import type { Step, Trend } from './types.ts';

const fits = ({ times, series }: Trend) => {
	expect(new Set(times).size).toBe(times.length);
	for (const { values } of series) {
		expect(values).toHaveLength(times.length);
		for (const value of values) expect(value ?? 0).toBeGreaterThanOrEqual(0);
	}
};

/** Steps only wait for steps before them, so that there are no circles. */
const isOrdered = (steps: Step[]) =>
	steps.forEach((step, i) => {
		for (const name of step.after) expect(steps.slice(0, i).map((s) => s.name)).toContain(name);
	});

test('every trend has one value for each time', async () => {
	const { cpu, load } = await sample.cluster();
	const { rows, lag } = await sample.ingestion();
	const { changes } = await sample.workspace();
	const models = (await sample.models()).flatMap(({ serving }) => (serving ? [serving.requests, serving.latency] : []));
	const queries = (await sample.queries()).map(({ runs }) => runs);
	for (const trend of [cpu, load, rows, lag, changes, ...models, ...queries]) fits(trend);
	for (const { days, measures } of await sample.dashboards()) {
		for (const { series } of measures) fits({ times: days, series });
	}
});

test('no machine uses more than it has', async () => {
	const { machines, cpu } = await sample.cluster();
	expect(cpu.series.map((s) => s.name)).toEqual(machines.map((m) => m.name));
	for (const { values } of cpu.series) for (const value of values) expect(value!).toBeLessThanOrEqual(100);
	for (const m of machines) {
		expect(m.memoryUsed).toBeLessThan(m.memory);
		expect(m.diskUsed).toBeLessThan(m.disk);
	}
});

test('jobs and pipelines agree with their last run', async () => {
	for (const { steps, runs } of [...(await sample.jobs()), ...(await sample.pipelines())]) {
		isOrdered(steps);
		const states = steps.map((s) => s.state);
		const expected = states.includes('failed') ? 'failed' : states.includes('running') ? 'running' : 'succeeded';
		expect(runs.at(-1)!.state).toBe(expected);
	}
});

test('dashboards only show measures that they have', async () => {
	for (const { tiles, measures } of await sample.dashboards()) {
		for (const { measure } of tiles) expect(measures.map((m) => m.name)).toContain(measure);
	}
});

test('the history is newest first, and reads only tables that exist', async () => {
	const history = await sample.history();
	const names = (await sample.tables()).map((t) => `${t.catalog}.${t.schema}.${t.table}`);
	expect(history.length).toBeGreaterThan(50);
	history.forEach((record, i) => {
		if (i) expect(record.started <= history[i - 1].started).toBe(true);
		expect(record.error !== null).toBe(record.state === 'failed');
		for (const [name] of record.sql.matchAll(/sample\.\w+\.\w+/g)) expect(names).toContain(name);
	});
});

test('the rows in the history are those that the table gives', async () => {
	for (const { sql, rows, state } of await sample.history()) {
		if (state === 'succeeded' && sql.startsWith('SELECT *')) expect((await sample.run(sql)).rows).toHaveLength(rows);
	}
});

test('models come from runs of an experiment', async () => {
	const runs = (await sample.experiments()).flatMap((e) => e.runs);
	for (const { versions, serving } of await sample.models()) {
		for (const { run, accuracy } of versions) expect(runs.find((r) => r.name === run)?.accuracy).toBe(accuracy);
		expect(versions.some((v) => v.stage === 'serving')).toBe(serving !== null);
	}
});
