// The HTML attributes a component may be given without declaring them: Vue passes them on to
// its root element. Vue's types leave them out, so checkUnknownProps would report each one;
// declared here, they are known on every component, and what it still reports is a name that is
// neither a prop nor one of these. They are declared rather than listed in vue-tsc's
// `htmlAttributes`, which only drops the report: TypeScript stops at the first unknown name on
// an element, so a listed attribute would hide a misspelled prop after it.
//
// They go in AllowedComponentProps, beside `class` and `style`, and ComponentCustomProps stays
// empty: once it holds only optional names, TypeScript refuses a component given nothing but a
// listener, as having no property in common with its props.
//
// Each value is `unknown`, so a component that declares one of these names as a prop keeps the
// prop's own type. `value` and `src` are left out: they carry what a component shows, so one
// that doesn't declare them would show nothing, with no word of it.
import type { AriaAttributes } from 'vue'

declare module 'vue' {
  interface AllowedComponentProps extends AriaAttributes {
    // Any element
    autofocus?: unknown
    dir?: unknown
    draggable?: unknown
    hidden?: unknown
    id?: unknown
    inert?: unknown
    lang?: unknown
    role?: unknown
    tabindex?: unknown
    title?: unknown

    // A button or a field
    autocapitalize?: unknown
    autocomplete?: unknown
    disabled?: unknown
    enterkeyhint?: unknown
    form?: unknown
    inputmode?: unknown
    list?: unknown
    max?: unknown
    maxlength?: unknown
    min?: unknown
    minlength?: unknown
    name?: unknown
    pattern?: unknown
    placeholder?: unknown
    readonly?: unknown
    required?: unknown
    spellcheck?: unknown
    step?: unknown
    type?: unknown

    // A link
    download?: unknown
    href?: unknown
    rel?: unknown
    target?: unknown

    // A picture
    alt?: unknown
    decoding?: unknown
    fetchpriority?: unknown
    loading?: unknown
    sizes?: unknown
    srcset?: unknown
  }
}
