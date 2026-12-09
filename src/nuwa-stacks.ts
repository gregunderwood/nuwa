import { App, Validations } from 'aws-cdk-lib';
import { AwsSolutionsChecks } from 'cdk-nag';
import { NuwaAppConfig, resolveConfig, toPascalCase } from './config';
import { NuwaFoundationStack } from './foundation-stack';
import { NuwaHostStack } from './host-stack';
import { NuwaUptimeStack } from './uptime-stack';

export interface NuwaStacksOptions {
  // Defaults to the app name in PascalCase, giving stacks such as `WayfinderFoundation`.
  readonly stackIdPrefix?: string;
  readonly additionalUserDataCommands?: readonly string[];
}

export interface NuwaStacks {
  readonly foundation: NuwaFoundationStack;
  readonly host: NuwaHostStack;
  readonly uptime: NuwaUptimeStack;
}

export function createNuwaStacks(
  app: App,
  config: NuwaAppConfig,
  options: NuwaStacksOptions = {},
): NuwaStacks {
  const stackIdPrefix =
    options.stackIdPrefix ?? toPascalCase(resolveConfig(config).appName);

  const foundation = new NuwaFoundationStack(
    app,
    `${stackIdPrefix}Foundation`,
    {
      config,
    },
  );
  const host = new NuwaHostStack(app, `${stackIdPrefix}Host`, {
    config,
    repositories: [...foundation.repositories.values()],
    elasticIpAllocationId: foundation.elasticIpAllocationId,
    alerts: foundation.alerts,
    dataVolume: foundation.dataVolume,
    additionalUserDataCommands: options.additionalUserDataCommands,
  });
  const uptime = new NuwaUptimeStack(app, `${stackIdPrefix}Uptime`, { config });
  return { foundation, host, uptime };
}

export function checkWithCdkNag(app: App): void {
  Validations.of(app).addPlugins(
    new AwsSolutionsChecks(app, { verbose: true }),
  );
}
