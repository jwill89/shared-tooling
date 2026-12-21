# lint/web

`@jwill89/lint-web`: the shared ESLint, Prettier, Stylelint and tsconfig for the front ends. It replaces the `jwill89/eslint-config` submodule, with the same rules plus template accessibility (`eslint-plugin-vuejs-accessibility`), which every project used to add on its own.

## What's in it

| Import | What it is |
| --- | --- |
| `@jwill89/lint-web` | ESLint for Vue 3 + TypeScript: Vue's recommended rules, typescript-eslint's `strictTypeChecked`, vuejs-accessibility's recommended rules, the curated rules below, the Vue conventions (`vueConventions`), test-file relaxations and the specs' wait rule, and `eslint-config-prettier` last. |
| `@jwill89/lint-web` named `vueConventions` | The Vue style-guide rules the default export already includes: `<script setup lang="ts">` only, typed refs, macros in order, buttons with a type, no inline styles, no unregistered components. A config that still lists it after the base loads to the same effect. |
| `@jwill89/lint-web` named `tsStylistic` | typescript-eslint's `stylisticTypeChecked` rules, with `prefer-nullish-coalescing` leaving strings and booleans to `\|\|`. |
| `@jwill89/lint-web` named `defineConfigWithVueTs`, `vueTsConfigs` | Re-exported from this package's install, for a project that needs more of them (see "One copy of each plugin"). |
| `@jwill89/lint-web/react` | ESLint for React + TypeScript: the same curated rules on `strictTypeChecked`, React's hooks rules (`exhaustive-deps` at error), and JSX accessibility from `eslint-plugin-jsx-a11y-x` (rules named `jsx-a11y-x/…`). |
| `@jwill89/lint-web/js` | ESLint for plain JavaScript, a static site's own scripts with no Vue, React or TypeScript: ESLint's recommended rules and the curated rules that apply to JavaScript, with browser globals, and Node's for the config files at the root. |
| `@jwill89/lint-web/js` named `tseslint` | typescript-eslint, re-exported from this package's install, for a plain-JavaScript site whose `jsconfig.json` or `tsconfig.json` sets `checkJs` and that adds the type-checked rules. |
| `@jwill89/lint-web/prettier` | `semi: false`, `singleQuote: true`, `printWidth: 100`, `trailingComma: 'all'`, with type declarations for a `prettier.config.ts`. |
| `@jwill89/lint-web/stylelint` | `stylelint-config-standard` and `stylelint-config-recommended-vue`, BEM-style kebab-case classes, kebab-case custom properties, grouped tokens. Named export `paletteRules(message)` adds the palette rule. |
| `@jwill89/lint-web/stylelint/tailwind` | Tailwind 4's at-rules, with their preludes unchecked (`@apply p-4`), its functions in a value (`--alpha()`, `--spacing()`, `theme(--spacing-4)`), and its `--color-*: initial` custom properties, layered on the above. Tailwind 3's dotted `theme(colors.gray.200)` still fails `value-no-invalid`: Tailwind 4 reads the theme as custom properties, `var(--color-gray-200)`. |
| `@jwill89/lint-web/tsconfig.app.json` | `@vue/tsconfig`'s DOM base with unused locals and parameters, switch fallthrough and unchecked indexes (`noUncheckedIndexedAccess`) checked, and vue-tsc's checks of what a template binds and names (see "What vue-tsc checks in a template"). |
| `@jwill89/lint-web/tsconfig.node.json` | The Node-side files (Vite, Vitest and Playwright configs): `@vue/tsconfig`'s base on ES2023 with Node's types, and the same checks as the app's. |
| `@jwill89/lint-web/tsconfig.vitest.json` | What the Vitest specs add to the app's config: Node's and Vite's types, and an empty `exclude` so the specs the app config leaves out are taken in. A project's `tsconfig.vitest.json` extends the app's config and then this. |

Each ESLint export has type declarations, as `/prettier` does, so a type-checked `eslint.config.ts` imports it without TS7016.

The curated rules: `prefer-const`, `no-param-reassign`, `eqeqeq` (smart), `curly` (all), `object-shorthand`, `no-console` (`console.warn` and `console.error` allowed), `consistent-type-imports`, `no-unused-vars` (a leading `_` opts out), `naming-convention` (PascalCase for types and enum members only, so API types stay as each API's JSON has them), `restrict-template-expressions` (numbers and booleans allowed), `no-confusing-void-expression` (arrow shorthand allowed), and `label-has-for` satisfied by nesting or by `for`/`id`. The Vue config adds `vue/no-v-html`. Every rule the configs set is an error, so none passes a build as a warning; the rules a plugin's own set leaves at warn are left as the plugin has them.

No rule reports formatting. Each config ends with `eslint-config-prettier`, which turns off every rule Prettier's output could break, and none runs a Prettier plugin: `prettier --check` is the format check.

In the specs (anything under `__tests__/`, and any `*.spec.ts` or `*.test.ts`), both the Vue and the React config refuse `vi.waitFor` and `vi.waitUntil` called without a timeout, through `no-restricted-syntax` (`eslint-specs.js`): their own 1 s fails on a busy CI runner. Wait with `soon()` from `shared/test/web/wait.js`, or pass a timeout. A project that sets `no-restricted-syntax` for its specs replaces the rule, so it puts the shared entry first in its own, from `specWaitRules`, a named export of both configs: `'no-restricted-syntax': [...specWaitRules['no-restricted-syntax'], { selector: '…', message: '…' }]`.

`curly` comes back on after `eslint-config-prettier`. In the old eslint-config, Prettier's list was last and switched it off, so it never ran; expect new findings when a project moves over (`eslint --fix` adds the braces).

## What vue-tsc checks in a template

`tsconfig.app.json` sets four of vue-tsc's own checks, under `vueCompilerOptions`, which a project's config inherits through its `extends`:

- `strictVModel`: what a component's `v-model` hands back fits what it is bound to. A number field that hands back `undefined` once it is emptied takes a ref typed `number | undefined`, not `number`.
- `checkUnknownComponents` and `checkUnknownDirectives`: every component and directive a template names is imported, or declared where the app registers it for every template. One that is neither has no types, so nothing it is given is checked. The declaration goes in a file that is itself a module:

  ```ts
  // src/types/globals.d.ts
  import type { FontAwesomeIcon } from '@fortawesome/vue-fontawesome'

  declare module 'vue' {
    interface GlobalComponents {
      FontAwesomeIcon: typeof FontAwesomeIcon
    }
  }
  ```

  A directive goes in `GlobalDirectives`, under its name in a script: `v-focus` is `vFocus`.
- `checkUnknownProps`: every name a template gives a component is a prop it declares, or an HTML attribute Vue passes on to its root element, so a misspelled optional prop is reported rather than dropped. An element's own attributes are checked the same way. The attributes any component may be given are declared in `template-attributes.d.ts`, which the config takes in under `files`, and a `data-*` attribute is never checked (`dataAttributes`).

  A wrapper that hands what it is given to the component at its root types those props without declaring them, so they still reach it through `$attrs`:

  ```ts
  import type { DataTableProps } from 'primevue/datatable'

  interface Props extends /* @vue-ignore */ DataTableProps {
    searchLabel?: string
  }

  defineProps<Props>()
  ```

  A prop a package takes but leaves out of its types is added to them, as `GlobalComponents` is above: `declare module 'primevue/button' { interface ButtonProps { to?: RouteLocationRaw } }`.

  A project's config with `files` of its own replaces the shared one, and every passed-on attribute is then reported: it lists its files under `include` instead.

A project with more findings than it can fix at once sets an option to `false` in its own `tsconfig.app.json`, under `vueCompilerOptions`, and the others stay on.

`strictTemplates` stays off: the one check it would add, `checkUnknownEvents`, reports each listener a component passes on to its root element without declaring it, such as `@click` on a button component, which Vue allows. So a misspelled event is still not reported.

`fallthroughAttributes`, which reads a component's passed-on attributes from its root element, stays off too: it writes the element's whole set of attributes into the component's type, which makes a package's declarations several times larger and can fail their build.

## Use it in a project

The project holds shared-tooling as a submodule at `shared/`, so from a front end in `frontend/` or `web/` the package is at `../shared/lint/web`.

1. Tell npm to install local packages as copies, not links, to run no dependency's install script that `package.json` doesn't approve, and to take no release under three days old ([packages.md](../../standards/packages.md#adding-a-dependency)). Add to the front end's tracked `.npmrc`:

   ```ini
   install-links=true
   strict-allow-scripts=true
   min-release-age=3
   ```

   Without the first, npm makes a symlink and installs none of the package's dependencies, and ESLint can't find its plugins. CI's install stops when either of the others is missing.

2. Install it with its peers:

   ```bash
   npm install -D ../shared/lint/web eslint prettier typescript stylelint
   ```

   A static site with no Vue, React or TypeScript, which takes only `/js` and Prettier, installs fewer (npm adds TypeScript beside them, as the package's peer):

   ```bash
   npm install -D ../shared/lint/web eslint prettier
   ```

   Once step 4 has removed the project's own copies of the plugins, run `npm dedupe`. A lockfile from before can keep an older copy nested under another package (an older `eslint-plugin-vue` under `@vue/eslint-config-typescript`, say), and ESLint warns that it is replacing one copy with the other.

3. Point the configs at it:

   ```ts
   // eslint.config.ts
   import shared, { tsStylistic } from '@jwill89/lint-web'

   export default [
     { ignores: ['dist/**', 'coverage/**', 'src/types/api.generated.ts'] },
     ...shared,
     tsStylistic,
     // the project's own rules
   ]
   ```

   `tsStylistic` sits outside the base's Vue wrapper, which skips a template-only component (a `.vue` file with no `<script lang="ts">`) for the type-aware rules. Its own type-aware rules then fail to load on such a file. A project with one turns the set off for it:

   ```ts
   {
     files: ['src/components/common/SvgDefs.vue'],
     rules: Object.fromEntries(Object.keys(tsStylistic.rules).map((rule) => [rule, 'off'])),
   },
   ```

   ```js
   // prettier.config.js
   export { default } from '@jwill89/lint-web/prettier'
   ```

   ```js
   // stylelint.config.js
   import { paletteRules } from '@jwill89/lint-web/stylelint'

   export default {
     extends: ['@jwill89/lint-web/stylelint'],
     rules: paletteRules('Use a tokens.css color: var(--x), or color-mix(in srgb, var(--x) N%, transparent) for a tint'),
     // The token file defines the colors, so all three palette rules are off there.
     overrides: [
       {
         files: ['src/assets/tokens.css'],
         rules: {
           'color-no-hex': null,
           'color-named': null,
           'declaration-property-value-disallowed-list': null,
         },
       },
     ],
   }
   ```

   ```jsonc
   // tsconfig.app.json
   { "extends": "@jwill89/lint-web/tsconfig.app.json", "include": ["src"] }
   ```

   ```jsonc
   // tsconfig.vitest.json, where the app has Vitest specs; web.yml fails without it
   {
     "extends": ["./tsconfig.app.json", "@jwill89/lint-web/tsconfig.vitest.json"],
     "include": ["src/**/*.ts", "src/**/*.vue"]
   }
   ```

   `task shared:update` writes it where it is missing, or adds the base to an `extends` that lacks it (`task shared:web:specs -- --fix` does the same at any time). An app with one `tsconfig.json` extends that file instead, and leaves the specs out of it; the base file's header shows both files.

   A static site with no Vue, React or TypeScript takes the plain-JavaScript config and Prettier's (the `prettier.config.js` above):

   ```js
   // eslint.config.js
   import shared from '@jwill89/lint-web/js'

   export default [{ ignores: ['dist/**', 'vendor/**'] }, ...shared]
   ```

   A site that type-checks its scripts, with `"checkJs": true` in a `jsconfig.json`, may add typescript-eslint's type-checked rules on top, from the `tseslint` this package re-exports, for the files its `jsconfig.json` takes in. Those rules come with typescript-eslint's switch-off of the core rules TypeScript already checks (`no-undef` among them), so the site's lint also runs `tsc --noEmit -p jsconfig.json`, which reports them:

   ```js
   // eslint.config.js
   import shared, { tseslint } from '@jwill89/lint-web/js'

   const typed = ['assets/js/**/*.js']

   export default [
     { ignores: ['dist/**', 'vendor/**'] },
     ...shared,
     ...tseslint.configs.recommendedTypeChecked.map((config) => ({ ...config, files: typed })),
     {
       files: typed,
       languageOptions: { parserOptions: { projectService: true, tsconfigRootDir: import.meta.dirname } },
     },
   ]
   ```

4. Remove what the package now supplies from the project's own `devDependencies`: `eslint-plugin-vue`, `eslint-plugin-vuejs-accessibility`, `@vue/eslint-config-typescript`, `stylelint-config-standard`, `stylelint-config-recommended-vue`, `postcss-html`, `@vue/tsconfig`, and the old `@jwill89/eslint-config`. Remove `@vue/eslint-config-prettier` and `eslint-plugin-prettier` too: no config runs Prettier inside ESLint, since Prettier's own check is the format check.

## One copy of each plugin

ESLint refuses two different copies of a plugin under one name. This package registers every plugin it uses, so a project imports them from here rather than installing its own: `defineConfigWithVueTs` and `vueTsConfigs` are re-exported for that. A project-specific plugin the package doesn't use is fine to install directly.

## Changing a config

`task presets` (`scripts/test-presets.mjs`) loads every config, then lints `fixtures/` with each and fails unless each reports exactly the findings it lists, every one an error. So a rule that goes missing, is misspelled or drops to a warning fails there, and a change to a rule changes that list, or a fixture, in the same change. It also runs vue-tsc on `fixtures/templates` under `tsconfig.app.json`, held to a list of its own, type-checks `fixtures/types/eslint.config.ts`, which imports every export through the type declarations, and fails when a file the package exports or imports is missing from `files`.

## Updating

npm only refreshes its copy of the package when its `version` moves. shared-tooling's release task sets it to the release's number, so every release moves it. A project takes a release with:

```bash
task shared:update -- v1.2.0
```

That moves the submodule and the workflow refs, and re-runs `npm install -D ../shared/lint/web` here (see the root README's "Versions"). When the release raises a peer's range, the same install raises the project's own ESLint, Prettier, Stylelint or TypeScript into it. A fresh clone or CI needs nothing extra: `npm ci` installs the copy the lockfile records.

## Stylelint 18

From v2.0.0 the Stylelint configs are on Stylelint 18 (`stylelint-config-standard` 41, `stylelint-config-recommended` 19), so a project needs Stylelint 18 itself, and Node ^24.15.0 or >=26. `task shared:update` raises the project's own `stylelint` (see "Updating"). What else [Stylelint's migration guide](https://stylelint.io/migration-guide/to-18) means for a project:

- Five rules join the recommended set: `value-no-invalid` (a value that doesn't parse, or math such as `10px + 2`), `selector-no-invalid`, `selector-no-unmatchable`, `selector-no-deprecated` and `at-charset-rule-no-invalid`. `declaration-property-value-no-unknown` now reads a `var()` as the custom property's declared value, so it finds what a token used to hide.
- `declaration-block-single-line-max-declarations` is gone, from Stylelint and from the standard config; a project that sets it removes it.
- A local `extends` or `plugins` path names its file: `./stylelint.local.js`, not `./stylelint.local`. Package names and this package's exports (`@jwill89/lint-web/stylelint`) resolve as before.
- CLI flags take their full names (`--max-warnings`, not `--mw`) in kebab-case (`--ignore-path`), and `--fix=lax` takes its value after `=`. A bare `--fix` is unchanged.
- A Stylelint plugin or config of the project's own that is still on Stylelint 17 can't install beside it. `stylelint-config-recommended-scss` and `stylelint-scss` have no Stylelint 18 release yet, so a `.scss` file is read with `postcss-scss` (a dev dependency of the project) and checked by the shared rules, with the Sass at-rules known:

  ```js
  overrides: [
    {
      files: ['**/*.scss'],
      customSyntax: 'postcss-scss',
      rules: { 'at-rule-no-unknown': [true, { ignoreAtRules: ['use', 'forward', 'include', 'mixin'] }] },
    },
  ],
  ```

## JSX accessibility

The React variant uses `eslint-plugin-jsx-a11y-x`, the eslint-community fork of `eslint-plugin-jsx-a11y`. The original was last released in October 2024 and supports ESLint up to 9. The fork has all of the original's rules but three it had deprecated (`accessible-emoji`, `label-has-for`, `no-onchange`), under the `jsx-a11y-x/` prefix, with settings under a `jsx-a11y-x` key. It is still pre-1.0, so read its release notes when its version moves.

Its recommended set doesn't report a bare `<input>` with no label (the original's didn't either); the Vue plugin's `form-control-has-label` does.

## Not here yet

- **Knip.** A project's Knip config is all its own entry points, so there is nothing to share yet.
