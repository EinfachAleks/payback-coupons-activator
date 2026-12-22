import { test, expect } from "@playwright/test";
import { execFile } from "node:child_process";
import { mkdir, mkdtemp, rm, writeFile } from "node:fs/promises";
import { tmpdir } from "node:os";
import { join, resolve } from "node:path";
import { promisify } from "node:util";
import { runActivation } from "../services/activation.service";
import { readRunState } from "../services/run-state.service";
import { runActivationLoop } from "../../scripts/activation-loop.mjs";

const LAUNCHER = resolve("scripts/run-activation.mjs");

// Stands in for the Playwright CLI: adds 5 coupons to the state file like a real batch, without a browser.
const FAKE_CLI = `
const { readFileSync, writeFileSync } = require("node:fs");
const file = process.env.RUN_STATE_FILE;
let total = 0;
try { total = JSON.parse(readFileSync(file, "utf8")).total; } catch {}
writeFileSync(file, JSON.stringify({ status: "done", total: total + 5 }));
`;

let dir: string;

test.beforeEach(async () => {
  dir = await mkdtemp(join(tmpdir(), "run-activation-test-"));
});

test.afterEach(async () => {
  await rm(dir, { recursive: true, force: true });
});

// The launcher resolves the CLI relative to its cwd and the state file relative to the home directory,
// so pointing both at a temp directory runs the real script without touching PayBack or the real state.
test("the launcher does not carry the total over from the previous run", async () => {
  const cliDir = join(dir, "node_modules", "@playwright", "test");
  await mkdir(cliDir, { recursive: true });
  await writeFile(join(cliDir, "cli.js"), FAKE_CLI);
  const launch = () =>
    promisify(execFile)(process.execPath, [LAUNCHER], {
      cwd: dir,
      env: { ...process.env, HOME: dir, USERPROFILE: dir },
    });

  expect((await launch()).stdout).toContain("Fertig. Gesamt aktiviert: 5\n");
  expect((await launch()).stdout).toContain("Fertig. Gesamt aktiviert: 5\n");
});

test("the total adds up across the batches of one run and starts at 0 in the next", async () => {
  const stateFile = join(dir, "state.json");
  const launch = async (available: number) => {
    const logs: string[] = [];
    let left = available;
    await runActivationLoop({
      resetState: () => rm(stateFile, { force: true }),
      runSpec: async () => {
        await runActivation({
          login: async () => {},
          couponPage: {
            navigate: async () => {},
            activateAllCoupons: async (limit = Infinity) => {
              const activated = Math.min(limit, left);
              left -= activated;
              return activated;
            },
          },
          batchLimit: 100,
          stateFile,
        });
        return 0;
      },
      readState: () => readRunState(stateFile),
      sleep: async () => {},
      log: (message: string) => void logs.push(message),
    });
    return logs.at(-1);
  };

  expect(await launch(250)).toBe("Fertig. Gesamt aktiviert: 250");
  expect(await launch(40)).toBe("Fertig. Gesamt aktiviert: 40");
});
