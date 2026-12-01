import js from '@eslint/js'
import globals from 'globals'

import { jsRules, prettierLast } from './eslint-rules.js'

/**
 * Shared ESLint flat config for plain JavaScript: a static site's own scripts, with no
 * Vue, React or TypeScript. ESLint's recommended rules and the curated rules the other
 * configs share, in the browser; config files at the root run in Node.
 *
 *   // eslint.config.js
 *   import shared from '@jwill89/lint-web/js'
 *   export default [{ ignores: ['dist/**', 'vendor/**'] }, ...shared]
 *
 * Every file is read as an ES module. A classic script, whose top-level functions a page
 * calls from its markup, is listed by the project with `sourceType: 'script'`.
 *
 * A site whose jsconfig.json or tsconfig.json sets checkJs may add typescript-eslint's
 * type-checked rules for its scripts, from this package's own install (the `tseslint`
 * export), so the project installs no second copy.
 */
export { default as tseslint } from 'typescript-eslint'

export default [
  {
    ...js.configs.recommended,
    name: 'jwill-js/recommended',
    files: ['**/*.{js,mjs,cjs}'],
    languageOptions: { globals: globals.browser },
  },

  {
    name: 'jwill-js/node-configs',
    files: ['*.config.{js,mjs,cjs}', 'eslint.config.{js,mjs,cjs}'],
    languageOptions: { globals: globals.node },
  },

  {
    name: 'jwill-js/rules',
    files: ['**/*.{js,mjs,cjs}'],
    rules: jsRules,
  },

  ...prettierLast('jwill-js'),
]
