// Metres, Y up. A channel here is one independent output of a payload.
export function layout(count, size) {
  const listener = [0, 1.2, 0];
  const outputs = Array.from({length: count}, (_, i) => {
    if (count === 1) return [0, 1.2, -size];
    if (count === 2) return [(i - 0.5) * size, 1.2, -Math.sqrt(3) * size / 2];
    const angle = (2 * i - 1) * Math.PI / count;
    return [size * Math.sin(angle), 1.2, -size * Math.cos(angle)];
  });
  return [...outputs, listener];
}
