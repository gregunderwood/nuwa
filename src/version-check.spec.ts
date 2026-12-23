import { execFileSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import { join } from 'node:path';

const repositoryRoot = join(__dirname, '..');
const versionCheckScript = join(repositoryRoot, 'scripts', 'check-version.sh');
const packageVersion: string = JSON.parse(
  readFileSync(join(repositoryRoot, 'package.json'), 'utf8'),
).version;

function runVersionCheck(...arguments_: string[]): string {
  return execFileSync(versionCheckScript, arguments_, {
    encoding: 'utf8',
    stdio: 'pipe',
  });
}

describe('version check', () => {
  it('passes without a tag when package.json, the lock file and the pins agree', () => {
    expect(runVersionCheck()).toContain(
      `version ${packageVersion} is consistent`,
    );
  });

  it('passes for the tag named after the package version', () => {
    expect(runVersionCheck(`v${packageVersion}`)).toContain('is consistent');
  });

  it('refuses a tag that differs from the package version', () => {
    expect(() => runVersionCheck('v99.0.0')).toThrow(
      /tag is v99\.0\.0 but should be v/,
    );
  });

  it('refuses a tag without the v prefix', () => {
    expect(() => runVersionCheck(packageVersion)).toThrow(/should be v/);
  });
});
