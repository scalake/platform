import { api, type TableSummary } from '#lib/api/index.ts';

export const load = async () => {
	const [history, jobs, tables, ingestion, cluster] = await Promise.all([
		api.history(),
		api.jobs(),
		api.tables().catch((): TableSummary[] => []),
		api.ingestion(),
		api.cluster()
	]);
	return { history, jobs, tables, ingestion, cluster };
};
