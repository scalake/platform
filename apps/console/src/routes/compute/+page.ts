import { api } from '#lib/api/index.ts';

export const load = async () => ({ cluster: await api.cluster() });
