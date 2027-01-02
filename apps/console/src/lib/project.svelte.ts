export interface ProjectInfo {
	id: string;
	name: string;
	region: string;
	defaultCompute: string;
	retention: string;
	engineVersion: string;
}

export interface BranchInfo {
	name: string;
	isDefault: boolean;
	compute: string;
	status: 'Active' | 'Idle';
	createdBy: string;
	avatarColor: string;
}

export const projects: ProjectInfo[] = [
	{
		id: 'scalake-prod',
		name: 'scalake-prod',
		region: 'Local (warehouse)',
		defaultCompute: '2 ↔ 4 CU',
		retention: '1 day',
		engineVersion: 'Scalake (Iceberg v2)'
	},
	{
		id: 'analytics-dev',
		name: 'analytics-dev',
		region: 'AWS (us-west-2)',
		defaultCompute: '1 ↔ 2 CU',
		retention: '7 days',
		engineVersion: 'Scalake (Iceberg v2)'
	}
];

export const branches: BranchInfo[] = [
	{
		name: 'production',
		isDefault: true,
		compute: '8 ↔ 16 CU',
		status: 'Active',
		createdBy: 'E',
		avatarColor: '#8f294d'
	},
	{
		name: 'staging',
		isDefault: false,
		compute: '2 ↔ 4 CU',
		status: 'Active',
		createdBy: 'A',
		avatarColor: '#2272d9'
	}
];

class ProjectState {
	projectId = $state(projects[0].id);
	branchName = $state(branches[0].name);

	readonly project = $derived(projects.find((p) => p.id === this.projectId) ?? projects[0]);
	readonly branch = $derived(branches.find((b) => b.name === this.branchName) ?? branches[0]);
}

export const projectState = new ProjectState();
