// Each export a project's eslint.config.ts or prettier.config.ts imports, read through
// the package's type declarations.
import type { Linter } from 'eslint'
import type { Config } from 'prettier'

import shared, {
  defineConfigWithVueTs,
  specWaitRules,
  tsStylistic,
  vueConventions,
  vueTsConfigs,
} from '@jwill89/lint-web'
import react, { specWaitRules as reactWaitRules } from '@jwill89/lint-web/react'
import plain, { tseslint } from '@jwill89/lint-web/js'
import prettier from '@jwill89/lint-web/prettier'

export const configs: Linter.Config[] = [
  ...shared,
  vueConventions,
  tsStylistic,
  ...react,
  ...plain,
  { rules: { ...specWaitRules, ...reactWaitRules } },
]

export const vue = defineConfigWithVueTs(vueTsConfigs.recommended)

export const typed = tseslint.configs.recommendedTypeChecked

export const format: Config = prettier
