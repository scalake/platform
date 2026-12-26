import { api } from '#lib/api/index.ts';

export const load = async () => ({ workspace: await api.workspace() });
