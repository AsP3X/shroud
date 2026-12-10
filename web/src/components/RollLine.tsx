import { useEffect, useRef, useState } from "react";

/**
 * A line of text that rolls as a whole when it changes: the old line leaves upwards as the new one
 * rises in (`--roll`, index.css). For headings and labels; `RollingText` rolls single characters,
 * which suits figures. The first text shows without motion; under reduced motion lines fade.
 */
export function RollLine({ text }: { text: string }) {
  const [lines, setLines] = useState<{ key: number; text: string; state: "still" | "in" | "out" }[]>([
    { key: 0, text, state: "still" },
  ]);
  const next = useRef(1);
  useEffect(() => {
    setLines((current) => {
      const shown = current[current.length - 1];
      if (shown.text === text) return current;
      const key = next.current++;
      return [{ ...shown, state: "out" }, { key, text, state: "in" }];
    });
  }, [text]);
  return (
    <span className="roll-line">
      <span className="sr-only">{text}</span>
      {lines.map((line) => (
        <span
          key={line.key}
          aria-hidden="true"
          className={line.state === "out" ? "roll-line-out" : line.state === "in" ? "roll-line-in" : undefined}
          onAnimationEnd={line.state === "out" ? () => setLines((l) => l.filter((x) => x.key !== line.key)) : undefined}
        >
          {line.text}
        </span>
      ))}
    </span>
  );
}
