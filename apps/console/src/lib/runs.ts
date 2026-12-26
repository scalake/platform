import type { Run, State, Trend } from './api/index.ts';

/** How long each run took, with one series for each state that occurs. */
export function byState(runs: Run[]): Trend {
	const states: [State, string][] = [['succeeded', 'Succeeded'], ['failed', 'Failed'], ['running', 'Running']];
	return {
		times: runs.map((run) => run.started),
		series: states
			.filter(([state]) => runs.some((run) => run.state === state))
			.map(([state, name]) => ({ name, values: runs.map((run) => (run.state === state ? run.seconds : null)) }))
	};
}

export const stateColors = {
	Succeeded: 'var(--chart-1)',
	Failed: 'var(--critical)',
	Running: 'var(--soft)'
};
