import { resolve } from '$app/paths';
import type { IconName } from './icons.ts';

export interface Section {
	slug: string;
	label: string;
	icon: IconName;
	page:
		| '/workspace'
		| '/catalog'
		| '/jobs'
		| '/compute'
		| '/sql'
		| '/queries'
		| '/dashboards'
		| '/history'
		| '/ingestion'
		| '/pipelines'
		| '/experiments'
		| '/models';
}

export const groups: { label?: string; sections: Section[] }[] = [
	{
		sections: [
			{ slug: 'workspace', label: 'Workspace', icon: 'folder', page: '/workspace' },
			{ slug: 'catalog', label: 'Catalog', icon: 'catalog', page: '/catalog' },
			{ slug: 'jobs', label: 'Jobs', icon: 'jobs', page: '/jobs' },
			{ slug: 'compute', label: 'Compute', icon: 'compute', page: '/compute' }
		]
	},
	{
		label: 'SQL',
		sections: [
			{ slug: 'sql', label: 'SQL editor', icon: 'sql', page: '/sql' },
			{ slug: 'queries', label: 'Queries', icon: 'queries', page: '/queries' },
			{ slug: 'dashboards', label: 'Dashboards', icon: 'dashboards', page: '/dashboards' },
			{ slug: 'history', label: 'Query history', icon: 'history', page: '/history' }
		]
	},
	{
		label: 'Data engineering',
		sections: [
			{ slug: 'ingestion', label: 'Data ingestion', icon: 'ingestion', page: '/ingestion' },
			{ slug: 'pipelines', label: 'Pipelines', icon: 'pipelines', page: '/pipelines' }
		]
	},
	{
		label: 'AI and ML',
		sections: [
			{ slug: 'experiments', label: 'Experiments', icon: 'experiments', page: '/experiments' },
			{ slug: 'models', label: 'Models', icon: 'models', page: '/models' }
		]
	}
];

export const sections = groups.flatMap((group) => group.sections);

export const address = (section: Section) => resolve(section.page);
