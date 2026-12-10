import { copyPhrase } from "./copyPhrase";

const words = Array.from({ length: 12 }, (_, i) => `fixture${i}`);
const writes: string[] = [];
let blocked = false;
Object.defineProperty(navigator, "clipboard", { value: {
  async writeText(text: string) {
    if (blocked) throw new Error("Permission denied");
    writes.push(text);
  },
} });

if ((await copyPhrase(words)) !== "Copied" || writes.join() !== words.join(" ")) {
  throw new Error("Copy must preserve all words in order");
}
blocked = true;
if (!(await copyPhrase(words)).includes("Write down")) throw new Error("Missing backup fallback");
