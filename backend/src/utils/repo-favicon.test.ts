import { afterEach, beforeEach, describe, expect, it } from "vitest";
import { rm, writeFile } from "node:fs/promises";
import { join } from "node:path";
import { createFixtureRepo, createTempDir } from "./test-helpers.js";
import { git } from "./git.js";
import { findFavicon, invalidateFavicon } from "./repo-favicon.js";

let tempDir: string;
let bare: string;

beforeEach(async () => {
  tempDir = await createTempDir("hive-repo-favicon-test-");
  bare = await createFixtureRepo(tempDir);
});

afterEach(async () => {
  await rm(tempDir, { recursive: true, force: true });
});

async function commitFaviconToBare(): Promise<void> {
  const work = join(tempDir, "favicon-work");
  await git(["clone", bare, work]);
  await git(["config", "user.email", "test@hive.dev"], work);
  await git(["config", "user.name", "Hive Test"], work);
  await writeFile(join(work, "favicon.svg"), "<svg xmlns='http://www.w3.org/2000/svg'></svg>");
  await git(["add", "."], work);
  await git(["commit", "-m", "add favicon"], work);
  await git(["push", "origin", "main"], work);
}

describe("findFavicon", () => {
  it("memoizes the lookup, including a missing favicon, until invalidated", async () => {
    expect(await findFavicon(bare)).toBeNull();

    await commitFaviconToBare();
    expect(await findFavicon(bare)).toBeNull();

    invalidateFavicon(bare);
    const favicon = await findFavicon(bare);
    expect(favicon?.path).toBe("favicon.svg");
    expect(favicon?.version).toMatch(/^[0-9a-f]{40}$/);
  });

  it("does not memoize a failed lookup", async () => {
    const missing = join(tempDir, "missing.git");
    await expect(findFavicon(missing)).rejects.toThrow();

    await git(["clone", "--bare", bare, missing]);
    expect(await findFavicon(missing)).toBeNull();
  });
});
