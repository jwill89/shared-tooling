<script setup lang="ts">
import { ref } from 'vue'
import AmountField from './AmountField.vue'

const amount = ref(1)
</script>

<template>
  <AmountField v-model="amount" />
</template>
