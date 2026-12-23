#!/usr/bin/env python3
"""Release what a merge to main changed, and submit it to the DuckDB community extensions repository.

The `release` job of .github/workflows/MainDistributionPipeline.yml runs this after the tests pass on `main`:

  release.py plan                      say what merging this commit releases (pull requests; changes nothing)
  release.py publish --repository DIR  tag the commit and create the GitHub release from the tested binaries
  release.py submit                    open, or update, the pull request to duckdb/community-extensions

A merge is released when it changes what `INSTALL gtfs` gives: SHIPPED below, or a build setting in
community/description.yml. The version is `version` in community/description.yml when that is newer than the last release,
else the next patch version. A merge that only changes the text of DuckDB's page (function_descriptions.csv, or the
description and docs of community/description.yml) sends DuckDB that text for the version it has, without a new one.
Other merges (README, tests, CI) do neither. Every step first looks at what exists, so a failed job can be run again,
and the next merge submits what an earlier one could not. A tag without its GitHub release stops later runs until the job
that made the tag is run again, because only that run has the binaries.

The descriptor sent to DuckDB is community/description.yml with `version` and `ref` set from the tag, because a commit
cannot contain its own hash.

Standard library, git and the GitHub CLI. GH_TOKEN reads, and creates the release in this repository.
COMMUNITY_EXTENSIONS_TOKEN is used for every API write: the branch on the fork and the pull request.
"""

import argparse
import base64
import csv
import hashlib
import io
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import time
from pathlib import Path

SOURCE = os.environ.get('GITHUB_REPOSITORY') or 'gabrielAHN/gtfs-duckdb'
UPSTREAM = 'duckdb/community-extensions'
FORK = 'gabrielAHN/community-extensions'
BRANCH = 'update-gtfs'
DOCS_TITLE = 'Update gtfs docs'

DESCRIPTOR = 'community/description.yml'
FUNCTIONS = 'community/docs/function_descriptions.csv'
UPSTREAM_DESCRIPTOR = 'extensions/gtfs/description.yml'
UPSTREAM_FUNCTIONS = 'extensions/gtfs/docs/function_descriptions.csv'
SHIPPED = ['sql', 'src', 'CMakeLists.txt', 'Makefile', 'extension_config.cmake', 'vcpkg.json']

BOT = ['-c', 'user.name=github-actions[bot]', '-c', 'user.email=41898282+github-actions[bot]@users.noreply.github.com']
TOKEN = 'COMMUNITY_EXTENSIONS_TOKEN'
TOKEN_HELP = (
    f'Set the {TOKEN} secret of the community-extensions environment (README, "Releasing"), then re-run this job.'
)


class ReleaseError(Exception):
    """Something a person has to decide or fix. Fails the job with this message."""


class GitHubError(Exception):
    def __init__(self, message, status=None):
        super().__init__(message)
        self.status = status


def git(*args):
    done = subprocess.run(['git', *args], capture_output=True, text=True)
    if done.returncode:
        raise ReleaseError(f'git {" ".join(args[:4])}: {done.stderr.strip()}')
    return done.stdout


def github(path, method='GET', body=None):
    """One GitHub API call. Reads are retried; writes are not, and use COMMUNITY_EXTENSIONS_TOKEN."""
    command = ['gh', 'api', '-X', method, path] + ([] if body is None else ['--input', '-'])
    env = dict(os.environ)
    if method != 'GET':
        env['GH_TOKEN'] = os.environ[TOKEN]
    attempts = 3 if method == 'GET' else 1
    for attempt in range(1, attempts + 1):
        done = subprocess.run(command, input=body and json.dumps(body), capture_output=True, text=True, env=env)
        if done.returncode == 0:
            return json.loads(done.stdout) if done.stdout.strip() else None
        status = re.search(r'\(HTTP (\d+)\)', done.stderr)
        status = int(status.group(1)) if status else None
        if status == 404 or attempt == attempts:
            raise GitHubError(f'{method} {path}: {done.stderr.strip()[:300]} {done.stdout.strip()[:300]}', status)
        time.sleep(3 * attempt)


def upstream_file(api, repository, path, ref):
    try:
        return base64.b64decode(api(f'repos/{repository}/contents/{path}?ref={ref}')['content']).decode('utf-8')
    except GitHubError as error:
        if error.status == 404:
            return None
        raise


# Versions and the descriptor


def parse(version):
    match = re.fullmatch(r'v?(\d+)\.(\d+)\.(\d+)', version)
    if not match:
        raise ReleaseError(f'{version!r} is not a version like 1.2.0.')
    return tuple(int(part) for part in match.groups())


def text(version):
    return '.'.join(str(part) for part in version)


def split(descriptor):
    """(everything before `docs:`, the rest). `version` and `ref` are only looked up in the first part."""
    head, separator, docs = descriptor.partition('\ndocs:')
    return head, separator + docs


def field(descriptor, name):
    found = re.findall(rf'^  {name}:[ \t]*(\S+)[ \t]*$', split(descriptor)[0], re.M)
    if len(found) != 1:
        raise ReleaseError(f'The gtfs descriptor has {len(found)} `{name}` lines; expected one.')
    return found[0]


def with_release(descriptor, version, ref):
    head, docs = split(descriptor)
    for name, value in (('version', version), ('ref', ref)):
        field(descriptor, name)
        head = re.sub(rf'^(  {name}:[ \t]*)\S+[ \t]*$', lambda match: match.group(1) + value, head, count=1, flags=re.M)
    return head + docs


def settings(descriptor, skipped='description|version|ref'):
    """The lines for DuckDB's build, such as excluded_platforms: all but the `skipped` keys and their indented lines."""
    head = re.sub(rf'^  ({skipped}):.*\n((    |  - ).*\n)*', '', split(descriptor)[0], flags=re.M)
    return [line for line in head.splitlines() if line.strip()]


def build_settings(descriptor):
    """`settings` without what only describes the extension, which needs no new version."""
    return settings(descriptor, 'description|version|ref|license|maintainers')


# What this commit releases


def last_tag(before=None):
    """The newest version tag of this history, or the newest one older than the tag `before`."""
    tags = [tag for tag in git('tag', '--merged', 'HEAD').split() if re.fullmatch(r'v\d+\.\d+\.\d+', tag)]
    if before:
        tags = [tag for tag in tags if parse(tag) < parse(before)]
    if not tags:
        raise ReleaseError('No vX.Y.Z tag is reachable from this commit. Is the checkout complete (fetch-depth: 0)?')
    return max(tags, key=parse)


def commit_of(revision):
    return git('rev-parse', f'{revision}^{{commit}}').strip()


def shipped_changes(tag, listed):
    """Files changed since `tag` that users get. `listed` is DuckDB's descriptor."""
    changed = git('diff', '--name-only', tag, 'HEAD', '--', *SHIPPED).split('\n')[:-1]
    if build_settings(git('show', f'HEAD:{DESCRIPTOR}')) not in (
        build_settings(git('show', f'{tag}:{DESCRIPTOR}')),
        build_settings(listed),
    ):
        changed.append(DESCRIPTOR)
    return changed


def next_version(tag, listed):
    """(version to release or None, why)"""
    last, declared = parse(tag), parse(field(git('show', f'HEAD:{DESCRIPTOR}'), 'version'))
    changed = shipped_changes(tag, listed)
    if declared > last:
        return text(declared), f'{DESCRIPTOR} sets version {text(declared)}'
    if not changed:
        return None, f'nothing `INSTALL gtfs` gives has changed since {tag}'
    names = ', '.join(changed[:3]) + (f' and {len(changed) - 3} more' if len(changed) > 3 else '')
    return text((last[0], last[1], last[2] + 1)), f'changed since {tag}: {names}'


def community_files(version, ref, listed):
    """The two files DuckDB should have for `version` at commit `ref`, and the number of functions described."""
    descriptor = git('show', f'HEAD:{DESCRIPTOR}')
    functions = git('show', f'HEAD:{FUNCTIONS}')
    # Settings DuckDB's maintainers added themselves: in neither this descriptor nor the one of the version they list.
    ours, tag = settings(descriptor), f'v{field(listed, "version")}'
    if git('tag', '--list', tag).strip():
        ours += settings(git('show', f'{tag}:{DESCRIPTOR}'))
    added = [line.strip() for line in settings(listed) if line not in ours]
    if added:
        raise ReleaseError(f"DuckDB's descriptor has settings that {DESCRIPTOR} lacks; add them first: {added}")
    rows = list(csv.reader(io.StringIO(functions)))
    if rows[0] != ['function', 'description', 'comment', 'example'] or len(rows) < 2:
        raise ReleaseError(f'{FUNCTIONS} has no rows or an unexpected header.')
    files = {
        UPSTREAM_DESCRIPTOR: with_release(descriptor, version, ref),
        UPSTREAM_FUNCTIONS: functions,
    }
    return files, len(rows) - 1


def listed_descriptor(api, ref='main'):
    listed = upstream_file(api, UPSTREAM, UPSTREAM_DESCRIPTOR, ref)
    if listed is None:
        raise ReleaseError(f'{UPSTREAM} has no {UPSTREAM_DESCRIPTOR}.')
    return listed


def files_at(api, ref):
    """The two gtfs files of DuckDB's repository at `ref`."""
    return {path: upstream_file(api, UPSTREAM, path, ref) for path in (UPSTREAM_DESCRIPTOR, UPSTREAM_FUNCTIONS)}


def edited_there(files):
    """Whether a file has text that no commit here ever had: someone at DuckDB edited it, so do not write over it."""
    unversioned = lambda descriptor: with_release(descriptor, '0', '0')
    for source, path, clean in ((DESCRIPTOR, UPSTREAM_DESCRIPTOR, unversioned), (FUNCTIONS, UPSTREAM_FUNCTIONS, str)):
        commits = git('log', '--full-history', '--diff-filter=d', '--format=%H', 'HEAD', '--', source).split()
        if files[path] is not None and clean(files[path]) not in {clean(git('show', f'{c}:{source}')) for c in commits}:
            return True
    return False


def superseded(api):
    """A message when a newer merge is on main: its own run releases both, so this one must not. Otherwise None."""
    newest = api(f'repos/{SOURCE}/commits/main')['sha']
    if newest != commit_of('HEAD'):
        return (
            f'::warning::main is at {newest[:10]} now, and its run releases this merge too. '
            'If that run was cancelled, run this workflow on main.'
        )


# Commands


def plan(api, args):
    listed = listed_descriptor(api)
    version, why = next_version(last_tag(), listed)
    if version is None:
        text_changed = git('diff', '--name-only', 'HEAD^1', 'HEAD', '--', DESCRIPTOR, FUNCTIONS).strip()
        page = " It sends DuckDB the new text for gtfs's page." if text_changed else ''
        return f'Merging this releases nothing: {why}.{page}'
    community_files(version, commit_of('HEAD'), listed)
    return f'Merging this releases gtfs {version} and submits it to DuckDB ({why}).'


def release_notes(version):
    """The version's CHANGELOG section, or None."""
    changelog = git('show', 'HEAD:CHANGELOG.md')
    section = re.search(rf'^## {re.escape(version)}[ \t]*\n(.*?)(?=^## |\Z)', changelog, re.M | re.S)
    return section.group(1).strip() + '\n' if section and section.group(1).strip() else None


def release_assets(repository, output, tag):
    """The native binaries of the staged repository under their release names, and SHA256SUMS."""
    entries = json.loads((repository / 'manifest.json').read_text())['artifacts']
    native = sorted((entry for entry in entries if entry['target'] == 'native'), key=lambda entry: entry['path'])
    if not native:
        raise ReleaseError(f'{repository} has no native binaries.')
    assets, sums = [], []
    for entry in native:
        data = (repository / entry['path']).read_bytes()
        if hashlib.sha256(data).hexdigest() != entry['sha256']:
            raise ReleaseError(f'{entry["path"]} does not match manifest.json.')
        built = entry['extension_version']  # the commit, or the tag when the whole run is repeated after tagging
        if built != tag and not (len(built) >= 7 and commit_of('HEAD').startswith(built)):
            raise ReleaseError(f'{entry["path"]} was built from {built}, not from this commit.')
        asset = output / f'gtfs-{entry["version"]}-{entry["platform"]}.duckdb_extension.gz'
        asset.write_bytes(data)
        assets.append(asset)
        sums.append(f'{entry["sha256"]}  {asset.name}\n')
    (output / 'SHA256SUMS').write_text(''.join(sums))
    return assets + [output / 'SHA256SUMS']


def create_release(tag, previous, assets, notes, folder):
    command = ['gh', 'release', 'create', tag, *map(str, assets), '--repo', SOURCE, '--verify-tag', '--latest']
    command += ['--title', f'GTFS DuckDB {tag[1:]}']
    if notes:
        (folder / 'notes.md').write_text(notes)
        command += ['--notes-file', str(folder / 'notes.md')]
    else:
        command += ['--generate-notes', '--notes-start-tag', previous]
    done = subprocess.run(command, capture_output=True, text=True)
    if done.returncode:
        raise ReleaseError(f'gh release create {tag}: {done.stderr.strip()}')
    return done.stdout.strip()


def has_release(api, tag):
    try:
        api(f'repos/{SOURCE}/releases/tags/{tag}')
        return True
    except GitHubError as error:
        if error.status != 404:
            raise
        return False


def publish(api, args, create=create_release):
    tag = last_tag()
    finish = not has_release(api, tag)  # an earlier attempt pushed the tag and then failed
    if finish and commit_of(tag) != commit_of('HEAD'):
        commit = commit_of(tag)[:10]
        raise ReleaseError(
            f'{tag} has no GitHub release. Re-run the failed release job of commit {commit}, then this one. If it is too '
            f'old to re-run, delete the tag (git push origin :refs/tags/{tag}) and re-run this one.'
        )
    if not finish:
        newer = superseded(api)
        if newer:
            return newer
        version, why = next_version(tag, listed_descriptor(api))
        if version is None:
            return f'No release: {why}.'
        tag = f'v{version}'
        if git('ls-remote', '--tags', 'origin', f'refs/tags/{tag}').strip():
            raise ReleaseError(f'Tag {tag} already exists on another commit. Set a newer version in {DESCRIPTOR}.')
    with tempfile.TemporaryDirectory() as folder:
        folder = Path(folder)
        assets = release_assets(args.repository, folder, tag)
        if not finish:
            git(*BOT, 'tag', '-a', tag, '-m', f'GTFS DuckDB {tag[1:]}')
            git('push', 'origin', f'refs/tags/{tag}')
        url = create(tag, last_tag(before=tag), assets, release_notes(tag[1:]), folder)
    return f'Released gtfs {tag[1:]}: {url}'


def token_problem():
    """Why COMMUNITY_EXTENSIONS_TOKEN cannot open the pull request, or None."""
    token = os.environ.get(TOKEN)
    if not token:
        return f'{TOKEN} is not set.'
    env = dict(os.environ, GH_TOKEN=token)
    done = subprocess.run(['gh', 'api', '-i', 'user'], capture_output=True, text=True, env=env)
    if done.returncode:
        if '(HTTP 401)' in done.stderr:
            return f'{TOKEN} is expired or revoked.'
        return f'{TOKEN} could not be checked: {done.stderr.strip()[:200]}'
    header = re.search(r'^x-oauth-scopes:(.*)$', done.stdout, re.M | re.I)
    scopes = {scope.strip() for scope in header.group(1).split(',')} if header else set()
    if not scopes & {'repo', 'public_repo'} or 'workflow' not in scopes:
        return f'{TOKEN} must be a classic token with the public_repo and workflow scopes.'


def push_branch(api, base, files, message):
    """Point BRANCH on the fork at one commit with `files` on top of the upstream commit `base`."""
    tree = api(f'repos/{UPSTREAM}/git/commits/{base}')['tree']['sha']
    entries = [dict(path=path, mode='100644', type='blob', content=files[path]) for path in sorted(files)]
    tree = api(f'repos/{FORK}/git/trees', 'POST', dict(base_tree=tree, tree=entries))['sha']
    commit = api(f'repos/{FORK}/git/commits', 'POST', dict(message=message, tree=tree, parents=[base]))['sha']
    try:
        api(f'repos/{FORK}/git/ref/heads/{BRANCH}')
    except GitHubError as error:
        if error.status != 404:
            raise
        api(f'repos/{FORK}/git/refs', 'POST', dict(ref=f'refs/heads/{BRANCH}', sha=commit))
    else:
        api(f'repos/{FORK}/git/refs/heads/{BRANCH}', 'PATCH', dict(sha=commit, force=True))


def docs_pull_request_body(version, functions):
    return f"""Updates the text on the `gtfs` page. The version stays {version} and `ref` is unchanged, so there is nothing to build.

`description.yml` and `function_descriptions.csv` now match https://github.com/{SOURCE}/tree/main/community, which describes the {functions} functions `LOAD gtfs` registers.

Opened by the [release job](https://github.com/{SOURCE}/blob/main/.github/workflows/MainDistributionPipeline.yml) of {SOURCE}.
"""


def pull_request_body(version, old, functions):
    return f"""Updates `gtfs` from {old} to {version}: https://github.com/{SOURCE}/releases/tag/v{version}

- `description.yml`: `version`, and `ref` set to the commit tagged `v{version}`.
- `function_descriptions.csv`: a description, comment and example for each of the {functions} functions `LOAD gtfs` registers.

The extension's CI passed on that commit. It also checks that the CSV lists exactly the registered functions, and runs every example.

Opened by the [release job](https://github.com/{SOURCE}/blob/main/.github/workflows/MainDistributionPipeline.yml) of {SOURCE}.
"""


def submit(api, args, problem=token_problem):
    newer = superseded(api)
    if newer:
        return newer
    problem = problem()
    tag = last_tag()
    version = tag[1:]
    base = api(f'repos/{UPSTREAM}/commits/main')['sha']
    listed = listed_descriptor(api, base)
    old = field(listed, 'version')
    if parse(old) > parse(version):
        raise ReleaseError(f'DuckDB lists gtfs {old}, newer than {version}.')
    if old == version:
        if field(listed, 'ref') != commit_of(tag):
            return f'::warning::DuckDB lists gtfs {version} at another commit than {tag}.'
        theirs = files_at(api, base)
        if edited_there(theirs):
            return "::warning::DuckDB edited gtfs's files. Copy the edit into community/; until then text changes stay here."
    files, functions = community_files(version, commit_of(tag), listed)
    title, body = f'Update gtfs to {version}', pull_request_body(version, old, functions)
    if old == version:
        if theirs == files:
            return f'::warning::{problem} {TOKEN_HELP}' if problem else f'DuckDB already lists gtfs {version}.'
        title, body = DOCS_TITLE, docs_pull_request_body(version, functions)

    pulls = api(f'repos/{UPSTREAM}/pulls?state=all&sort=created&direction=desc&head={FORK.split("/")[0]}:{BRANCH}')
    last = pulls[0] if pulls else None
    current = next((pull for pull in pulls if pull['state'] == 'open'), None)
    if current:
        proposed = files_at(api, f'refs/pull/{current["number"]}/head')
        same_version = field(proposed[UPSTREAM_DESCRIPTOR], 'version') == version
        pushed = proposed == files or (same_version and edited_there(proposed))
        # Only replace a title this job wrote.
        rename = current['title'] != title and re.fullmatch(rf'Update gtfs to [\d.]+|{DOCS_TITLE}', current['title'])
        if pushed and not rename:
            edited = '' if proposed == files else ' It was edited there, so this run leaves it alone.'
            return f'The pull request for gtfs {version} is open: {current["html_url"]}.{edited}'
    elif last and last['title'] == title:
        # A documentation title repeats, so also compare what was proposed.
        if title != DOCS_TITLE or files_at(api, f'refs/pull/{last["number"]}/head') == files:
            if last['merged_at']:
                return f'DuckDB just merged "{title}": {last["html_url"]}'
            return f'::warning::DuckDB closed "{title}" without merging: {last["html_url"]}'
    if problem:
        raise ReleaseError(f'"{title}" is not submitted to DuckDB. {problem} {TOKEN_HELP}')
    if not current:
        push_branch(api, base, files, title)
        head = f'{FORK.split("/")[0]}:{BRANCH}'
        pull = api(f'repos/{UPSTREAM}/pulls', 'POST', dict(title=title, body=body, head=head, base='main'))
        return f'Submitted "{title}" to DuckDB: {pull["html_url"]}'
    if not pushed:
        push_branch(api, base, files, title)
    if rename or not same_version:
        api(f'repos/{UPSTREAM}/pulls/{current["number"]}', 'PATCH', dict(title=title, body=body))
    return f'Updated the open pull request, "{title}": {current["html_url"]}'


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    commands = parser.add_subparsers(dest='command', required=True)
    commands.add_parser('plan').set_defaults(run=plan)
    command = commands.add_parser('publish')
    command.add_argument('--repository', type=Path, required=True, help='output of scripts/stage-repository.py')
    command.set_defaults(run=publish)
    commands.add_parser('submit').set_defaults(run=submit)
    args = parser.parse_args(argv)
    if not shutil.which('gh'):
        parser.error('the GitHub CLI (gh) is required')
    try:
        message, status = args.run(github, args), 0
    except (ReleaseError, GitHubError) as error:
        message, status = f'::error::{error}', 1
    if os.environ.get('GITHUB_ACTIONS') and not message.startswith('::'):
        message = f'::notice::{message}'
    print(message)
    if os.environ.get('GITHUB_STEP_SUMMARY'):
        with open(os.environ['GITHUB_STEP_SUMMARY'], 'a', encoding='utf-8') as summary:
            summary.write(re.sub(r'^::\w+::', '', message) + '\n\n')
    return status


if __name__ == '__main__':
    sys.exit(main())
