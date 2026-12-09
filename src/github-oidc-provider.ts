import { Stack, StackProps } from 'aws-cdk-lib';
import * as iam from 'aws-cdk-lib/aws-iam';
import { Construct } from 'constructs';

export const GITHUB_OIDC_ISSUER = 'token.actions.githubusercontent.com';
export const STS_AUDIENCE = 'sts.amazonaws.com';

// Subclassed rather than wrapped, so its resource keeps the logical ID of a bare OidcProviderNative with the same construct ID.
export class GitHubOidcProvider extends iam.OidcProviderNative {
  constructor(scope: Construct, id: string) {
    super(scope, id, {
      url: `https://${GITHUB_OIDC_ISSUER}`,
      clientIds: [STS_AUDIENCE],
    });
  }

  static arnInAccount(account: string): string {
    return `arn:aws:iam::${account}:oidc-provider/${GITHUB_OIDC_ISSUER}`;
  }
}

export class NuwaAccountStack extends Stack {
  readonly githubOidcProvider: GitHubOidcProvider;

  constructor(scope: Construct, id: string, props: StackProps) {
    // Every app in the account trusts this provider; deleting it would stop all their deploys.
    super(scope, id, { ...props, terminationProtection: true });
    this.githubOidcProvider = new GitHubOidcProvider(this, 'GitHubOidc');
  }
}
