import { api } from '#lib/api/index.ts';

export const load = async () => {
	const [history, jobs, tables, ingestion] = await Promise.all([
		api.history(),
		api.jobs(),
		api.tables(),
		api.ingestion()
	]);
	return { history, jobs, tables, ingestion };
};
