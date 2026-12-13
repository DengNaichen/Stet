import { readBaseSystemPrompt } from '../lib/swift_prompt.mjs';

export default function currentPrompt() {
  return readBaseSystemPrompt();
}
