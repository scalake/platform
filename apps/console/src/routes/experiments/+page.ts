import { api } from '#lib/api/index.ts';

export const load = async () => ({ experiments: await api.experiments() });
