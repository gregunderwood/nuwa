import { Duration, Stack, StackProps } from 'aws-cdk-lib';
import * as cloudwatch from 'aws-cdk-lib/aws-cloudwatch';
import * as actions from 'aws-cdk-lib/aws-cloudwatch-actions';
import * as route53 from 'aws-cdk-lib/aws-route53';
import * as sns from 'aws-cdk-lib/aws-sns';
import * as subscriptions from 'aws-cdk-lib/aws-sns-subscriptions';
import { Construct } from 'constructs';
import { acknowledgeAlertTopicEncryption } from './alerts-topic';
import { NuwaAppConfig, ResolvedNuwaAppConfig, resolveConfig } from './config';

const HTTPS_PORT = 443;
const HEALTHY = 1;

export interface NuwaUptimeStackProps extends StackProps {
  readonly config: NuwaAppConfig;
}

// Construct IDs here are resource identities: renaming one replaces the resource.
export class NuwaUptimeStack extends Stack {
  readonly config: ResolvedNuwaAppConfig;
  readonly siteHealthCheck: route53.HealthCheck;
  readonly uptimeAlerts: sns.Topic;

  constructor(scope: Construct, id: string, props: NuwaUptimeStackProps) {
    const config = resolveConfig(props.config);
    super(scope, id, {
      env: { account: config.account, region: config.uptimeRegion },
      ...props,
    });
    this.config = config;

    this.siteHealthCheck = this.checkTheSiteLikeAVisitor();
    this.uptimeAlerts = this.createUptimeAlertsTopic();
    this.alarmWhenTheSiteIsDown();
  }

  private checkTheSiteLikeAVisitor(): route53.HealthCheck {
    return new route53.HealthCheck(this, 'Site', {
      type: route53.HealthCheckType.HTTPS,
      fqdn: this.config.domain,
      port: HTTPS_PORT,
      resourcePath: this.config.uptimeCheckPath,
      enableSNI: true,
      requestInterval: Duration.seconds(30),
      failureThreshold: 3,
    });
  }

  private createUptimeAlertsTopic(): sns.Topic {
    const uptimeAlerts = new sns.Topic(this, 'Alerts', {
      topicName: `${this.config.appName}-uptime-alerts`,
      displayName: `${this.config.appName} uptime`,
      enforceSSL: true,
    });
    acknowledgeAlertTopicEncryption(uptimeAlerts);
    for (const email of this.config.alertEmails) {
      uptimeAlerts.addSubscription(new subscriptions.EmailSubscription(email));
    }
    return uptimeAlerts;
  }

  private alarmWhenTheSiteIsDown(): void {
    const siteUrl = `https://${this.config.domain}${this.config.uptimeCheckPath}`;
    const siteDownAlarm = new cloudwatch.Alarm(this, 'SiteDown', {
      alarmName: `${this.config.appName}-site-down`,
      alarmDescription: `${siteUrl} is not answering from most checker regions`,
      metric: new cloudwatch.Metric({
        namespace: 'AWS/Route53',
        metricName: 'HealthCheckStatus',
        dimensionsMap: { HealthCheckId: this.siteHealthCheck.healthCheckId },
        statistic: 'Minimum',
        period: Duration.minutes(1),
      }),
      threshold: HEALTHY,
      comparisonOperator: cloudwatch.ComparisonOperator.LESS_THAN_THRESHOLD,
      // Two minutes, so a deploy's few seconds of restart never pages.
      evaluationPeriods: 2,
      treatMissingData: cloudwatch.TreatMissingData.BREACHING,
    });
    const notifyAlerts = new actions.SnsAction(this.uptimeAlerts);
    siteDownAlarm.addAlarmAction(notifyAlerts);
    siteDownAlarm.addOkAction(notifyAlerts);
  }
}
