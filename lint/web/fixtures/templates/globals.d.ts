// What an app registers for all its templates, declared so each is checked where it is used.
import type { Directive } from 'vue'
import type AmountField from './AmountField.vue'

declare module 'vue' {
  interface GlobalComponents {
    AppAmount: typeof AmountField
  }
  interface GlobalDirectives {
    vFocus: Directive<HTMLElement>
  }
}
