import { defineConfig } from 'vitest/config';

export default defineConfig({
  test: {
    include: ['lib/**/*.test.ts'],
    environment: 'node',
    typecheck: { enabled: true, include: ['lib/**/*.test-d.ts'], tsconfig: './tsconfig.typecheck.json' },
  },
});
