import { readFileSync } from 'node:fs';
import * as path from 'node:path';
import { load } from 'js-yaml';

interface ComposeService {
  readonly user?: string;
  readonly volumes?: readonly string[];
}

interface ComposeFile {
  readonly services: Readonly<Record<string, ComposeService>>;
}

interface CallingWorkflow {
  readonly on: Readonly<Record<string, unknown>>;
  readonly jobs: Readonly<
    Record<
      string,
      {
        readonly if?: string;
        readonly with?: Readonly<Record<string, unknown>>;
      }
    >
  >;
}

const ONLY_AFTER_A_PUSH_TO_THE_APPS_OWN_MAIN = [
  "github.event_name == 'workflow_dispatch' ||",
  "(github.event.workflow_run.conclusion == 'success' &&",
  "github.event.workflow_run.event == 'push' &&",
  'github.event.workflow_run.head_repository.full_name == github.repository)',
].join(' ');

interface ReusableWorkflow {
  readonly on: {
    readonly workflow_call: {
      readonly inputs: Readonly<Record<string, unknown>>;
    };
  };
}

const RELEASE_REQUEST_MOUNT =
  '/var/lib/myapp/release-request:/run/nuwa/release-request';
const RELEASE_STATUS_MOUNT =
  '/var/lib/myapp/release-status:/run/nuwa/release-status:ro';

function readRepositoryFile(relativePath: string): string {
  return readFileSync(path.join(__dirname, '..', relativePath), 'utf8');
}

function readCdkJson(relativePath: string): { context: unknown } {
  return JSON.parse(readRepositoryFile(relativePath));
}

function readYaml<T>(relativePath: string): T {
  return load(readRepositoryFile(relativePath)) as T;
}

function hostPathsMountedBy(compose: ComposeFile): string[] {
  return Object.values(compose.services).flatMap((service) =>
    (service.volumes ?? []).map((volume) => volume.split(':')[0]),
  );
}

describe('the starter templates', () => {
  it('give a new app the same feature flags the example is tested with', () => {
    expect(readCdkJson('templates/infra/cdk.json').context).toEqual(
      readCdkJson('example/cdk.json').context,
    );
  });
});

describe('the release-on-request templates', () => {
  const releaseRequests = readYaml<ComposeFile>(
    'templates-release-on-request/docker-compose.release-requests.yml',
  );

  it('let only the web service see the release folders', () => {
    expect(Object.keys(releaseRequests.services)).toEqual(['web']);
  });

  it('mount the request folder writable, the status read-only, and nothing else of the host', () => {
    expect(releaseRequests.services.web.volumes).toEqual([
      RELEASE_REQUEST_MOUNT,
      RELEASE_STATUS_MOUNT,
    ]);
  });

  it('run the web service as the owner of the request folder', () => {
    expect(releaseRequests.services.web.user).toBe('1000');
  });

  it('leave the release folders and the Docker socket out of every other compose file', () => {
    const otherHostPaths = [
      'templates/docker-compose.yml',
      'templates/docker-compose.production.yml',
    ].flatMap((composeFile) =>
      hostPathsMountedBy(readYaml<ComposeFile>(composeFile)),
    );
    expect(otherHostPaths).not.toContainEqual(
      expect.stringMatching(/release-request|release-status|docker\.sock/),
    );
  });

  it('build only on a version tag or by hand, never on a merge', () => {
    const workflow = readYaml<CallingWorkflow>(
      'templates-release-on-request/.github/workflows/deploy.yml',
    );
    expect(Object.keys(workflow.on).sort()).toEqual([
      'push',
      'workflow_dispatch',
    ]);
    expect(workflow.on.push).toEqual({ tags: ['v*'] });
  });

  it("pass only inputs that nuwa's deploy workflow declares", () => {
    const workflow = readYaml<CallingWorkflow>(
      'templates-release-on-request/.github/workflows/deploy.yml',
    );
    const declaredInputs = Object.keys(
      readYaml<ReusableWorkflow>('.github/workflows/deploy.yml').on
        .workflow_call.inputs,
    );
    const passedInputs = Object.values(workflow.jobs).flatMap((job) =>
      Object.keys(job.with ?? {}),
    );
    expect(declaredInputs).toEqual(expect.arrayContaining(passedInputs));
  });
});

describe('the starter deploy workflow', () => {
  it("deploys only by hand or after a push to the app's own main", () => {
    const workflow = readYaml<CallingWorkflow>(
      'templates/.github/workflows/deploy.yml',
    );
    expect(workflow.on.workflow_run).toEqual({
      workflows: ['CI'],
      types: ['completed'],
      branches: ['main'],
    });
    expect(workflow.jobs.deploy.if).toBe(
      ONLY_AFTER_A_PUSH_TO_THE_APPS_OWN_MAIN,
    );
  });
});
