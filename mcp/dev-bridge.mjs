#!/usr/bin/env node
/**
 * 仅用于仓库开发的薄转发入口。
 *
 *   --list  运行原生 MCP 适配程序的 --mcp-list，工具声明只有原生程序一份
 *   stdio   原样启动原生适配程序的 --mcp-stdio，转发标准输入输出与退出码
 *
 * 发布后的客户端配置直接指向安装包内的原生入口：
 *   macOS  /Applications/SoulClip.app/Contents/MacOS/soul-clip-mcp
 *   Windows %LOCALAPPDATA%\SoulClip\soul-clip-mcp.exe
 */
import { spawn, spawnSync } from 'node:child_process';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const PROJECT = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
const ENTRY_BASE = path.join(PROJECT, 'mcp/target/release/soul-clip-mcp');
const ENTRY = process.platform === 'win32' ? `${ENTRY_BASE}.exe` : ENTRY_BASE;
const BUILD_HINT = 'cargo build --release --locked --manifest-path mcp/Cargo.toml';

function missing(detail) {
  process.stderr.write(
    `[soul-clip] 原生 MCP 入口不可用：${ENTRY}\n` +
      (detail ? `${detail}\n` : '') +
      `先构建：${BUILD_HINT}\n`,
  );
  process.exit(1);
}

const argv = process.argv.slice(2);

if (argv.includes('--list')) {
  if (!fs.existsSync(ENTRY)) missing();
  const run = spawnSync(ENTRY, ['--mcp-list'], {
    cwd: PROJECT,
    encoding: 'utf8',
    stdio: ['ignore', 'pipe', 'pipe'],
  });
  if (run.error || run.status !== 0) {
    missing(((run.stderr || '') + (run.error ? String(run.error.message) : '')).trim());
  }
  process.stdout.write(run.stdout);
  process.exit(0);
}

if (!fs.existsSync(ENTRY)) missing();

const child = spawn(ENTRY, ['--mcp-stdio', ...argv], {
  cwd: PROJECT,
  stdio: 'inherit',
});

for (const signal of ['SIGINT', 'SIGTERM']) {
  process.on(signal, () => child.kill(signal));
}
child.on('error', (error) => missing(error.message));
child.on('exit', (code, signal) => {
  if (signal) {
    process.kill(process.pid, signal);
    return;
  }
  process.exit(code ?? 1);
});
