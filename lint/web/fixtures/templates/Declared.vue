<script setup lang="ts">
import { ref } from 'vue'
import AmountField from './AmountField.vue'

const amount = ref<number>()
</script>

<template>
  <AmountField v-model="amount" />
  <AppAmount v-model="amount" v-focus />
</template>
