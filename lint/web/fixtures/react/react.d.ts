// The parts of React the component uses, typed here since this package doesn't install it.
declare module 'react' {
  export function useState<T>(initial: T): [T, (next: T) => void]
  export function useEffect(effect: () => void, deps?: readonly unknown[]): void
}

declare namespace JSX {
  type Element = object
  type IntrinsicElements = Record<string, Record<string, unknown>>
}
