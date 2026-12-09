import { defineConfig } from 'vitest/config';

export default defineConfig({
  test: {
    globals: true,
    environment: 'node',
    include: ['src/**/*.spec.ts'],
    // Synthesizing the stacks on a cold run can exceed the default 5 s.
    testTimeout: 30_000,
  },
});
