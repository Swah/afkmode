'use strict';

// Agent pre-launch policy; host gates validate structured arguments separately.
// This guards known accidental launches, not arbitrary generated code.
// The project may name its own launcher (Project.LaunchGuidance, passed in AGENT_QUEUE_LAUNCH_GUIDANCE).
const GUIDANCE = (process.env.AGENT_QUEUE_LAUNCH_GUIDANCE || '').trim()
  || 'Run the engine with --headless --audio-driver Dummy for unattended checks.';
const REASON = 'Queued Godot launches require --headless before --, with no display-driver override. ' + GUIDANCE;

function unsafeLaunch(command) {
  // Split shell statements: a safe invocation must not bless a later unsafe one.
  // Quoted regex alternation/file text is not a shell pipeline.
  const statements = [];
  let start = 0, quote = '';
  for (let i = 0; i < command.length; i++) {
    const char = command[i];
    if (char === '`' || (char === '\\' && quote === '"')) { i++; continue; }
    if (quote) { if (char === quote) quote = ''; continue; }
    if (char === '"' || char === "'") { quote = char; continue; }
    if (/[;\r\n|&]/.test(char)) { statements.push(command.slice(start, i)); start = i + 1; }
  }
  statements.push(command.slice(start));
  return statements.some(part => {
    // Exempt only this statement, never a later launch in the same tool call.
    if (/^\s*(rg|git\s+(status|diff|log)|Get-Content|Get-ChildItem|Get-Item|Select-String|cat|head|tail)\b/i.test(part)) return false;
    // Nested shell strings and exec code can themselves contain several launches.
    // Be conservative for executable statements while keeping quoted search data readable.
    return part.split(/[;\r\n|&]/).some(part => {
    const refused = (process.env.AGENT_QUEUE_REFUSED_COMMANDS || '').replace(/^\(\?i\)/, '');
    if (refused && new RegExp(refused, 'i').test(part)) return true;
    if (!/(?:godot(?:_v[^\s'"/\\]+)?(?:\.exe|\.ps1)?)(?=[\s'"`]|$)/i.test(part)) return false;
    const engineArgs = part.replace(/["'`]/g, '').split(/\s--(?:\s|$)/)[0];
    return !/(?:^|[\s'"`])--headless(?=[\s'"`]|$)/.test(engineArgs)
      || /--display-driver\b/i.test(engineArgs);
    });
  });
}

const PATH_REASON = 'This path is outside what a queued task may read or write '
  + '(local-only data, private repositories, credentials or agent account homes, per WorkerDeniedPaths). '
  + 'Ask the owner in the result instead.';

const SHELL_TOOL = /^(Bash|PowerShell|exec_command|shell_command|run_shell_command|run_command|exec)$/i;

const HOST_REASON = 'The queue host owns git and GitHub: commit, branch, history and issue or pull request '
  + 'commands are refused. Leave your changes in the working tree; the host stages, checks and commits them.';
const SANDBOX_REASON = 'Queue worker commands must run inside the terminal sandbox.';
// git with any global options (-C <dir>, -c <k=v>, --flag[=v]) before a subcommand that changes the
// repository's history, index or branches; gh issue/pr. Read-only git (status, diff, log, show) passes.
const HOST_COMMAND = new RegExp(String.raw`(?:^|[\s"'\x60(&;|\\/])(?:git(?:\.exe)?["']?(?:\s+(?:-[Cc]\s+\S+|--?[\w-]+(?:=\S+)?))*\s+`
  + String.raw`(?:add|commit|push|pull|reset|rebase|merge|checkout|switch|restore|stash|cherry-pick|clean)`
  + String.raw`|gh(?:\.exe)?["']?\s+(?:issue|pr))(?=$|[\s"'\x60;|&)])`, 'i');

// True when a shell command runs one of the host's git or GitHub operations.
function hostCommand(command) {
  return HOST_COMMAND.test(String(command));
}

function normalize(text) {
  // JSON-escaped backslashes first, then every separator as '/'.
  return String(text).replace(/\\\\/g, '\\').replace(/\\/g, '/').toLowerCase();
}

// True when the text names one of the denied paths (WorkerDeniedPaths).
function deniedPath(text, denied) {
  const haystack = normalize(text);
  return (denied || []).some(entry => {
    const needle = normalize(entry).replace(/\/+$/, '');
    if (!needle) return false;
    let at = haystack.indexOf(needle);
    while (at >= 0) {
      // A prefix of a longer name (".../local-notes") is not the denied folder itself.
      const next = haystack.charAt(at + needle.length);
      if (next === '' || next === '/' || /["'`\s,;)\]}]/.test(next)) return true;
      at = haystack.indexOf(needle, at + 1);
    }
    return false;
  });
}

// The whole pre-tool decision: '' to allow, or the reason to deny. hostCommands: also refuse the host's
// git and GitHub commands (Antigravity, whose session deny rules do not match by prefix on Windows).
function decide(event, denied, { hostCommands = false } = {}) {
  // Antigravity sends the call as toolCall {name, args}; its shell tool takes CommandLine.
  const call = event.toolCall || {};
  const tool = String(event.tool_name || call.name || '').split(/\.|__/).pop();
  const input = event.tool_input || event.toolInput || call.args || {};
  const text = typeof input === 'string' ? input : JSON.stringify(input);
  if (deniedPath(text, denied)) return PATH_REASON;
  // apply_patch also uses a field named command in Codex. Its contents are file
  // data, not a launch: allow agents to edit/audit even the unsafe examples.
  if (!SHELL_TOOL.test(tool)) return '';
  if (hostCommands && input.BypassSandbox === true) return SANDBOX_REASON;
  const command = typeof input === 'string' ? input : (input.command || input.cmd || input.code || input.CommandLine || '');
  if (typeof command === 'string' && unsafeLaunch(command)) return REASON;
  if (hostCommands && typeof command === 'string' && hostCommand(command)) return HOST_REASON;
  return '';
}

module.exports = { unsafeLaunch, deniedPath, hostCommand, decide, REASON, PATH_REASON, HOST_REASON };
