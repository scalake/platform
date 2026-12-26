import { api } from '#lib/api/index.ts';

export const load = async () => ({ history: await api.history() });
