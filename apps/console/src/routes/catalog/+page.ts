import { api } from '#lib/api/index.ts';

export const load = async () => ({ tables: await api.tables() });
