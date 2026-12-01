import type { Linter } from 'eslint'

declare const config: Linter.Config[]
export default config

export { default as tseslint } from 'typescript-eslint'
