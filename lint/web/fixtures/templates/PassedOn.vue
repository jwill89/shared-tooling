<script setup lang="ts">
import LabeledField from './LabeledField.vue'

function pick() {}
</script>

<template>
  <LabeledField
    id="amount"
    label="Amount"
    title="In whole numbers"
    aria-describedby="hint"
    data-row="1"
    @click="pick"
  />
  <LabeledField @click="pick" />
</template>
