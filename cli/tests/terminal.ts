// dayhand as on a terminal, without a pseudo-terminal (node-pty cannot start
// everywhere, see tty.test.ts): it runs in this process with streams that say
// they are a terminal, and every yes/no question gets the next answer.
import { PassThrough } from "node:stream";
import type { Io } from "../src/core/io.js";
import { main } from "../src/main.js";
import { helm, isolated, type Run } from "./helpers.js";

/** Runs a command and returns what it printed and asked; a question without an answer left gets a plain Enter. */
export async function dayhandOnTerminal(key: string, args: string[], answers: string[], fetchImpl?: typeof fetch): Promise<Run & { asked: string[] }> {
  const run = { stdout: "", stderr: "", asked: [] as string[] };
  const left = [...answers];
  const stdin = Object.assign(new PassThrough(), { isTTY: true });
  const io: Io = {
    stdin,
    stdout: { isTTY: true, write: (chunk) => (run.stdout += chunk) },
    stderr: {
      write: (chunk) => {
        run.stderr += chunk;
        if (!chunk.endsWith("[y/N] ")) return;
        run.asked.push(chunk);
        setImmediate(() => stdin.write(`${left.shift() ?? ""}\n`));
      },
    },
    env: { ...isolated(), DAYHAND_URL: helm().siteUrl, DAYHAND_API_KEY: key, NO_COLOR: "1" },
    fetch: fetchImpl,
  };
  return { code: await main(args, io), ...run };
}
