import { resolve } from '$app/paths';
import type { IconName } from './icons.ts';

/** A section has a page of its own, or a `plan` that says what it will be. */
export type Section = { slug: string; label: string; icon: IconName } & (
	| { page: '/sql' | '/catalog'; plan?: never }
	| { page?: never; plan: string }
);

export const groups: { label?: string; sections: Section[] }[] = [
	{
		sections: [
			{
				slug: 'workspace',
				label: 'Workspace',
				icon: 'folder',
				plan: 'Folders for your queries, notebooks and dashboards, shared with your team.'
			},
			{ slug: 'catalog', label: 'Catalog', icon: 'catalog', page: '/catalog' },
			{
				slug: 'jobs',
				label: 'Jobs',
				icon: 'jobs',
				plan: 'Work that runs on a schedule, with its runs, logs and alerts.'
			},
			{
				slug: 'compute',
				label: 'Compute',
				icon: 'compute',
				plan: 'The machines of your cluster, their load, and what runs on them.'
			}
		]
	},
	{
		label: 'SQL',
		sections: [
			{ slug: 'sql', label: 'SQL editor', icon: 'sql', page: '/sql' },
			{
				slug: 'queries',
				label: 'Queries',
				icon: 'queries',
				plan: 'Saved queries, with folders, sharing and versions.'
			},
			{
				slug: 'dashboards',
				label: 'Dashboards',
				icon: 'dashboards',
				plan: 'Charts and tables on one page, kept up to date.'
			},
			{
				slug: 'history',
				label: 'Query history',
				icon: 'history',
				plan: 'Every query that ran, who ran it, and where its time went.'
			}
		]
	},
	{
		label: 'Data engineering',
		sections: [
			{
				slug: 'ingestion',
				label: 'Data ingestion',
				icon: 'ingestion',
				plan: 'Tables filled from files, Kafka, Postgres and MySQL.'
			},
			{
				slug: 'pipelines',
				label: 'Pipelines',
				icon: 'pipelines',
				plan: 'Tables defined in SQL or Python, updated in the right order.'
			}
		]
	},
	{
		label: 'AI and ML',
		sections: [
			{
				slug: 'experiments',
				label: 'Experiments',
				icon: 'experiments',
				plan: 'Training runs and their results, recorded over the MLflow API.'
			},
			{
				slug: 'models',
				label: 'Models',
				icon: 'models',
				plan: 'Registered models, their versions, and the ones being served.'
			}
		]
	}
];

export const sections = groups.flatMap((group) => group.sections);

export const address = (section: Section) =>
	section.page ? resolve(section.page) : resolve('/[section]', { section: section.slug });
