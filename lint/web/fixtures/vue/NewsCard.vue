<script setup lang="ts">
const props = defineProps<{ title: string; body: string }>()

const prefix = "Card: ";

function announce(times: number): void {
  if (times > 1) return
  console.log(prefix + props.title)
}
</script>

<template>
  <section class="card">
    <h2>{{ props.title }}</h2>
    <div v-html="props.body" />
    <button @click="announce(1)">Announce</button>
    <img src="/card.png" />
  </section>
</template>

<style scoped>
.card {
  color: oklch(60% 0.2 250deg);
}
</style>
