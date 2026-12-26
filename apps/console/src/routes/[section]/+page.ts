import { error } from '@sveltejs/kit';
import { sections } from '#lib/nav.ts';
import type { PageLoad } from './$types';

/** Sections of the sidebar that have no page of their own yet. */
export const load: PageLoad = ({ params }) => {
	const section = sections.find(({ slug, plan }) => plan && slug === params.section);
	if (!section) error(404, 'Not found');
	return { section };
};
