"""Launch tracking: register an experiment with where it runs and how to check it, so it is not forgotten.

Scheduler-agnostic. An experiment may carry a check command (any shell command that prints a state word
on its first output line: running, ended/done/succeeded/completed, or failed/killed/cancelled). The Stop hook
runs due checks and holds a turn end once per change when a launch is unlabeled, ended without a verdict, or
cannot be located. State lives in .token-kit/experiments.json (tool-owned); experiments.md stays the readable log.
"""
from __future__ import annotations

import json
import re
import subprocess
import time
from pathlib import Path

from .simple_process import locked
from .simple_records import EXPERIMENTS, EXPERIMENTS_SKELETON, UNLABELED, _inside, _lock as _file_lock, _stamp

SIDECAR = 'experiments.json'
CHECK_INTERVAL = 600     # seconds between checks of one experiment from the Stop hook
CHECK_TIMEOUT = 15       # seconds one check command may run in the hook
MAX_CHECKS_PER_STOP = 3
LOST_AFTER = 3           # consecutive unknown checks before an experiment counts as lost
ENDED = ('ended', 'done', 'finished', 'succeeded', 'success', 'completed', 'complete')
FAILED = ('failed', 'fail', 'killed', 'cancelled', 'canceled', 'error', 'timeout', 'oom')
LINE = re.compile(r'^- \[([^\]]*)\] (E[0-9]+)\b(.*)$')


def _path(root: Path) -> Path:
    return _inside(root, root / '.token-kit' / SIDECAR)


def load(root: Path) -> dict:
    try:
        data = json.loads(_path(root).read_text())
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def _save(root: Path, data: dict) -> None:
    path = _path(root)
    path.parent.mkdir(exist_ok=True)
    tmp = path.with_suffix('.tmp')
    tmp.write_text(json.dumps(data, indent=1, sort_keys=True))
    tmp.replace(path)


def _lock(root: Path):
    (root / '.token-kit').mkdir(exist_ok=True)
    return locked(root / '.token-kit' / (SIDECAR + '.lock'))


def sections(root: Path) -> dict:
    """experiments.md ids mapped to (section, status, text). The file is model-edited, so parse leniently."""
    try:
        text = (root / EXPERIMENTS).read_text()
    except (OSError, UnicodeDecodeError):
        return {}
    found, section = {}, ''
    for line in text.splitlines():
        if line.startswith('## '):
            section = line[3:].strip()
            continue
        match = LINE.match(line)
        if match:
            found[match.group(2)] = (section, match.group(1).strip(), match.group(3).strip())
    return found


def classify(output: str, returncode: int | None) -> str:
    """Map a check command's first output line to running, ended, failed or unknown."""
    first = next((w for w in re.findall(r'[a-z]+', output.strip().splitlines()[0].lower())
                  if w in ENDED + FAILED + ('running', 'pending', 'queued', 'starting')), '') if output.strip() else ''
    if first in ENDED:
        return 'ended'
    if first in FAILED:
        return 'failed'
    if first in ('running', 'pending', 'queued', 'starting'):
        return 'running'
    return 'unknown'


def run_check(command: str, cwd: Path, timeout: int = CHECK_TIMEOUT) -> tuple[str, str]:
    try:
        done = subprocess.run(['bash', '-c', command], cwd=cwd, capture_output=True, text=True, timeout=timeout,
                              stdin=subprocess.DEVNULL)
    except subprocess.TimeoutExpired:
        return 'unknown', f'check timed out after {timeout}s'
    except OSError as exc:
        return 'unknown', f'check could not start: {exc}'
    output = (done.stdout or '') + (done.stderr if not done.stdout.strip() else '')
    detail = ' '.join(output.split())[:200]
    return classify(output, done.returncode), detail


def check(root: Path, ident: str, timeout: int = CHECK_TIMEOUT) -> dict:
    """Run one experiment's check command and record the result; the command runs outside the sidecar lock."""
    entry = load(root).get(ident)
    if not entry or not entry.get('check'):
        raise ValueError(f'{ident} has no check command (register with: token-kit exp add --check CMD)')
    state, detail = run_check(entry['check'], root, timeout)
    with _lock(root):
        data = load(root)
        entry = data.get(ident, entry)
        entry['state'], entry['detail'], entry['checked_at'] = state, detail, time.time()
        entry['unknown_count'] = entry.get('unknown_count', 0) + 1 if state == 'unknown' else 0
        data[ident] = entry
        _save(root, data)
    return entry


def _next_id(text: str, data: dict) -> str:
    numbers = [int(n) for n in re.findall(r'^- \[[^\]]*\] E([0-9]+)\b', text, re.M)]
    numbers += [int(k[1:]) for k in data if re.fullmatch(r'E[0-9]+', k)]
    return f'E{max(numbers, default=0) + 1}'


def _rewrite_line(text: str, ident: str, status: str, new_line: str | None, target: str) -> str:
    """Remove ident's line wherever it is and append new_line under the target heading (created if missing)."""
    lines = [ln for ln in text.splitlines() if not re.match(rf'^- \[[^\]]*\] {ident}\b', ln)]
    if new_line is None:
        return '\n'.join(lines) + '\n'
    out, placed, in_target = [], False, False
    for ln in lines + ['## __end__']:
        if ln.startswith('## '):
            if in_target and not placed:
                while out and not out[-1].strip():
                    out.pop()
                out += [new_line, '']
                placed = True
            in_target = ln.strip() == target
        if ln != '## __end__':
            out.append(ln)
    if not placed:
        while out and not out[-1].strip():
            out.pop()
        out += ['', target, '', new_line]
    return '\n'.join(out).rstrip('\n') + '\n'


def add(root: Path, question: str, where: str, check_cmd: str = '', expect: str = '', cmd: str = '',
        ident: str = '') -> str:
    """Register (or label an existing unlabeled E<n>) as an open experiment; returns its id."""
    if not question.strip() or not where.strip():
        raise ValueError('An experiment needs a question and where it runs/lands (--question, --where)')
    path = _inside(root, root / EXPERIMENTS)
    with _file_lock(root, EXPERIMENTS):
        text = path.read_text() if path.exists() else EXPERIMENTS_SKELETON
        data = load(root)
        ident = ident or _next_id(text, data)
        old = sections(root).get(ident)
        prior = old[2] if old else ''
        line = f'- [running] {ident} {_stamp()} {question.strip()}'
        if cmd or prior:
            line += f' cmd: {cmd or re.sub(r"^.*?launch by [^:]*: ", "", prior)}'
        line += f' where: {where.strip()}'
        if check_cmd:
            line += f' check: {check_cmd.strip()}'
        if expect:
            line += f' expect: {expect.strip()}'
        path.write_text(_rewrite_line(text, ident, 'running', line, '## Open'))
    with _lock(root):
        data = load(root)
        data[ident] = {'question': question.strip(), 'where': where.strip(), 'check': check_cmd.strip(),
                       'expect': expect.strip(), 'registered_at': time.time(), 'state': 'running' if check_cmd else 'untracked',
                       'detail': '', 'checked_at': 0, 'unknown_count': 0}
        _save(root, data)
    return ident


def close(root: Path, ident: str, verdict: str = '', doc: str = '', why: str = '') -> None:
    """Move an experiment to ## Closed with a verdict (read the result) or a why (abandoned)."""
    if not (verdict.strip() or why.strip()):
        raise ValueError('Closing needs --verdict "<what the result says>" [--doc LINK], or --why "<reason abandoned>"')
    path = _inside(root, root / EXPERIMENTS)
    with _file_lock(root, EXPERIMENTS):
        text = path.read_text() if path.exists() else ''
        found = sections(root).get(ident)
        if not found:
            raise ValueError(f'{ident} is not in {EXPERIMENTS}')
        body = re.sub(r'^\[[^\]]*\]\s*', '', found[2])
        tail = f'verdict: {verdict.strip()}' + (f' -> {doc.strip()}' if doc else '') if verdict.strip() else f'why: {why.strip()}'
        status = 'done' if verdict.strip() else 'abandoned'
        line = f'- [{status}] {ident} {body} {tail}'
        path.write_text(_rewrite_line(text, ident, status, line, '## Closed'))
    with _lock(root):
        data = load(root)
        if ident in data:
            data[ident]['closed_at'] = time.time()
            _save(root, data)


def attention(root: Path) -> list[tuple[str, str]]:
    """Experiments that need the agent now: (id, reason). Closed ones never appear."""
    data, found = load(root), sections(root)
    items = []
    for ident, (section, status, text) in found.items():
        if section == 'Closed' or status in ('done', 'abandoned'):
            continue
        entry = data.get(ident, {})
        if entry.get('closed_at'):
            continue
        if section == UNLABELED.removeprefix('## ') or status == '?':
            items.append((ident, 'unlabeled launch: register it with token-kit exp add'))
        elif entry.get('state') in ('ended', 'failed'):
            items.append((ident, f'{entry["state"]} without a verdict: read its result, then token-kit exp close'))
        elif entry.get('unknown_count', 0) >= LOST_AFTER:
            items.append((ident, f'cannot tell where it is ({entry.get("detail") or "no output"}): fix its check or close it'))
    return items


def due(root: Path, now: float | None = None) -> list[str]:
    now = now or time.time()
    found = sections(root)
    return [i for i, e in load(root).items()
            if e.get('check') and not e.get('closed_at') and found.get(i, ('', '', ''))[0] != 'Closed'
            and now - e.get('checked_at', 0) >= CHECK_INTERVAL and e.get('state') not in ('ended', 'failed')][:MAX_CHECKS_PER_STOP]


def stop_gate(control: dict) -> dict:
    """Stop-hook gate: run due checks, then block once per change of the attention set (never loops)."""
    root = Path(control['task_root'])
    if not (root / EXPERIMENTS).is_file():
        return {}
    for ident in due(root):
        try:
            check(root, ident)
        except (OSError, ValueError):
            pass
    items = attention(root)
    key = sorted(f'{i}:{r.split(":")[0]}' for i, r in items)
    if not items:
        control.pop('experiments_noted', None)
        return {}
    if control.get('experiments_noted') == key:
        return {}
    control['experiments_noted'] = key
    listed = '; '.join(f'{i}: {r}' for i, r in items[:8]) + (f'; +{len(items) - 8} more' if len(items) > 8 else '')
    return {'decision': 'block', 'reason': f'Token Kit: experiments need attention before you stop. {listed}. '
            f'See {root / EXPERIMENTS}. Use: token-kit exp list | check E<n> | close E<n> --verdict "..." --doc LINK.'}


def status_note(root: Path) -> dict:
    """id -> short state word for the kickoff line."""
    return {i: e.get('state', '') for i, e in load(root).items() if not e.get('closed_at')}


def render(root: Path) -> str:
    data, found = load(root), sections(root)
    rows = []
    for ident, (section, status, text) in found.items():
        if section == 'Closed':
            continue
        entry = data.get(ident, {})
        age = f'{int((time.time() - entry["checked_at"]) / 60)}m ago' if entry.get('checked_at') else 'never checked'
        rows.append(f'{ident}  {entry.get("state") or ("unlabeled" if status == "?" else "untracked")}  ({age})  '
                    f'where: {entry.get("where") or "-"}  {entry.get("detail") or ""}'.rstrip())
    return '\n'.join(rows) or 'No open experiments.'
