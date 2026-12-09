import {
  CfnOutput,
  Duration,
  Fn,
  RemovalPolicy,
  Size,
  Stack,
  StackProps,
  Validations,
} from 'aws-cdk-lib';
import * as budgets from 'aws-cdk-lib/aws-budgets';
import * as ec2 from 'aws-cdk-lib/aws-ec2';
import * as ecr from 'aws-cdk-lib/aws-ecr';
import * as iam from 'aws-cdk-lib/aws-iam';
import * as route53 from 'aws-cdk-lib/aws-route53';
import * as s3 from 'aws-cdk-lib/aws-s3';
import * as sns from 'aws-cdk-lib/aws-sns';
import * as subscriptions from 'aws-cdk-lib/aws-sns-subscriptions';
import { Construct } from 'constructs';
import {
  NuwaAppConfig,
  NuwaServiceConfig,
  ResolvedNuwaAppConfig,
  resolveConfig,
  toPascalCase,
} from './config';
import {
  GITHUB_OIDC_ISSUER,
  GitHubOidcProvider,
  STS_AUDIENCE,
} from './github-oidc-provider';
import { acknowledgeAlertTopicEncryption } from './alerts-topic';

const WEB_RECORD_TTL = Duration.minutes(5);
const ACTUAL_SPEND_ALERT_PERCENT = 80;
const FORECAST_SPEND_ALERT_PERCENT = 100;

export interface NuwaFoundationStackProps extends StackProps {
  readonly config: NuwaAppConfig;
}

// Construct IDs here are resource identities: renaming one replaces the resource.
export class NuwaFoundationStack extends Stack {
  readonly config: ResolvedNuwaAppConfig;
  readonly zone: route53.PublicHostedZone;
  readonly elasticIp: ec2.CfnEIP;
  readonly elasticIpAllocationId: string;
  readonly repositories: ReadonlyMap<string, ecr.Repository>;
  readonly deployRole: iam.Role;
  readonly dataVolume: ec2.Volume;
  readonly backupBucket: s3.Bucket;
  readonly alerts: sns.Topic;

  constructor(scope: Construct, id: string, props: NuwaFoundationStackProps) {
    // Recreating the zone changes its nameservers at the registrar, and recreating the IP breaks DNS.
    super(scope, id, {
      env: { account: props.config.account, region: props.config.region },
      ...props,
      terminationProtection: true,
    });
    this.config = resolveConfig(props.config);

    this.zone = new route53.PublicHostedZone(this, 'Zone', {
      zoneName: this.config.domain,
    });
    this.elasticIp = this.createElasticIp();
    this.elasticIpAllocationId = this.elasticIp.attrAllocationId;
    this.pointDomainAt(this.elasticIp);
    this.allowOnlyLetsEncryptCertificates();

    this.repositories = this.createImageRepositories();
    this.deployRole = this.createGitHubDeployRole();

    this.dataVolume = this.createDataVolume();
    this.backupBucket = this.createBackupBucket();

    this.alerts = this.createAlertsTopic();
    this.addMonthlyBudget();

    this.addOutputs();
  }

  private createElasticIp(): ec2.CfnEIP {
    const elasticIp = new ec2.CfnEIP(this, 'WebIp', {
      domain: 'vpc',
      tags: [{ key: 'Name', value: `${this.config.appName}-web` }],
    });
    elasticIp.applyRemovalPolicy(RemovalPolicy.RETAIN);
    return elasticIp;
  }

  private pointDomainAt(elasticIp: ec2.CfnEIP): void {
    const target = route53.RecordTarget.fromIpAddresses(elasticIp.attrPublicIp);
    new route53.ARecord(this, 'Apex', {
      zone: this.zone,
      target,
      ttl: WEB_RECORD_TTL,
    });
    if (!this.config.hasWwwRecord) return;
    new route53.ARecord(this, 'Www', {
      zone: this.zone,
      recordName: 'www',
      target,
      ttl: WEB_RECORD_TTL,
    });
  }

  private allowOnlyLetsEncryptCertificates(): void {
    new route53.CaaRecord(this, 'Caa', {
      zone: this.zone,
      values: [
        { flag: 0, tag: route53.CaaTag.ISSUE, value: 'letsencrypt.org' },
        // ';' is the CAA way of saying no CA may issue wildcard certificates.
        { flag: 0, tag: route53.CaaTag.ISSUEWILD, value: ';' },
      ],
    });
  }

  private createImageRepositories(): ReadonlyMap<string, ecr.Repository> {
    return new Map(
      this.config.services.map((service) => [
        service.name,
        this.createImageRepository(service),
      ]),
    );
  }

  private createImageRepository(service: NuwaServiceConfig): ecr.Repository {
    return new ecr.Repository(this, repositoryConstructId(service), {
      repositoryName: `${this.config.appName}/${service.name}`,
      // Tags are git SHAs; rollback by SHA relies on a tag never moving.
      imageTagMutability: ecr.TagMutability.IMMUTABLE,
      imageScanOnPush: true,
      lifecycleRules: [
        {
          description: `Keep the last ${this.config.imagesKept} images`,
          maxImageCount: this.config.imagesKept,
        },
      ],
      removalPolicy: RemovalPolicy.RETAIN,
    });
  }

  private createDataVolume(): ec2.Volume {
    const dataVolume = new ec2.Volume(this, 'DataVolume', {
      volumeName: `${this.config.appName}-data`,
      availabilityZone: this.config.availabilityZone,
      size: Size.gibibytes(this.config.dataVolumeGib),
      volumeType: ec2.EbsDeviceVolumeType.GP3,
      encrypted: true,
      removalPolicy: RemovalPolicy.RETAIN,
    });
    Validations.of(dataVolume).acknowledge({
      id: 'CloudFormation-Validate::W3010',
      reason:
        'The host attaches this volume, and an EBS volume attaches only within its own zone, so the zone is pinned on purpose.',
    });
    return dataVolume;
  }

  private createBackupBucket(): s3.Bucket {
    const retention = Duration.days(this.config.backupRetentionDays);
    const backupBucket = new s3.Bucket(this, 'BackupBucket', {
      bucketName: this.config.backupBucketName,
      encryption: s3.BucketEncryption.S3_MANAGED,
      blockPublicAccess: s3.BlockPublicAccess.BLOCK_ALL,
      enforceSSL: true,
      versioned: true,
      lifecycleRules: [
        { expiration: retention, noncurrentVersionExpiration: retention },
      ],
      removalPolicy: RemovalPolicy.RETAIN,
    });
    Validations.of(backupBucket).acknowledge({
      id: 'AwsSolutions::AwsSolutions-S1',
      reason:
        'Only the host role writes here and only the owner reads; CloudTrail records both, and access logs would need a second bucket.',
    });
    return backupBucket;
  }

  private createGitHubDeployRole(): iam.Role {
    const { subject, environment } = this.config.github;
    const deployRole = new iam.Role(this, 'GitHubDeployRole', {
      roleName: `${this.config.appName}-github-deploy`,
      description: 'Assumed by GitHub Actions to publish and roll out the site',
      maxSessionDuration: Duration.hours(1),
      // Without the subject condition, any GitHub repository could assume this role.
      assumedBy: new iam.WebIdentityPrincipal(this.githubOidcProviderArn(), {
        StringEquals: {
          [`${GITHUB_OIDC_ISSUER}:aud`]: STS_AUDIENCE,
          [`${GITHUB_OIDC_ISSUER}:sub`]: `${subject}:environment:${environment}`,
        },
      }),
    });

    for (const repository of this.repositories.values()) {
      repository.grantPullPush(deployRole);
      // A deploy skips the build when the SHA is already pushed; pushing an immutable tag again fails.
      repository.grant(deployRole, 'ecr:DescribeImages');
    }
    this.allowRunningCommandsOnTheWebHost(deployRole);
    this.acknowledgeDeployRoleWildcards(deployRole);
    return deployRole;
  }

  private githubOidcProviderArn(): string {
    const choice = this.config.github.oidcProvider;
    if ('existingProviderArn' in choice) return choice.existingProviderArn;
    return new GitHubOidcProvider(this, 'GitHubOidc').oidcProviderArn;
  }

  private allowRunningCommandsOnTheWebHost(deployRole: iam.Role): void {
    const { key, value } = this.config.hostTag;
    deployRole.addToPolicy(
      new iam.PolicyStatement({
        sid: 'RunCommandsOnTheWebHostOnly',
        actions: ['ssm:SendCommand'],
        resources: [`arn:aws:ec2:${this.region}:${this.account}:instance/*`],
        conditions: { StringEquals: { [`ssm:resourceTag/${key}`]: value } },
      }),
    );
    deployRole.addToPolicy(
      new iam.PolicyStatement({
        sid: 'OnlyTheShellScriptDocument',
        actions: ['ssm:SendCommand'],
        resources: [`arn:aws:ssm:${this.region}::document/AWS-RunShellScript`],
      }),
    );
    deployRole.addToPolicy(
      new iam.PolicyStatement({
        sid: 'FollowTheDeploy',
        // None of these actions support resource-level permissions.
        actions: [
          'ssm:GetCommandInvocation',
          'ssm:ListCommandInvocations',
          'ec2:DescribeInstances',
        ],
        resources: ['*'],
      }),
    );
  }

  private acknowledgeDeployRoleWildcards(deployRole: iam.Role): void {
    Validations.of(deployRole).acknowledge(
      {
        id: 'AwsSolutions::AwsSolutions-IAM5[Resource::*]',
        reason:
          'ecr:GetAuthorizationToken, ssm:GetCommandInvocation, ssm:ListCommandInvocations and ec2:DescribeInstances do not support resource-level permissions.',
      },
      {
        id: `AwsSolutions::AwsSolutions-IAM5[Resource::arn:aws:ec2:${this.config.region}:${this.config.account}:instance/*]`,
        reason:
          'Narrowed by the ssm:resourceTag condition to instances tagged as the web host, so the host can be replaced without changing this role.',
      },
    );
  }

  private createAlertsTopic(): sns.Topic {
    const alerts = new sns.Topic(this, 'Alerts', {
      topicName: `${this.config.appName}-alerts`,
      displayName: `${this.config.appName} alerts`,
      enforceSSL: true,
    });
    acknowledgeAlertTopicEncryption(alerts);
    for (const email of this.config.alertEmails) {
      alerts.addSubscription(new subscriptions.EmailSubscription(email));
    }
    return alerts;
  }

  private addMonthlyBudget(): void {
    this.alerts.addToResourcePolicy(
      new iam.PolicyStatement({
        sid: 'AllowBudgetsToPublish',
        principals: [new iam.ServicePrincipal('budgets.amazonaws.com')],
        actions: ['sns:Publish'],
        resources: [this.alerts.topicArn],
        conditions: { StringEquals: { 'aws:SourceAccount': this.account } },
      }),
    );
    const subscribers = [
      { subscriptionType: 'SNS', address: this.alerts.topicArn },
    ];
    new budgets.CfnBudget(this, 'MonthlyBudget', {
      budget: {
        budgetName: `${this.config.appName}-monthly`,
        budgetType: 'COST',
        timeUnit: 'MONTHLY',
        budgetLimit: { amount: this.config.monthlyBudgetUsd, unit: 'USD' },
      },
      notificationsWithSubscribers: [
        {
          notification: spendNotification('ACTUAL', ACTUAL_SPEND_ALERT_PERCENT),
          subscribers,
        },
        {
          notification: spendNotification(
            'FORECASTED',
            FORECAST_SPEND_ALERT_PERCENT,
          ),
          subscribers,
        },
      ],
    });
  }

  private addOutputs(): void {
    new CfnOutput(this, 'NameServers', {
      description: `Set these as custom DNS nameservers at ${this.config.domainRegistrar}`,
      value: Fn.join(', ', this.zone.hostedZoneNameServers ?? []),
    });
    new CfnOutput(this, 'PublicIp', { value: this.elasticIp.attrPublicIp });
    for (const service of this.config.services) {
      new CfnOutput(this, repositoryUriOutputId(service), {
        value: this.repositoryFor(service.name).repositoryUri,
      });
    }
    new CfnOutput(this, 'DeployRoleArn', { value: this.deployRole.roleArn });
    new CfnOutput(this, 'AlertsTopicArn', { value: this.alerts.topicArn });
    new CfnOutput(this, 'BackupBucketName', {
      value: this.backupBucket.bucketName,
    });
  }

  repositoryFor(serviceName: string): ecr.Repository {
    const repository = this.repositories.get(serviceName);
    if (!repository) {
      throw new Error(`No image repository for service "${serviceName}".`);
    }
    return repository;
  }
}

function repositoryConstructId(service: NuwaServiceConfig): string {
  return `${toPascalCase(service.name)}Repository`;
}

function repositoryUriOutputId(service: NuwaServiceConfig): string {
  return (
    service.repositoryUriOutputId ??
    `${toPascalCase(service.name)}RepositoryUri`
  );
}

function spendNotification(
  notificationType: 'ACTUAL' | 'FORECASTED',
  thresholdPercent: number,
): budgets.CfnBudget.NotificationProperty {
  return {
    notificationType,
    comparisonOperator: 'GREATER_THAN',
    threshold: thresholdPercent,
    thresholdType: 'PERCENTAGE',
  };
}
