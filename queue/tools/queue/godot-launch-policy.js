'use strict';

const path = require('path');

// Agent pre-launch policy; host gates validate structured arguments separately.
// It judges the program each shell statement runs, never text that merely mentions Godot or a
// launcher: search patterns, heredoc and here-string data, comments, file names and the arguments of
// other programs pass. Nested shell code is followed (bash -c, pwsh -Command/-EncodedCommand/-File,
// cmd /c, Invoke-Expression, Start-Process, $(...), a heredoc fed to a shell), and so is inline
// Python/Node code that starts a process named godot (a process API named only in that code's strings
// or comments is text, and so is prose that begins with the engine's name). This guards known
// accidental launches, not arbitrary generated code or scripts on disk.
// The project may name its own launcher (Project.LaunchGuidance, passed in AGENT_QUEUE_LAUNCH_GUIDANCE).
const GUIDANCE = (process.env.AGENT_QUEUE_LAUNCH_GUIDANCE || '').trim()
  || 'Run the engine with --headless --audio-driver Dummy for unattended checks.';
const REASON = 'Queued Godot launches require --headless before --, with no display-driver override. ' + GUIDANCE;
const UNBOUNDED_REASON = 'A Godot script or scene needs a time limit: one that hits an error before quit() never exits. '
  + `Put the runner before the same command: node "${path.join(__dirname, 'run-godot.js').replace(/\\/g, '/')}" [--timeout=SECONDS] `
  + '<launcher> --headless ... It stops Godot soon after a script error (default limit 90 s).';
const REFUSED_REASON = 'The project refuses this command in queued tasks (Project.RefusedCommands). ' + GUIDANCE;

const GODOT = /^godot\d*(?:_v[^/\\]*)?(?:\.(?:exe|ps1|cmd|bat|sh|x86_64))?$/i;
const SHELLS = /^(?:bash|sh|zsh|dash|ksh)$/;
const POWERSHELLS = /^(?:pwsh|powershell)$/;
const INTERPRETERS = /^(?:python[\d.]*|pythonw|py|node)$/;
// Words that run the next word: prefixes, control keywords, the cmd/PowerShell dot-source and call.
const PREFIXES = /^(?:\.|call|exec|nohup|time|command|builtin|sudo|env|nice|timeout|xargs|if|then|else|elif|do|while|until|!)$/;
const PROCESS_API = /\b(?:subprocess|Popen|os\.(?:system|popen|spawn\w*|exec\w*)|child_process|spawn(?:Sync)?|exec(?:File)?(?:Sync)?)\b/;

const leafOf = word => String(word).replace(/[)}\];,]+$/, '').split(/[\\/]/).pop();
const programOf = word => leafOf(word).toLowerCase().replace(/\.exe$/, '');
const quoteArg = arg => (/[\s'"]/.test(arg) || arg === '' ? `"${arg.replace(/"/g, '\\"')}"` : arg);
const joinArgs = args => args.map(quoteArg).join(' ');
// One argument is itself the code (cmd /c "a b"); several are re-joined as a command line.
const joinCode = args => (args.length === 1 ? args[0] : joinArgs(args));

// Index of the ')' closing the '(' at `open`, skipping quoted text.
function closeParen(text, open) {
  let depth = 0, quote = '';
  for (let i = open; i < text.length; i++) {
    const c = text[i];
    if (quote) { if (c === quote) quote = ''; continue; }
    if (c === '"' || c === "'") quote = c;
    else if (c === '(') depth++;
    else if (c === ')' && --depth === 0) return i;
  }
  return text.length;
}

// Splits a shell command into statements of words. flavor: 'posix' (Bash), 'ps' (PowerShell) or ''
// (unknown: either). Statements end at ; | & { } and line breaks outside quotes. Comments are dropped,
// a heredoc body stays data attached to its statement (`body`), a here-string is one word, and command
// substitutions are kept as nested code (`subs`).
function parse(command, flavor) {
  const posix = flavor !== 'ps', ps = flavor !== 'posix';
  const n = command.length;
  const statements = [], heredocs = [];
  let current = { start: 0, words: [], body: '', subs: [] };
  let word = null;
  const append = (text, at) => { if (!word) word = { text: '', start: at - current.start }; word.text += text; };
  const endWord = () => { if (word) current.words.push(word); word = null; };
  const endStatement = at => {
    endWord();
    current.raw = command.slice(current.start, at);
    statements.push(current);
    current = { start: at + 1, words: [], body: '', subs: [] };
  };
  const substitution = (open, at) => {
    const close = closeParen(command, open);
    current.subs.push(command.slice(open + 1, close));
    append(command.slice(at, close + 1), at);
    return close + 1;
  };
  let i = 0;
  while (i < n) {
    const c = command[i], next = command[i + 1] || '';
    if (c === '\n' && heredocs.length) {
      endStatement(i);
      i++;
      for (const doc of heredocs.splice(0)) {
        const lines = [];
        while (i < n) {
          const eol = command.indexOf('\n', i) < 0 ? n : command.indexOf('\n', i);
          const line = command.slice(i, eol).replace(/\r$/, '');
          i = eol + 1;
          if ((doc.strip ? line.replace(/^\t+/, '') : line) === doc.delimiter) break;
          lines.push(line);
        }
        doc.statement.body += lines.join('\n') + '\n';
      }
      current.start = i;
      continue;
    }
    if (/[;\r\n|&{}]/.test(c)) { endStatement(i); i++; continue; }
    if (/\s/.test(c)) { endWord(); i++; continue; }
    if (c === '#' && !word) { while (i < n && command[i] !== '\n') i++; continue; }
    if (ps && c === '<' && next === '#') { const end = command.indexOf('#>', i + 2); i = end < 0 ? n : end + 2; continue; }
    if (posix && c === '<' && next === '<' && command[i + 2] !== '<') {
      const m = /^<<(-?)[ \t]*(?:'([^'\n]*)'|"([^"\n]*)"|\\?([^\s;|&<>()'"]+))/.exec(command.slice(i));
      if (m) {
        endWord();
        heredocs.push({ strip: m[1] === '-', delimiter: m[2] ?? m[3] ?? m[4], statement: current });
        i += m[0].length;
        continue;
      }
    }
    if (ps && c === '@' && (next === "'" || next === '"') && /^\r?\n/.test(command.slice(i + 2, i + 4))) {
      const close = command.indexOf('\n' + next + '@', i + 2);
      append(command.slice(i + 2, close < 0 ? n : close).replace(/^\r?\n/, '').replace(/\r$/, ''), i);
      i = close < 0 ? n : close + 3;
      continue;
    }
    if (c === '$' && next === '(') { i = substitution(i + 1, i); continue; }
    if (c === '$' && next === '{') { const close = command.indexOf('}', i); append(command.slice(i, close < 0 ? n : close + 1), i); i = close < 0 ? n : close + 1; continue; }
    if (flavor === 'posix' && c === '`') {
      const close = command.indexOf('`', i + 1) < 0 ? n : command.indexOf('`', i + 1);
      current.subs.push(command.slice(i + 1, close));
      append(command.slice(i, close + 1), i);
      i = close + 1;
      continue;
    }
    if ((flavor === 'posix' && c === '\\') || (ps && c === '`')) {
      if (next !== '\n' && next !== '\r') append(next, i);
      i += next === '\r' && command[i + 2] === '\n' ? 3 : 2;
      continue;
    }
    if (flavor === '' && c === '\\' && (next === '\n' || next === '\r')) { i += next === '\r' ? 3 : 2; continue; }
    if (c === "'") {
      let j = i + 1, text = '';
      while (j < n) {
        if (command[j] === "'") { if (ps && command[j + 1] === "'") { text += "'"; j += 2; continue; } break; }
        text += command[j++];
      }
      append(text, i);
      i = j + 1;
      continue;
    }
    if (c === '"') {
      let j = i + 1, text = '';
      while (j < n && command[j] !== '"') {
        const ch = command[j], after = command[j + 1] || '';
        if (ch === '$' && after === '(') { const close = closeParen(command, j + 1); current.subs.push(command.slice(j + 2, close)); text += command.slice(j, close + 1); j = close + 1; continue; }
        if (flavor === 'posix' && ch === '`') {
          const close = command.indexOf('`', j + 1) < 0 ? n : command.indexOf('`', j + 1);
          current.subs.push(command.slice(j + 1, close));
          text += command.slice(j, close + 1);
          j = close + 1;
          continue;
        }
        if (ps && ch === '`' && after) { text += after; j += 2; continue; }
        if (posix && ch === '\\' && /[\\"$`\n]/.test(after)) { if (after !== '\n') text += after; j += 2; continue; }
        text += ch;
        j++;
      }
      append(text, i);
      i = j + 1;
      continue;
    }
    append(c, i);
    i++;
  }
  endStatement(n);
  return statements.filter(s => s.words.length || s.body || s.subs.length);
}

// Godot's own arguments: those before --.
function engineArgs(args) {
  const tokens = args.flatMap(arg => arg.split(/[\s,]+/)).map(t => t.replace(/^[@$]?\(+|\)+$/g, '')).filter(Boolean);
  const end = tokens.indexOf('--');
  return end < 0 ? tokens : tokens.slice(0, end);
}

// They must include --headless and no display-driver override.
function unsafeGodotArgs(args) {
  const engine = engineArgs(args);
  return !engine.includes('--headless') || engine.some(t => /^--display-driver\b/i.test(t));
}

// A run that ends only when its own script calls quit(): a script or a scene, without a mode that ends by itself.
function endsOnlyByScript(args) {
  const engine = engineArgs(args);
  return engine.some(t => /^(?:-s|--script(?:=.*)?|.*\.tscn)$/i.test(t))
    && !engine.some(t => /^--(?:check-only|import|export-\w+|quit|quit-after|version|help)(?:=|$)/i.test(t));
}

// Python or Node source with comments and string contents blanked, keeping what an f-string or
// template literal evaluates and the name of an imported process module.
function codeOnly(code, python) {
  const lexeme = python
    ? /(#.*)|([rRbBuUfF]{0,2})("""[\s\S]*?(?:"""|$)|'''[\s\S]*?(?:'''|$)|"(?:\\[\s\S]|[^"\\\n])*"|'(?:\\[\s\S]|[^'\\\n])*')/g
    : /(\/\/.*|\/\*[\s\S]*?(?:\*\/|$))|()(`(?:\\[\s\S]|[^`\\])*`|"(?:\\[\s\S]|[^"\\\n])*"|'(?:\\[\s\S]|[^'\\\n])*')/g;
  return code.replace(lexeme, (match, comment, prefix, literal) => {
    if (comment) return ' ';
    if (/^["'](?:node:)?child_process["']$/.test(literal)) return match;
    const evaluated = /f/i.test(prefix) ? /\{[^{}]*\}/g : literal[0] === '`' ? /\$\{[^{}]*\}/g : null;
    const kept = evaluated ? literal.match(evaluated) || [] : [];
    return ` "" ${kept.map(part => codeOnly(part.replace(/^\$/, ''), python)).join(' ')} `;
  });
}

// Inline Python/Node code that starts a process from a string literal naming godot.
function unsafeCode(code, python) {
  if (!PROCESS_API.test(codeOnly(code, python))) return false;
  const literals = code.match(/(["'`])(?:\\[\s\S]|(?!\1)[^\\\n])*\1/g) || [];
  const launches = literals.some(literal => {
    const text = literal.slice(1, -1).replace(/\\\\/g, '\\').trim();
    const exe = /^(.*?\.exe)(?:\s|$)/i.exec(text);
    // A first word counts only when options or a project file follow it, not prose.
    const [first, ...others] = text.split(/\s+/);
    const program = others.some(a => /^--?[a-z]|\.(?:godot|tscn|gd)$/i.test(a)) ? first.replace(/^["']|["']$/g, '') : '';
    return [text, program, exe ? exe[1] : ''].some(c => c && GODOT.test(leafOf(c)));
  });
  return launches && (!/--headless\b/.test(code) || /--display-driver\b/i.test(code));
}

// The program a statement's words run, followed through wrappers. Returns 'godot', 'unbounded', 'refused' or ''.
// bounded: something outside already limits its time.
function runs(argv, body, depth, bounded) {
  const name = programOf(argv[0]);
  const rest = argv.slice(1);
  const nested = (code, flavor) => check(code, flavor, depth + 1, bounded);
  if (GODOT.test(leafOf(argv[0]))) return unsafeGodotArgs(rest) ? 'godot' : !bounded && endsOnlyByScript(rest) ? 'unbounded' : '';
  if (/^(?:start-process|saps|start)$/.test(name)) {
    let file = null;
    const positional = [], args = [];
    for (let k = 0; k < rest.length; k++) {
      const a = rest[k];
      if (a.startsWith('--')) args.push(a); // the program's own options, never Start-Process's
      else if (/^-(?:f|fi|fil|file|filep\w*)$/i.test(a)) file = rest[++k] || '';
      else if (/^-(?:a|ar|arg|args|argu\w*)$/i.test(a)) args.push(rest[++k] || '');
      else if (/^-(?:wait|nonewwindow|nnw|passthru|loaduserprofile|lup|usenewenvironment|useshellexecute)$/i.test(a) || /^\/(?!d$|affinity$|node$)/i.test(a)) continue;
      else if (/^[-/]/.test(a)) k++;
      else positional.push(a);
    }
    // cmd's start takes an optional window title first; try the next positional as the program too.
    const candidates = file !== null ? [file] : positional.slice(0, name === 'start' ? 2 : 1);
    for (const candidate of candidates) {
      const others = positional.filter(p => p !== candidate).concat(args).flatMap(a => a.split(/[\s,]+/)).filter(Boolean);
      const result = nested(joinArgs([candidate, ...others]), 'ps');
      if (result) return result;
    }
    return '';
  }
  if (/^(?:invoke-expression|iex)$/.test(name)) return nested(joinCode(rest), 'ps');
  if (name === 'cmd') {
    const k = rest.findIndex(a => /^\/[ck]$/i.test(a));
    return k < 0 ? '' : nested(joinCode(rest.slice(k + 1)), '');
  }
  if (SHELLS.test(name)) {
    const k = rest.findIndex(a => /^-[a-z]*c[a-z]*$/i.test(a));
    if (k >= 0) return nested(rest[k + 1] || '', 'posix');
    return body ? nested(body, 'posix') : '';
  }
  if (POWERSHELLS.test(name)) {
    for (let k = 0; k < rest.length; k++) {
      const a = rest[k];
      if (/^-(?:c|co|com|comm|comma|comman|command)$/i.test(a)) {
        const code = joinCode(rest.slice(k + 1));
        return nested(code === '-' ? body : code, 'ps');
      }
      if (/^-(?:e|ec|en|enc\w*)$/i.test(a)) return nested(Buffer.from(rest[k + 1] || '', 'base64').toString('utf16le'), 'ps');
      if (/^-(?:f|fi|fil|file)$/i.test(a)) return nested(joinArgs(rest.slice(k + 1)), 'ps');
      if (/^-(?:executionpolicy|ex|ep|windowstyle|w|workingdirectory|wd|configurationname|outputformat|o|of|inputformat|if|version|v|psconsolefile|custompipename|settingsfile)$/i.test(a)) { k++; continue; }
      if (a.startsWith('-')) continue;
      // A bare argument: a script path, or code (Windows PowerShell's default -Command).
      return nested(/\.ps1$/i.test(a) ? joinArgs(rest.slice(k)) : joinCode(rest.slice(k)), 'ps');
    }
    return body ? nested(body, 'ps') : '';
  }
  if (name === 'node' && leafOf(rest[0] || '') === 'run-godot.js') {
    const command = rest.slice(/^--timeout$/.test(rest[1] || '') ? 3 : /^--timeout=/.test(rest[1] || '') ? 2 : 1);
    return check(joinArgs(command), 'ps', depth + 1, true);
  }
  if (INTERPRETERS.test(name)) {
    const k = rest.findIndex(a => /^(?:-c|-e|--eval|-p|--print)$/.test(a));
    const code = k >= 0 ? rest[k + 1] || '' : body;
    return code && unsafeCode(code, name !== 'node') ? 'godot' : '';
  }
  return '';
}

function analyze(statement, flavor, depth, refused, bounded) {
  for (const sub of statement.subs) {
    const result = check(sub, flavor, depth + 1);
    if (result) return result;
  }
  const words = statement.words;
  const text = k => (words[k] ? words[k].text : '');
  let i = 0;
  // Skip what runs the next word: variable assignments, prefixes and their options, grouping.
  while (i < words.length) {
    const w = text(i).replace(/^[$@]?\(+/, '');
    const name = programOf(w);
    if (w === '' || /^[A-Za-z_]\w*=/.test(w) || /^\$[\w:.]+[-+*/%]?=$/.test(w)) { i++; continue; }
    if (/^\$[\w:.]+$/.test(w) && /^[-+*/%]?=$/.test(text(i + 1))) { i += 2; continue; }
    if (PREFIXES.test(name)) {
      i++;
      if (name === 'timeout' && flavor !== 'ps') bounded = true; // the POSIX command; PowerShell's only sleeps
      if (/^(?:env|sudo|nice|timeout|xargs)$/.test(name)) while (i < words.length && /^(?:-|\d|[A-Za-z_]\w*=)/.test(text(i))) i++;
      continue;
    }
    break;
  }
  const raw = statement.raw;
  if (refused && (refused.test(raw.trimStart()) || (i < words.length && refused.test(raw.slice(words[i].start))))) return 'refused';
  if (i >= words.length) return '';
  const argv = words.slice(i).map(w => w.text);
  argv[0] = argv[0].replace(/^[$@]?\(+/, '');
  return runs(argv, statement.body, depth, bounded);
}

// 'godot' for an unsafe Godot launch, 'unbounded' for one that may never end, 'refused' for a project-refused
// command, '' to allow.
function check(command, flavor, depth = 0, bounded = false) {
  if (depth > 8 || !command) return '';
  const source = (process.env.AGENT_QUEUE_REFUSED_COMMANDS || '').replace(/^\(\?i\)/, '');
  const refused = source ? new RegExp(source, 'i') : null;
  for (const statement of parse(String(command), flavor)) {
    const result = analyze(statement, flavor, depth, refused, bounded);
    if (result) return result;
  }
  return '';
}

// The refusal reason for a shell command ('' when allowed). tool picks the quoting rules. needsLimit: also
// refuse a script or scene without a time limit.
function unsafeLaunch(command, tool = '', needsLimit = true) {
  const flavor = /^Bash$/i.test(tool) ? 'posix' : /^PowerShell$/i.test(tool) ? 'ps' : '';
  const result = check(Array.isArray(command) ? joinArgs(command.map(String)) : command, flavor, 0, !needsLimit);
  return result === 'unbounded' ? UNBOUNDED_REASON : result === 'godot' ? REASON : result === 'refused' ? REFUSED_REASON : '';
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

// Antigravity's file-changing tools, under their CLI and stream names (write_to_file, replace_file_content,
// multi_replace_file_content, sed_file, notebook_edit, write_file, edit_file), and the argument naming the file.
const WRITE_TOOL = /write|edit|replace|sed_file/i;
const WRITE_TARGET = /^(?:path|targetfile|absolutepath|filepath|file_path|notebookpath)$/i;

// The refusal for a file change outside writeRoots ('' when inside, or with no roots given). agy asks for
// approval of such a write, and with nobody to approve it the whole run ends without a result; a guard
// refusal is an ordinary tool error the worker corrects.
function outsideWrite(tool, input, writeRoots) {
  if (!writeRoots || !writeRoots.length || !WRITE_TOOL.test(tool) || typeof input !== 'object') return '';
  const fold = file => (process.platform === 'win32' ? file.toLowerCase() : file);
  for (const [name, value] of Object.entries(input)) {
    if (!WRITE_TARGET.test(name) || typeof value !== 'string' || !value.trim()) continue;
    const target = path.resolve(writeRoots[0], value.trim().replace(/^"(.*)"$/, '$1').replace(/^file:\/\/\/?/i, ''));
    const inside = writeRoots.some(root => fold(target) === fold(path.resolve(root))
      || fold(target).startsWith(fold(path.resolve(root)).replace(/[\\/]+$/, '') + path.sep));
    if (!inside) {
      return `Not written: ${target} is outside your worktree. Your worktree root is ${path.resolve(writeRoots[0])}; `
        + 'write this file under that root and carry on. Keep scratch and evidence in its .agent-scratch/<task>/ '
        + 'and list evidence files in the result.';
    }
  }
  return '';
}

// The whole pre-tool decision: '' to allow, or the reason to deny. hostCommands: also refuse the host's
// git and GitHub commands (Antigravity, whose session deny rules do not match by prefix on Windows).
// writeRoots: the folders Antigravity's file tools may change (outsideWrite).
function decide(event, denied, { hostCommands = false, writeRoots = [] } = {}) {
  // Antigravity sends the call as toolCall {name, args}; its shell tool takes CommandLine.
  const call = event.toolCall || {};
  const tool = String(event.tool_name || call.name || '').split(/\.|__/).pop();
  const input = event.tool_input || event.toolInput || call.args || {};
  const text = typeof input === 'string' ? input : JSON.stringify(input);
  if (deniedPath(text, denied)) return PATH_REASON;
  const outside = outsideWrite(tool, input, writeRoots);
  if (outside) return outside;
  // apply_patch also uses a field named command in Codex. Its contents are file
  // data, not a launch: allow agents to edit/audit even the unsafe examples.
  if (!SHELL_TOOL.test(tool)) return '';
  if (hostCommands && input.BypassSandbox === true) return SANDBOX_REASON;
  const command = typeof input === 'string' ? input : (input.command || input.cmd || input.code || input.CommandLine || '');
  const launch = typeof command === 'string' || Array.isArray(command) ? unsafeLaunch(command, tool, !hostCommands) : ''; // Antigravity's sandbox cannot read run-godot.js
  if (launch) return launch;
  if (hostCommands && typeof command === 'string' && hostCommand(command)) return HOST_REASON;
  return '';
}

module.exports = { unsafeLaunch, unsafeGodotArgs, deniedPath, hostCommand, decide, REASON, REFUSED_REASON, PATH_REASON, HOST_REASON };
