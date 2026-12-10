/**
 * What the Vitest preset loads in every test worker, before Vitest itself (Node's
 * --import): Date.now reads Node's monotonic clock, counted on from the wall clock's time when the worker started, so it
 * never steps back where the wall clock may, as a virtual machine's does when it is set to
 * its host's time.
 *
 * Vue Test Utils stamps each event it dispatches with Date.now() + 1, and Vue drops an
 * event stamped no later than when the listener it reaches was attached. On a wall clock
 * that has stepped back since a dialog opened, a test's click on the dialog's button does
 * nothing at all.
 *
 * new Date() still reads the wall clock, and fake timers still replace both. It holds in
 * Vitest's forks and threads pools; the vmForks and vmThreads pools give each test file a
 * Date of its own, which this doesn't reach.
 */
import { performance } from 'node:perf_hooks'

Date.now = () => Math.floor(performance.timeOrigin + performance.now())
