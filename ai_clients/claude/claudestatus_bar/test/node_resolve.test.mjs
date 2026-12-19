import assert from "node:assert/strict";
import fs from "node:fs";
import test from "node:test";

// node_resolve.js is a .js ES module (GJS loads it as such); a data: URL imports it as ESM in node
// without depending on node's .js module-type detection.
const src = fs.readFileSync(new URL("../gnome-extension/node_resolve.js", import.meta.url), "utf8");
const { NODE_NOT_FOUND, resolveNodeBin } = await import(`data:text/javascript,${encodeURIComponent(src)}`);

const HOME = "/home/u";
const NVM = `${HOME}/.nvm`;
const SHIM = `${HOME}/.asdf/shims/node`;
const bin = (v) => `${NVM}/versions/node/${v}/bin/node`;

// Fake tree: files maps path -> text, execs lists executable paths, onPath is what PATH yields.
function io({ onPath = null, files = {}, execs = [] } = {}) {
    return {
        which: (name) => (name === "node" ? onPath : null),
        readText: (p) => files[p] ?? null,
        listDir: (p) => {
            const prefix = `${p}/`;
            const names = execs.filter((e) => e.startsWith(prefix)).map((e) => e.slice(prefix.length).split("/")[0]);
            return [...new Set(names)];
        },
        isExecutable: (p) => execs.includes(p),
    };
}

test("PATH wins over nvm and asdf", () => {
    const r = resolveNodeBin(HOME, NVM, io({ onPath: "/usr/bin/node", execs: [bin("v22.1.0"), SHIM] }));
    assert.equal(r, "/usr/bin/node");
});

test("nvm default alias wins over a higher installed version", () => {
    const fake = io({ files: { [`${NVM}/alias/default`]: "20\n" }, execs: [bin("v20.11.1"), bin("v22.1.0")] });
    assert.equal(resolveNodeBin(HOME, NVM, fake), bin("v20.11.1"));
});

test("nvm default alias follows the alias chain (lts/* -> lts/iron -> version)", () => {
    const fake = io({
        files: {
            [`${NVM}/alias/default`]: "lts/*",
            [`${NVM}/alias/lts/*`]: "lts/iron",
            [`${NVM}/alias/lts/iron`]: "v20.18.0",
        },
        execs: [bin("v20.18.0"), bin("v22.1.0")],
    });
    assert.equal(resolveNodeBin(HOME, NVM, fake), bin("v20.18.0"));
});

test("an exact version alias picks that version", () => {
    const fake = io({ files: { [`${NVM}/alias/default`]: "v22.1.0" }, execs: [bin("v20.11.1"), bin("v22.1.0"), bin("v23.0.0")] });
    assert.equal(resolveNodeBin(HOME, NVM, fake), bin("v22.1.0"));
});

test("no alias: the highest installed nvm version, compared numerically", () => {
    const fake = io({ execs: [bin("v9.11.2"), bin("v20.2.0"), bin("v20.10.0"), SHIM] });
    assert.equal(resolveNodeBin(HOME, NVM, fake), bin("v20.10.0"));
});

test("an alias with no matching install falls back to the highest installed version", () => {
    const fake = io({ files: { [`${NVM}/alias/default`]: "18" }, execs: [bin("v20.2.0"), bin("v22.1.0")] });
    assert.equal(resolveNodeBin(HOME, NVM, fake), bin("v22.1.0"));
});

test("a version dir without an executable node is skipped", () => {
    const fake = io({ execs: [bin("v20.2.0")] });
    const listDir = fake.listDir;
    fake.listDir = (p) => (p === `${NVM}/versions/node` ? ["v23.0.0", ...listDir(p)] : listDir(p));
    assert.equal(resolveNodeBin(HOME, NVM, fake), bin("v20.2.0"));
});

test("no nvm install: the asdf shim", () => {
    assert.equal(resolveNodeBin(HOME, NVM, io({ execs: [SHIM] })), SHIM);
});

test("nothing found: null, and the not-found message names what was checked", () => {
    assert.equal(resolveNodeBin(HOME, NVM, io()), null);
    assert.match(NODE_NOT_FOUND, /node not found/);
});
