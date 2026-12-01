import type { Linter } from 'eslint'

declare const config: Linter.Config[]
export default config

/** The specs' wait rule, for a project that sets its own no-restricted-syntax. */
export declare const specWaitRules: Linter.RulesRecord
