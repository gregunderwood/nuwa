import { IAspect } from 'aws-cdk-lib';
import * as ec2 from 'aws-cdk-lib/aws-ec2';
import { IConstruct } from 'constructs';

// One hop reaches the host itself; a container behind Docker's bridge is a second hop.
const HOST_ONLY_METADATA_HOP_LIMIT = 1;

// An aspect, because the launch template it changes is itself made by CDK's IMDSv2 aspect during synth.
export class KeepHostRoleFromContainers implements IAspect {
  visit(node: IConstruct): void {
    if (!(node instanceof ec2.CfnLaunchTemplate)) return;
    node.addPropertyOverride(
      'LaunchTemplateData.MetadataOptions.HttpPutResponseHopLimit',
      HOST_ONLY_METADATA_HOP_LIMIT,
    );
  }
}
