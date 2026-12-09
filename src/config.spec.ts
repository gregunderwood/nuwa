import { EXAMPLE_CONFIG } from '../example/example-config';
import { resolveConfig, toPascalCase } from './config';

describe('resolveConfig', () => {
  it('names everything after the app when nothing else is given', () => {
    const resolved = resolveConfig(EXAMPLE_CONFIG);
    expect(resolved).toMatchObject({
      uptimeRegion: 'us-east-1',
      hostTag: { key: 'example:role', value: 'web' },
      appDirectory: '/opt/example',
      dataDirectory: '/var/lib/example',
      dataFilesystemLabel: 'example-data',
      backupBucketName: 'example-backups-111111111111',
      backupRetentionDays: 30,
      alertEmails: [],
      hasWwwRecord: true,
    });
  });

  it('keeps every value the app sets', () => {
    const resolved = resolveConfig({
      ...EXAMPLE_CONFIG,
      backupBucketName: 'kept-backups',
      hasWwwRecord: false,
    });
    expect(resolved.backupBucketName).toBe('kept-backups');
    expect(resolved.hasWwwRecord).toBe(false);
  });

  it('refuses an app name that cannot name S3, ECR and IAM resources', () => {
    expect(() =>
      resolveConfig({ ...EXAMPLE_CONFIG, appName: 'Example_App' }),
    ).toThrow(/lower case/);
  });

  it('refuses a data filesystem label ext4 would truncate', () => {
    expect(() =>
      resolveConfig({ ...EXAMPLE_CONFIG, appName: 'a-very-long-app-name' }),
    ).toThrow(/dataFilesystemLabel/);
    expect(() =>
      resolveConfig({
        ...EXAMPLE_CONFIG,
        appName: 'a-very-long-app-name',
        dataFilesystemLabel: 'long-app-data',
      }),
    ).not.toThrow();
  });
});

describe('toPascalCase', () => {
  it('turns service and app names into construct ID prefixes', () => {
    expect(toPascalCase('web')).toBe('Web');
    expect(toPascalCase('tempestas-hub')).toBe('TempestasHub');
  });
});
