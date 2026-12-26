import { api } from '#lib/api/index.ts';

export const load = async () => ({ ingestion: await api.ingestion() });
