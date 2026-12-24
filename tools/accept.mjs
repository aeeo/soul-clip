import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { execFileSync, spawn, spawnSync } from 'node:child_process';

/** 验收记录协议版本（02 §4）。 */
export const ACCEPT_VERSION = 1;
/** 历史账本只保留最近多少条。 */
export const HISTORY_LIMIT = 20;
/** 单个 check 与 ctx.exec 的默认超时。 */
export const DEFAULT_TIMEOUT_MS = 60000;
/** A / B 档记录的过期天数（02 §4 表）。 */
export const STALE_DAYS = Object.freeze({ A: 90, B: 180 });

const DAY_MS = 86400000;
const GRADES = new Set(['S', 'A', 'B', 'R']);
const GIT_TIMEOUT_MS = 15000;

function firstLine(value) {
  return String(value ?? '').split(/\r?\n/)[0].trim() || '未知错误';
}

/** 保留失败命令实际输出的诊断，优先于 smoke 框架写的退出码摘要。 */
export function commandFailureReason(command, { code, timedOut, stderr = '', stdout = '' }) {
  if (timedOut) return command + ' 超时';
  const lines = (stderr + '\n' + stdout).split(/\r?\n/).map((line) => line.trim()).filter(Boolean);
  const content = lines.filter((line) => !/^\[smoke\] .+ 失败（(?:exit -?\d+|spawn error)）$/.test(line));
  const diagnostic = content.find((line) => /^FAIL\b|\b(error|failed|fatal|ENOENT|assertionerror)\b|失败/i.test(line));
  const reason = diagnostic ?? content[0] ?? lines[0];
  return command + ' 退出 ' + code + (reason ? '：' + reason : '');
}

function isStringArray(value) {
  return Array.isArray(value) && value.every((item) => typeof item === 'string');
}

function isEntryArray(value) {
  return Array.isArray(value)
    && value.every((item) => item && typeof item.id === 'string' && typeof item.reason === 'string');
}

function git(args, cwd) {
  try {
    return execFileSync('git', args, {
      cwd,
      encoding: 'utf8',
      timeout: GIT_TIMEOUT_MS,
      windowsHide: true,
      stdio: ['ignore', 'pipe', 'ignore'],
    }).trim();
  } catch {
    return null;
  }
}

/** 记录的 commit / dirty 与仓库根；拿不到 git 时全部降级为 null / 项目目录。 */
function gitInfo(projectDir) {
  const toplevel = git(['rev-parse', '--show-toplevel'], projectDir);
  const commit = git(['rev-parse', '--short', 'HEAD'], projectDir);
  const status = git(['status', '--porcelain', '--', '.'], projectDir);
  return {
    repoRoot: toplevel || projectDir,
    commit: commit || null,
    dirty: status === null ? null : status !== '',
  };
}

function sleep(ms) {
  return new Promise((resolve) => setTimeout(resolve, ms));
}

/** 杀整棵进程树：Windows 用 taskkill /T /F，POSIX 先 SIGTERM 再 SIGKILL 整个进程组。 */
function killTree(pid) {
  if (!pid) return;
  if (process.platform === 'win32') {
    spawnSync('taskkill', ['/pid', String(pid), '/T', '/F'], { stdio: 'ignore', windowsHide: true });
    return;
  }
  try {
    process.kill(-pid, 'SIGTERM');
  } catch {}
  const timer = setTimeout(() => {
    try {
      process.kill(-pid, 'SIGKILL');
    } catch {}
  }, 2000);
  timer.unref?.();
}

/**
 * 在独立进程组里跑一条 shell 命令；超时杀掉整组并返回 timedOut。
 * 库不碰 process.exitCode：调用方拿返回值决定自己的退出码。
 */
function execInGroup(cmd, opts = {}) {
  const timeoutMs = Number.isFinite(opts.timeoutMs) && opts.timeoutMs > 0 ? opts.timeoutMs : DEFAULT_TIMEOUT_MS;
  return new Promise((resolve) => {
    const child = spawn(cmd, {
      cwd: opts.cwd,
      shell: true,
      // Windows 的 detached 会让 cmd 的输出不回到管道；进程树杀灭靠 taskkill /T，不需要 detached。
      detached: process.platform !== 'win32',
      windowsHide: true,
      stdio: ['ignore', 'pipe', 'pipe'],
    });
    let stdout = '';
    let stderr = '';
    let timedOut = false;
    let settled = false;
    let hardStop = null;
    child.stdout.on('data', (chunk) => {
      stdout += chunk;
    });
    child.stderr.on('data', (chunk) => {
      stderr += chunk;
    });
    const finish = (code) => {
      if (settled) return;
      settled = true;
      clearTimeout(timer);
      if (hardStop) clearTimeout(hardStop);
      resolve({ code: timedOut ? null : code, stdout, stderr, timedOut });
    };
    const timer = setTimeout(() => {
      timedOut = true;
      killTree(child.pid);
      // taskkill 不可用或子进程不响应时兜底，避免整个验收挂住。
      hardStop = setTimeout(() => finish(null), 3000);
    }, timeoutMs);
    child.on('error', (error) => {
      stderr += `${error.message}\n`;
      finish(null);
    });
    child.on('close', (code) => finish(code));
  });
}

function withTimeout(promise, timeoutMs, label) {
  let timer;
  return new Promise((resolve, reject) => {
    timer = setTimeout(() => {
      const error = new Error(`${label}超时（${timeoutMs}ms）`);
      error.name = 'AcceptTimeout';
      reject(error);
    }, timeoutMs);
    Promise.resolve(promise).then(
      (value) => {
        clearTimeout(timer);
        resolve(value);
      },
      (error) => {
        clearTimeout(timer);
        reject(error);
      },
    );
  });
}

/** 拿一个空闲端口：listen 0 后立刻关闭。 */
function freePort() {
  return new Promise((resolve, reject) => {
    const server = net.createServer();
    server.unref();
    server.once('error', reject);
    server.listen(0, '127.0.0.1', () => {
      const { port } = server.address();
      server.close(() => resolve(port));
    });
  });
}

function portFree(port) {
  return new Promise((resolve) => {
    const server = net.createServer();
    server.unref();
    server.once('error', () => resolve(false));
    server.listen(port, '127.0.0.1', () => server.close(() => resolve(true)));
  });
}

function probePort(port) {
  return new Promise((resolve) => {
    const socket = net.connect({ port, host: '127.0.0.1' });
    const done = (ok) => {
      socket.destroy();
      resolve(ok);
    };
    socket.setTimeout(2000);
    socket.once('connect', () => done(true));
    socket.once('error', () => done(false));
    socket.once('timeout', () => done(false));
  });
}

async function waitPort(port, timeoutMs = DEFAULT_TIMEOUT_MS) {
  const deadline = Date.now() + timeoutMs;
  while (Date.now() < deadline) {
    if (await probePort(port)) return true;
    await sleep(100);
  }
  return false;
}

function timeoutOf(check) {
  return Number.isFinite(check.timeoutMs) && check.timeoutMs > 0 ? check.timeoutMs : DEFAULT_TIMEOUT_MS;
}

async function runOneCheck(ctx, check) {
  if (Array.isArray(check.platforms) && check.platforms.length && !check.platforms.includes(process.platform)) {
    return { status: 'skipped', reason: `平台不匹配（仅支持 ${check.platforms.join('/')}）` };
  }
  const timeoutMs = timeoutOf(check);
  try {
    const result = await withTimeout(Promise.resolve().then(() => check.run(ctx)), timeoutMs, `check ${check.id} `);
    if (result && result.ok === true) return { status: 'passed' };
    // 可选检查（如未声明 budget）由 check 自己说明为什么没测，记 skipped 而不是失败。
    if (result && result.skipped === true) return { status: 'skipped', reason: firstLine(result.reason) };
    return { status: 'failed', reason: firstLine(result && result.reason) || '未通过（run 没有返回 ok:true）' };
  } catch (error) {
    return { status: 'failed', reason: firstLine(error && error.message) };
  }
}

/** checks 是验收的唯一判据：空列表、缺 id、id 重复、缺 run 都是配置错误，直接抛。 */
function assertChecks(checks) {
  if (!Array.isArray(checks) || checks.length === 0) {
    throw new Error('checks 必须是非空数组：没有检查的验收只会假绿');
  }
  const seen = new Set();
  checks.forEach((check, index) => {
    if (!check || typeof check !== 'object') throw new Error(`checks[${index}] 必须是对象`);
    if (typeof check.id !== 'string' || !check.id.trim()) throw new Error(`checks[${index}].id 必须是非空字符串`);
    if (seen.has(check.id)) throw new Error(`check id 重复：${check.id}`);
    seen.add(check.id);
    if (typeof check.run !== 'function') throw new Error(`check ${check.id} 缺 run 函数`);
  });
}

function atomicWrite(file, text) {
  fs.mkdirSync(path.dirname(file), { recursive: true });
  const tmp = `${file}.${process.pid}.${Date.now()}.tmp`;
  fs.writeFileSync(tmp, text);
  fs.renameSync(tmp, file);
}

/** 历史是账本不是判据：写失败只报一行，不改变本次验收结果。 */
function appendHistory(repoRoot, tool, record) {
  const file = path.join(repoRoot, '.cache', 'acceptance', `${tool}.jsonl`);
  try {
    fs.mkdirSync(path.dirname(file), { recursive: true });
    const previous = fs.existsSync(file)
      ? fs.readFileSync(file, 'utf8').split('\n').filter((line) => line.trim())
      : [];
    previous.push(JSON.stringify(record));
    fs.writeFileSync(file, `${previous.slice(-HISTORY_LIMIT).join('\n')}\n`);
  } catch (error) {
    console.error(`历史账本写入失败（不影响本次验收）：${firstLine(error && error.message)}`);
  }
}

/**
 * 依次执行 checks，写 `<projectDir>/build/acceptance.json` 与仓库内历史 jsonl。
 * 返回 `{ record, exitCode }`；不设置 process.exitCode，由项目脚本 / CLI 决定。
 */
export async function runAcceptance({ tool, projectDir, checks, manual = [], screenshots = [] } = {}) {
  if (typeof tool !== 'string' || !tool.trim()) throw new Error('tool 必须是非空字符串');
  if (typeof projectDir !== 'string' || !projectDir.trim()) throw new Error('projectDir 必须是非空字符串');
  assertChecks(checks);
  const abs = path.resolve(projectDir);
  fs.mkdirSync(abs, { recursive: true });
  const info = gitInfo(abs);
  const tmpdirs = [];
  const ctx = {
    platform: process.platform,
    projectDir: abs,
    repoRoot: info.repoRoot,
    exec: (cmd, opts = {}) => execInGroup(cmd, { cwd: abs, ...opts }),
    tmpdir: () => {
      const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'accept-'));
      tmpdirs.push(dir);
      return dir;
    },
    freePort,
    portFree,
    waitPort,
  };
  const startedAt = Date.now();
  const passed = [];
  const failed = [];
  const skipped = [];
  try {
    for (const check of checks) {
      const outcome = await runOneCheck(ctx, check);
      if (outcome.status === 'passed') {
        passed.push(check.id);
        console.log(`通过 ${check.id}`);
      } else if (outcome.status === 'skipped') {
        skipped.push({ id: check.id, reason: outcome.reason });
        console.log(`跳过 ${check.id}：${outcome.reason}`);
      } else {
        failed.push({ id: check.id, reason: outcome.reason });
        console.log(`失败 ${check.id}：${outcome.reason}`);
      }
    }
  } finally {
    for (const dir of tmpdirs) {
      try {
        fs.rmSync(dir, { recursive: true, force: true });
      } catch {}
    }
  }
  const record = {
    version: ACCEPT_VERSION,
    tool: tool.trim(),
    at: new Date().toISOString(),
    commit: info.commit,
    dirty: info.dirty,
    platform: process.platform,
    node: process.version,
    durationMs: Date.now() - startedAt,
    passed,
    failed,
    skipped,
    screenshots: [...screenshots],
    manual: [...manual],
  };
  atomicWrite(path.join(abs, 'build', 'acceptance.json'), `${JSON.stringify(record, null, 2)}\n`);
  appendHistory(info.repoRoot, record.tool, record);
  return { record, exitCode: failed.length === 0 ? 0 : 1 };
}

function recordIssue(record) {
  if (!record || typeof record !== 'object' || Array.isArray(record)) return '记录必须是对象';
  if (record.version !== ACCEPT_VERSION) return `version 必须是 ${ACCEPT_VERSION}`;
  for (const key of ['tool', 'at', 'platform', 'node']) {
    if (typeof record[key] !== 'string' || !record[key].trim()) return `${key} 必须是非空字符串`;
  }
  if (Number.isNaN(Date.parse(record.at))) return 'at 必须是可解析的时间';
  if (!(record.commit === null || typeof record.commit === 'string')) return 'commit 必须是字符串或 null';
  if (!(record.dirty === null || typeof record.dirty === 'boolean')) return 'dirty 必须是布尔或 null';
  if (!Number.isFinite(record.durationMs) || record.durationMs < 0) return 'durationMs 必须是非负有限数';
  if (!isStringArray(record.passed)) return 'passed 必须是字符串数组';
  if (!isEntryArray(record.failed)) return 'failed 必须是 {id, reason} 对象数组';
  if (!isEntryArray(record.skipped)) return 'skipped 必须是 {id, reason} 对象数组';
  if (!isStringArray(record.screenshots)) return 'screenshots 必须是字符串数组';
  if (!isStringArray(record.manual)) return 'manual 必须是字符串数组';
  return null;
}

/** 读并校验 v1 记录：成功 `{record}`，任何问题 `{error}`，不抛错。 */
export function readAcceptance(projectDir) {
  const file = path.join(projectDir, 'build', 'acceptance.json');
  let text;
  try {
    text = fs.readFileSync(file, 'utf8');
  } catch (error) {
    return { error: '没有 build/acceptance.json', missing: error && error.code === 'ENOENT' };
  }
  let record;
  try {
    record = JSON.parse(text);
  } catch (error) {
    return { error: `JSON 解析失败：${firstLine(error && error.message)}` };
  }
  const issue = recordIssue(record);
  return issue ? { error: issue } : { record };
}

/**
 * 历史账本的只读视图：追加顺序是旧→新，返回按新→旧；坏行跳过，不抛错。
 * limit 截的是账本末尾（最近 limit 条），不是文件开头。
 */
export function readAcceptanceHistory(repoRoot, tool, limit = HISTORY_LIMIT) {
  if (typeof repoRoot !== 'string' || !repoRoot.trim()) return [];
  if (typeof tool !== 'string' || !tool.trim()) return [];
  const file = path.join(repoRoot, '.cache', 'acceptance', `${tool}.jsonl`);
  let text;
  try {
    text = fs.readFileSync(file, 'utf8');
  } catch {
    return [];
  }
  const records = [];
  for (const line of text.split('\n')) {
    if (!line.trim()) continue;
    let record;
    try {
      record = JSON.parse(line);
    } catch {
      continue;
    }
    if (recordIssue(record)) continue;
    records.push(record);
  }
  const cap = Number.isInteger(limit) && limit > 0 ? limit : HISTORY_LIMIT;
  return records.slice(-cap).reverse();
}

function shortCommit(commit) {
  return typeof commit === 'string' && commit ? commit.slice(0, 7) : '未知提交';
}

/**
 * 新鲜度唯一实现（02 §4 表）：record 由调用方读好，git 事实由调用方传入。
 * 时间戳比较宁可漏报不误报（时钟回拨 / 同秒提交按未变处理）。
 */
export function staleness({ record, grade, lastChangeCommit = null, lastChangeAt = null, now = Date.now() } = {}) {
  const g = GRADES.has(grade) ? grade : 'B';
  if (!record) {
    return g === 'R'
      ? { state: 'exempt', reason: 'R 档不要求验收' }
      : { state: 'missing', reason: '还没有验收记录' };
  }
  const failed = Array.isArray(record.failed) ? record.failed : [];
  if (failed.length > 0) {
    return {
      state: 'failed',
      reason: `最近一次验收失败 ${failed.length} 项：${failed.map((item) => item.id).join('、')}`,
    };
  }
  if (g === 'R') return { state: 'passed', reason: 'R 档不要求新鲜度' };
  const atMs = Date.parse(record.at);
  const ageDays = Number.isNaN(atMs) ? 0 : Math.max(0, Math.floor((now - atMs) / DAY_MS));
  const lastMs = typeof lastChangeAt === 'string' ? Date.parse(lastChangeAt) : NaN;
  const newer = !Number.isNaN(atMs) && !Number.isNaN(lastMs) && lastMs > atMs;
  const newerReason = `记录后项目又有提交（${shortCommit(lastChangeCommit)}，${lastChangeAt}）`;
  if (g === 'S') {
    if (record.dirty === true) {
      return { state: 'stale', reason: '记录时工作区有未提交改动（S 档要求干净提交后验收）' };
    }
    if (newer) return { state: 'stale', reason: newerReason };
    return { state: 'passed', reason: `新鲜（${ageDays} 天前）` };
  }
  if (g === 'A') {
    if (ageDays > STALE_DAYS.A) return { state: 'stale', reason: `已过期 ${ageDays} 天（A 档 90 天）` };
    if (newer) return { state: 'stale', reason: newerReason };
    return { state: 'passed', reason: `新鲜（${ageDays} 天前）` };
  }
  if (ageDays > STALE_DAYS.B) return { state: 'stale', reason: `已过期 ${ageDays} 天（B 档 180 天）` };
  return { state: 'passed', reason: `新鲜（${ageDays} 天前）` };
}

/**
 * 读记录 + 判新鲜度的组合：只补「未声明 / 没有记录 / 记录损坏」三种 reason，
 * 其余规则一律来自 staleness()，不在这里复制。
 */
export function acceptanceOf({ projectDir, grade, declared, lastChangeCommit = null, lastChangeAt = null, now = Date.now() }) {
  const read = readAcceptance(projectDir);
  const record = read.error ? null : read.record;
  if (!record && grade === 'R') return { state: 'exempt', reason: 'R 档不要求验收', record: null };
  if (!declared) return { state: 'missing', reason: '未声明 commands.accept', record: null };
  if (read.missing) return { state: 'missing', reason: '已声明但还没有验收记录', record: null };
  if (read.error) return { state: 'missing', reason: `记录损坏：${read.error}`, record: null };
  if (!record) return { state: 'missing', reason: '已声明但还没有验收记录', record: null };
  return { ...staleness({ record, grade, lastChangeCommit, lastChangeAt, now }), record };
}
