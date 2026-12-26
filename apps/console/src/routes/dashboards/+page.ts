import { api } from '#lib/api/index.ts';

export const load = async () => ({ dashboards: await api.dashboards() });
