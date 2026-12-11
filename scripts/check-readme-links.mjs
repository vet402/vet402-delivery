/**
 * Fetch each concrete URL in README.md. A non-200 is a warning.
 * The process exits 0 so a remote outage does not fail the job.
 * URLs with < or > are templates, not addresses to fetch.
 */
import { readFileSync } from "node:fs";

const text = readFileSync(new URL("../README.md", import.meta.url), "utf8");
const found = [];
const seen = new Set();
for (const match of text.matchAll(/https?:\/\/[^\s)\]>"'`]+/g)) {
  const url = match[0].replace(/[.,;:]+$/, "");
  if (url.includes("<") || url.includes(">") || seen.has(url)) continue;
  seen.add(url);
  found.push(url);
}

let bad = 0;
for (const url of found) {
  let status = "ERR";
  try {
    const res = await fetch(url, {
      redirect: "follow",
      signal: AbortSignal.timeout(20_000),
      headers: { "user-agent": "vet402-linkcheck/1.0" },
    });
    status = String(res.status);
  } catch {
    status = "ERR";
  }
  console.log(`${status} ${url}`);
  if (status !== "200") {
    bad += 1;
    console.log(`::warning title=README link::${status} ${url}`);
  }
}
console.log(`checked ${found.length} non-200 ${bad}`);
