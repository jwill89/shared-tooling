<script setup lang="ts">
import LabeledField from './LabeledField.vue'
</script>

<template>
  <LabeledField
    id="amount"
    title="In whole numbers"
    aria-describedby="hint"
    data-row="1"
    missing="Amount"
  />
</template>
