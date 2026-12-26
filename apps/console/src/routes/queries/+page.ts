import { api } from '#lib/api/index.ts';

export const load = async () => ({ queries: await api.queries() });
