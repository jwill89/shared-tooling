import configPrettier from 'eslint-config-prettier'

import { specWaitRules } from './eslint-specs.js'

/**
 * The rules and blocks eslint.js, eslint-react.js and eslint-js.js share, so the three
 * configs hold one list of them.
 */

/** A leading `_` marks a name that is unused on purpose. */
const unusedOptions = {
  argsIgnorePattern: '^_',
  varsIgnorePattern: '^_',
  caughtErrorsIgnorePattern: '^_',
}

/** The curated rules every config sets, in plain JavaScript as in TypeScript. */
const coreRules = {
  'prefer-const': 'error',
  'no-param-reassign': ['error', { props: false }],
  eqeqeq: ['error', 'smart'],
  curly: ['error', 'all'],
  'object-shorthand': 'error',
  'no-console': ['error', { allow: ['warn', 'error'] }],
}

/** The curated rules for plain JavaScript. */
export const jsRules = {
  ...coreRules,
  'no-unused-vars': ['error', unusedOptions],
}

/** The curated rules for TypeScript, in the Vue and the React config. */
export const tsRules = {
  ...coreRules,
  '@typescript-eslint/consistent-type-imports': 'error',
  '@typescript-eslint/no-unused-vars': ['error', unusedOptions],
  // Types, interfaces and enums are PascalCase. Not applied to variables or object
  // properties: the generated API types mirror each API's JSON, and an API whose
  // fields are snake_case would fail them.
  '@typescript-eslint/naming-convention': [
    'error',
    { selector: 'typeLike', format: ['PascalCase'] },
    { selector: 'enumMember', format: ['PascalCase'] },
  ],
  // Template literals with numbers and booleans are fine (`${count} items`).
  '@typescript-eslint/restrict-template-expressions': [
    'error',
    { allowNumber: true, allowBoolean: true },
  ],
  // An arrow-shorthand handler that returns void is idiomatic in Vue and React
  // (`@click="() => doThing()"`, `onClick={() => setOpen(false)}`).
  '@typescript-eslint/no-confusing-void-expression': ['error', { ignoreArrowShorthand: true }],
  // no-unnecessary-condition stays on (strictTypeChecked's default). Type a genuinely
  // optional fetch result as `T | undefined`, so the rule sees a defensive `?.` or `??`
  // as necessary rather than flagging it.
}

/**
 * What the specs relax, and the wait rule they add.
 *
 * @param {string} prefix The config's name prefix, such as `jwill`.
 */
export function specOverrides(prefix) {
  return {
    name: `${prefix}/test-overrides`,
    files: ['**/*.{test,spec}.{ts,tsx}', '**/__tests__/**'],
    rules: {
      // Test mocks and assertions legitimately use these patterns.
      '@typescript-eslint/no-non-null-assertion': 'off',
      '@typescript-eslint/require-await': 'off',
      '@typescript-eslint/no-floating-promises': 'off',
      '@typescript-eslint/unbound-method': 'off',
      ...specWaitRules,
    },
  }
}

/**
 * The last blocks of each config: eslint-config-prettier, which turns off every rule
 * that would fight Prettier, so no rule here reports formatting; then `curly` again,
 * which it turns off though `all` is safe beside Prettier (only its multi-line options
 * conflict).
 *
 * @param {string} prefix The config's name prefix, such as `jwill`.
 */
export function prettierLast(prefix) {
  return [
    { ...configPrettier, name: `${prefix}/prettier` },
    { name: `${prefix}/after-prettier`, rules: { curly: coreRules.curly } },
  ]
}
