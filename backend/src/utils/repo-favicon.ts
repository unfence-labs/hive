import { git } from "./git.js";

const FAVICON_NAMES = new Set(["favicon.ico", "favicon.png", "favicon.svg"]);

export interface FaviconMetadata {
  path: string;
  version: string;
}

// GET /api/projects needs the favicon of every project. Spawning `git ls-tree`
// per project on each request blocks the event loop (spawn is synchronous), so
// the lookup is memoized per bare repo, including "no favicon". Any code that
// moves the default branch of a bare repo must call invalidateFavicon().
const cache = new Map<string, Promise<FaviconMetadata | null>>();

async function lookupFavicon(bare: string): Promise<FaviconMetadata | null> {
  const { stdout: tree } = await git(["ls-tree", "-r", "HEAD"], bare);
  for (const line of tree.split("\n")) {
    const match = line.match(/^[0-7]+ \w+ ([0-9a-f]+)\t(.+)$/);
    if (!match) continue;
    const [, version, path] = match;
    const basename = path.split("/").pop() ?? "";
    if (FAVICON_NAMES.has(basename)) return { path, version };
  }
  return null;
}

/** Find the first favicon path in the repo tree (recursive). */
export function findFavicon(bare: string): Promise<FaviconMetadata | null> {
  const cached = cache.get(bare);
  if (cached) return cached;
  const lookup = lookupFavicon(bare);
  cache.set(bare, lookup);
  // Never memoize a failure (e.g. an empty repo without HEAD yet).
  lookup.catch(() => {
    if (cache.get(bare) === lookup) cache.delete(bare);
  });
  return lookup;
}

/** Call after the bare repo's default branch moved. */
export function invalidateFavicon(bare: string): void {
  cache.delete(bare);
}
