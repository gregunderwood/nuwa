import { App, Stack } from 'aws-cdk-lib';
import { Match, Template } from 'aws-cdk-lib/assertions';
import { EXAMPLE_CONFIG } from '../example/example-config';
import { readExampleContext } from '../example/example-context';
import { NuwaAppConfig } from './config';
import { GitHubOidcProvider, NuwaAccountStack } from './github-oidc-provider';
import {
  NuwaStacksOptions,
  checkWithCdkNag,
  createNuwaStacks,
} from './nuwa-stacks';

interface SynthesizedTemplates {
  foundation: Template;
  host: Template;
  uptime: Template;
}

function createApp(): App {
  return new App({ context: readExampleContext() });
}

function synthesizeTemplates(
  config: NuwaAppConfig = EXAMPLE_CONFIG,
  options: NuwaStacksOptions = {},
): SynthesizedTemplates {
  const stacks = createNuwaStacks(createApp(), config, options);
  return {
    foundation: Template.fromStack(stacks.foundation),
    host: Template.fromStack(stacks.host),
    uptime: Template.fromStack(stacks.uptime),
  };
}

function userDataOf(host: Template): string {
  const [instance] = Object.values(host.findResources('AWS::EC2::Instance'));
  return JSON.stringify(instance.Properties.UserData);
}

const { foundation, host, uptime } = synthesizeTemplates();

describe('createNuwaStacks', () => {
  it('names the stacks after the app, in its home and uptime regions', () => {
    const app = createApp();
    const stacks = createNuwaStacks(app, EXAMPLE_CONFIG);
    expect(
      [stacks.foundation, stacks.host, stacks.uptime].map(
        (stack: Stack) => `${stack.stackName}@${stack.region}`,
      ),
    ).toEqual([
      'ExampleFoundation@ca-central-1',
      'ExampleHost@ca-central-1',
      'ExampleUptime@us-east-1',
    ]);
    expect(stacks.foundation.terminationProtection).toBe(true);
  });

  it('passes the cdk-nag AwsSolutions checks', () => {
    const app = createApp();
    createNuwaStacks(app, EXAMPLE_CONFIG);
    checkWithCdkNag(app);
    expect(() => app.synth()).not.toThrow();
  });
});

describe('NuwaFoundationStack', () => {
  it('lets only the configured environment of the repo assume the deploy role', () => {
    foundation.hasResourceProperties('AWS::IAM::Role', {
      RoleName: 'example-github-deploy',
      AssumeRolePolicyDocument: {
        Statement: [
          Match.objectLike({
            Action: 'sts:AssumeRoleWithWebIdentity',
            Condition: {
              StringEquals: {
                'token.actions.githubusercontent.com:aud': 'sts.amazonaws.com',
                'token.actions.githubusercontent.com:sub':
                  'repo:example-owner@1000/example@2000:environment:production',
              },
            },
          }),
        ],
      },
    });
  });

  it('creates the account’s GitHub OIDC provider when asked to', () => {
    foundation.resourceCountIs('AWS::IAM::OIDCProvider', 1);
  });

  it('trusts an existing GitHub OIDC provider instead of creating a second one', () => {
    const existingProviderArn = GitHubOidcProvider.arnInAccount('111111111111');
    const { foundation: sharingFoundation } = synthesizeTemplates({
      ...EXAMPLE_CONFIG,
      github: {
        ...EXAMPLE_CONFIG.github,
        oidcProvider: { existingProviderArn },
      },
    });
    sharingFoundation.resourceCountIs('AWS::IAM::OIDCProvider', 0);
    sharingFoundation.hasResourceProperties('AWS::IAM::Role', {
      AssumeRolePolicyDocument: {
        Statement: [
          Match.objectLike({ Principal: { Federated: existingProviderArn } }),
        ],
      },
    });
  });

  it('limits SendCommand on instances to the tagged web host', () => {
    foundation.hasResourceProperties('AWS::IAM::Policy', {
      PolicyDocument: {
        Statement: Match.arrayWith([
          Match.objectLike({
            Sid: 'RunCommandsOnTheWebHostOnly',
            Action: 'ssm:SendCommand',
            Condition: {
              StringEquals: { 'ssm:resourceTag/example:role': 'web' },
            },
          }),
        ]),
      },
    });
  });

  it('lets the deploy role check whether an image was already built', () => {
    const policies = JSON.stringify(
      foundation.findResources('AWS::IAM::Policy'),
    );
    expect(policies).toContain('ecr:DescribeImages');
  });

  it('keeps the IP and an immutable repository per service if the stack is ever deleted', () => {
    foundation.hasResource('AWS::EC2::EIP', { DeletionPolicy: 'Retain' });
    const repositories = foundation.findResources('AWS::ECR::Repository', {
      DeletionPolicy: 'Retain',
      Properties: Match.objectLike({ ImageTagMutability: 'IMMUTABLE' }),
    });
    expect(
      Object.values(repositories).map(
        (repository) => repository.Properties.RepositoryName,
      ),
    ).toEqual(['example/web', 'example/api']);
  });

  it('outputs each repository URI, under an ID the app may keep from before', () => {
    const { foundation: renamedOutputs } = synthesizeTemplates({
      ...EXAMPLE_CONFIG,
      services: [{ name: 'web', repositoryUriOutputId: 'RepositoryUri' }],
    });
    expect(Object.keys(foundation.findOutputs('*'))).toEqual(
      expect.arrayContaining(['WebRepositoryUri', 'ApiRepositoryUri']),
    );
    expect(Object.keys(renamedOutputs.findOutputs('*'))).toContain(
      'RepositoryUri',
    );
  });

  it('keeps an encrypted data volume in the host zone if the stack is ever deleted', () => {
    foundation.hasResource('AWS::EC2::Volume', {
      DeletionPolicy: 'Retain',
      Properties: Match.objectLike({
        AvailabilityZone: 'ca-central-1a',
        Encrypted: true,
      }),
    });
  });

  it('keeps backups private, encrypted, versioned and for 30 days', () => {
    foundation.hasResource('AWS::S3::Bucket', {
      DeletionPolicy: 'Retain',
      Properties: Match.objectLike({
        BucketName: 'example-backups-111111111111',
        VersioningConfiguration: { Status: 'Enabled' },
        PublicAccessBlockConfiguration: {
          BlockPublicAcls: true,
          BlockPublicPolicy: true,
          IgnorePublicAcls: true,
          RestrictPublicBuckets: true,
        },
        LifecycleConfiguration: {
          Rules: [
            Match.objectLike({
              ExpirationInDays: 30,
              NoncurrentVersionExpiration: { NoncurrentDays: 30 },
            }),
          ],
        },
      }),
    });
    foundation.hasResourceProperties('AWS::S3::BucketPolicy', {
      PolicyDocument: Match.objectLike({
        Statement: Match.arrayWith([
          Match.objectLike({
            Effect: 'Deny',
            Condition: { Bool: { 'aws:SecureTransport': 'false' } },
          }),
        ]),
      }),
    });
  });

  it('sends budget alerts to the alerts topic', () => {
    foundation.hasResourceProperties('AWS::Budgets::Budget', {
      Budget: Match.objectLike({ BudgetLimit: { Amount: 30, Unit: 'USD' } }),
      NotificationsWithSubscribers: Match.arrayWith([
        Match.objectLike({
          Notification: Match.objectLike({ NotificationType: 'FORECASTED' }),
          Subscribers: [Match.objectLike({ SubscriptionType: 'SNS' })],
        }),
      ]),
    });
  });

  it('restricts certificate issuance to Let’s Encrypt', () => {
    foundation.hasResourceProperties('AWS::Route53::RecordSet', {
      Type: 'CAA',
      ResourceRecords: ['0 issue "letsencrypt.org"', '0 issuewild ";"'],
    });
  });

  it('subscribes alert emails only when the app lists them', () => {
    foundation.resourceCountIs('AWS::SNS::Subscription', 0);
    const subscribed = synthesizeTemplates({
      ...EXAMPLE_CONFIG,
      alertEmails: ['ops@example.com'],
    });
    for (const template of [subscribed.foundation, subscribed.uptime]) {
      template.hasResourceProperties('AWS::SNS::Subscription', {
        Protocol: 'email',
        Endpoint: 'ops@example.com',
      });
    }
  });

  it('leaves out the www record when the app has none', () => {
    const { foundation: apexOnly } = synthesizeTemplates({
      ...EXAMPLE_CONFIG,
      hasWwwRecord: false,
    });
    apexOnly.resourcePropertiesCountIs(
      'AWS::Route53::RecordSet',
      { Type: 'A' },
      1,
    );
  });
});

describe('NuwaAccountStack', () => {
  it('holds the one GitHub OIDC provider the account allows', () => {
    const accountStack = new NuwaAccountStack(createApp(), 'Account', {
      env: { account: '111111111111', region: 'ca-central-1' },
    });
    Template.fromStack(accountStack).hasResourceProperties(
      'AWS::IAM::OIDCProvider',
      {
        Url: 'https://token.actions.githubusercontent.com',
        ClientIdList: ['sts.amazonaws.com'],
      },
    );
    expect(accountStack.terminationProtection).toBe(true);
  });
});

describe('NuwaHostStack', () => {
  it('opens only the web ports, and no SSH', () => {
    const securityGroups = host.findResources('AWS::EC2::SecurityGroup');
    const ingressRules = Object.values(securityGroups).flatMap(
      (securityGroup) => securityGroup.Properties.SecurityGroupIngress ?? [],
    );
    const ports = ingressRules.map(
      (rule: { IpProtocol: string; FromPort: number }) =>
        `${rule.IpProtocol}/${rule.FromPort}`,
    );
    expect(ports.sort()).toEqual(['tcp/443', 'tcp/80', 'udp/443']);
  });

  it('runs a tagged, IMDSv2-only Graviton instance on an encrypted disk', () => {
    host.hasResourceProperties('AWS::EC2::Instance', {
      InstanceType: 't4g.small',
      BlockDeviceMappings: [
        Match.objectLike({ Ebs: Match.objectLike({ Encrypted: true }) }),
      ],
      Tags: Match.arrayWith([{ Key: 'example:role', Value: 'web' }]),
    });
    host.hasResourceProperties('AWS::EC2::LaunchTemplate', {
      LaunchTemplateData: { MetadataOptions: { HttpTokens: 'required' } },
    });
  });

  it('lets the host read only its own secrets, and never delete a backup', () => {
    const policies = JSON.stringify(host.findResources('AWS::IAM::Policy'));
    for (const parameterName of EXAMPLE_CONFIG.secretParameters) {
      expect(policies).toContain(`parameter${parameterName}`);
    }
    expect(policies).not.toMatch(/parameter\/example\/production\/\*/);
    expect(policies).not.toMatch(/ssm:GetParameters?ByPath|ssm:\*/);
    expect(policies).not.toMatch(/s3:Delete|s3:\*/);
  });

  it('lets the host pull from every service repository', () => {
    const policies = JSON.stringify(host.findResources('AWS::IAM::Policy'));
    expect(policies).toContain('WebRepository');
    expect(policies).toContain('ApiRepository');
  });

  it('formats the data volume only when it has no filesystem, and mounts it by label', () => {
    const userData = userDataOf(host);
    expect(userData).toContain(
      'blkid \\"$device\\" || mkfs.ext4 -L example-data',
    );
    expect(userData).toContain('LABEL=example-data /var/lib/example ext4');
  });

  it('verifies the Compose download before installing it', () => {
    const userData = userDataOf(host);
    expect(userData).toContain(`${EXAMPLE_CONFIG.compose.sha256}  `);
    expect(userData).toContain('sha256sum -c -');
  });

  it('runs app-specific setup last, once the data volume is mounted', () => {
    const { host: extendedHost } = synthesizeTemplates(EXAMPLE_CONFIG, {
      additionalUserDataCommands: ['install-the-app-agent'],
    });
    const userData = userDataOf(extendedHost);
    expect(userData.indexOf('install-the-app-agent')).toBeGreaterThan(
      userData.indexOf('mount /var/lib/example'),
    );
  });

  it('turns tracing off around app-specific setup, so a secret it reads stays out of the boot log', () => {
    const { host: extendedHost } = synthesizeTemplates(EXAMPLE_CONFIG, {
      additionalUserDataCommands: ['read-a-secret'],
    });
    const userData = userDataOf(extendedHost);
    expect(userData).toMatch(/set \+x\\nread-a-secret\\nset -x/);
    expect(userDataOf(host)).not.toContain('set +x');
  });

  it('recovers on a system check failure and reboots on an instance check failure', () => {
    const alarmActionsFor = (metricName: string): string => {
      const [alarm] = Object.values(
        host.findResources('AWS::CloudWatch::Alarm', {
          Properties: { MetricName: metricName },
        }),
      );
      return JSON.stringify(alarm.Properties.AlarmActions);
    };
    expect(alarmActionsFor('StatusCheckFailed_System')).toContain(
      ':ec2:recover',
    );
    expect(alarmActionsFor('StatusCheckFailed_Instance')).toContain(
      ':ec2:reboot',
    );
  });

  it('uses standard CPU credits so load cannot run up the bill', () => {
    host.hasResourceProperties('AWS::EC2::Instance', {
      CreditSpecification: { CPUCredits: 'standard' },
    });
  });
});

describe('NuwaUptimeStack', () => {
  it('checks the public HTTPS site and alarms when it is down', () => {
    uptime.hasResourceProperties('AWS::Route53::HealthCheck', {
      HealthCheckConfig: Match.objectLike({
        Type: 'HTTPS',
        FullyQualifiedDomainName: 'example.com',
        ResourcePath: '/',
        EnableSNI: true,
      }),
    });
    uptime.hasResourceProperties('AWS::CloudWatch::Alarm', {
      AlarmName: 'example-site-down',
      Namespace: 'AWS/Route53',
      MetricName: 'HealthCheckStatus',
      TreatMissingData: 'breaching',
    });
  });
});
