import { useEffect, useState } from 'react'

export function Counter({ step }: { step: number }) {
  const [count, setCount] = useState(0)

  useEffect(() => {
    document.title = String(count + step)
  }, [count])

  console.log(count)

  return (
    <div>
      <img src="/counter.png" />
      <button type="button" onClick={() => setCount(count + step)}>
        Add
      </button>
    </div>
  )
}
