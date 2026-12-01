// Stands in for Vitest's vi, which this package doesn't install; the rule reads the call.
const vi = {
  waitFor: async (check: () => unknown, _options?: { timeout: number }): Promise<void> => {
    check()
  },
}

const rows = [1, 2]

export async function waits(): Promise<void> {
  await vi.waitFor(() => rows[0]!)
  await vi.waitFor(() => rows[1]!, { timeout: 5_000 })
}
