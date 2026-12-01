# Fixtures

Files `scripts/test-presets.mjs` lints with the package's own configs, each holding the findings the test expects from it, so a rule that goes missing, is misspelled or drops to a warning fails there. They are not in the package's `files`, so no project installs them.
