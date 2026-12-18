#!/usr/bin/env node
// Developer-only converter for the Flowseal 2.0 strategy pack.
// Usage: node tools/convert-flowseal.cjs <path-to-Flowseal-repo> [source-commit]
//
// Flowseal's general*.bat files start winws2.exe with a mix of global flags,
// WinDivert filters, templates and profiles. This script keeps only the
// domain-facing profiles that Z2-Manager ships in the first Flowseal pack,
// expands its templates, maps its files to Z2-Manager paths and writes the
// resulting NFQWS2_OPT strings into strategies/flowseal.sh.
'use strict';

const fs = require('node:fs');
const path = require('node:path');

const ROOT = path.resolve(__dirname, '..');
const SOURCE = process.argv[2] ? path.resolve(process.argv[2]) : process.env.FLOWSEAL_SRC;
const COMMIT = process.argv[3] || process.env.FLOWSEAL_COMMIT || '71c60a9';
const OUTPUT = path.join(ROOT, 'strategies', 'flowseal.sh');

if (!SOURCE) {
    console.error('usage: node tools/convert-flowseal.cjs <path-to-Flowseal-repo> [source-commit]');
    process.exit(2);
}

const KEEP_PROFILES = new Set([
    'Domain Quic',
    'Discord Voice',
    'Discord Media',
    'Youtube',
    'Googlevideo',
    'Domain TLS',
    'IP Quic',
    'IP TLS',
    'GameFilter TCP',
    'GameFilter UDP',
]);

const LIST_MAP = {
    'list-general.txt': 'zapret-hosts-flowseal-general.txt',
    'list-google.txt': 'zapret-hosts-flowseal-google.txt',
    'list-exclude.txt': 'zapret-hosts-flowseal-exclude.txt',
    'ipset-exclude.txt': 'zapret-ip-flowseal-exclude.txt',
    'ipset-all.txt': 'zapret-ipflowseal-all.txt',
    // Reuse the user-editable lists that Z2-Manager already owns.
    'list-general-user.txt': 'zapret-hosts-user.txt',
    'list-exclude-user.txt': 'zapret-hosts-user-exclude.txt',
    'ipset-exclude-user.txt': 'zapret-ip-exclude.txt',
};

// fake blobs are copied into a namespaced top-level file to avoid collisions
// with Z2-Manager's SNI-adjusted versions (notably tls_google).
const BLOB_PREFIX = 'flowseal_';
const BUILTIN_BLOBS = new Set(['fake_default_tls', 'fake_default_http', 'fake_default_quic']);
const BUILTIN_DESYNCS = new Set([
    'fake', 'fakedsplit', 'hostfakesplit', 'multidisorder', 'multisplit',
    'send', 'syndata', 'udplen',
]);
const CUSTOM_DESYNCS = new Map([
    ['quic_upgrade', 'flowseal-quic-upgrade.lua'],
]);

function fail(message) {
    throw new Error(message);
}

function read(file) {
    return fs.readFileSync(file, 'utf8').replace(/^\uFEFF/, '');
}

function shellSplit(input) {
    const out = [];
    let current = '';
    let quoted = false;
    for (const ch of input) {
        if (ch === '"') {
            quoted = !quoted;
            continue;
        }
        if (/\s/.test(ch) && !quoted) {
            if (current) out.push(current);
            current = '';
        } else {
            current += ch;
        }
    }
    if (quoted) fail('unterminated double quote');
    if (current) out.push(current);
    return out;
}

function escapeShellSingle(value) {
    return "'" + value.replace(/'/g, "'\\''") + "'";
}

function naturalCompare(a, b) {
    return a.localeCompare(b, 'en', { numeric: true, sensitivity: 'base' });
}

function parseBlobMap(file) {
    const text = read(file);
    const map = Object.create(null);
    const re = /^\s*([A-Za-z0-9_]+)\s*=\s*"([^"]+\.bin)"/gm;
    let m;
    while ((m = re.exec(text)) !== null) map[m[1]] = m[2];
    return map;
}

function parseStrategyFile(file, blobMap) {
    let text = read(file).replace(/\^[ \t]*\r?\n/g, ' ');
    const winws = text.search(/winws2?\.exe"?/i);
    if (winws < 0) fail(`${path.basename(file)}: winws2.exe not found`);
    const afterExe = text.slice(winws).replace(/^winws2?\.exe"?\s*/i, '');
    const tokens = shellSplit(afterExe);
    if (!tokens.includes('--new')) fail(`${path.basename(file)}: no --new separators`);

    const chunks = [];
    let chunk = [];
    for (const token of tokens) {
        if (token === '--new') {
            chunks.push(chunk);
            chunk = [];
        } else {
            chunk.push(token);
        }
    }
    chunks.push(chunk);

    const globalTokens = [];
    const templates = new Map();
    const chunksWithNames = [];
    for (let chunkIndex = 0; chunkIndex < chunks.length; chunkIndex++) {
        const tokensInChunk = chunks[chunkIndex];
        const templateIndex = tokensInChunk.findIndex(t =>
            t === '--template' || t.startsWith('--template='));
        if (templateIndex >= 0) {
            // The first chunk also contains winws2's global options before
            // --template=i. Those are not part of the template.
            if (templateIndex > 0) {
                if (chunkIndex !== 0) fail(`${path.basename(file)}: global tokens after first chunk`);
                globalTokens.push(...tokensInChunk.slice(0, templateIndex));
            }
            const templateToken = tokensInChunk[templateIndex];
            let name;
            if (templateToken === '--template') name = tokensInChunk[templateIndex + 1];
            else name = templateToken.slice('--template='.length);
            if (!name) fail(`${path.basename(file)}: anonymous template`);
            const tplTokens = tokensInChunk.slice(templateIndex).filter(t =>
                t !== templateToken && t !== name);
            templates.set(name, tplTokens);
            continue;
        }
        if (chunkIndex === 0) {
            globalTokens.push(...tokensInChunk);
            continue;
        }
        const nameToken = tokensInChunk.find(t => t.startsWith('--name='));
        if (!nameToken) continue;
        chunksWithNames.push({ name: nameToken.slice('--name='.length), tokens: tokensInChunk });
    }

    function expandImports(tokensIn, stack) {
        const out = [];
        for (const token of tokensIn) {
            if (token.startsWith('--import=')) {
                const name = token.slice('--import='.length);
                if (stack.includes(name)) fail(`${path.basename(file)}: cyclic import ${name}`);
                const tpl = templates.get(name);
                if (!tpl) fail(`${path.basename(file)}: missing template ${name}`);
                out.push(...expandImports(tpl, stack.concat(name)));
            } else if (token.startsWith('--name=') || token.startsWith('--template=') || token === '--template') {
                continue;
            } else {
                out.push(token);
            }
        }
        return out;
    }

    function mapList(token) {
        const m = /^--(hostlist|hostlist-exclude|ipset|ipset-exclude)=(.+)$/.exec(token);
        if (!m) return null;
        const value = m[2];
        const lm = /^%LISTS%[\\/]?(.+)$/.exec(value);
        if (!lm) fail(`${path.basename(file)}: unexpected list path ${token}`);
        const mapped = LIST_MAP[lm[1]];
        if (!mapped) fail(`${path.basename(file)}: unmapped list ${lm[1]}`);
        return `--${m[1]}=%IPSET%/${mapped}`;
    }

    const profiles = [];
    for (const { name, tokens: rawChunk } of chunksWithNames) {
        if (!KEEP_PROFILES.has(name)) continue;
        const expanded = expandImports(rawChunk, []);
        const out = [];
        for (const token of expanded) {
            if (/^%[A-Za-z0-9_]+%$/.test(token)) continue;
            if (token.startsWith('--lua-init=') || token === '--lua-init') {
                fail(`${path.basename(file)}: profile-level --lua-init is not supported`);
            }
            const mapped = mapList(token);
            let next = mapped === null ? token : mapped;
            next = next.replace(/%GameFilterTCP%/g, '%GF_TCP%')
                .replace(/%GameFilterUDP%/g, '%GF_UDP%');
            if (next.replace(/%IPSET%\//g, '').replace(/%GF_TCP%|%GF_UDP%/g, '').includes('%')) {
                fail(`${path.basename(file)}: unexpanded token ${next}`);
            }
            out.push(next);
        }
        if (!out.some(t => t.startsWith('--filter-'))) {
            fail(`${path.basename(file)}: profile ${name} has no --filter-*`);
        }
        profiles.push({ name, tokens: out });
    }
    if (!profiles.length) fail(`${path.basename(file)}: no selected profiles`);

    const inlineBlobs = new Map();
    const inlineLuaInits = [];
    const inlineLuaBlobNames = new Set();
    const extraGlobal = [];
    for (const token of globalTokens) {
        if (/^%[A-Za-z0-9_]+%$/.test(token)) continue;
        if (token.startsWith('--wf-') || token === '--lua-init') continue;
        if (token.startsWith('--lua-init=')) {
            const value = token.slice('--lua-init='.length);
            if (value.startsWith('@')) continue;
            if (/\s/.test(value)) fail(`${path.basename(file)}: inline lua code contains whitespace`);
            const lm = /^([A-Za-z0-9_]+)=/.exec(value);
            if (lm) inlineLuaBlobNames.add(lm[1]);
            inlineLuaInits.push(token);
            continue;
        }
        const bm = /^--blob=([A-Za-z0-9_]+):(.+)$/.exec(token);
        if (bm) {
            if (bm[2].startsWith('@')) fail(`${path.basename(file)}: global file blob ${bm[1]} is not supported`);
            inlineBlobs.set(bm[1], token);
        } else {
            extraGlobal.push(token);
        }
    }
    for (const token of extraGlobal) {
        if (token.includes('%')) fail(`${path.basename(file)}: unexpanded global token ${token}`);
    }

    const allProfileTokens = profiles.flatMap(p => p.tokens);
    const neededAliases = new Set();
    const neededDesyncs = new Set();
    for (const token of allProfileTokens) {
        if (token.startsWith('--lua-desync=')) {
            const body = token.slice('--lua-desync='.length);
            const name = body.split(':')[0];
            neededDesyncs.add(name);
            if (!BUILTIN_DESYNCS.has(name) && !CUSTOM_DESYNCS.has(name)) {
                fail(`${path.basename(file)}: unsupported lua-desync ${name}`);
            }
            const re = /(?:^|:)(?:blob|seqovl_pattern)=([A-Za-z0-9_]+)/g;
            let m;
            while ((m = re.exec(body)) !== null) {
                if (!m[1].startsWith('0x')) neededAliases.add(m[1]);
            }
        }
    }

    const fileBlobs = [];
    for (const alias of [...neededAliases].sort(naturalCompare)) {
        if (inlineBlobs.has(alias) || inlineLuaBlobNames.has(alias) || BUILTIN_BLOBS.has(alias)) continue;
        const file = blobMap[alias];
        if (!file) fail(`${path.basename(file)}: unknown blob alias ${alias}`);
        fileBlobs.push({ alias, file, target: BLOB_PREFIX + file });
    }

    const luaInits = [];
    for (const name of [...neededDesyncs].sort()) {
        const file = CUSTOM_DESYNCS.get(name);
        if (file) luaInits.push(`--lua-init=@%LUA%/${file}`);
    }

    const inlineUsed = [...inlineBlobs.entries()]
        .filter(([alias]) => neededAliases.has(alias))
        .map(([, token]) => token);
    const globalPrefix = [
        ...extraGlobal,
        ...inlineLuaInits,
        ...luaInits,
        ...inlineUsed,
        ...fileBlobs.map(b => `--blob=${b.alias}:@%FAKE%/${b.target}`),
    ];
    const profileTokens = profiles.flatMap((p, index) => (index === 0 ? p.tokens : ['--new', ...p.tokens]));
    const opt = [...globalPrefix, ...profileTokens].join(' ').replace(/\s+/g, ' ').trim();

    if (/["$`\\]/.test(opt)) fail(`${path.basename(file)}: unsafe shell character in option`);
    if (/%/.test(opt.replace(/%FAKE%|%IPSET%|%LUA%|%GF_TCP%|%GF_UDP%/g, ''))) {
        fail(`${path.basename(file)}: stray percent in option`);
    }

    return { opt, profiles: profiles.map(p => p.name), blobs: fileBlobs.map(b => b.target) };
}

function main() {
    const blobMap = parseBlobMap(path.join(SOURCE, 'lua', 'blobs.lua'));
    const service = read(path.join(SOURCE, 'service.bat'));
    const versionMatch = /set "LOCAL_VERSION=([^"]+)"/.exec(service);
    const version = versionMatch ? versionMatch[1] : 'unknown';
    const files = fs.readdirSync(SOURCE)
        .filter(name => /^general.*\.bat$/.test(name))
        .sort((a, b) => {
            if (a === 'general.bat') return -1;
            if (b === 'general.bat') return 1;
            return naturalCompare(a, b);
        });
    if (!files.length) fail('no general*.bat files in source');

    const entries = files.map(file => {
        const result = parseStrategyFile(path.join(SOURCE, file), blobMap);
        return { name: file.replace(/\.bat$/, ''), ...result };
    });
    if (new Set(entries.map(e => e.opt)).size !== entries.length) fail('duplicate generated options');

    const blobFiles = [...new Set(entries.flatMap(e => e.blobs))].sort(naturalCompare);
    const out = [];
    out.push('#!/bin/sh');
    out.push('# Flowseal 2.0 strategy pack for Z2-Manager.');
    out.push('# Generated by tools/convert-flowseal.cjs; do not edit by hand.');
    out.push(`# Source: https://github.com/Flowseal/zapret-discord-youtube (${version}, ${COMMIT}).`);
    out.push('# Original strategies: MIT, Copyright (c) bol-van, Flowseal; see NOTICE.');
    out.push('# Domain, IP and GameFilter profiles are included; YouTube WS is added by Z2-Manager.');
    out.push('# GameFilter ranges are selected by /opt/zapret2/.z2m-flowseal-gamefilter (off|tcp|udp|all).');
    out.push('');
    out.push(`FLOWSEAL_COUNT=${entries.length}`);
    out.push(`FLOWSEAL_VERSION=${escapeShellSingle(version)}`);
    out.push(`FLOWSEAL_SOURCE_COMMIT=${escapeShellSingle(COMMIT)}`);
    out.push('');
    out.push('flowseal_get_name() {');
    out.push('    case "${1:-}" in');
    entries.forEach((entry, index) => {
        out.push(`        ${index + 1}) printf '%s\\n' ${escapeShellSingle(entry.name)} ;;`);
    });
    out.push('        *) return 1 ;;');
    out.push('    esac');
    out.push('}');
    out.push('');
    out.push('flowseal_get_raw_opt() {');
    out.push('    case "${1:-}" in');
    entries.forEach((entry, index) => {
        out.push(`        # ${entry.name}: ${entry.profiles.join(', ')}`);
        out.push(`        ${index + 1}) printf '%s' ${escapeShellSingle(entry.opt)} ;;`);
    });
    out.push('        *) return 1 ;;');
    out.push('    esac');
    out.push('}');
    out.push('');
    out.push('flowseal_expand_paths() {');
    out.push('    local _gf_mode="" _gf_tcp="12" _gf_udp="12"');
    out.push('    if [ -f "${ZAPRET2_DIR}/.z2m-flowseal-gamefilter" ]; then');
    out.push("        _gf_mode=$(cut -d'|' -f1 \"${ZAPRET2_DIR}/.z2m-flowseal-gamefilter\" 2>/dev/null | tr -d ' \\t\\r\\n')");
    out.push('    fi');
    out.push('    case "${_gf_mode}" in');
    out.push('        tcp) _gf_tcp="1024-65535" ;;');
    out.push('        udp) _gf_udp="1024-65535" ;;');
    out.push('        all) _gf_tcp="1024-65535"; _gf_udp="1024-65535" ;;');
    out.push('    esac');
    out.push('    printf \'%s\' "$1" | sed \\');
    out.push('        -e "s|%FAKE%|${ZAPRET2_FAKE_DIR}|g" \\');
    out.push('        -e "s|%IPSET%|${ZAPRET2_IPSET_DIR}|g" \\');
    out.push('        -e "s|%LUA%|${Z2M_DIR}/lua|g" \\');
    out.push('        -e "s|%GF_TCP%|${_gf_tcp}|g" \\');
    out.push('        -e "s|%GF_UDP%|${_gf_udp}|g"');
    out.push('}');
    out.push('');
    out.push('flowseal_get_opt() {');
    out.push('    local _raw');
    out.push('    _raw=$(flowseal_get_raw_opt "${1:-}") || return 1');
    out.push('    flowseal_expand_paths "${_raw}"');
    out.push('}');
    out.push('');
    out.push('flowseal_list() {');
    out.push('    local _i=1');
    out.push('    while [ "${_i}" -le "${FLOWSEAL_COUNT}" ]; do');
    out.push('        printf \'  %2s. %s\\n\' "${_i}" "$(flowseal_get_name "${_i}")"');
    out.push('        _i=$(( _i + 1 ))');
    out.push('    done');
    out.push('}');
    out.push('');

    fs.writeFileSync(OUTPUT, out.join('\n'), 'utf8');
    console.log(`wrote ${path.relative(ROOT, OUTPUT)}: ${entries.length} strategies, Flowseal ${version} (${COMMIT})`);
    for (const entry of entries) console.log(`  ${entry.name}: ${entry.profiles.join(', ')}`);
    console.log('required Flowseal blobs:');
    for (const file of blobFiles) console.log(`  ${file}`);
}

try {
    main();
} catch (error) {
    console.error(`convert-flowseal: ${error.message}`);
    process.exit(1);
}
