<script setup lang="ts">
defineProps<{ label?: string; id?: string }>()
</script>

<template>
  <label :for="id">{{ label }}</label>
</template>
