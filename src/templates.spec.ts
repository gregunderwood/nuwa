import { readFileSync } from 'node:fs';
import * as path from 'node:path';

function readCdkJson(relativePath: string): { context: unknown } {
  return JSON.parse(
    readFileSync(path.join(__dirname, '..', relativePath), 'utf8'),
  );
}

describe('the starter templates', () => {
  it('give a new app the same feature flags the example is tested with', () => {
    expect(readCdkJson('templates/infra/cdk.json').context).toEqual(
      readCdkJson('example/cdk.json').context,
    );
  });
});
