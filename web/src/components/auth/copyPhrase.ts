export async function copyPhrase(words: readonly string[]): Promise<string> {
  try {
    await navigator.clipboard.writeText(words.join(" "));
    return "Copied";
  } catch {
    return "Copy was blocked. Write down the numbered words in order.";
  }
}
