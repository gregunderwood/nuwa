import { NuwaAppConfig } from '../src';

// Identifiers, not credentials: nothing here is secret.
export const EXAMPLE_CONFIG: NuwaAppConfig = {
  appName: 'example',
  domain: 'example.com',
  account: '111111111111',
  region: 'ca-central-1',
  availabilityZone: 'ca-central-1a',
  instanceType: 't4g.small',
  services: [{ name: 'web' }, { name: 'api' }],
  github: {
    subject: 'repo:example-owner@1000/example@2000',
    environment: 'production',
    oidcProvider: { createInFoundation: true },
  },
  secretParameters: [
    '/example/production/database-password',
    '/example/production/session-secret',
  ],
  monthlyBudgetUsd: 30,
  compose: {
    version: 'v5.6.1',
    sha256: '42cfa75f51ad0ccf290bad37899e0038a8c10a0069e85233ecc1d53e3ff1347d',
  },
};
