import { App } from 'aws-cdk-lib';
import { checkWithCdkNag, createNuwaStacks } from 'nuwa';

// Identifiers, not credentials: nothing here is secret.
const app = new App();
createNuwaStacks(app, {
  appName: 'myapp',
  domain: 'myapp.example.com',
  account: '111111111111',
  region: 'ca-central-1',
  availabilityZone: 'ca-central-1a',
  instanceType: 't4g.small',
  services: [{ name: 'web' }, { name: 'api' }],
  github: {
    subject: 'repo:my-owner@1000/myapp@2000',
    environment: 'production',
    oidcProvider: { createInFoundation: true },
  },
  secretParameters: [
    '/myapp/production/database-password',
    '/myapp/production/session-secret',
  ],
  monthlyBudgetUsd: 30,
  compose: {
    version: 'v5.6.1',
    sha256: '42cfa75f51ad0ccf290bad37899e0038a8c10a0069e85233ecc1d53e3ff1347d',
  },
});
checkWithCdkNag(app);
