import { api } from '#lib/api/index.ts';

export const load = async () => ({ jobs: await api.jobs() });
