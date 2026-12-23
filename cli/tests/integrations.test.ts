// dayhand key, dayhand webhook and dayhand import against the local backend (REST /api/v1):
// each --json output follows its schema, changes that break something ask for
// --yes, --dry-run holds changes (import asks the server instead), revoking a key
// says what else it turned off or changed, and an export imported into an empty
// account gives the same plan.
import { mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { describe, expect, test } from "vitest";
import { parseExpiry } from "../src/registry/integrations.js";
import { admin, createKey, dayhand, dayhandJson, jsonError, newUser, schemaValidator } from "./helpers.js";
import { dayhandOnTerminal } from "./terminal.js";

const validate = schemaValidator();
const DAY = 24 * 60 * 60 * 1000;

describe("dayhand key", () => {
  test("--expires reads spans, dates and never", () => {
    const now = Date.UTC(2026, 9, 23);
    expect(parseExpiry("90d", now)).toBe(now + 90 * DAY);
    expect(parseExpiry("2w", now)).toBe(now + 14 * DAY);
    expect(parseExpiry("1y", now)).toBe(now + 365 * DAY);
    expect(parseExpiry("2027-01-31", now)).toBe(Date.UTC(2027, 0, 31));
    expect(parseExpiry("never", now)).toBeNull();
    for (const bad of ["0d", "soon", "2020-01-01", "5m"]) expect(() => parseExpiry(bad, now)).toThrow(/--expires/);
  });

  test("create a read key, list it, use it, revoke it", async () => {
    const { key } = await newUser();
    const created = await dayhandJson(key, ["key", "create", "n8n", "--expires", "30d"]);
    expect(validate("api-key-created.schema.json", created)).toEqual([]);
    expect(created).toMatchObject({ name: "n8n", kind: "agent", scope: "read", key: expect.stringMatching(/^dayhand_/) });
    expect(created.expiresAt).toBeGreaterThan(Date.now() + 29 * DAY);

    const listed = await dayhandJson(key, ["key", "list"]);
    expect(validate("api-key-list.schema.json", listed)).toEqual([]);
    expect(listed.keys.map((k: { name: string }) => k.name)).toEqual(["macbook", "n8n"]);
    const human = (await dayhand(key, ["key"])).stdout;
    expect(human).toContain(`${created.id}  n8n  agent/read  active  expires `);
    expect(human).not.toContain(created.key);

    // The read key reads, but cannot change or manage keys.
    expect((await dayhand(created.key, ["today"])).code).toBe(0);
    const write = await dayhand(created.key, ["add", "nope", "--json"]);
    expect(write.code).toBe(3);
    const manage = await dayhand(created.key, ["key", "list", "--json"]);
    expect(manage.code).toBe(3);
    expect(jsonError(manage).message).toMatch(/scope full/);

    expect(await dayhandJson(key, ["key", "create", "x", "--scope", "write", "--dry-run"])).toEqual({
      dryRun: true,
      calls: [{ endpoint: "/api/v1/keys", body: { name: "x", scope: "write", expiresAt: expect.any(Number) } }],
    });
    const refused = await dayhand(key, ["key", "revoke", created.id, "--json"]);
    expect(refused.code).toBe(2);
    expect(jsonError(refused).message).toMatch(/without --yes/);
    const dry = await dayhandJson(key, ["key", "revoke", created.id, "--dry-run"]);
    expect(dry).toEqual({ dryRun: true, calls: [{ endpoint: `/api/v1/keys/${created.id}`, body: null, method: "DELETE" }] });
    expect(validate("dry-run.schema.json", dry)).toEqual([]);
    const revoked = await dayhandJson(key, ["key", "revoke", created.id, "--yes"]);
    expect(validate("api-key-revoke.schema.json", revoked)).toEqual([]);
    expect((await dayhand(created.key, ["today", "--json"])).code).toBe(3);

    const badExpiry = await dayhand(key, ["key", "create", "y", "--expires", "soon", "--json"]);
    expect(badExpiry.code).toBe(2);
  });
});

describe("dayhand key revoke", () => {
  test("lists the webhooks it turned off, older ones with the command that removes them, and the calendar change", async () => {
    const { key, userId } = await newUser();
    // Added without a key, like the webhooks from before their key was recorded.
    const older = (await admin("action", "webhooks:create", { userId, actor: "app", url: "https://hooks.example.invalid/older" })).webhook;
    const lost = async (name: string) => {
      const created = await createKey(userId, name);
      const { webhook } = await dayhandJson(created.key, ["webhook", "add", `https://hooks.example.invalid/${name}`, "-e", "task.created"]);
      return { ...created, webhook };
    };
    const old = (await dayhandJson(key, ["calendar", "on"])).feed.url as string;

    const laptop = await lost("laptop");
    const run = await dayhand(key, ["key", "revoke", laptop.id, "--yes"]);
    expect(run).toMatchObject({ code: 0, stderr: "" });
    const lines = run.stdout.split("\n");
    expect(lines[0]).toBe(`Revoked ${laptop.id}; it and the keys it created stop working now`);
    expect(run.stdout).toContain("Turned off 1 webhook it added (dayhand webhook enable <webhookId> turns one back on):");
    expect(run.stdout).toMatch(new RegExp(`^  ${laptop.webhook.id}  https://hooks.example.invalid/laptop  OFF: API key .*\\(laptop\\) was revoked$`, "m"));
    expect(run.stdout).toContain("1 older webhook has no recorded key");
    expect(lines).toContain(`  ${older.id}  https://hooks.example.invalid/older  on`);
    expect(lines).toContain(`      dayhand webhook rm ${older.id}`);
    expect(run.stdout).toContain("The calendar address changed");
    expect(run.stdout).toContain("dayhand calendar");
    expect((await fetch(old)).status).toBe(404);

    const desktop = await lost("desktop");
    const revoked = await dayhandJson(key, ["key", "revoke", desktop.id, "--yes"]);
    expect(validate("api-key-revoke.schema.json", revoked)).toEqual([]);
    expect(revoked).toMatchObject({
      id: desktop.id,
      webhooksTurnedOff: [{ id: desktop.webhook.id, enabled: false }],
      webhooksWithoutKey: [{ id: older.id, enabled: true }],
      calendarAddressChanged: true,
    });
    expect((await dayhandJson(key, ["webhook", "list"])).webhooks).toHaveLength(3);
  });

  test("on a terminal it asks whether to change the calendar address too: no keeps it, yes changes it", async () => {
    const { key, userId } = await newUser();
    const { feed } = await dayhandJson(key, ["calendar", "on"]);
    const revoke = async (answers: string[]) => {
      const { id, key: lost } = await createKey(userId, "laptop");
      return { lost, ...(await dayhandOnTerminal(key, ["key", "revoke", id], answers)) };
    };

    const cancelled = await revoke(["n"]);
    expect(cancelled).toMatchObject({ code: 2, asked: [expect.stringContaining("Revoke this key?")] });
    expect((await dayhand(cancelled.lost, ["today"])).code).toBe(0);

    const kept = await revoke(["y", "n"]);
    expect(kept.code, kept.stderr).toBe(0);
    expect(kept.asked).toEqual([expect.stringContaining("Revoke this key?"), expect.stringContaining("Change your calendar address too?")]);
    expect(kept.stdout).toContain("The calendar address stays the same");
    expect((await dayhand(kept.lost, ["today"])).code).toBe(3);
    expect((await dayhandJson(key, ["calendar"])).feed).toEqual(feed);

    const changed = await revoke(["y", "y"]);
    expect(changed.code, changed.stderr).toBe(0);
    expect(changed.stdout).toContain("The calendar address changed");
    expect((await fetch(feed.url)).status).toBe(404);
  });

  test("it does not ask about the address when the feed is off or the key could not read it", async () => {
    const { key, userId } = await newUser();
    const full = await createKey(userId, "laptop");
    const reader = await dayhandJson(key, ["key", "create", "n8n"]);
    const off = await dayhandOnTerminal(key, ["key", "revoke", full.id], ["y"]);
    expect(off).toMatchObject({ code: 0, asked: [expect.stringContaining("Revoke this key?")] });
    const { feed } = await dayhandJson(key, ["calendar", "on"]);
    const read = await dayhandOnTerminal(key, ["key", "revoke", reader.id], ["y"]);
    expect(read).toMatchObject({ code: 0, asked: [expect.stringContaining("Revoke this key?")] });
    for (const run of [off, read]) expect(run.stdout).not.toContain("calendar address");
    expect((await dayhandJson(key, ["calendar"])).feed).toEqual(feed);
  });

  test("a server from before 0.15.0: the request it knows, no second question, and a warning about what it leaves", async () => {
    const calls: string[] = [];
    const old = (async (url: string, init: RequestInit) => {
      calls.push(`${init.method} ${new URL(url).pathname}${new URL(url).search}`);
      const { method, id } = init.body ? JSON.parse(String(init.body)) : {};
      return Response.json(method === "initialize" ? { jsonrpc: "2.0", id, result: { serverInfo: { name: "dayhand", version: "0.14.1" } } } : { id: "k1", revokedAt: 1 });
    }) as typeof fetch;
    const run = await dayhandOnTerminal("sample", ["key", "revoke", "k1"], ["y"], old);
    expect(run).toMatchObject({ code: 0, asked: [expect.stringContaining("Revoke this key?")] });
    expect(calls.filter((call) => !call.endsWith("/mcp"))).toEqual(["DELETE /api/v1/keys/k1"]);
    expect(run.stderr).toMatch(/warning: .*0\.15\.0.*dayhand webhook list.*dayhand calendar rotate/);
  });
});

describe("dayhand webhook", () => {
  test("add (secret once), list, test, deliveries, enable, rm; each --json follows its schema", async () => {
    const { key } = await newUser();
    // .invalid never resolves, so the test message fails without leaving this machine.
    const added = await dayhandJson(key, ["webhook", "add", "https://hooks.example.invalid/helm", "-e", "task.completed", "-d", "n8n"]);
    expect(validate("webhook-created.schema.json", added)).toEqual([]);
    expect(added.secret).toMatch(/^whsec_/);
    expect(added.webhook).toMatchObject({ events: ["task.completed"], description: "n8n", enabled: true });
    const id = added.webhook.id as string;

    const listed = await dayhandJson(key, ["webhook", "list"]);
    expect(validate("webhook-list.schema.json", listed)).toEqual([]);
    expect(JSON.stringify(listed)).not.toContain(added.secret);
    expect((await dayhand(key, ["webhook"])).stdout).toContain(`${id}  https://hooks.example.invalid/helm  on\n    events: task.completed\n    n8n`);

    const queued = await dayhandJson(key, ["webhook", "test", id]);
    expect(validate("webhook-test.schema.json", queued)).toEqual([]);
    const deliveries = await dayhandJson(key, ["webhook", "deliveries", id, "-n", "5"]);
    expect(validate("webhook-delivery-list.schema.json", deliveries)).toEqual([]);
    expect(deliveries.deliveries[0]).toMatchObject({ type: "webhook.test", eventId: queued.eventId });

    expect(validate("webhook-one.schema.json", await dayhandJson(key, ["webhook", "enable", id]))).toEqual([]);
    const http = await dayhand(key, ["webhook", "add", "http://hooks.example.com/x", "--json"]);
    expect(http.code).toBe(2);
    expect(jsonError(http).message).toBe("url must be https://");

    expect((await dayhand(key, ["webhook", "rm", id, "--json"])).code).toBe(2);
    const removed = await dayhandJson(key, ["webhook", "rm", id, "--yes"]);
    expect(validate("webhook-delete.schema.json", removed)).toEqual([]);
    expect(await dayhandJson(key, ["webhook", "list"])).toEqual({ webhooks: [] });
    expect((await dayhand(key, ["webhook", "test", id, "--json"])).code).toBe(4);
  });
});

describe("dayhand import", () => {
  test("an export imported into an empty account gives the same plan; --dry-run stores nothing; again imports nothing", async () => {
    const source = await newUser();
    await dayhand(source.key, ["add", "Dentist", "--due", "2026-11-03", "--time", "15:30"]);
    await dayhand(source.key, ["add", "Read a book", "--note", "the long one"]);
    await dayhand(source.key, ["add", "Bins", "--due", "2026-11-02", "--every", "week"]);
    await dayhand(source.key, ["done", "2", "--yes"]);
    const dir = mkdtempSync(join(process.env.DAYHAND_TEST_TMPDIR ?? tmpdir(), "dayhand-import-"));
    try {
      const file = join(dir, "helm.json");
      await dayhand(source.key, ["export", "--format", "json", "-o", file]);

      const target = await newUser();
      const preview = await dayhandJson(target.key, ["import", file, "--dry-run"]);
      expect(validate("import-result.schema.json", preview)).toEqual([]);
      expect(preview).toMatchObject({ format: "dayhand-json", dryRun: true, total: 3, created: 3 });
      expect((await dayhandJson(target.key, ["list", "--done", "--archived"])).result).toHaveLength(0);

      const human = (await dayhand(target.key, ["import", file])).stdout;
      expect(human).toMatch(/^Imported 3 of 3 task\(s\) \(dayhand-json\)\./);
      const strip = (list: any[]) =>
        list.map(({ id, createdAt, updatedAt, clientId, completedAt, overdue, ...rest }) => rest).sort((a, b) => a.ref - b.ref);
      const listAll = async (k: string) => (await dayhandJson(k, ["list", "--done", "--archived"])).result;
      expect(strip(await listAll(target.key))).toEqual(strip(await listAll(source.key)));

      const again = await dayhandJson(target.key, ["import", file]);
      expect(again).toMatchObject({ created: 0, failed: [] });
      expect(again.skipped).toHaveLength(3);

      const csv = join(dir, "todoist.csv");
      writeFileSync(csv, "TYPE,CONTENT,DESCRIPTION,PRIORITY,INDENT,AUTHOR,RESPONSIBLE,DATE,DATE_LANG,TIMEZONE\ntask,Call mum @family,,1,1,A,,tomorrow,en,Europe/London\n");
      const fromTodoist = await dayhandJson(target.key, ["import", csv]);
      expect(fromTodoist).toMatchObject({ format: "todoist-csv", created: 1 });
      expect((await dayhand(target.key, ["import", join(dir, "missing.csv"), "--json"])).code).toBe(2);
    } finally {
      rmSync(dir, { recursive: true, force: true });
    }
  });
});
