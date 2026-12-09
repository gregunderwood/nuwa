import eslint from '@eslint/js';
import tseslint from 'typescript-eslint';

export default tseslint.config(
  { ignores: ['dist', 'node_modules', '**/cdk.out'] },
  eslint.configs.recommended,
  ...tseslint.configs.recommended,
  {
    rules: {
      'id-length': ['error', { min: 2, properties: 'never' }],
      '@typescript-eslint/explicit-function-return-type': 'error',
    },
  },
);
