import { App } from 'aws-cdk-lib';
import { checkWithCdkNag, createNuwaStacks } from '../../src';
import { EXAMPLE_CONFIG } from '../example-config';

const app = new App();
createNuwaStacks(app, EXAMPLE_CONFIG);
checkWithCdkNag(app);
