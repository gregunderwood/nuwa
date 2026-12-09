# nuwa

Named for the creator goddess who shaped new beings from clay and mended the sky: nuwa brings a new
app into the world on its own small AWS host, and repairs it when a release breaks.

> [!NOTE]
> Being extracted from wayfinder's infrastructure. Nothing here is usable yet; see
> [issue #1](https://github.com/gregunderwood/nuwa/issues/1).

## What it gives an app

- **CDK constructs**, configured by one config: an optional account stack (the GitHub OIDC
  provider), a foundation (DNS zone, Elastic IP, ECR, a retained data volume, backups, the deploy
  role, alerts, a budget), a Graviton host reached by SSM with no SSH, and an uptime check.
- **Host scripts:** a release that backs up, migrates, waits for health and rolls back on failure,
  plus nightly backups to S3 and a restore.
- **A reusable GitHub workflow** that builds arm64 images, pushes them to ECR and deploys over SSM,
  then runs the app's own smoke checks.

Every app gets its own host, data and backups. Apps may share an AWS account, and then also share
its GitHub OIDC provider, its CDK bootstrap, its account quotas such as Elastic IPs, and its spend:
each app's budget counts the whole account.

## What it does not do

It hosts apps on a cloud host. It does not deploy to devices on a LAN, and it never holds an app's
secrets, account IDs or domains: those live in each app's own config.

## Licence

[MIT](LICENSE).
