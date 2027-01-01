'use strict';
// The project of the checkout a start-issue helper runs in, and where this computer's queue state and board live.

const fs = require('fs');
const path = require('path');
const { execFileSync } = require('child_process');

const read = (file, args) => execFileSync(file, args, { encoding: 'utf8', windowsHide: true }).trim();

function currentProject() {
  const root = read('git', ['rev-parse', '--show-toplevel']);
  const repository = (/github\.com[:/]([\w.-]+\/[\w.-]+?)(?:\.git)?$/.exec(read('git', ['remote', 'get-url', 'origin'])) || [])[1];
  if (!repository) throw new Error('This checkout has no GitHub origin.');
  const queue = JSON.parse(read('afkmode', ['config', '--json', '--section', 'queue', '--project', root])) || {};
  const expand = (dir) => dir.replace(/%([^%]+)%/g, (all, name) => process.env[name] ?? all);
  const sharedState = process.env.AGENT_QUEUE_SHARED_STATE || (queue.SharedState ? expand(queue.SharedState) : path.join(process.env.LOCALAPPDATA, 'AgentQueue'));
  // One board serves every project on this computer, so where it last ran comes before this project's own setting.
  let last = 0;
  try { last = Number(fs.readFileSync(path.join(sharedState, 'dashboard', 'port'), 'utf8')); } catch (e) { /* never ran */ }
  return { root, repository, sharedState, port: last || queue.Dashboard?.Port || 8765 };
}

// The thread that runs this command. Antigravity first: started from a Claude thread, its commands carry both ids.
function currentThread() {
  const antigravity = process.env.ANTIGRAVITY_CONVERSATION_ID;
  return { antigravity: !!antigravity, session: antigravity || process.env.CLAUDE_CODE_SESSION_ID || '' };
}

module.exports = { currentProject, currentThread };
