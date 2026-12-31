"""Render service-library results and synchronize scheduled reviews via GitHub CLI."""
import hashlib
import html
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile

ISSUE = '<!-- wayline-service-review -->'
PR = '<!-- wayline-service-proposal '
TITLE = '服务库待审核变更'
CONFIG = Path('Configuration/Services/review.json')


def code(value):
    return '<code>' + html.escape(str(value)).replace('\n', ' ').replace('\r', ' ') + '</code>'


def changes(items):
    lines = []
    for key, delta in sorted(items.items()):
        lines.append(f"- **{key}**")
        if not delta:
            lines[-1] += ' 仅更新审核决定'
        elif not delta['added'] and not delta['removed']:
            lines[-1] += ' 目录信息变化'
        else:
            for field, label in [('added', '新增'), ('removed', '移除')]:
                if delta[field]:
                    lines.append(f"  - {label} " + '、'.join(map(code, delta[field])))
    return lines


def bounded(lines):
    body = '\n'.join(lines)
    if len(body.encode()) > 60000:
        return body.encode()[:59000].decode(errors='ignore') + '\n\n内容过长，完整信息见 service-review 中的 report.json。'
    return body


def held(report):
    return [f'- **{key}** {code(reason)}' for key, reason in sorted(report['held'].items())]


def summary(report, outcome, candidate):
    status = {'success': '发布成功', 'failure': '发布失败', 'cancelled': '发布取消'}.get(
        outcome, '有候选包，未发布' if candidate else '无有效变化，跳过发布')
    lines = [f'## 服务库 · {status}', '',
             f"上游 {code(report['v2fly'])} · 变化 {len(report['changed'])} 项 · 暂缓 {len(report['held'])} 项",
             '', '### 暂缓并沿用旧数据', *(held(report) or ['无']),
             '', '### 有效变化', *(changes(report['changed']) or ['无'])]
    if report.get('automatic'):
        lines += ['', '### 自动处理']
        for key, rows in sorted(report['automatic'].items()):
            for item in rows:
                action = '收窄为精确匹配' if item['action'] == 'narrow' else '父域已覆盖，忽略单独条目'
                lines.append(f"- **{key}** {action} {code(item['row'])}")
    if report.get('coveredIgnored'):
        lines += ['', '<details><summary>已忽略但仍由父域覆盖的条目</summary>', '']
        for key, rows in sorted(report['coveredIgnored'].items()):
            for item in rows:
                lines.append(f"- **{key}** {code(item['row'])} ← {code(', '.join(item['suffixes']))}")
        lines.append('</details>')
    if report.get('suggested'):
        lines += ['', '### 审核建议合并后的变化（未发布）', *changes(report['suggested'])]
    return bounded(lines)


def api(path, method='GET', **fields):
    cmd = ['gh', 'api', 'repos/{owner}/{repo}/' + path, '--method', method]
    if fields:
        cmd += ['--input', '-']
    return json.loads(subprocess.check_output(cmd, input=json.dumps(fields).encode() if fields else None))


def reviews():
    page = 1
    while True:
        items = api(f'issues?creator=github-actions%5Bbot%5D&state=all&per_page=100&page={page}')
        for item in items:
            if item['user']['login'] == 'github-actions[bot]':
                yield item
        if len(items) < 100:
            break
        page += 1


def push_suggestion(path, fingerprint):
    # Immutable snapshot. A retry from the same checkout produces the same commit.
    base = os.environ['GITHUB_SHA']
    branch = f'wayline/service-review-{fingerprint[:16]}-{base[:12]}'
    # Build directly from the workflow revision, excluding runner edits and staged files.
    with tempfile.TemporaryDirectory() as tmp:
        index = dict(os.environ, GIT_INDEX_FILE=str(Path(tmp)/'index'))
        subprocess.run(['git', 'read-tree', base], env=index, check=True)
        blob = subprocess.check_output(['git', 'hash-object', '-w', str(path)], text=True).strip()
        subprocess.run(['git', 'update-index', '--cacheinfo', '100644', blob, str(CONFIG)],
                       env=index, check=True)
        tree = subprocess.check_output(['git', 'write-tree'], env=index, text=True).strip()
    date = subprocess.check_output(['git', 'show', '-s', '--format=%cI', base], text=True).strip()
    env = os.environ.copy()
    for role in ('AUTHOR', 'COMMITTER'):
        env.update({f'GIT_{role}_NAME': 'github-actions[bot]',
                    f'GIT_{role}_EMAIL': '41898282+github-actions[bot]@users.noreply.github.com',
                    f'GIT_{role}_DATE': date})
    commit = subprocess.check_output(['git', 'commit-tree', tree, '-p', base, '-m', TITLE],
                                     text=True, env=env).strip()
    subprocess.run(['git', 'push', 'origin', f'{commit}:refs/heads/{branch}'], check=True)
    return branch, commit


def fingerprint(value):
    return hashlib.sha256(json.dumps(value, sort_keys=True).encode()).hexdigest()


def sync(report, folder):
    items = list(reviews())
    issue = next((i for i in items if 'pull_request' not in i and (i['body'] or '').startswith(ISSUE)), None)
    pending = report['held']
    if pending:
        body = bounded([ISSUE, f"<!-- {fingerprint(pending)} -->", '以下服务继续使用旧数据。请核对建议 PR，其他异常需单独处理。',
                        '', *held(report)])
        if not issue:
            issue = api('issues', 'POST', title=TITLE, body=body)
        elif issue['body'] != body:
            api(f"issues/{issue['number']}", 'PATCH', state='open', body=body)
    elif issue and issue['state'] == 'open':
        api(f"issues/{issue['number']}", 'PATCH', state='closed', body=ISSUE + '\n当前没有待审核项。')

    suggested = report.get('suggested', {})
    identity = fingerprint({k: [report['pending'][k], delta] for k, delta in suggested.items()})
    marker = PR + identity + ' '
    existing = False
    for item in items:
        body = item['body'] or ''
        if 'pull_request' not in item or not body.startswith(PR):
            continue
        if suggested and body.startswith(marker):
            existing = True
        elif item['state'] == 'open':
            # Keep any maintainer edits intact.
            path = f"pulls/{item['number']}"
            head = api(path)['head']
            if body.splitlines()[0].endswith(' ' + head['sha'] + ' -->'):
                api(path, 'PATCH', state='closed', body=body.replace(PR, '<!-- superseded ', 1))
    if suggested and not existing:
        branch, commit = push_suggestion(folder/'review.json', identity)
        body = bounded([marker + commit + ' -->', f"关联 #{issue['number']}。合并前请逐项确认来源、匹配范围和移除项。",
                        '建议纳入可表达的域名或网段，忽略广告、遥测和不支持的匹配类型。合并后由下一次运行重新校验。',
                        '', *changes(suggested)])
        api('pulls', 'POST', head=branch, base='main', title=TITLE, body=body)


if __name__ == '__main__':
    folder = Path('candidate')
    report = json.loads((folder/'report.json').read_bytes())
    if sys.argv[1] == 'summary':
        print(summary(report, sys.argv[2], (folder/'services.json').exists()))
    elif sys.argv[1] == 'sync':
        sync(report, folder)
