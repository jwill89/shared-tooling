import js from '@eslint/js'
import { defineConfig } from 'eslint/config'
import jsxA11y from 'eslint-plugin-jsx-a11y-x'
import reactHooks from 'eslint-plugin-react-hooks'
import globals from 'globals'
import tseslint from 'typescript-eslint'

import { prettierLast, specOverrides, tsRules } from './eslint-rules.js'
import { specWaitRules } from './eslint-specs.js'

export { specWaitRules }

/**
 * Shared ESLint flat config for React + TypeScript front ends. The same curated rules
 * as the Vue config, on typescript-eslint's strictTypeChecked, React's hooks rules and
 * JSX accessibility.
 *
 *   import shared from '@jwill89/lint-web/react'
 *   export default [{ ignores: ['dist/**'] }, ...shared]
 *
 * The accessibility rules come from eslint-plugin-jsx-a11y-x, the eslint-community
 * fork of eslint-plugin-jsx-a11y: the original supports ESLint up to 9. Its rules are
 * named `jsx-a11y-x/…`.
 */
export default defineConfig(
  {
    name: 'jwill-react/files',
    files: ['**/*.{ts,mts,tsx}'],
    extends: [js.configs.recommended, ...tseslint.configs.strictTypeChecked],
    languageOptions: {
      globals: globals.browser,
      parserOptions: { projectService: true },
    },
  },

  {
    name: 'jwill-react/hooks',
    files: ['**/*.{ts,mts,tsx}'],
    ...reactHooks.configs.flat['recommended-latest'],
  },

  // JSX accessibility: labels, alt text, interactive roles (WCAG 2.2 AA).
  {
    ...jsxA11y.configs.recommended,
    name: 'jwill-react/a11y',
    files: ['**/*.{ts,mts,tsx}'],
  },

  {
    name: 'jwill-react/rules',
    files: ['**/*.{ts,mts,tsx}'],
    rules: {
      ...tsRules,
      // An effect or memo that leaves out a value it reads runs on stale data.
      'react-hooks/exhaustive-deps': 'error',
    },
  },

  specOverrides('jwill-react'),

  ...prettierLast('jwill-react'),
)
