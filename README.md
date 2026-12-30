# nuwa

Named for the creator goddess who shaped new beings from clay and mended the sky: nuwa brings a new
app into the world on its own small AWS host, and repairs it when a release breaks.

> [!NOTE]
> Extracted from wayfinder's infrastructure, and in use: wayfinder and the tempestas hub both deploy
> with it. It is below 1.0, so a new minor version may ask an app for a change; see
> [Versioning and releases](docs/Versioning.md).

## What it gives an app

- **CDK stacks**, configured by one `NuwaAppConfig`: an optional account stack (the GitHub OIDC
  provider), a foundation (DNS zone, Elastic IP, ECR, a retained data volume, backups, the deploy
  role, alerts, a budget), a Graviton host reached by SSM with no SSH, and an uptime check.
- **Host scripts**, configured by the app's `nuwa.env`: a release that backs up, migrates, waits
  for health and rolls back on failure, plus nightly backups to S3 and a restore.
- **A reusable GitHub workflow** that builds arm64 images, pushes them to ECR and deploys over SSM,
  then runs the app's own smoke checks.
- **Starter files** in `templates/`: a hardened compose file, Caddy with Let's Encrypt, the CDK app,
  `nuwa.env`, the calling workflow and a smoke check.

Every app gets its own host, data and backups. Apps may share an AWS account, and then also share
its GitHub OIDC provider, its CDK bootstrap, its account quotas such as Elastic IPs, and its spend:
each app's budget counts the whole account.

## What it does not do

It hosts apps on a cloud host. It does not deploy to devices on a LAN, and it never holds an app's
secrets, account IDs or domains: those live in each app's own config.

## Installing

nuwa is installed from git, pinned to a tag, and never published to a registry:

```bash
npm install --save-dev github:gregunderwood/nuwa#v0.4.0 aws-cdk-lib constructs cdk-nag aws-cdk tsx
```

The repository holds TypeScript only. When npm installs a git dependency it runs the package's
`prepare` script, which here compiles `dist/` with nuwa's own dev dependencies in a scratch
directory before packing. `aws-cdk-lib`, `constructs` and `cdk-nag` are peer dependencies, so the
app's copies are used and its construct tree has one `aws-cdk-lib`. The host scripts ship in the
same package, so the scripts that deploy an app are the version its constructs came from.

The version is the tag. [docs/Versioning.md](docs/Versioning.md) says when it moves, how a release
is cut and how an app moves to a new one.

## From nothing to a live HTTPS domain

You need an AWS account with an IAM user who signs in with `aws login`, a registered domain, a
GitHub repository with a Dockerfile per image, Node 22, and the
[Session Manager plugin](https://docs.aws.amazon.com/systems-manager/latest/userguide/session-manager-working-with-install-plugin.html).

1. **Install nuwa** as above, then copy the starter files into the repository without overwriting
   anything:

   ```bash
   cp -r --update=none node_modules/nuwa/templates/. .
   ```

   That adds `infra/` (the CDK app), `deploy/nuwa.env`, `deploy/smoke-check.sh`, `caddy/Caddyfile`,
   `docker-compose.yml`, `docker-compose.production.yml` and `.github/workflows/deploy.yml`.

2. **Fill in `infra/bin/app.ts`** (see [Configuration](#configuration)). The GitHub subject is the
   immutable form with numeric IDs, so a recreated repository of the same name cannot deploy:

   ```bash
   gh api repos/OWNER/REPO --jq '"repo:\(.owner.login)@\(.owner.id)/\(.name)@\(.id)"'
   ```

   If another app already created the account's GitHub OIDC provider, use
   `oidcProvider: { existingProviderArn: GitHubOidcProvider.arnInAccount('<account>') }`.

3. **Pin the AMI.** In `infra/`, the first `npx cdk synth` looks the AMI up and writes it to
   `cdk.context.json`. Commit that file, so a new Amazon Linux release never replaces the host.
   Read the cdk-nag report it prints.

4. **Deploy the stacks** by hand, after reading the diff. CDK must be bootstrapped in the home
   region and in us-east-1, where the uptime check lives:

   ```bash
   npx cdk bootstrap aws://<account>/<region> aws://<account>/us-east-1
   npx cdk diff
   npx cdk deploy --all
   ```

   The monthly budget counts the whole account's spend, not just this app's. With two apps in one
   account, each budget measures both, so set each app's limit with the other in mind.

5. **Point the domain at the zone:** set the `NameServers` output of `<App>Foundation` as the
   domain's custom nameservers at the registrar.

6. **Create the secrets** as SSM SecureStrings, from the CLI so they never touch the repository:

   ```bash
   for name in database-password session-secret; do
     aws ssm put-parameter --region <region> --type SecureString \
       --name /<app>/production/$name --value "$(openssl rand -hex 32)"
   done
   ```

7. **Subscribe to the alerts**, unless `alertEmails` is set. Each subscription sends a
   confirmation email:

   ```bash
   aws sns subscribe --region <region> --protocol email --notification-endpoint <email> \
     --topic-arn arn:aws:sns:<region>:<account>:<app>-alerts
   aws sns subscribe --region us-east-1 --protocol email --notification-endpoint <email> \
     --topic-arn arn:aws:sns:us-east-1:<account>:<app>-uptime-alerts
   ```

8. **Connect GitHub:** create a `production` environment that accepts only `main`, and set its
   `AWS_DEPLOY_ROLE_ARN` variable to the `DeployRoleArn` output.

9. **Fill in `deploy/nuwa.env`**, the compose files and the smoke check, then merge to `main`. The
   Deploy workflow builds the images and releases them on the host, and Caddy fetches a Let's
   Encrypt certificate on the first request. The site is live at `https://<domain>`.

## Configuration

### `NuwaAppConfig`

| Field                                             | Default                                | What it sets                                                                                                                                     |
| ------------------------------------------------- | -------------------------------------- | ------------------------------------------------------------------------------------------------------------------------------------------------ |
| `appName`                                         | required                               | The prefix of every physical name: `<app>/<service>` repos, `<app>-github-deploy`, `<app>-alerts`, `<app>-web-*` alarms, the `<app>-data` volume |
| `domain`, `account`, `region`, `availabilityZone` | required                               | The zone, and where the host and its data volume live: one zone, since a volume attaches only within its own                                     |
| `instanceType`                                    | required                               | A Graviton type such as `t4g.small`; standard credits slow the host under load rather than billing for it                                        |
| `services`                                        | required                               | An immutable ECR repository per `{ name }`; `repositoryUriOutputId` keeps an older output name                                                   |
| `github.subject`, `github.environment`            | required                               | The only OIDC subject the deploy role trusts: `<subject>:environment:<environment>`                                                              |
| `github.oidcProvider`                             | required                               | `{ createInFoundation: true }` or `{ existingProviderArn }`; see [below](#the-github-oidc-provider)                                              |
| `secretParameters`                                | required                               | The full SSM parameter names the host may read, and nothing else                                                                                 |
| `monthlyBudgetUsd`                                | required                               | A cost budget for the **whole account**, with no per-app filter, that alerts at 80% of actual and 100% of forecast spend                         |
| `compose`                                         | required                               | The Docker Compose plugin release and the SHA-256 of its `docker-compose-linux-aarch64` asset                                                    |
| `uptimeRegion`                                    | `us-east-1`                            | Route 53 publishes health check metrics only there                                                                                               |
| `hostTag`                                         | `<app>:role` = `web`                   | How the deploy role and the host find the instance, so it can be replaced                                                                        |
| `appDirectory`, `dataDirectory`                   | `/opt/<app>`, `/var/lib/<app>`         | Where releases unpack, and where the data volume mounts                                                                                          |
| `dataVolumeGib`, `dataFilesystemLabel`            | `10`, `<app>-data`                     | The retained volume; ext4 labels hold 16 characters, so a long app name must set a shorter label                                                 |
| `backupBucketName`, `backupRetentionDays`         | `<app>-backups-<account>`, `30`        | The private, versioned, SSL-only backup bucket                                                                                                   |
| `alertEmails`                                     | none                                   | Subscribed to both alert topics; leave it empty to subscribe from the CLI and keep addresses out of the repository                               |
| `uptimeCheckPath`                                 | `/`                                    | What the Route 53 HTTPS check fetches                                                                                                            |
| `hasWwwRecord`                                    | `true`                                 | A `www` record beside the apex                                                                                                                   |
| `canContainersReadHostRole`                       | `false`                                | Whether containers can reach the host's AWS role; changing it [replaces the host](#who-can-use-the-hosts-aws-role)                               |
| `vpcCidr`, `imagesKept`, `domainRegistrar`        | `10.40.0.0/24`, `20`, `your registrar` | The VPC, the ECR lifecycle rule, and the wording of the `NameServers` output                                                                     |

`createNuwaStacks(app, config, options)` makes the three stacks, named `<App>Foundation`,
`<App>Host` and `<App>Uptime` (or `options.stackIdPrefix`), and `checkWithCdkNag(app)` adds the
cdk-nag AwsSolutions checks. `NuwaFoundationStack`, `NuwaHostStack`, `NuwaUptimeStack` and
`NuwaAccountStack` are exported on their own for apps that wire them differently.

### Who can use the host's AWS role

The host's role can read the app's secrets, write its backups and publish alerts. Everything that
needs it runs on the host itself: the boot script, image pulls, releases, backups and alerts. So the
metadata service, which hands the role's credentials out, answers one network hop away, and a
container on Docker's network is two. A container with `network_mode: host` is not limited: it shares
the host's network, whatever this option says. Set `canContainersReadHostRole: true` only for an app
with a container that calls AWS as the host.

> [!IMPORTANT]
> Moving an app to a nuwa version with this default **replaces its host**, as any change to the
> launch template does. The data volume and the Elastic IP are kept, but the site is down until the
> new host is up and a deploy has run. With `RELEASE_ON=request`, the new host has no version on it
> and no app to ask for one, so run the Deploy workflow for a version, then write that version to
> `<data directory>/release-request/version` on the host yourself.

To move to that version without replacing the host:

1. **In one change**, move the nuwa pin and set `canContainersReadHostRole: true`. The version before
   does not know the option, so it cannot be set any earlier.
2. **Run `cdk diff`** and check that it shows no change to the host's launch template or instance.
   Without the option, the next `cdk deploy` after the pin moves replaces the host.
3. **Run `cdk deploy`.**

When a replacement suits, remove the option, read `cdk diff` again and deploy.

### `nuwa.env`

The host scripts and the deploy workflow read one `KEY=value` file. A variable already set in the
environment wins over the file, which is how CI points a script at a scratch directory.

| Key                                                                   | Default                                                  | What it does                                                                            |
| --------------------------------------------------------------------- | -------------------------------------------------------- | --------------------------------------------------------------------------------------- |
| `APP_NAME`, `SITE_DOMAIN`, `AWS_REGION`                               | required                                                 | As in the CDK config                                                                    |
| `IMAGES`                                                              | required to deploy                                       | `service=Dockerfile` pairs; compose reads each image as `<SERVICE>_IMAGE`               |
| `BACKUP_BUCKET`, `ALERTS_TOPIC_ARN`                                   | required with a database                                 | Where backups go, and where a failed nightly backup is reported                         |
| `SECRETS`, `SECRET_PARAMETER_PATH`                                    | none, `/<app>/production`                                | `VARIABLE=parameter-name` pairs, read from SSM into the host's root-only `.env`         |
| `MIGRATION_SERVICE`, `MIGRATE_COMMAND`, `REVERT_MIGRATION_COMMAND`    | none                                                     | Run in the new image; set all three or none, since a rollback needs the revert command  |
| `MIGRATIONS_TABLE`, `MIGRATION_NAME_COLUMN`, `MIGRATION_ORDER_COLUMN` | `migrations`, `name`, `id`                               | How a rollback counts and names the migrations a release applied                        |
| `DATABASE_SERVICE`, `DATABASE_USER`, `DATABASE_NAME`                  | `postgres`, `<app>`, `<app>`                             | The Postgres service; an empty `DATABASE_SERVICE` turns off backups and migrations      |
| `APP_DIRECTORY`, `DATA_DIRECTORY`, `HOST_TAG_KEY`, `HOST_TAG_VALUE`   | as in the CDK config                                     | Must match it                                                                           |
| `COMPOSE_FILES`                                                       | `docker-compose.yml:docker-compose.production.yml`       | Written to the host's `.env` as `COMPOSE_FILE`                                          |
| `RELEASE_FILES`                                                       | `docker-compose.yml docker-compose.production.yml caddy` | Shipped to the app directory with every deploy                                          |
| `BACKUP_SCHEDULE`                                                     | `*-*-* 10:30:00 UTC`                                     | The `OnCalendar` of `<app>-backup.timer`                                                |
| `HEALTHY_TIMEOUT_SECONDS`                                             | `180`                                                    | How long a release may take to become healthy                                           |
| `AFTER_RELEASE_COMMAND`                                               | `caddy reload`                                           | Run after a healthy release; a reload keeps the old Caddyfile if the new one is invalid |
| `HOST_CONFIG_DIRECTORY`, `SYSTEMD_DIRECTORY`                          | `/etc/<app>`, `/etc/systemd/system`                      | Where the host keeps `backup.env` and the rendered units                                |
| `HOST_UNITS`                                                          | none                                                     | A folder of the app's own systemd units; see [below](#an-apps-own-host-units)           |
| `HOST_UNITS_DIRECTORY`                                                | `<app directory>/host-units`                             | Where the running release's copy of that folder is kept on the host                     |
| `RELEASE_ON`                                                          | `push`                                                   | `push` releases every build; `request` builds versions the app releases when it asks    |
| `RELEASE_REQUEST_DIRECTORY`, `RELEASE_STATUS_DIRECTORY`               | `<data>/release-request`, `<data>/release-status`        | Where the app writes a request and reads its status; see [below](#releasing-on-request) |
| `RELEASE_REQUESTER_UID`                                               | `1000`                                                   | The user the app's container runs as, and the only one who may write a request          |

### The deploy workflow

```yaml
jobs:
  deploy:
    if: >-
      github.event_name == 'workflow_dispatch' ||
      (github.event.workflow_run.conclusion == 'success' &&
      github.event.workflow_run.event == 'push' &&
      github.event.workflow_run.head_repository.full_name == github.repository)
    uses: gregunderwood/nuwa/.github/workflows/deploy.yml@v0.4.0
    with:
      sha: ${{ inputs.sha || github.event.workflow_run.head_sha || github.sha }}
      environment-url: https://myapp.example.com
      smoke-check-script: deploy/smoke-check.sh
```

A caller that starts on `workflow_run` needs that condition: the branch filter matches by name alone,
so the job itself checks that the run was a push to the app's own repository.

nuwa's workflow checks the same rule again before it signs in to AWS. It goes on only when it was
started by hand, by a tag push, or by a successful push run on the default branch of the app's own
repository, and fails otherwise. Deploys follow the default branch, as the template already does, so
an app that wants to deploy from another branch does it by hand or with a tag.

The caller grants `id-token: write` and sets its own `concurrency`. The inputs are `config-file`
(`deploy/nuwa.env`), `sha`, `version` (see [Releasing on request](#releasing-on-request)), `environment` (`production`), `environment-url`, `aws-role-arn`
(defaulting to the environment's `AWS_DEPLOY_ROLE_ARN` variable), `aws-region`, `images`,
`host-tag` and `app-dir` (each overriding `nuwa.env`), `build-context` (`.`),
`smoke-check-script`, `package-dir` (where the app's `package.json` pins nuwa, `.`) and
`node-version` (`22`).

It installs the app's pinned nuwa with `npm ci --ignore-scripts`, which skips the build because
only the host scripts are needed. It builds each image for `linux/arm64`, tagged with the commit
SHA, and skips any already in ECR, since tags are immutable. Then `deploy-to-host.sh` finds the
host by its tag and sends `RELEASE_FILES`, nuwa's host scripts and the resolved `nuwa.env` over SSM
Run Command. On the host, `activate-release.sh` refuses to start unless the data volume is mounted,
writes `.env` from SSM, installs the backup timer, pulls, and runs `release.sh` and the
after-release command. Last, the smoke check runs with `SITE_DOMAIN`, `HOST_PUBLIC_IP` and
`SMOKE_CHECK_HELPERS`: a file of `fetch_from_host`, `expect_status` and `expect_header`, which pin
the domain to the host's IP.

## Releasing on request

An app with `RELEASE_ON=request` publishes versions, and its owner chooses when one goes live from
the app's own screen, so a merge never changes production and a release that needs something else
upgraded first never goes out by itself.

- **A version tag builds and stages.** Pushing a tag such as `v1.2.3` runs the same workflow, which
  builds the images tagged `v1.2.3` and sends the release files and host scripts to the host as
  `releases/v1.2.3`, without releasing anything. A version is `v` (optional), three numbers, and an
  optional `-suffix`; nothing else builds, so a push to `main` fails rather than going live.
- **The app asks by writing one line.** The web service writes the version to
  `/run/nuwa/release-request/version.next` and renames it to `version`. A systemd path unit,
  `<app>-release-request.path`, runs `handle-release-request.sh`, which takes the request, checks it
  and runs the usual release: backup, migrations, health check, and rollback on failure. Each
  version is released with the `nuwa.env` and release files it was staged with, so staging a newer
  one never changes how another is released. When a release fails, the previous version is
  released again with its own `nuwa.env`, release files, services and `.env`, so a rollback works
  even when the two versions run different services.
- **It reports in a status file** at `/run/nuwa/release-status/status.json`, read-only to the app:

  ```json
  {
    "requested": "v1.2.3",
    "previous": "v1.2.2",
    "state": "released",
    "reason": "v1.2.3 is serving.",
    "updatedAt": "2026-12-22T23:35:43Z"
  }
  ```

  `state` moves to `releasing`, then to `released`, `rolled-back`, `refused` or `failed`, and
  `history.jsonl` beside it keeps the last 50. A request is refused, with the running version left
  alone, unless it is one line naming a version that was staged on this host and whose images are
  all in ECR. A request written while a release runs waits for it.

- **The app decides who may ask.** nuwa checks only the request's form; access control is the app's.

To set an app up this way, copy these starter files before the usual ones, so their `deploy.yml`
wins, then add three lines to `deploy/nuwa.env`:

```bash
cp -r --update=none node_modules/nuwa/templates-release-on-request/. .
cp -r --update=none node_modules/nuwa/templates/. .
```

```bash
RELEASE_ON=request
COMPOSE_FILES=docker-compose.yml:docker-compose.production.yml:docker-compose.release-requests.yml
RELEASE_FILES=docker-compose.yml docker-compose.production.yml docker-compose.release-requests.yml caddy
```

Releasing on request needs nuwa v0.2.0 or later. The starter `deploy.yml` calls nuwa's workflow at
`v0.4.0`, and the app's `package.json` must pin the same version, since the host scripts come from it.

`docker-compose.release-requests.yml` mounts the two folders into the web service, and nothing else
of the host, and runs it as `RELEASE_REQUESTER_UID`. The `production` environment must also accept
the version tags: add a deployment tag rule for `v*` beside `main`.

The first version has no app running to ask for it, so release it from a shell on the host:

```bash
sudo sh -c 'cd /var/lib/<app>/release-request && echo v1.0.0 >version.next && mv version.next version'
```

## Extension points

- **App-specific host setup** goes in `createNuwaStacks(app, config, { additionalUserDataCommands })`
  or `buildHostUserData({ additionalCommands })`. The commands run last on first boot, once Docker
  is up and the data volume is mounted; the tempestas hub installs Tailscale here. Changing them
  replaces the host. They run with tracing off (`set +x`) while the rest of the boot script traces
  every line to the boot log and the EC2 console output. Read any secret they need from SSM at boot,
  never inline, since inline values land in the CloudFormation template.
- **More resources** hang off the stacks' public members: `foundation.zone`,
  `foundation.elasticIp`, `foundation.repositories`, `foundation.deployRole`, `foundation.alerts`,
  `host.instance`, `host.securityGroup`, `host.vpc` and `uptime.uptimeAlerts`. For example, a
  wildcard record for per-name certificates is
  `new route53.ARecord(foundation, 'Wildcard', { zone: foundation.zone, recordName: '*', target: route53.RecordTarget.fromIpAddresses(foundation.elasticIp.attrPublicIp) })`.
- **A secret read at boot** must be listed in `secretParameters`, because the host role may read
  those parameters and no others.
- **Smoke checks** are the app's own script, and **after-release steps** are
  `AFTER_RELEASE_COMMAND`.
- **A timer on the host** is a [host unit](#an-apps-own-host-units).

## An app's own host units

An app that needs a job on the host, such as a timer that announces new messages, keeps it in its
repository and names the folder in `deploy/nuwa.env`:

```bash
HOST_UNITS=deploy/units
```

The folder holds systemd `.service` and `.timer` files, and beside them anything they run, such as a
script. It ships with every deploy, so it does not belong in `RELEASE_FILES`. Once a release is
healthy, nuwa copies the folder to `HOST_UNITS_DIRECTORY`, installs each unit as
`<app>-<file name>`, and enables and starts the timers. The after-release command runs after that. A
timer needs an `[Install]` section to start again after a reboot.

A service runs as root unless it sets `User=`, so give it one if it does not need root.

A unit writes any `nuwa.env` setting as `@KEY@`, and runs its script from the installed copy:

```ini
[Service]
Type=oneshot
Environment=ALERTS_TOPIC_ARN=@ALERTS_TOPIC_ARN@ AWS_REGION=@AWS_REGION@
WorkingDirectory=@APP_DIRECTORY@
ExecStart=@HOST_UNITS_DIRECTORY@/announce.sh
```

- **The units always belong to the release that is serving.** A release that fails leaves the
  previous units and their scripts as they were. If systemd refuses a new unit, or the after-release
  command fails, the previous ones go back and the deploy fails: with `RELEASE_ON=push` the new
  release keeps serving, and on request the previous version is released again.
- **A release without a unit removes it**, and only units installed this way are ever removed. The
  release must carry a nuwa that knows `HOST_UNITS`. Going back to one from before that leaves the
  units in place, so remove them by hand with `systemctl disable --now <app>-<file name>`.
- **A timer the app installed itself can move here** under the same name. nuwa takes it over, and puts
  the app's own back if the new one is refused.
- **nuwa's own names are taken**, with any suffix: `backup`, `backup-failed` and `release-request`.
  A folder that uses one, or has no unit in it, is refused before anything is released.

### Telling when a release is running

A release holds a lock on `<data directory>/release.lock` from before it touches the containers until it
ends, whether a push or a request started it. A job that talks to the app's containers can wait for
its next run while one is going on:

```bash
is_release_running() {
  ! flock --nonblock --shared /var/lib/<app>/release.lock true
}
```

The kernel lets the lock go when the release's processes end, so one that was cut off leaves nothing
behind. The file itself is always there and says nothing. Staging a version also takes the lock, for
a moment, and a push takes it before it replaces any file of the release that is running.

## The GitHub OIDC provider

AWS allows one `token.actions.githubusercontent.com` provider per account. The first app creates
it, either in its foundation (`oidcProvider: { createInFoundation: true }`) or in a
`NuwaAccountStack` of its own. Every other app references it with
`{ existingProviderArn: GitHubOidcProvider.arnInAccount('<account>') }`. `GitHubOidcProvider`
subclasses `OidcProviderNative`, so a provider made with the construct ID `GitHubOidc` keeps the
logical ID of one made directly.

## The compose baseline

`templates/docker-compose.yml` is the hardening every app service keeps: a read-only root with
`/tmp` on tmpfs, `cap_drop: [ALL]`, `no-new-privileges`, a memory limit, a healthcheck that gates
the release, and log rotation of 3 × 10 MB, since Docker never rotates logs on its own. Postgres and
Caddy write their data, so they skip the read-only root; their data lives on the retained volume
through `docker-compose.production.yml`. Caddy mounts its directory rather than the file, because a
single-file bind mount stays on the copy a deploy replaces.

## Operating an app

- **Roll back** by running the app's Deploy workflow with the SHA to return to. Its images are
  still in ECR, so nothing is rebuilt. The schema stays, which is safe when migrations expand
  before they contract. A release that never becomes healthy rolls itself back: the previous images
  first, then the migrations it applied, reverted with the new image, since only it knows their
  `down`. A line starting `ROLLBACK INCOMPLETE` names whatever it could not undo.
- **Get a shell** with `aws ssm start-session --target <InstanceId>`; there is no SSH and no key.
- **Back up and restore** from a shell on the host. `latest` skips pre-deploy backups, since after
  a lost volume the newest is of an empty database:

  ```bash
  set -a && . /etc/<app>/backup.env && set +a && cd /opt/<app>
  host/backup-database.sh
  host/restore-database.sh latest <app>_restore_drill
  ```

- **Replace the host** with `npx cdk deploy <App>Host`. The new host attaches the retained data
  volume itself, retrying until the old one lets go, and a deploy brings the site back.

## Migrating wayfinder

wayfinder adopts nuwa with no resource replaced. `npm run compare-with-wayfinder` synthesizes
wayfinder's own `infra/` at its last commit before nuwa, and nuwa's stacks with wayfinder's config,
both with wayfinder's `cdk.json` and pinned AMI. It then diffs the three templates and each stack's
name, environment and termination protection. They are identical, so after the switch `cdk diff`
shows no change at all. That needs `canContainersReadHostRole: true`, since the default
[replaces the host](#who-can-use-the-hosts-aws-role). CI runs the same comparison on every change to nuwa.

1. **Install** `github:gregunderwood/nuwa#v0.4.0` at the repository root.
2. **Replace `infra/lib/*-stack.ts` and `host-user-data.ts`** with `createNuwaStacks`. Keep the
   stack IDs, the OIDC provider in the foundation, the `RepositoryUri` output name and the
   registrar's name. [`scripts/synth-wayfinder-on-nuwa.ts`](scripts/synth-wayfinder-on-nuwa.ts) is
   this mapping:

   ```ts
   createNuwaStacks(app, {
     ...CONFIG,
     appName: 'wayfinder',
     services: [
       { name: 'web', repositoryUriOutputId: 'RepositoryUri' },
       { name: 'api' },
     ],
     github: { ...CONFIG.github, oidcProvider: { createInFoundation: true } },
     domainRegistrar: 'Namecheap',
     canContainersReadHostRole: true,
   });
   checkWithCdkNag(app);
   ```

3. **Add `deploy/nuwa.env`** with the values the Deploy workflow's `env` holds today. Every other
   key defaults to what wayfinder already uses:

   ```bash
   APP_NAME=wayfinder
   SITE_DOMAIN=<domain>
   AWS_REGION=<region>
   IMAGES=web=Dockerfile.web api=Dockerfile.server
   BACKUP_BUCKET=<backup bucket>
   ALERTS_TOPIC_ARN=<alerts topic ARN>
   SECRETS=DATABASE_PASSWORD=database-password JWT_SECRET=jwt-secret DATA_ENCRYPTION_KEY=data-encryption-key
   MIGRATION_SERVICE=api
   MIGRATE_COMMAND=node main.js migrate:run
   REVERT_MIGRATION_COMMAND=node main.js migrate:revert
   ```

4. **Delete `deploy/host/` and `.github/scripts/deploy-to-host.sh`.** The rendered systemd units
   keep their names (`wayfinder-backup.timer` and the rest), `/etc/wayfinder/backup.env` stays, and
   the scripts still land in `/opt/wayfinder/host/`, so the runbook in `docs/Deployment.md` holds.
5. **Call the shared workflow** from `.github/workflows/deploy.yml`, keeping its triggers and
   concurrency, and move the outside checks into `deploy/smoke-check.sh` with `fetch_from_host` and
   `expect_status`. The image build cache keeps its `web` and `api` scopes.
6. **Point CI's rollback tests** at `node_modules/nuwa/host/release.sh` with
   `NUWA_CONFIG=deploy/nuwa.env`, after `npm ci`. The arguments and log lines are unchanged:
   `release.sh <label> [<previous web image> <previous api image>]`, in the order of `IMAGES`.
7. **Run `npx cdk diff`**, expect no differences, then deploy once through the shared workflow.

## Developing nuwa

```bash
npm ci
npm run typecheck && npm run lint && npm run lint:shell
npm test                        # the constructs, with cdk-nag
npm run synth                   # the example app; needs no AWS access
scripts/check-version.sh        # package.json, the lock file and every pin name one version
npm run test:host               # release, rollback, restore and host units against a toy app on Docker
npm run compare-with-wayfinder  # needs a wayfinder checkout at ../wayfinder
```

`test/release/run-systemd-tests.sh` installs host units on a real systemd. It runs only in CI and
refuses to start anywhere else, because booting systemd in a container can end the login session of
the computer it runs on.

**Construct IDs are resource identities.** Renaming one, or nesting a resource inside a new
construct, replaces it in every app built on nuwa. The wayfinder comparison catches that in CI.

## Licence

[MIT](LICENSE).
