import { readFileSync } from 'node:fs';
import * as path from 'node:path';

// The feature flags and pinned lookups a `cdk synth` of the example would use, for tests that build an App directly.
export function readExampleContext(): Record<string, unknown> {
  const readJson = (fileName: string): Record<string, unknown> =>
    JSON.parse(readFileSync(path.join(__dirname, fileName), 'utf8'));
  return {
    ...(readJson('cdk.json').context as Record<string, unknown>),
    ...readJson('cdk.context.json'),
  };
}
