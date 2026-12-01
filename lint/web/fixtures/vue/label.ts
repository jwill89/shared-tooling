import { Size } from './size'

export type cardLabel = Array<string>

export function label(size: Size, count: number): cardLabel {
  let text = `${size}: ${count}`
  if (count == 0) {
    return [text]
  }
  return [text, { size: size }.size]
}
