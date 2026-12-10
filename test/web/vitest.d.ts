export interface CoverageFloor {
  statements?: number
  branches?: number
  functions?: number
  lines?: number
}

export interface VitestDefaultsOptions {
  /** 'jsdom' (the default) for tests that need a DOM, 'node' for those that don't. */
  environment?: 'jsdom' | 'node'
  include?: string[]
  setupFiles?: string[]
  /** The coverage floor; `vitest run --coverage` fails below it. */
  floor?: CoverageFloor
  /** More files to leave out of the coverage count (generated code, startup wiring). */
  coverageExclude?: string[]
}

/** How long a test waits for what the app does in its own time, in milliseconds. */
export declare const waitTimeout: number

export declare function vitestDefaults(options?: VitestDefaultsOptions): {
  environment: 'jsdom' | 'node'
  include: string[]
  setupFiles: string[]
  /** Loads clock.js, which gives Date.now a clock that never steps back, in every test worker. */
  execArgv: string[]
  /** TZ is UTC in every test worker. */
  env: { TZ: 'UTC' }
  testTimeout: number
  /** Set from CI_CPUS, when it is: one worker for each CPU but one. */
  maxWorkers?: number
  expect: { poll: { timeout: number } }
  restoreMocks: true
  unstubGlobals: true
  coverage: {
    provider: 'v8'
    include: string[]
    exclude: string[]
    reporter: string[]
    thresholds?: CoverageFloor
  }
}
