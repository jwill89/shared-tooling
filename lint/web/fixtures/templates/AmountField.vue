<script setup lang="ts">
// Hands back undefined once it is emptied.
const model = defineModel<number>()
</script>

<template>
  <input v-model="model" type="number" />
</template>
