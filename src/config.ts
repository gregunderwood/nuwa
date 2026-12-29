export interface NuwaAppConfig {
  readonly appName: string;
  readonly domain: string;
  readonly account: string;
  readonly region: string;
  // The data volume and the host must share one zone; an EBS volume cannot attach across zones.
  readonly availabilityZone: string;
  // Route 53 publishes health check metrics only in us-east-1, so that is the default.
  readonly uptimeRegion?: string;
  readonly instanceType: string;
  readonly services: readonly NuwaServiceConfig[];
  readonly github: NuwaGitHubConfig;
  readonly secretParameters: readonly string[];
  // Counts the whole account's spend: AWS Budgets has no per-app filter here, so apps sharing an account share it.
  readonly monthlyBudgetUsd: number;
  // Amazon Linux does not package the Compose plugin, so the release binary is downloaded and verified.
  readonly compose: NuwaComposeRelease;
  readonly hostTag?: NuwaHostTag;
  readonly appDirectory?: string;
  readonly dataDirectory?: string;
  readonly dataVolumeGib?: number;
  readonly dataFilesystemLabel?: string;
  readonly backupBucketName?: string;
  readonly backupRetentionDays?: number;
  readonly alertEmails?: readonly string[];
  readonly domainRegistrar?: string;
  readonly uptimeCheckPath?: string;
  readonly vpcCidr?: string;
  readonly imagesKept?: number;
  readonly hasWwwRecord?: boolean;
  // Changing it replaces the host.
  readonly canContainersReadHostRole?: boolean;
}

export interface NuwaServiceConfig {
  readonly name: string;
  readonly repositoryUriOutputId?: string;
}

export interface NuwaGitHubConfig {
  // The immutable form with numeric IDs, `repo:owner@123/app@456`, so a recreated repository of the same name cannot deploy.
  readonly subject: string;
  readonly environment: string;
  readonly oidcProvider: NuwaGitHubOidcProviderChoice;
}

// AWS allows one GitHub OIDC provider per account: the first app creates it, every other app references it.
export type NuwaGitHubOidcProviderChoice =
  | { readonly createInFoundation: true }
  | { readonly existingProviderArn: string };

export interface NuwaComposeRelease {
  readonly version: string;
  readonly sha256: string;
}

export interface NuwaHostTag {
  readonly key: string;
  readonly value: string;
}

const DEFAULT_UPTIME_REGION = 'us-east-1';
const DEFAULT_HOST_ROLE = 'web';
const DEFAULT_DATA_VOLUME_GIB = 10;
const DEFAULT_BACKUP_RETENTION_DAYS = 30;
const DEFAULT_UPTIME_CHECK_PATH = '/';
const DEFAULT_VPC_CIDR = '10.40.0.0/24';
const DEFAULT_IMAGES_KEPT = 20;
const EXT4_LABEL_MAXIMUM_LENGTH = 16;

export type ResolvedNuwaAppConfig = Required<NuwaAppConfig>;

export function resolveConfig(config: NuwaAppConfig): ResolvedNuwaAppConfig {
  assertValidAppName(config.appName);
  const { appName, account } = config;
  const resolved: ResolvedNuwaAppConfig = {
    ...config,
    uptimeRegion: config.uptimeRegion ?? DEFAULT_UPTIME_REGION,
    hostTag: config.hostTag ?? {
      key: `${appName}:role`,
      value: DEFAULT_HOST_ROLE,
    },
    appDirectory: config.appDirectory ?? `/opt/${appName}`,
    dataDirectory: config.dataDirectory ?? `/var/lib/${appName}`,
    dataVolumeGib: config.dataVolumeGib ?? DEFAULT_DATA_VOLUME_GIB,
    dataFilesystemLabel: config.dataFilesystemLabel ?? `${appName}-data`,
    backupBucketName:
      config.backupBucketName ?? `${appName}-backups-${account}`,
    backupRetentionDays:
      config.backupRetentionDays ?? DEFAULT_BACKUP_RETENTION_DAYS,
    alertEmails: config.alertEmails ?? [],
    domainRegistrar: config.domainRegistrar ?? 'your registrar',
    uptimeCheckPath: config.uptimeCheckPath ?? DEFAULT_UPTIME_CHECK_PATH,
    vpcCidr: config.vpcCidr ?? DEFAULT_VPC_CIDR,
    imagesKept: config.imagesKept ?? DEFAULT_IMAGES_KEPT,
    hasWwwRecord: config.hasWwwRecord ?? true,
    canContainersReadHostRole: config.canContainersReadHostRole ?? false,
  };
  assertValidFilesystemLabel(resolved.dataFilesystemLabel);
  return resolved;
}

export function toPascalCase(name: string): string {
  return name
    .split(/[^a-zA-Z0-9]+/)
    .filter((word) => word.length > 0)
    .map((word) => word[0].toUpperCase() + word.slice(1))
    .join('');
}

function assertValidAppName(appName: string): void {
  const isLowerCaseName = /^[a-z][a-z0-9-]*$/.test(appName);
  if (!isLowerCaseName) {
    throw new Error(
      `appName "${appName}" must be lower case letters, digits and dashes, starting with a letter: it names S3, ECR and IAM resources.`,
    );
  }
}

function assertValidFilesystemLabel(label: string): void {
  if (label.length > EXT4_LABEL_MAXIMUM_LENGTH) {
    throw new Error(
      `dataFilesystemLabel "${label}" is longer than ext4's ${EXT4_LABEL_MAXIMUM_LENGTH} characters, so the host could not mount it by label; set a shorter one.`,
    );
  }
}
