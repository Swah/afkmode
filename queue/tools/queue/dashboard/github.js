'use strict';
// GitHub access of the board (board.js), as the queue's own account (queue.GitHubUser) whatever `gh auth
// switch` last selected. The stored token is read from GitHub CLI into this process's memory and handed to
// gh in its environment: never logged, written to a file, put on a command line or sent to the page.

const fs = require('fs');
const { execFile } = require('child_process');

const REPO = /^[\w.-]+\/[\w.-]+$/;
const USER = /^[A-Za-z0-9][A-Za-z0-9_-]{0,99}$/;
const SETTINGS_MS = 5 * 60000;
const BLOCKED = ['agent:blocked', 'agent:infra-blocked', 'agent:source-failed', 'agent:needs-human-validation'];

const tokens = new Map();
const settingsCache = new Map();

function run(file, args, { env = {}, input = null, cwd, timeout = 45000, encoding = 'utf8' } = {}) {
  return new Promise((resolve, reject) => {
    const child = execFile(file, args, { cwd, timeout, windowsHide: true, maxBuffer: 64 * 1024 * 1024, encoding, env: { ...process.env, GH_PROMPT_DISABLED: '1', ...env } },
      (error, stdout, stderr) => {
        if (!error) return resolve(stdout);
        const why = error.code === 'ENOENT' ? `${file} is not on PATH` : error.killed ? `${file} timed out` : String(stderr || error.message).trim().split('\n')[0];
        const secret = env.GH_TOKEN;
        return reject(new Error(secret ? why.split(secret).join('***') : why));
      });
    child.stdin.on('error', () => { /* it ended before reading its input */ });
    child.stdin.end(input === null ? undefined : input);
  });
}

// The queue settings the board needs, from afkmode's own resolver (the layers the watcher reads).
async function settings(project) {
  const cached = settingsCache.get(project.id);
  if (cached && Date.now() - cached.at < SETTINGS_MS) return cached.value;
  const raw = JSON.parse(await run('afkmode', ['config', '--json', '--section', 'queue', '--project', project.projectRoot])) || {};
  const repository = project.repository;
  if (!REPO.test(repository)) throw new Error('this project has no GitHub repository');
  const user = String(raw.GitHubUser || '').trim();
  if (!USER.test(user)) throw new Error('queue.GitHubUser is not set');
  const value = {
    repository, user,
    trusted: [...new Set([repository.split('/')[0], ...[].concat(raw.TrustedAuthors || [])].map((x) => String(x).trim().replace(/^@/, '').toLowerCase()).filter(Boolean))],
    titlePrefix: String(raw.TitlePrefix || '[agent-task]'),
    marker: `<!-- ${(raw.Project && raw.Project.MarkerPrefix) || 'agent-queue'}`,
    branch: String(raw.DefaultBranch || ''),
  };
  settingsCache.set(project.id, { at: Date.now(), value });
  return value;
}

async function token(s) {
  if (!tokens.has(s.user)) tokens.set(s.user, (await run('gh', ['auth', 'token', '--hostname', 'github.com', '--user', s.user])).trim());
  return tokens.get(s.user);
}

async function gh(s, args, input = null, encoding = 'utf8') {
  const secret = await token(s);
  try { return await run('gh', args, { env: { GH_TOKEN: secret }, input, encoding }); }
  catch (e) { if (/\b401\b|bad credentials/i.test(e.message)) tokens.delete(s.user); throw e; }
}

// ---- Images in issues ----------------------------------------------------------------------------

const ATTACHMENT = /^https:\/\/github\.com\/(?:user-attachments\/assets|[\w.-]+\/[\w.-]+\/assets\/\d+)\/[0-9a-f-]{36}$/i;
const IMAGE_BYTES = 25 * 1024 * 1024;

// A file of the project's own repository: { path, ref } candidates (a branch name may contain slashes).
function repositoryFile(s, url) {
  let u; try { u = new URL(url); } catch (e) { return []; }
  const parts = u.pathname.split('/').slice(1).map((x) => { try { return decodeURIComponent(x); } catch (e) { return ''; } });
  const raw = u.hostname === 'raw.githubusercontent.com';
  if (u.protocol !== 'https:' || !(raw || (u.hostname === 'github.com' && ['blob', 'raw'].includes(parts[2])))) return [];
  if (parts.slice(0, 2).join('/').toLowerCase() !== s.repository.toLowerCase() || parts.some((x) => !x || x === '.' || x === '..')) return [];
  const rest = parts.slice(raw ? 2 : 3);
  return [1, 2, 3].filter((n) => rest.length > n).map((n) => ({ ref: rest.slice(0, n).join('/'), path: rest.slice(n).join('/') }));
}

const imageAllowed = (s, url) => ATTACHMENT.test(url) || repositoryFile(s, url).length > 0;

// By its first bytes, never by its name or the sender's word: only these are ever served as images.
function imageType(b) {
  if (b.subarray(0, 4).toString('hex') === '89504e47') return 'image/png';
  if (b.subarray(0, 3).toString('hex') === 'ffd8ff') return 'image/jpeg';
  if (/^GIF8[79]a/.test(b.subarray(0, 6).toString('latin1'))) return 'image/gif';
  if (b.subarray(0, 4).toString('latin1') === 'RIFF' && b.subarray(8, 12).toString('latin1') === 'WEBP') return 'image/webp';
  return '';
}

async function image(s, url) {
  let data = null;
  if (ATTACHMENT.test(url)) {
    // GitHub answers with a signed link on its storage host; the token goes to github.com only.
    const first = await fetch(url, { headers: { authorization: `Bearer ${await token(s)}` }, redirect: 'manual', signal: AbortSignal.timeout(30000) });
    const next = first.headers.get('location');
    const res = next ? await fetch(new URL(next, url), { signal: AbortSignal.timeout(30000) }) : first;
    if (!res.ok || Number(res.headers.get('content-length')) > IMAGE_BYTES) throw new Error('GitHub did not return this image');
    data = Buffer.from(await res.arrayBuffer());
  } else {
    for (const f of repositoryFile(s, url)) {
      const file = f.path.split('/').map(encodeURIComponent).join('/');
      try { data = await gh(s, ['api', '-H', 'Accept: application/vnd.github.raw', `repos/${s.repository}/contents/${file}?ref=${encodeURIComponent(f.ref)}`], null, 'buffer'); break; }
      catch (e) { /* another split of branch and path */ }
    }
  }
  const type = data && data.length <= IMAGE_BYTES ? imageType(data) : '';
  if (!type) throw new Error('not an image the board can show');
  return { data, type };
}

// A file of this computer, by the same rules.
function localImage(file) {
  if (fs.statSync(file).size > IMAGE_BYTES) throw new Error('the image is too large');
  const data = fs.readFileSync(file), type = imageType(data);
  if (!type) throw new Error('not an image the board can show');
  return { data, type };
}

const names = (issue) => (issue.labels || []).map((l) => l.name);
const LIST = 'number,title,labels,author,createdAt,updatedAt,closedAt,stateReason,body';

async function openIssues(s) {
  return JSON.parse(await gh(s, ['issue', 'list', '--repo', s.repository, '--state', 'open', '--limit', '300', '--json', LIST]));
}

async function closedIssues(s, sinceDays) {
  const since = new Date(Date.now() - sinceDays * 86400000).toISOString().slice(0, 10);
  return JSON.parse(await gh(s, ['issue', 'list', '--repo', s.repository, '--state', 'closed', '--limit', '60', '--search', `closed:>=${since} sort:updated-desc`, '--json', LIST]));
}

async function issue(s, number) {
  return JSON.parse(await gh(s, ['issue', 'view', String(number), '--repo', s.repository, '--json', 'number,title,state,body,labels,author,createdAt,closedAt,comments,url']));
}

const comment = (s, number, text) => gh(s, ['issue', 'comment', String(number), '--repo', s.repository, '--body-file', '-'], text);

async function labels(s, number, { add = [], remove = [] }) {
  const args = [...add.flatMap((l) => ['--add-label', l]), ...remove.flatMap((l) => ['--remove-label', l])];
  if (args.length) await gh(s, ['issue', 'edit', String(number), '--repo', s.repository, ...args]);
}

const close = (s, number) => gh(s, ['issue', 'close', String(number), '--repo', s.repository, '--reason', 'completed']);
const reopen = (s, number) => gh(s, ['issue', 'reopen', String(number), '--repo', s.repository]);

// Make an issue one the watcher admits, then label it agent:ready last (README.md, "Writing a task").
async function queue(s, item, difficulty) {
  const metadata = (/```ya?ml\s*\r?\n([\s\S]*?)\r?\n```/.exec(item.body || '') || [])[1] ?? (item.body || '');
  const args = [];
  let body = null;
  if (!item.title.startsWith(s.titlePrefix)) args.push('--title', `${s.titlePrefix} ${item.title}`);
  if (!/^queue_schema:[ \t]*['"]?[12]\b/m.test(metadata)) {
    // The engine reads the first yaml block, so this one goes on top.
    const block = ['queue_schema: 1', 'priority: 50', `difficulty: ${difficulty}`, 'agent: any', 'run_tests: true', 'depends_on: []', ...(s.branch ? [`target_branch: "${s.branch}"`] : [])];
    body = `\`\`\`yaml\n${block.join('\n')}\n\`\`\`\n\n${item.body || ''}`;
    args.push('--body-file', '-');
  }
  if (args.length) await gh(s, ['issue', 'edit', String(item.number), '--repo', s.repository, ...args], body);
  const have = names(item);
  await labels(s, item.number, { add: ['agent:ready'], remove: [...BLOCKED, 'agent:manual'].filter((l) => have.includes(l)) });
}

module.exports = { settings, openIssues, closedIssues, issue, comment, labels, close, reopen, queue, names, image, localImage, imageAllowed, BLOCKED };
