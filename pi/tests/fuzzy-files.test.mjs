// Run with: node --test pi/tests/fuzzy-files.test.mjs
import assert from "node:assert/strict";
import { mkdirSync, mkdtempSync, rmSync, writeFileSync } from "node:fs";
import { tmpdir } from "node:os";
import { join } from "node:path";
import { test } from "node:test";

const fixture = mkdtempSync(join(tmpdir(), "pif-fuzzy-files-"));
const ignoreList = join(fixture, "ignore");
writeFileSync(ignoreList, "node_modules\n");
process.env.FILE_MENTIONS_IGNORE = ignoreList;
const { suggest } = await import("../.config/pif/extensions/fuzzy-files.ts");

test("@ search offers gitignored files and hides the shared ignore list", async (t) => {
	t.after(() => rmSync(fixture, { recursive: true, force: true }));
	const root = join(fixture, "repo");
	for (const dir of [".git", "logs", "node_modules", "skipped"]) mkdirSync(join(root, dir), { recursive: true });
	writeFileSync(join(root, ".gitignore"), "logs/\n");
	writeFileSync(join(root, ".ignore"), "skipped/\n");
	for (const file of ["logs/run.log", "node_modules/pkg.js", "skipped/note.md", "kept.md"]) {
		writeFileSync(join(root, file), "fixture\n");
	}

	const labels = async (query) =>
		((await suggest(query, false, root, new AbortController().signal)) ?? []).map((item) => item.label);

	const top = await labels("");
	assert.ok(top.includes("logs/"), `gitignored directory missing: ${top}`);
	assert.ok(top.includes("kept.md"), `plain file missing: ${top}`);
	for (const hidden of [".git/", "node_modules/", "skipped/"]) {
		assert.ok(!top.includes(hidden), `${hidden} should be hidden: ${top}`);
	}
	assert.deepEqual(await labels("run.log"), ["logs/run.log"]);
	assert.deepEqual(await labels("pkg.js"), []);
});
