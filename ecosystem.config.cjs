'use strict';

/**
 * PM2 process file for the production droplet.
 *
 * Rate limiting uses an in-memory store, so this app must stay a single
 * fork-mode instance. Do not switch to cluster mode or raise `instances`.
 *
 * The droplet's system Node is v20 and serves other live apps. Metropolitan
 * requires Node 22 (`engines.node`). Resolve a side-by-side Node 22 binary
 * instead of `interpreter: 'node'`, which would pick up `/usr/bin/node`.
 */

const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

function isExecutable(filePath) {
  try {
    fs.accessSync(filePath, fs.constants.X_OK);
    return true;
  } catch {
    return false;
  }
}

function nodeVersion(bin) {
  try {
    return execFileSync(bin, ['-p', 'process.versions.node'], { encoding: 'utf8' }).trim();
  } catch {
    return '';
  }
}

function isNode22(bin) {
  const version = nodeVersion(bin);
  const [major, minor] = version.split('.').map((part) => Number(part));
  return major > 22 || (major === 22 && minor >= 12);
}

function findNvmNode22() {
  const nvmDir = process.env.NVM_DIR || path.join(os.homedir(), '.nvm');
  const versionsDir = path.join(nvmDir, 'versions', 'node');
  if (!fs.existsSync(versionsDir)) return '';

  const matches = fs
    .readdirSync(versionsDir)
    .filter((name) => /^v22\.\d+\.\d+$/.test(name))
    .sort((left, right) => right.localeCompare(left, undefined, { numeric: true }));

  for (const name of matches) {
    const bin = path.join(versionsDir, name, 'bin', 'node');
    if (isExecutable(bin) && isNode22(bin)) return bin;
  }
  return '';
}

function resolveInterpreter() {
  const candidates = [process.env.NODE_BIN, findNvmNode22()].filter(Boolean);
  for (const candidate of candidates) {
    if (isExecutable(candidate) && isNode22(candidate)) return candidate;
  }

  throw new Error(
    'Metropolitan requires Node.js >= 22.12. Set NODE_BIN to a Node 22 binary (nvm under the deploy user). Do not use the system Node 20.'
  );
}

module.exports = {
  apps: [
    {
      name: 'metropolitan-backend',
      cwd: __dirname,
      script: 'dist/server.js',
      interpreter: resolveInterpreter(),
      instances: 1,
      exec_mode: 'fork',
      autorestart: true,
      max_restarts: 10,
      min_uptime: '10s',
      kill_timeout: 12_000,
      listen_timeout: 10_000,
      merge_logs: true,
      time: true,
      env: {
        NODE_ENV: 'production',
      },
    },
  ],
};
