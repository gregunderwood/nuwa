import { App } from 'aws-cdk-lib';
import * as path from 'node:path';
import { NuwaAppConfig, checkWithCdkNag, createNuwaStacks } from '../src';

interface WayfinderConfig {
  readonly account: string;
  readonly region: string;
  readonly availabilityZone: string;
  readonly uptimeRegion: string;
  readonly domain: string;
  readonly github: { readonly subject: string; readonly environment: string };
  readonly instanceType: string;
  readonly monthlyBudgetUsd: number;
  readonly hostTag: { readonly key: string; readonly value: string };
  readonly appDirectory: string;
  readonly dataDirectory: string;
  readonly dataVolumeGib: number;
  readonly secretParameters: readonly string[];
  readonly backupBucketName: string;
  readonly backupRetentionDays: number;
  readonly compose: { readonly version: string; readonly sha256: string };
}

function readWayfinderConfig(): WayfinderConfig {
  const wayfinderInfraDir = process.env.WAYFINDER_INFRA_DIR;
  if (!wayfinderInfraDir) {
    throw new Error('Set WAYFINDER_INFRA_DIR to a copy of wayfinder/infra.');
  }
  // eslint-disable-next-line @typescript-eslint/no-require-imports
  return require(path.resolve(wayfinderInfraDir, 'lib/config')).CONFIG;
}

function toNuwaConfig(wayfinder: WayfinderConfig): NuwaAppConfig {
  return {
    ...wayfinder,
    appName: 'wayfinder',
    services: [
      { name: 'web', repositoryUriOutputId: 'RepositoryUri' },
      { name: 'api' },
    ],
    github: {
      ...wayfinder.github,
      oidcProvider: { createInFoundation: true },
    },
    domainRegistrar: 'Namecheap',
    canContainersReadHostRole: true,
  };
}

const app = new App();
createNuwaStacks(app, toNuwaConfig(readWayfinderConfig()));
checkWithCdkNag(app);
