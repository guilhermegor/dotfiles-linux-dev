// The two popover buttons. Both call the installed, patched claudestatus code (no scraper here).
//
//   node refresh.mjs usage    -> fetchAllUsage (API, no browser); snapshot saved to usage.json
//   node refresh.mjs billing  -> fetchAllBilling (re-scrapes only what the #733 cache lacks)
//   node refresh.mjs add <name>          -> validate, log in in a plain Chrome (#1349), then run
//                                          `claudestatus add`, which saves the session (#751)
//
// The CLI prints a chalk table, so the usage snapshot is taken by importing the same api.js the
// CLI uses. dist/ is found from the `claudestatus` binary on PATH.

import fs from "fs";
import path from "path";
import { execFileSync, spawnSync } from "child_process";
import { pathToFileURL } from "url";
import { usagePath } from "./model.mjs";
import { addCommand, validateName } from "./labels.mjs";
import { loadCache, recordWeeklyReset, saveCache } from "../lib/claudestatus_billing.mjs";

const kind = process.argv[2];
if (!["usage", "billing", "add"].includes(kind)) {
    console.error("usage: refresh.mjs usage|billing|add <name>");
    process.exit(2);
}

// The GNOME session PATH has no nvm (#1332): npm installs claudestatus beside this node, and its
// `env node` shebang needs that directory too. Appended, so a claudestatus on PATH still wins.
process.env.PATH = [process.env.PATH, path.dirname(process.execPath)].filter(Boolean).join(path.delimiter);

// asdf shims are shell scripts, so realpath alone returns the shim; `asdf which` finds the real
// binary (same approach as lib/patch_claudestatus.sh).
function claudestatusBin() {
    try {
        return execFileSync("asdf", ["which", "claudestatus"], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
    } catch {
        try {
            return execFileSync("which", ["claudestatus"], { encoding: "utf8", stdio: ["ignore", "pipe", "ignore"] }).trim();
        } catch {
            // one line: the extension shows only the last stderr line
            console.error(`claudestatus not found on PATH or beside ${process.execPath}`);
            process.exit(1);
        }
    }
}
const bin = fs.realpathSync(claudestatusBin());
const dist = path.join(path.dirname(bin), "..", "dist");
const load = (name) => import(pathToFileURL(path.join(dist, name)).href);
const { listAccounts, getAccountsDir } = await load("accounts.js");
const api = await load("api.js");
const names = listAccounts().map((a) => a.name);

// claude.ai shows a captcha to the Playwright-driven Chrome of `claudestatus add`, and it takes no
// clicks there (#1349). So log in first in a plain Chrome on the same profile: once it is logged
// in, `claudestatus add` only confirms the session and saves it. No browser found: old flow.
function plainBrowserLogin(name) {
    const candidates = process.env.CLAUDESTATUS_BROWSER
        ? [process.env.CLAUDESTATUS_BROWSER]
        : ["google-chrome", "google-chrome-stable", "chromium", "chromium-browser"];
    const browser = candidates.find((c) => spawnSync("which", [c], { stdio: "ignore" }).status === 0);
    if (!browser) {
        if (process.env.CLAUDESTATUS_BROWSER) console.log(`CLAUDESTATUS_BROWSER not found: ${process.env.CLAUDESTATUS_BROWSER}`);
        return;
    }
    // the same folder claudestatus's api.js getProfileDir() uses
    const accounts = getAccountsDir ? getAccountsDir() : path.join(dist, "..", "accounts");
    const profile = path.join(accounts, `profile-${String(name).trim()}`);
    fs.mkdirSync(profile, { recursive: true, mode: 0o700 });
    console.log("Log in to Claude in the window that opens, then close it.");
    // waits until the window closes: a separate profile is its own Chrome process
    // basic: claudestatus's Playwright Chrome runs with --password-store=basic and cannot decrypt
    // cookies a keyring-backed Chrome wrote, so it would see the profile logged out.
    spawnSync(browser, [`--user-data-dir=${profile}`, "--password-store=basic", "--no-first-run", "--no-default-browser-check",
        "https://claude.ai/login"], { stdio: "inherit" });
}

if (kind === "add") {
    const [name] = process.argv.slice(3);
    const problem = validateName(name, names);
    if (problem) {
        console.error(problem);
        process.exit(1);
    }
    plainBrowserLogin(name);
    const { cmd, args } = addCommand(name);
    const r = spawnSync(cmd, args, { stdio: "inherit" });
    if (r.status !== 0) {
        console.error(`claudestatus add failed (exit ${r.status ?? r.error?.message})`);
        process.exit(1);
    }
} else if (kind === "usage") {
    const accounts = await api.fetchAllUsage(names);
    const file = usagePath();
    fs.mkdirSync(path.dirname(file), { recursive: true });
    fs.writeFileSync(file, JSON.stringify({ at: new Date().toISOString(), accounts }, null, 2) + "\n", { mode: 0o600 });
    // Same as the terminal dashboard: remember future weekly resets so a later response that
    // omits seven_day.resets_at does not lose the date.
    const cache = loadCache();
    for (const a of accounts) recordWeeklyReset(cache, a.name, a.usage?.seven_day?.resets_at);
    saveCache(cache);
} else {
    await api.fetchAllBilling(names);
}
