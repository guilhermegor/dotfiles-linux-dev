// #1238. Finds the node binary for the extension. The GNOME Shell session PATH lacks nvm (it only
// edits PATH in interactive bash), so PATH alone misses the node this toolkit installs.
// Order: PATH -> nvm default alias -> highest installed nvm version -> asdf shim; null when none.
// Pure: every filesystem read goes through `io`, so node --test can drive it with a fake tree.
//   io.which(name)       -> absolute path or null
//   io.readText(path)    -> file contents or null
//   io.listDir(path)     -> entry names ([] when missing)
//   io.isExecutable(path) -> boolean

export const NODE_NOT_FOUND = 'node not found (checked PATH, ~/.nvm, ~/.asdf/shims)';

const MAX_ALIAS_HOPS = 8;

function parseVersion(name) {
    const m = /^v(\d+)\.(\d+)\.(\d+)$/.exec(name);
    return m ? m.slice(1).map(Number) : null;
}

function compareVersions(a, b) {
    for (let i = 0; i < 3; i++) {
        if (a[i] !== b[i])
            return a[i] - b[i];
    }
    return 0;
}

// Installed versions as {name, parts}, highest first, keeping only those with an executable node.
function installedVersions(nvmDir, io) {
    return io.listDir(`${nvmDir}/versions/node`)
        .map(name => ({name, parts: parseVersion(name)}))
        .filter(v => v.parts && io.isExecutable(`${nvmDir}/versions/node/${v.name}/bin/node`))
        .sort((a, b) => compareVersions(b.parts, a.parts));
}

// nvm aliases chain through files under alias/ (default -> lts/* -> lts/iron -> v20.18.0).
function followAlias(nvmDir, io) {
    let value = io.readText(`${nvmDir}/alias/default`)?.trim();
    for (let hop = 0; value && hop < MAX_ALIAS_HOPS; hop++) {
        const next = io.readText(`${nvmDir}/alias/${value}`)?.trim();
        if (!next)
            break;
        value = next;
    }
    return value || null;
}

// "node"/"stable" mean the highest install; "20", "v20.11" or "v20.11.1" match by version prefix.
function matchAlias(value, versions) {
    if (value === 'node' || value === 'stable')
        return versions[0] ?? null;
    const want = value.replace(/^v/, '').split('.');
    if (!want.every(p => /^\d+$/.test(p)))
        return null;
    return versions.find(v => want.every((p, i) => Number(p) === v.parts[i])) ?? null;
}

export function resolveNodeBin(home, nvmDir, io) {
    const onPath = io.which('node');
    if (onPath)
        return onPath;
    const versions = installedVersions(nvmDir, io);
    const alias = followAlias(nvmDir, io);
    const chosen = (alias && matchAlias(alias, versions)) ?? versions[0];
    if (chosen)
        return `${nvmDir}/versions/node/${chosen.name}/bin/node`;
    const shim = `${home}/.asdf/shims/node`;
    return io.isExecutable(shim) ? shim : null;
}
