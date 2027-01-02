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

export const groups: { label?: string; switcher?: 'project' | 'branch'; sections: Section[] }[] = [
	{
		label: 'Project',
		switcher: 'project',
		sections: [
			{ slug: 'workspace', label: 'Workspace', icon: 'folder', page: '/workspace' },
			{ slug: 'jobs', label: 'Jobs', icon: 'jobs', page: '/jobs' },
			{ slug: 'compute', label: 'Compute', icon: 'compute', page: '/compute' }
		]
	},
	{
		label: 'Branch',
		switcher: 'branch',
		sections: [
			{ slug: 'dashboards', label: 'Dashboards', icon: 'monitoring', page: '/dashboards' },
			{ slug: 'sql', label: 'SQL Editor', icon: 'sql', page: '/sql' },
			{ slug: 'catalog', label: 'Tables', icon: 'table', page: '/catalog' },
			{ slug: 'queries', label: 'Queries', icon: 'queries', page: '/queries' },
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
