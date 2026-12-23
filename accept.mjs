#!/usr/bin/env node
/**
 * soul-clip 验收：检查当前平台产物、CLI JSON 数据流与 MCP 工具清单。
 * GUI 的辅助功能、安全输入与真实来源排除仍按 manual 项人工确认。
 */
import fs from 'node:fs';
import path from 'node:path';
import { spawnSync } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { runAcceptance } from '../kit/accept.mjs';
import { validateProject } from '../kit/contract.mjs';

const here = path.dirname(fileURLToPath(import.meta.url));
const manifest = JSON.parse(fs.readFileSync(path.join(here, 'project.json'), 'utf8'));
const project = { dir: 'soul-clip', abs: here, manifest };
const windows = process.platform === 'win32';
const darwin = process.platform === 'darwin';

const paths = darwin
  ? {
      gui: path.join(here, 'macos/build/SoulClip.app/Contents/MacOS/soul-clip'),
      cli: path.join(here, 'macos/build/SoulClip.app/Contents/MacOS/soul-clip-cli'),
      mcp: path.join(here, 'macos/build/SoulClip.app/Contents/MacOS/soul-clip-mcp'),
      plist: path.join(here, 'macos/build/SoulClip.app/Contents/Info.plist'),
    }
  : {
      gui: path.join(here, 'windows/target/release/soul-clip.exe'),
      cli: path.join(here, 'windows/target/release/soul-clip-cli.exe'),
      mcp: path.join(here, 'mcp/target/release/soul-clip-mcp.exe'),
    };

function run(command, args, options = {}) {
  return spawnSync(command, args, {
    cwd: here,
    encoding: 'utf8',
    timeout: options.timeout ?? 30000,
    windowsHide: true,
    env: { ...process.env, ...(options.env ?? {}) },
  });
}

function output(result) {
  return `${result.stdout || ''}${result.stderr || ''}`.trim();
}

function parseJson(text, label) {
  try {
    return JSON.parse(text);
  } catch (error) {
    throw new Error(`${label} 不是合法 JSON：${String(error.message).slice(0, 120)}`);
  }
}

function existsNonEmpty(file) {
  try {
    return fs.statSync(file).size > 0;
  } catch {
    return false;
  }
}

const checks = [
  {
    id: 'contract-valid',
    run: async () => {
      const issues = validateProject(project);
      return issues.length === 0 ? { ok: true } : { ok: false, reason: issues.join('；') };
    },
  },
  {
    id: 'build-artifacts',
    platforms: ['darwin', 'win32'],
    run: async () => {
      if (!darwin && !windows) {
        return { skipped: true, reason: `当前平台 ${process.platform} 未声明` };
      }
      const missing = Object.entries(paths)
        .filter(([key, value]) => key !== 'plist' && !existsNonEmpty(value))
        .map(([key]) => key);
      if (missing.length) {
        return { ok: false, reason: `缺少构建产物：${missing.join('、')}（先运行当前平台 build）` };
      }
      if (darwin) {
        const plist = fs.readFileSync(paths.plist, 'utf8');
        if (!plist.includes('soulclip') || !plist.includes('CFBundleURLSchemes')) {
          return { ok: false, reason: 'Info.plist 未声明 soulclip URL scheme' };
        }
      }
      return { ok: true };
    },
  },
  {
    id: 'cli-flow',
    platforms: ['darwin', 'win32'],
    run: async (ctx) => {
      const dataDir = ctx.tmpdir();
      const env = { SOUL_APP_DATA_DIR: dataDir };
      const runCli = (args) => run(paths.cli, [...args, '--json'], { env });
      const token = `clip-${process.pid}-${Date.now()}`;

      const status = runCli(['status']);
      if (status.status !== 0) {
        return { ok: false, reason: `status 失败：${output(status)}` };
      }
      const statusReport = parseJson(status.stdout, 'status');
      if (statusReport.version !== 1 || statusReport.app !== 'soul 粘贴板') {
        return { ok: false, reason: 'status 报告缺少 version=1 或应用名' };
      }

      const put = runCli(['put', '--text', token]);
      if (put.status !== 0) {
        return { ok: false, reason: `put 失败：${output(put)}` };
      }
      const putReport = parseJson(put.stdout, 'put');
      const firstId = putReport.item?.id;
      if (!Number.isInteger(firstId) || putReport.item?.kind !== 'text') {
        return { ok: false, reason: 'put 报告没有返回新文本条目 id' };
      }

      const list = parseJson(runCli(['list']).stdout, 'list');
      if (list.version !== 1 || !list.items.some((item) => item.id === firstId)) {
        return { ok: false, reason: 'list 没找到刚写入的条目' };
      }

      const search = parseJson(runCli(['search', token]).stdout, 'search');
      if (!search.items.some((item) => item.id === firstId)) {
        return { ok: false, reason: 'search 没找到刚写入的条目' };
      }

      const detail = parseJson(runCli(['get', String(firstId)]).stdout, 'get');
      if (detail.item?.text !== token) {
        return { ok: false, reason: 'get 返回的文本与 put 不一致' };
      }

      const pin = runCli(['pin', String(firstId)]);
      if (pin.status !== 0 || parseJson(pin.stdout, 'pin').item?.pinned !== true) {
        return { ok: false, reason: 'pin 没有固定条目' };
      }

      const secondToken = `${token}-second`;
      const secondPut = runCli(['put', '--text', secondToken]);
      if (secondPut.status !== 0) {
        return { ok: false, reason: `第二次 put 失败：${output(secondPut)}` };
      }
      const secondId = parseJson(secondPut.stdout, 'put-second').item?.id;

      const clear = runCli(['clear', '--yes']);
      if (clear.status !== 0) {
        return { ok: false, reason: `clear 失败：${output(clear)}` };
      }
      const afterClear = parseJson(runCli(['list']).stdout, 'list-after-clear');
      if (!afterClear.items.some((item) => item.id === firstId && item.pinned === true)) {
        return { ok: false, reason: 'clear 误删了固定条目' };
      }
      if (afterClear.items.some((item) => item.id === secondId)) {
        return { ok: false, reason: 'clear 没有删除未固定条目' };
      }

      const unpin = runCli(['unpin', String(firstId)]);
      if (unpin.status !== 0 || parseJson(unpin.stdout, 'unpin').item?.pinned !== false) {
        return { ok: false, reason: 'unpin 没有取消固定' };
      }
      const deleteReport = runCli(['delete', String(firstId)]);
      if (deleteReport.status !== 0 || parseJson(deleteReport.stdout, 'delete').deleted !== true) {
        return { ok: false, reason: 'delete 没有删除条目' };
      }
      const afterDelete = parseJson(runCli(['list']).stdout, 'list-after-delete');
      if (afterDelete.items.some((item) => item.id === firstId)) {
        return { ok: false, reason: 'delete 后条目仍然存在' };
      }

      const pause = runCli(['pause', '--for', '15m']);
      const pauseReport = parseJson(pause.stdout, 'pause');
      if (pause.status !== 0 || pauseReport.paused !== true) {
        return { ok: false, reason: 'pause 没有进入暂停' };
      }
      const pausedStatus = parseJson(runCli(['status']).stdout, 'status-paused');
      if (pausedStatus.paused !== true) {
        return { ok: false, reason: 'status 没反映暂停状态' };
      }
      const resume = runCli(['resume']);
      if (resume.status !== 0 || parseJson(resume.stdout, 'resume').paused !== false) {
        return { ok: false, reason: 'resume 没有恢复' };
      }

      return { ok: true };
    },
  },
  {
    id: 'mcp-tools',
    platforms: ['darwin', 'win32'],
    run: async () => {
      const result = run(paths.mcp, ['--mcp-list']);
      if (result.status !== 0) {
        return { ok: false, reason: `--mcp-list 失败：${output(result)}` };
      }
      const tools = parseJson(result.stdout, 'mcp-list');
      if (!Array.isArray(tools)) {
        return { ok: false, reason: '--mcp-list 必须返回工具对象数组' };
      }
      const expected = [
        'soulclip_status',
        'soulclip_list',
        'soulclip_search',
        'soulclip_get',
        'soulclip_put',
        'soulclip_pin',
        'soulclip_delete',
        'soulclip_clear',
        'soulclip_pause',
        'soulclip_resume',
        'soulclip_open',
      ].sort();
      const actual = tools
        .map((tool) => tool?.name)
        .filter((name) => typeof name === 'string')
        .sort();
      if (
        actual.length !== expected.length ||
        actual.some((name, index) => name !== expected[index])
      ) {
        return {
          ok: false,
          reason: `MCP 工具集合不一致（期望 ${expected.join('、')}；实际 ${actual.join('、')}）`,
        };
      }
      const schemaKeys = (name) => {
        const tool = tools.find((item) => item?.name === name);
        return Object.keys(tool?.inputSchema?.properties ?? {});
      };
      const putKeys = schemaKeys('soulclip_put');
      if (!putKeys.includes('filePath') || putKeys.includes('file_path')) {
        return { ok: false, reason: 'soulclip_put schema 必须使用 filePath（不能用 file_path）' };
      }
      const pauseKeys = schemaKeys('soulclip_pause');
      if (!pauseKeys.includes('untilRestart') || pauseKeys.includes('until_restart')) {
        return {
          ok: false,
          reason: 'soulclip_pause schema 必须使用 untilRestart（不能用 until_restart）',
        };
      }
      return { ok: true };
    },
  },
];

const manual = [
  'macOS 真机：授予/撤销辅助功能后验证自动粘贴与写回剪贴板降级',
  'macOS 真机：开启安全输入后打开面板，确认不显示历史且不记录',
  'macOS 真机：1Password 等密码管理器复制不进历史；排除名单与暂停态生效',
  'macOS 真机：⌘⇧V 打开 nonactivatingPanel、Esc 关闭后原前台 app 保持焦点；面板出现在鼠标所在屏',
  'macOS 真机：截图/图片粘贴到 Keynote 或备忘录，菜单栏暂停/恢复/清空入口',
  'Windows 真机：托盘打开面板、无边框面板回收键盘焦点、Ctrl+Shift+V 与 Ctrl+Enter 纯文本粘贴',
  'Windows 真机：发送方密码管理器标记、排除名单、暂停态不落盘；SendInput 失败时降级提示',
  'Windows 真机：Esc/×/热键/托盘隐藏后回到打开前窗口；无可用目标时粘贴保留面板并提示；托盘清空先确认',
  'Windows 真机：面板收到后台事件（焦点请求、历史变化、粘贴失败与 toast）',
  '两端：soulclip://?q= 唤起并预填搜索；CLI/MCP 的 open 与 reveal 只弹出一个面板并选中目标条目',
  '两端：真实 app 图标缓存与首字母回退（图标提取失败时）',
];

const { exitCode } = await runAcceptance({
  tool: 'soul-clip',
  projectDir: here,
  checks,
  manual,
});
process.exitCode = exitCode;
