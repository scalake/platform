import { api } from '#lib/api/index.ts';

export const load = async () => ({ models: await api.models() });
