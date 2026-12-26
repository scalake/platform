import { sample } from './sample.ts';
import type { Api } from './types.ts';

export * from './types.ts';

/** The one place that chooses where data comes from. */
export const api: Api = sample;
export const isSample = true;
