#!/usr/bin/env node
/**
 * 组装 Windows x64 未签名便携版：
 *   build/windows-x64/{soul-clip.exe, soul-clip-cli.exe, soul-clip-mcp.exe, README.txt, LICENSE}
 *   dist/SoulClip-<版本>-windows-x64.zip
 *   dist/SHA256SUMS-windows-x64
 *
 * 只用 Node 内置模块与系统 cargo；版本来源是 macos/Sources/SoulClipCore/Version.swift。
 *
 * 环境变量：
 *   EXPECTED_VERSION=tag（去掉 v 的版本号）；不一致时失败。
 */
import { spawnSync } from 'node:child_process';
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import zlib from 'node:zlib';
import { fileURLToPath } from 'node:url';

const ROOT = path.dirname(path.dirname(fileURLToPath(import.meta.url)));
const EXPECTED_VERSION = process.env.EXPECTED_VERSION || '';

function fail(message) {
  console.error(`\n[package-windows] 失败：${message}`);
  process.exit(1);
}

function readVersion() {
  const swift = fs.readFileSync(path.join(ROOT, 'macos/Sources/SoulClipCore/Version.swift'), 'utf8');
  const match = swift.match(/static let value = "([^"]+)"/);
  if (!match) fail('未能从 macos/Sources/SoulClipCore/Version.swift 读出版本号');
  return match[1];
}

function run(command, args, options = {}) {
  console.log(`==> ${command} ${args.join(' ')}`);
  const result = spawnSync(command, args, {
    cwd: ROOT,
    stdio: 'inherit',
    shell: false,
    ...options,
  });
  if (result.error) fail(`启动 ${command} 失败：${result.error.message}`);
  if (result.status !== 0) fail(`${command} 退出码 ${result.status}`);
}

function sha256(buffer) {
  return crypto.createHash('sha256').update(buffer).digest('hex');
}

const CRC_TABLE = (() => {
  const table = new Uint32Array(256);
  for (let index = 0; index < 256; index += 1) {
    let value = index;
    for (let bit = 0; bit < 8; bit += 1) {
      value = value & 1 ? 0xedb88320 ^ (value >>> 1) : value >>> 1;
    }
    table[index] = value >>> 0;
  }
  return table;
})();

function crc32(buffer) {
  let crc = 0xffffffff;
  for (let index = 0; index < buffer.length; index += 1) {
    crc = CRC_TABLE[(crc ^ buffer[index]) & 0xff] ^ (crc >>> 8);
  }
  return (crc ^ 0xffffffff) >>> 0;
}

function dosDateTime(date) {
  const year = Math.max(1980, date.getFullYear());
  const time = ((date.getHours() & 0x1f) << 11)
    | ((date.getMinutes() & 0x3f) << 5)
    | ((date.getSeconds() >> 1) & 0x1f);
  const day = (((year - 1980) & 0x7f) << 9)
    | (((date.getMonth() + 1) & 0x0f) << 5)
    | (date.getDate() & 0x1f);
  return { time, day };
}

// 最小 ZIP 写入器：deflate + CRC32；UTF-8 文件名；不依赖 npm 包或系统 tar。
function buildZip(entries) {
  const { time, day } = dosDateTime(new Date());
  const chunks = [];
  const central = [];
  let offset = 0;
  for (const entry of entries) {
    const name = Buffer.from(entry.name, 'utf8');
    const data = entry.data;
    const compressed = zlib.deflateRawSync(data, { level: 9 });
    const crc = crc32(data);

    const local = Buffer.alloc(30);
    local.writeUInt32LE(0x04034b50, 0);
    local.writeUInt16LE(20, 4);
    local.writeUInt16LE(0x0800, 6);
    local.writeUInt16LE(8, 8);
    local.writeUInt16LE(time, 10);
    local.writeUInt16LE(day, 12);
    local.writeUInt32LE(crc, 14);
    local.writeUInt32LE(compressed.length, 18);
    local.writeUInt32LE(data.length, 22);
    local.writeUInt16LE(name.length, 26);
    local.writeUInt16LE(0, 28);
    chunks.push(local, name, compressed);

    const header = Buffer.alloc(46);
    header.writeUInt32LE(0x02014b50, 0);
    header.writeUInt16LE(20, 4);
    header.writeUInt16LE(20, 6);
    header.writeUInt16LE(0x0800, 8);
    header.writeUInt16LE(8, 10);
    header.writeUInt16LE(time, 12);
    header.writeUInt16LE(day, 14);
    header.writeUInt32LE(crc, 16);
    header.writeUInt32LE(compressed.length, 20);
    header.writeUInt32LE(data.length, 24);
    header.writeUInt16LE(name.length, 28);
    header.writeUInt16LE(0, 30);
    header.writeUInt16LE(0, 32);
    header.writeUInt16LE(0, 34);
    header.writeUInt16LE(0, 36);
    header.writeUInt32LE(0, 38);
    header.writeUInt32LE(offset, 42);
    central.push(header, name);

    offset += local.length + name.length + compressed.length;
  }
  const centralDirectory = Buffer.concat(central);
  const end = Buffer.alloc(22);
  end.writeUInt32LE(0x06054b50, 0);
  end.writeUInt16LE(0, 4);
  end.writeUInt16LE(0, 6);
  end.writeUInt16LE(entries.length, 8);
  end.writeUInt16LE(entries.length, 10);
  end.writeUInt32LE(centralDirectory.length, 12);
  end.writeUInt32LE(offset, 16);
  end.writeUInt16LE(0, 20);
  return Buffer.concat([...chunks, centralDirectory, end]);
}

function zipEntryNames(zip) {
  let eocd = -1;
  for (let index = zip.length - 22; index >= 0; index -= 1) {
    if (zip.readUInt32LE(index) === 0x06054b50) {
      eocd = index;
      break;
    }
  }
  if (eocd < 0) fail('zip 缺少 EOCD');
  const count = zip.readUInt16LE(eocd + 10);
  let pointer = zip.readUInt32LE(eocd + 16);
  const names = [];
  for (let index = 0; index < count; index += 1) {
    if (zip.readUInt32LE(pointer) !== 0x02014b50) fail('zip 中央目录损坏');
    const nameLength = zip.readUInt16LE(pointer + 28);
    const extraLength = zip.readUInt16LE(pointer + 30);
    const commentLength = zip.readUInt16LE(pointer + 32);
    names.push(zip.subarray(pointer + 46, pointer + 46 + nameLength).toString('utf8'));
    pointer += 46 + nameLength + extraLength + commentLength;
  }
  return names;
}

const VERSION = readVersion();
if (EXPECTED_VERSION && EXPECTED_VERSION !== VERSION) {
  fail(`EXPECTED_VERSION=${EXPECTED_VERSION} 与 Version.swift 的 ${VERSION} 不一致`);
}

const tauriConf = JSON.parse(fs.readFileSync(path.join(ROOT, 'windows/tauri.conf.json'), 'utf8'));
if (tauriConf.version !== VERSION) {
  fail(`windows/tauri.conf.json 版本 ${tauriConf.version} 与 Version.swift 的 ${VERSION} 不一致`);
}
const cargoToml = fs.readFileSync(path.join(ROOT, 'windows/Cargo.toml'), 'utf8');
const cargoVersion = (cargoToml.match(/^version = "([^"]+)"/m) || [])[1];
if (cargoVersion !== VERSION) {
  fail(`windows/Cargo.toml 版本 ${cargoVersion} 与 Version.swift 的 ${VERSION} 不一致`);
}
const mcpCargoToml = fs.readFileSync(path.join(ROOT, 'mcp/Cargo.toml'), 'utf8');
const mcpVersion = (mcpCargoToml.match(/^version = "([^"]+)"/m) || [])[1];
if (mcpVersion !== VERSION) {
  fail(`mcp/Cargo.toml 版本 ${mcpVersion} 与 Version.swift 的 ${VERSION} 不一致`);
}
if (process.platform !== 'win32' || process.arch !== 'x64') {
  fail(`Windows 便携版必须在 Windows x64 上构建（当前 ${process.platform}/${process.arch}）`);
}

run('cargo', ['build', '--release', '--locked', '--manifest-path', 'windows/Cargo.toml', '--bin', 'soul-clip-cli']);
run('cargo', ['build', '--release', '--locked', '--manifest-path', 'windows/Cargo.toml', '--features', 'gui', '--bin', 'soul-clip']);
run('cargo', ['build', '--release', '--locked', '--manifest-path', 'mcp/Cargo.toml']);

const binaries = [
  {
    name: 'soul-clip.exe',
    source: path.join(ROOT, 'windows/target/release/soul-clip.exe'),
    note: '桌面应用：剪贴板历史面板、托盘与全局快捷键',
  },
  {
    name: 'soul-clip-cli.exe',
    source: path.join(ROOT, 'windows/target/release/soul-clip-cli.exe'),
    note: '命令行：status / list / search / get / put / pin / unpin / delete / clear / pause / resume / open',
  },
  {
    name: 'soul-clip-mcp.exe',
    source: path.join(ROOT, 'mcp/target/release/soul-clip-mcp.exe'),
    note: 'MCP（stdio）适配程序：由 MCP 客户端按需启动，调用同目录 soul-clip-cli.exe',
  },
];
for (const binary of binaries) {
  if (!fs.existsSync(binary.source)) fail(`缺少构建产物 ${binary.source}`);
}

const stage = path.join(ROOT, 'build/windows-x64');
fs.rmSync(stage, { recursive: true, force: true });
fs.mkdirSync(stage, { recursive: true });
for (const binary of binaries) {
  fs.copyFileSync(binary.source, path.join(stage, binary.name));
}
fs.copyFileSync(path.join(ROOT, 'LICENSE'), path.join(stage, 'LICENSE'));

const validationDir = fs.mkdtempSync(path.join(os.tmpdir(), 'soul-clip-package-'));
// fail() 直接退出时不会执行 finally，退出前也要同步清理本轮校验目录。
const cleanupValidation = () => fs.rmSync(validationDir, { recursive: true, force: true });
process.once('exit', cleanupValidation);
const validationEnv = {
  ...process.env,
  SOUL_APP_DATA_DIR: validationDir,
};

const cli = path.join(stage, 'soul-clip-cli.exe');
const versionRun = spawnSync(cli, ['--version'], { encoding: 'utf8', env: validationEnv });
if (versionRun.status !== 0 || versionRun.stdout.trim() !== VERSION) {
  fail(`soul-clip-cli.exe --version 输出 ${JSON.stringify(versionRun.stdout)} 与 Version.swift 的 ${VERSION} 不一致`);
}
const statusRun = spawnSync(cli, ['status', '--json'], { encoding: 'utf8', env: validationEnv });
if (statusRun.status !== 0) fail(`soul-clip-cli.exe status --json 退出码 ${statusRun.status}：${statusRun.stderr}`);
try {
  const report = JSON.parse(statusRun.stdout);
  if (report.version !== 1 || typeof report.app !== 'string' || !report.app.includes('soul')) {
    fail('status --json 形状或应用名不符合预期');
  }
} catch (error) {
  fail(`soul-clip-cli.exe status --json 输出不是 JSON：${error.message}`);
}
const listRun = spawnSync(cli, ['list', '--json'], { encoding: 'utf8', env: validationEnv });
if (listRun.status !== 0) fail(`soul-clip-cli.exe list --json 退出码 ${listRun.status}：${listRun.stderr}`);
try {
  const report = JSON.parse(listRun.stdout);
  if (report.version !== 1 || !Array.isArray(report.items)) fail('list --json 形状不符合 version=1');
} catch (error) {
  fail(`soul-clip-cli.exe list --json 输出不是 JSON：${error.message}`);
}

const mcp = path.join(stage, 'soul-clip-mcp.exe');
const mcpRun = spawnSync(mcp, ['--mcp-list'], { encoding: 'utf8' });
if (mcpRun.status !== 0) fail(`soul-clip-mcp.exe --mcp-list 退出码 ${mcpRun.status}：${mcpRun.stderr}`);
let toolNames;
try {
  toolNames = JSON.parse(mcpRun.stdout).map((tool) => tool.name).sort();
} catch (error) {
  fail(`soul-clip-mcp.exe --mcp-list 输出不是 JSON：${error.message}`);
}
const expectedTools = [
  'soulclip_clear',
  'soulclip_delete',
  'soulclip_get',
  'soulclip_list',
  'soulclip_open',
  'soulclip_pause',
  'soulclip_pin',
  'soulclip_put',
  'soulclip_resume',
  'soulclip_search',
  'soulclip_status',
];
if (toolNames.join(',') !== expectedTools.join(',')) {
  fail(`MCP 工具清单不符：${toolNames.join(',')}`);
}
process.off('exit', cleanupValidation);
cleanupValidation();

const readme = `SoulClip ${VERSION} — Windows x64 便携版（未签名预览）
============================================================

支持：Windows 10 1903+ / Windows 11，仅 x64。不提供 ARM64、MSI、代码签名与自动更新。
运行时：需要 Microsoft Edge WebView2 Runtime（Windows 11 自带；Windows 10 通常随 Edge 安装，
缺失时请从微软官网安装：https://developer.microsoft.com/microsoft-edge/webview2/）。
包内 exe 已静态链接 C 运行库，不需要另装 VC++ Redistributable。
未签名：首次运行可能被 SmartScreen 拦下，点「更多信息」→「仍要运行」。本工具不联网，
不需要管理员权限。

压缩包内文件
------------
soul-clip.exe        桌面应用：剪贴板历史面板、托盘与全局快捷键。
soul-clip-cli.exe    命令行（--json 输出）：status / list / search / get / put / pin / unpin /
                     delete / clear / pause / resume / open。
soul-clip-mcp.exe    MCP（stdio）适配程序：由 MCP 客户端按需启动，默认调用同目录的
                     soul-clip-cli.exe（可用环境变量 SOUL_CLIP_CLI 覆盖）。
LICENSE              AGPL-3.0-only 许可证全文。
README.txt           本文件。

使用
----
1. 解压到任意目录（不需要安装）。
2. 双击 soul-clip.exe：托盘出现图标；按 Ctrl+Shift+V（默认）打开面板。
3. 面板里可以搜索内容与来源、按类型筛选、固定 / 删除 / 清空；Esc 关闭。
4. 数据只保存在本机：
     %LOCALAPPDATA%\\soul-clip\\
   可用环境变量 SOUL_APP_DATA_DIR 指定其他目录（CLI、GUI、MCP 必须使用同一目录）。
5. 自动粘贴使用 SendInput，目标窗口权限更高时可能失败并退化为写回剪贴板。

命令行
------
  .\\soul-clip-cli.exe status --json
  .\\soul-clip-cli.exe list --limit 20 --json
  .\\soul-clip-cli.exe search "报错" --json
  .\\soul-clip-cli.exe put --text "要粘贴的内容" --reveal --json
  .\\soul-clip-cli.exe pin 42 --json
  .\\soul-clip-cli.exe pause --for 15m --json
  .\\soul-clip-cli.exe clear --yes --json
  .\\soul-clip-cli.exe --version
所有命令输出紧凑 JSON；错误形状为 {"version":1,"ok":false,"error":{"code":"...","message":"..."}}。

MCP
---
在 MCP 客户端里把 command 指向 soul-clip-mcp.exe，args 为 ["--mcp-stdio"]。
  soul-clip-mcp.exe --mcp-list
列出 11 个工具：
  soulclip_status / soulclip_list / soulclip_search / soulclip_get / soulclip_put / soulclip_pin /
  soulclip_delete / soulclip_clear / soulclip_pause / soulclip_resume / soulclip_open
工具名与参数在 macOS 版与 Windows 版一致。

限制与隐私
----------
仅 x64、未签名。不联网、不监听端口、不上传遥测；数据只在本机读写。
密码管理器标记、排除应用名单与暂停态是 Windows 端的主要隐私防线；
没有 macOS 的安全输入等价 API。

构建与许可
----------
源码与问题反馈：https://github.com/aeeo/soul-clip
从源码构建（Windows x64，需 Rust 1.92+ / MSVC Build Tools / WebView2 Runtime / Node）：
  node scripts/package-windows.mjs
许可：AGPL-3.0-only。Copyright © 2026 aeeo。
`;
fs.writeFileSync(path.join(stage, 'README.txt'), readme, 'utf8');

const zipName = `SoulClip-${VERSION}-windows-x64.zip`;
const entries = [
  { name: 'soul-clip-windows-x64/README.txt', data: fs.readFileSync(path.join(stage, 'README.txt')) },
  { name: 'soul-clip-windows-x64/LICENSE', data: fs.readFileSync(path.join(stage, 'LICENSE')) },
  ...binaries.map((binary) => ({
    name: `soul-clip-windows-x64/${binary.name}`,
    data: fs.readFileSync(path.join(stage, binary.name)),
  })),
];
const zip = buildZip(entries);
const names = zipEntryNames(zip);
const expectedNames = entries.map((entry) => entry.name).sort();
if (names.slice().sort().join('|') !== expectedNames.join('|')) {
  fail(`zip 内容校验失败：${names.join(', ')}`);
}

const dist = path.join(ROOT, 'dist');
fs.mkdirSync(dist, { recursive: true });
const zipPath = path.join(dist, zipName);
fs.writeFileSync(zipPath, zip);
const checksumPath = path.join(dist, 'SHA256SUMS-windows-x64');
fs.writeFileSync(checksumPath, `${sha256(zip)}  ${zipName}\n`, 'utf8');

console.log('\n打包完成：');
console.log(`  版本：${VERSION}（macos/Sources/SoulClipCore/Version.swift）`);
for (const binary of binaries) {
  const file = path.join(stage, binary.name);
  const bytes = fs.statSync(file).size;
  console.log(`  ${binary.name}  ${(bytes / 1024).toFixed(1)} KiB  sha256=${sha256(fs.readFileSync(file))}`);
}
console.log(`  ${path.relative(ROOT, path.join(stage, 'README.txt'))}  ${fs.statSync(path.join(stage, 'README.txt')).size} B`);
console.log(`  暂存目录：${path.relative(ROOT, stage)}`);
console.log(`  ${path.relative(ROOT, zipPath)}  ${(zip.length / 1024 / 1024).toFixed(2)} MiB  sha256=${sha256(zip)}`);
console.log(`  ${path.relative(ROOT, checksumPath)}`);
console.log(`  MCP 工具：${toolNames.join(', ')}`);
console.log('注意：未签名、仅 x64；Windows 端主要隐私防线是排除标记、排除名单与暂停态。');
