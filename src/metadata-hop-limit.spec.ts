import { App } from 'aws-cdk-lib';
import { Template } from 'aws-cdk-lib/assertions';
import { EXAMPLE_CONFIG } from '../example/example-config';
import { readExampleContext } from '../example/example-context';
import { NuwaAppConfig } from './config';
import { createNuwaStacks } from './nuwa-stacks';

interface LaunchTemplateResource {
  readonly Properties: {
    readonly LaunchTemplateData: {
      readonly MetadataOptions: Record<string, unknown>;
    };
  };
}

function synthesizeHost(config: NuwaAppConfig): Template {
  const app = new App({ context: readExampleContext() });
  return Template.fromStack(createNuwaStacks(app, config).host);
}

function metadataOptionsOf(host: Template): Record<string, unknown> {
  const launchTemplates = Object.values(
    host.findResources('AWS::EC2::LaunchTemplate'),
  ) as LaunchTemplateResource[];
  expect(launchTemplates).toHaveLength(1);
  return launchTemplates[0].Properties.LaunchTemplateData.MetadataOptions;
}

describe("the host's metadata service", () => {
  const defaultHost = synthesizeHost(EXAMPLE_CONFIG);
  const openHost = synthesizeHost({
    ...EXAMPLE_CONFIG,
    canContainersReadHostRole: true,
  });

  it('answers the host alone, one hop away, unless the app asks otherwise', () => {
    expect(metadataOptionsOf(defaultHost)).toEqual({
      HttpTokens: 'required',
      HttpPutResponseHopLimit: 1,
    });
  });

  it("keeps Amazon Linux's two hops, unset as before, for an app whose containers need the role", () => {
    expect(metadataOptionsOf(openHost)).toEqual({ HttpTokens: 'required' });
  });

  it('differs between the two in that one setting and nothing else', () => {
    const hostWithoutTheLimit = structuredClone(defaultHost.toJSON());
    delete metadataOptionsOf(Template.fromJSON(hostWithoutTheLimit))
      .HttpPutResponseHopLimit;
    expect(hostWithoutTheLimit).not.toEqual(defaultHost.toJSON());
    expect(hostWithoutTheLimit).toEqual(openHost.toJSON());
  });
});
