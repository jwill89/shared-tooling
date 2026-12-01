import type { Linter } from 'eslint'

declare const config: Linter.Config[]
export default config

/** The Vue style-guide rules the default export already includes. */
export declare const vueConventions: Linter.Config
/** typescript-eslint's stylistic-type-checked rules, spread after the default export. */
export declare const tsStylistic: Linter.Config
/** The specs' wait rule, for a project that sets its own no-restricted-syntax. */
export declare const specWaitRules: Linter.RulesRecord

export { defineConfigWithVueTs, vueTsConfigs } from '@vue/eslint-config-typescript'
