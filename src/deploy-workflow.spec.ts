import { spawnSync } from 'node:child_process';
import { readFileSync } from 'node:fs';
import * as path from 'node:path';
import { runInNewContext } from 'node:vm';
import { load } from 'js-yaml';

interface WorkflowStep {
  readonly uses?: string;
  readonly run?: string;
  readonly env?: Readonly<Record<string, string>>;
}

interface WorkflowJob {
  readonly needs?: string | readonly string[];
  readonly if?: string;
  readonly permissions?: Readonly<Record<string, string>>;
  readonly steps: readonly WorkflowStep[];
}

interface DeployWorkflow {
  readonly jobs: Readonly<Record<string, WorkflowJob>>;
}

interface WorkflowStart {
  readonly eventName: string;
  readonly refType: 'branch' | 'tag';
  readonly repository: string;
  readonly event: Readonly<Record<string, unknown>>;
}

type JobResult = 'success' | 'failure' | 'cancelled' | 'skipped';

const WAYFINDER = 'gregunderwood/wayfinder';
const TEMPESTAS = 'gregunderwood/tempestas';
const DEFAULT_BRANCH = 'main';
const DEPLOY_JOB_CONDITION =
  "${{ !cancelled() && needs.triggering-run.result == 'success' }}";
const AWS_SIGN_IN_ACTION = 'aws-actions/configure-aws-credentials@';
const EVENT_FIELD_EXPRESSION = /^\$\{\{ github\.event\.([\w.]+) \}\}$/;

const deployWorkflow = load(
  readFileSync(
    path.join(__dirname, '..', '.github/workflows/deploy.yml'),
    'utf8',
  ),
) as DeployWorkflow;

function startedByHand(repository: string): WorkflowStart {
  return {
    eventName: 'workflow_dispatch',
    refType: 'branch',
    repository,
    event: { inputs: {} },
  };
}

function startedByPush(
  repository: string,
  refType: WorkflowStart['refType'],
): WorkflowStart {
  return { eventName: 'push', refType, repository, event: {} };
}

function startedAfterRun(
  repository: string,
  triggeringRun: Readonly<Record<string, unknown>> = {},
): WorkflowStart {
  return {
    eventName: 'workflow_run',
    refType: 'branch',
    repository,
    event: {
      repository: { default_branch: DEFAULT_BRANCH },
      workflow_run: {
        conclusion: 'success',
        event: 'push',
        head_branch: DEFAULT_BRANCH,
        head_repository: { full_name: repository },
        ...triggeringRun,
      },
    },
  };
}

// GitHub gives an expression naming a field the event lacks as an empty string.
function readEventField(start: WorkflowStart, expression: string): string {
  const fieldPath = EVENT_FIELD_EXPRESSION.exec(expression)?.[1];
  if (!fieldPath) {
    throw new Error(`The spec cannot evaluate ${expression}`);
  }
  const fieldValue = fieldPath
    .split('.')
    .reduce<unknown>(
      (parent, fieldName) =>
        (parent as Record<string, unknown> | undefined)?.[fieldName],
      start.event,
    );
  return String(fieldValue ?? '');
}

function mayDeploy(start: WorkflowStart): boolean {
  const [check] = deployWorkflow.jobs['triggering-run'].steps;
  const eventFields = Object.fromEntries(
    Object.entries(check.env ?? {}).map(([variable, expression]) => [
      variable,
      readEventField(start, expression),
    ]),
  );
  const { status } = spawnSync('bash', ['-e', '-c', check.run ?? ''], {
    env: {
      PATH: process.env.PATH,
      GITHUB_EVENT_NAME: start.eventName,
      GITHUB_REF_TYPE: start.refType,
      GITHUB_REPOSITORY: start.repository,
      ...eventFields,
    },
  });
  return status === 0;
}

function runsDeployJob(checkResult: JobResult, isCancelled: boolean): boolean {
  expect(deployWorkflow.jobs.deploy.if).toBe(DEPLOY_JOB_CONDITION);
  const condition = DEPLOY_JOB_CONDITION.slice('${{'.length, -'}}'.length)
    .replace('cancelled()', String(isCancelled))
    .replace('needs.triggering-run.result', JSON.stringify(checkResult));
  return runInNewContext(condition) as boolean;
}

describe('the shared deploy workflow', () => {
  it.each([
    ['wayfinder after CI passes on a push to main', startedAfterRun(WAYFINDER)],
    ['wayfinder by hand, to roll back', startedByHand(WAYFINDER)],
    ['the tempestas hub on a release tag', startedByPush(TEMPESTAS, 'tag')],
    ['the tempestas hub by hand, to stage a version', startedByHand(TEMPESTAS)],
  ])('deploys %s', (_wayIn, start) => {
    expect(mayDeploy(start)).toBe(true);
  });

  it.each([
    [
      'a run that failed',
      startedAfterRun(WAYFINDER, { conclusion: 'failure' }),
    ],
    [
      'a run that was cancelled',
      startedAfterRun(WAYFINDER, { conclusion: 'cancelled' }),
    ],
    [
      'a run that was not a push',
      startedAfterRun(WAYFINDER, { event: 'pull_request' }),
    ],
    [
      'a run of another repository',
      startedAfterRun(WAYFINDER, {
        head_repository: { full_name: 'someone-else/wayfinder' },
      }),
    ],
    [
      'a run whose repository is unknown',
      startedAfterRun(WAYFINDER, { head_repository: null }),
    ],
    [
      'a push run on another branch',
      startedAfterRun(WAYFINDER, { head_branch: 'next' }),
    ],
    [
      'a run whose branch is unknown',
      startedAfterRun(WAYFINDER, { head_branch: null }),
    ],
    ['a push to a branch', startedByPush(WAYFINDER, 'branch')],
    [
      'any other event',
      { ...startedByHand(WAYFINDER), eventName: 'pull_request' },
    ],
  ])('stops after %s', (_start, start) => {
    expect(mayDeploy(start)).toBe(false);
  });

  it('checks the triggering run before any job that signs in to AWS', () => {
    const jobsSigningIn = Object.entries(deployWorkflow.jobs).filter(
      ([, job]) =>
        job.steps.some((step) => step.uses?.startsWith(AWS_SIGN_IN_ACTION)),
    );
    expect(jobsSigningIn.map(([jobName]) => jobName)).toEqual(['deploy']);
    for (const [, job] of jobsSigningIn) {
      expect(job.needs).toBe('triggering-run');
    }
    expect(deployWorkflow.jobs['triggering-run'].permissions).toEqual({});
  });

  // Without a status function of its own, GitHub skips a job when any job before it in the chain was skipped.
  it('deploys whenever the check succeeded, whatever was skipped before it', () => {
    expect(runsDeployJob('success', false)).toBe(true);
  });

  it.each<[JobResult, boolean]>([
    ['failure', false],
    ['skipped', false],
    ['cancelled', true],
    ['success', true],
  ])(
    'does not deploy when the check ended in %s and cancelling the run is %s',
    (checkResult, isCancelled) => {
      expect(runsDeployJob(checkResult, isCancelled)).toBe(false);
    },
  );
});
