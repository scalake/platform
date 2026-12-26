import { error } from '@sveltejs/kit';
import { api, fullName } from '#lib/api/index.ts';
import type { PageLoad } from './$types';

export const load: PageLoad = async ({ params }) => {
	const table = await api.table(params);
	if (!table) error(404, `There is no table ${fullName(params)}.`);
	return { table };
};
