import { defineConfig } from 'vitest/config'
import elm from 'vite-plugin-elm'

export default defineConfig({
  plugins: [elm({ debug: false, optimize: true })],
  test: { include: ['tests/ts/**/*.test.ts'] },
})
