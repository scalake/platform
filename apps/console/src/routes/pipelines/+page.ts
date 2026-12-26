import { api } from '#lib/api/index.ts';

export const load = async () => ({ pipelines: await api.pipelines() });
