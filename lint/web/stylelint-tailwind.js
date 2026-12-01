/**
 * Tailwind CSS 4's at-rules and conventions, on top of the shared Stylelint config:
 *
 *   export default {
 *     extends: ['@jwill89/lint-web/stylelint', '@jwill89/lint-web/stylelint/tailwind'],
 *   }
 */

// Tailwind's own at-rules, which CSS doesn't know, so neither their names nor their
// preludes (`@apply p-4`) are checked.
const tailwindAtRules = [
  'theme',
  'utility',
  'custom-variant',
  'variant',
  'apply',
  'reference',
  'source',
  'plugin',
  'config',
]

export default {
  rules: {
    'at-rule-no-unknown': [true, { ignoreAtRules: tailwindAtRules }],
    'at-rule-prelude-no-invalid': [true, { ignoreAtRules: tailwindAtRules }],
    // Tailwind's functions (`--alpha()`, `--spacing()`, `theme()`) are replaced at build
    // time, so a value that holds one isn't checked against CSS's own grammar.
    'declaration-property-value-no-unknown': [
      true,
      { ignoreProperties: { '/.*/': ['/(?:^|[\\s,(])(?:--alpha|--spacing|theme)\\(/'] } },
    ],
    // Tailwind imports by name, not by url().
    'import-notation': 'string',
    // `--color-*: initial` is how Tailwind clears a namespace of its defaults.
    'custom-property-pattern': [
      '^[a-z][a-z0-9]*(-[a-z0-9]+)*(-\\*)?$',
      { message: 'Name custom properties in kebab-case' },
    ],
  },
}
