"""Tests for scripts/release.py: a real git repository with a bare `origin`, and a fake GitHub API that records writes.

Run: python3 -m unittest discover -s test -p 'test_release.py' -v     (from the repository root)
"""

import base64
import hashlib
import importlib.util
import json
import os
import subprocess
import tempfile
import unittest
from argparse import Namespace
from pathlib import Path
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
SPEC = importlib.util.spec_from_file_location('release', ROOT / 'scripts' / 'release.py')
release = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(release)

BASE = 'c' * 40
CSV = 'function,description,comment,example\nf,Does f.,Note.,SELECT f();\ng,Does g.,Note.,SELECT g();\n'
CHANGELOG = '# Changelog\n\n## 1.2.0\n\nAdds g.\n\n- `g()`\n\n## 1.1.0\n\nAdds f.\n'
OPENED = ['trees', 'commits', 'refs', 'pulls']


def descriptor(version, ref='a' * 40, words='Text.', extra=''):
    return (
        f'extension:\n  name: gtfs\n  description: {words}\n  version: {version}\n{extra}\n'
        f'repo:\n  github: gabrielAHN/gtfs-duckdb\n  ref: {ref}\n\ndocs:\n  hello_world: |\n    version: 9\n  ref: 9\n'
    )


class FakeGitHub:
    def __init__(self):
        self.main = None  # commit of this repository's main; None means HEAD
        self.releases = {'v1.1.0'}
        self.files = {}
        self.pulls = []
        self.branch = False
        self.writes = []

    def __call__(self, path, method='GET', body=None):
        if method != 'GET':
            self.writes.append((method, path, body))
            if path.endswith('/trees'):
                for entry in body['tree']:
                    self.files[release.FORK, entry['path']] = entry['content']
            return {'sha': 'd' * 40, 'html_url': 'new-pull'}
        if path == f'repos/{release.SOURCE}/commits/main':
            return {'sha': self.main or release.commit_of('HEAD')}
        if path == f'repos/{release.UPSTREAM}/commits/main':
            return {'sha': BASE}
        if path == f'repos/{release.UPSTREAM}/git/commits/{BASE}':
            return {'tree': {'sha': 'base-tree'}}
        if path.startswith(f'repos/{release.UPSTREAM}/pulls?'):
            return self.pulls
        found = None
        if '/contents/' in path:
            name, ref = path[len('repos/') :].split('?ref=')
            repository, name = name.split('/contents/')
            if ref == 'refs/pull/7/head':
                repository = release.FORK
            content = self.files.get((repository, name))
            found = content and {'content': base64.b64encode(content.encode()).decode()}
        elif '/releases/tags/' in path:
            found = path.rsplit('/', 1)[1] in self.releases and {'html_url': 'release'}
        elif '/git/ref/heads/' in path:
            found = self.branch and {'object': {}}
        else:
            raise AssertionError(f'unexpected read: {path}')
        if not found:
            raise release.GitHubError('Not Found', 404)
        return found


def pull(state='open', merged=None, title='Update gtfs to 1.1.1'):
    return {'number': 7, 'state': state, 'merged_at': merged, 'title': title, 'html_url': 'old-pull'}


class ReleaseTests(unittest.TestCase):
    def setUp(self):
        temp = tempfile.TemporaryDirectory()
        self.addCleanup(temp.cleanup)
        self.addCleanup(os.chdir, os.getcwd())
        self.base = Path(temp.name)
        self.git('init', '-q', '--bare', str(self.base / 'origin'), cwd=self.base)
        self.git('init', '-q', str(self.base / 'work'), cwd=self.base)
        os.chdir(self.base / 'work')
        self.git('remote', 'add', 'origin', str(self.base / 'origin'))
        self.commit({'sql/a.sql': '1', release.DESCRIPTOR: descriptor('1.1.0'), release.FUNCTIONS: CSV})
        self.commit({'CHANGELOG.md': CHANGELOG, 'README.md': '1'})
        self.git('tag', '-a', 'v1.1.0', '-m', 'x')
        self.git('tag', 'main-latest')
        self.api = FakeGitHub()
        self.api.files[release.UPSTREAM, release.UPSTREAM_DESCRIPTOR] = descriptor('1.1.0', release.commit_of('v1.1.0'))
        self.api.files[release.UPSTREAM, release.UPSTREAM_FUNCTIONS] = CSV
        self.created = []
        self.built = None  # what the staged binaries report as their version; None means HEAD

    def git(self, *args, cwd=None):
        subprocess.run(['git', '-c', 'user.name=t', '-c', 'user.email=t@example.com', *args], cwd=cwd, check=True)

    def commit(self, files):
        for name, content in files.items():
            Path(name).parent.mkdir(parents=True, exist_ok=True)
            Path(name).write_text(content)
        self.git('add', '-A')
        self.git('commit', '-q', '-m', 'change')

    def plan(self):
        return release.plan(self.api, None)

    def publish(self, fail=False):
        def create(tag, previous, assets, notes, folder):
            if fail:
                raise release.ReleaseError('upload failed')
            self.created.append((tag, previous, [asset.name for asset in assets], notes))
            self.api.releases.add(tag)
            return 'release-url'

        return release.publish(self.api, Namespace(repository=self.staged()), create)

    def submit(self, problem=None):
        return release.submit(self.api, None, lambda: problem)

    def staged(self, damage=False):
        repository = self.base / 'staged'
        entries = []
        for target, version, platform, suffix in [
            ('native', 'v2.0.0', 'osx_arm64', 'gz'),
            ('wasm', 'v1.4.3', 'wasm_eh', 'wasm'),
        ]:
            path = f'{version}/{platform}/gtfs.duckdb_extension.{suffix}'
            (repository / path).parent.mkdir(parents=True, exist_ok=True)
            (repository / path).write_bytes(platform.encode())
            digest = hashlib.sha256(b'other' if damage else platform.encode()).hexdigest()
            entries.append(
                dict(
                    target=target,
                    version=version,
                    platform=platform,
                    path=path,
                    sha256=digest,
                    extension_version=release.commit_of('HEAD')[:10] if self.built is None else self.built,
                )
            )
        (repository / 'manifest.json').write_text(json.dumps({'artifacts': entries}))
        return repository

    def writes(self):
        return [path.rsplit('/', 1)[1] for _method, path, _body in self.api.writes]

    def tags_on_origin(self):
        return subprocess.check_output(['git', 'ls-remote', '--tags', 'origin'], text=True)

    def test_a_merge_that_ships_nothing_releases_nothing(self):
        self.commit({'README.md': '2', 'test/a.py': '1', '.github/workflows/a.yml': '1'})
        self.assertIn('releases nothing', self.plan())
        self.assertIn('No release', self.publish())
        self.assertIn('already lists gtfs 1.1.0', self.submit())
        self.assertEqual((self.created, self.writes(), self.tags_on_origin()), ([], [], ''))

    def test_a_changed_macro_is_released_as_the_next_patch_and_submitted(self):
        self.commit({'sql/a.sql': '2'})
        self.assertIn('releases gtfs 1.1.1 and submits it to DuckDB (changed since v1.1.0: sql/a.sql)', self.plan())
        self.assertIn('Released gtfs 1.1.1', self.publish())
        self.assertEqual(
            self.created, [('v1.1.1', 'v1.1.0', ['gtfs-v2.0.0-osx_arm64.duckdb_extension.gz', 'SHA256SUMS'], None)]
        )
        self.assertIn('refs/tags/v1.1.1^{}', self.tags_on_origin())
        self.assertIn('Submitted "Update gtfs to 1.1.1" to DuckDB: new-pull', self.submit())
        self.assertEqual(self.writes(), OPENED)
        self.assertEqual(
            {
                name: self.api.files[release.FORK, name]
                for name in (release.UPSTREAM_DESCRIPTOR, release.UPSTREAM_FUNCTIONS)
            },
            {
                release.UPSTREAM_DESCRIPTOR: descriptor('1.1.1', release.commit_of('HEAD')),
                release.UPSTREAM_FUNCTIONS: CSV,
            },
        )
        _method, path, body = self.api.writes[-1]
        self.assertEqual(path, f'repos/{release.UPSTREAM}/pulls')
        self.assertEqual((body['title'], body['head']), ('Update gtfs to 1.1.1', 'gabrielAHN:update-gtfs'))
        self.assertIn('each of the 2 functions', body['body'])
        self.assertEqual(
            {path.split('/git/')[0] for _m, path, _b in self.api.writes if '/git/' in path}, {f'repos/{release.FORK}'}
        )

    def test_changed_comments_or_page_text_go_to_duckdb_without_a_version(self):
        tagged = release.commit_of('v1.1.0')
        for files, path, expected in (
            ({release.FUNCTIONS: CSV.replace('Note.', 'N.')}, release.UPSTREAM_FUNCTIONS, CSV.replace('Note.', 'N.')),
            (
                {release.DESCRIPTOR: descriptor('1.1.0', words='New.')},
                release.UPSTREAM_DESCRIPTOR,
                descriptor('1.1.0', tagged, words='New.'),
            ),
        ):
            self.api.writes = []
            self.commit(files)
            self.assertIn(
                "releases nothing: nothing `INSTALL gtfs` gives has changed since v1.1.0. It sends", self.plan()
            )
            self.assertIn('No release', self.publish())
            with self.assertRaisesRegex(
                release.ReleaseError, '"Update gtfs docs" is not submitted to DuckDB. NO TOKEN'
            ):
                self.submit('NO TOKEN')
            self.assertIn('Submitted "Update gtfs docs" to DuckDB: new-pull', self.submit())
            self.assertEqual(self.writes(), OPENED)
            self.assertEqual(self.api.files[release.FORK, path], expected)
            self.assertIn('The version stays 1.1.0', self.api.writes[-1][2]['body'])
            self.git('reset', '-q', '--hard', 'HEAD~1')
        self.assertEqual((self.created, self.tags_on_origin()), ([], ''))

    def test_a_maintainer_or_a_wrapped_description_is_not_a_build_setting(self):
        people = '  maintainers:\n    - gabrielAHN\n'
        for text in (
            descriptor('1.1.0', extra=people + '    - someone\n'),
            descriptor('1.1.0', extra='  license: MIT\n'),
            descriptor('1.1.0', words='One line\n    and another.'),
        ):
            self.commit({release.DESCRIPTOR: text})
            self.assertIn(
                "releases nothing: nothing `INSTALL gtfs` gives has changed since v1.1.0. It sends", self.plan()
            )
            self.assertIn('Submitted "Update gtfs docs"', self.submit())
            self.git('reset', '-q', '--hard', 'HEAD~1')
        self.commit({release.DESCRIPTOR: descriptor('1.1.0', extra=people + '  excluded_platforms: wasm_mvp\n')})
        self.assertIn('releases gtfs 1.1.1', self.plan())

    def test_new_text_joins_the_open_pull_request_of_the_same_version(self):
        self.commit({'sql/a.sql': '2'})
        self.publish()
        self.submit()
        tagged = release.commit_of('v1.1.1')
        self.api.pulls, self.api.branch, self.api.writes = [pull()], True, []
        self.commit({release.FUNCTIONS: CSV.replace('Note.', 'N.')})
        self.assertIn('No release', self.publish())
        self.assertIn('Updated the open pull request, "Update gtfs to 1.1.1": old-pull', self.submit())
        self.assertEqual(self.writes(), ['trees', 'commits', release.BRANCH], 'title and description stay')
        self.assertEqual(self.api.files[release.FORK, release.UPSTREAM_FUNCTIONS], CSV.replace('Note.', 'N.'))
        self.assertEqual(self.api.files[release.FORK, release.UPSTREAM_DESCRIPTOR], descriptor('1.1.1', tagged))
        self.api.writes = []
        self.commit({'README.md': '2'})
        self.assertIn('is open: old-pull', self.submit())
        self.assertEqual((self.writes(), len(self.created)), ([], 1))

    def test_a_release_takes_over_an_open_text_pull_request(self):
        self.commit({release.FUNCTIONS: CSV.replace('Note.', 'N.')})
        self.submit()
        self.api.pulls, self.api.branch, self.api.writes = [pull(title=release.DOCS_TITLE)], True, []
        self.commit({'sql/a.sql': '2'})
        self.publish()
        self.assertIn('Updated the open pull request, "Update gtfs to 1.1.1"', self.submit())
        self.assertEqual(self.api.writes[-1][2]['title'], 'Update gtfs to 1.1.1')

    def test_a_closed_text_pull_request_is_not_opened_again_until_the_text_changes(self):
        self.commit({release.FUNCTIONS: CSV.replace('Note.', 'N.')})
        self.submit()
        self.api.pulls, self.api.writes = [pull('closed', title=release.DOCS_TITLE)], []
        self.commit({'README.md': '2'})
        self.assertIn('::warning::DuckDB closed "Update gtfs docs" without merging', self.submit())
        self.assertEqual(self.writes(), [])
        self.commit({release.FUNCTIONS: CSV.replace('Note.', 'M.')})
        self.assertIn('Submitted "Update gtfs docs"', self.submit())

    def test_text_duckdb_edited_is_not_written_over(self):
        for path, edit in (
            (release.UPSTREAM_FUNCTIONS, 'h,H.,H.,SELECT h();\n'),
            (release.UPSTREAM_DESCRIPTOR, '# x\n'),
        ):
            before = self.api.files[release.UPSTREAM, path]
            self.api.files[release.UPSTREAM, path] += edit
            self.commit({release.FUNCTIONS: CSV.replace('Note.', edit[0])})
            self.assertIn("::warning::DuckDB edited gtfs's files", self.submit())
            self.api.files[release.UPSTREAM, path] = before
        added = descriptor('1.1.0', release.commit_of('v1.1.0'), extra='  excluded_platforms: wasm_mvp\n')
        self.api.files[release.UPSTREAM, release.UPSTREAM_DESCRIPTOR] = added
        self.commit({'README.md': '2'})
        self.assertIn('releases nothing', self.plan())
        self.assertIn("::warning::DuckDB edited gtfs's files", self.submit())
        self.assertEqual(self.writes(), [])

    def test_a_version_set_in_the_descriptor_is_used_with_its_changelog_section(self):
        self.commit({'sql/a.sql': '2', release.DESCRIPTOR: descriptor('1.2.0')})
        self.assertIn('releases gtfs 1.2.0', self.plan())
        self.publish()
        self.assertEqual((self.created[0][0], self.created[0][3]), ('v1.2.0', 'Adds g.\n\n- `g()`\n'))

    def test_patches_continue_after_an_automatic_release(self):
        for expected in ('1.1.1', '1.1.2'):
            self.commit({'sql/a.sql': expected})
            self.assertIn(f'Released gtfs {expected}', self.publish())
        self.commit({'README.md': '2'})
        self.assertIn('No release', self.publish())

    def test_a_second_release_updates_the_open_pull_request(self):
        self.commit({'sql/a.sql': '2'})
        self.publish()
        self.submit()
        self.api.pulls, self.api.branch, self.api.writes = [pull()], True, []
        self.api.files[release.FORK, release.UPSTREAM_DESCRIPTOR] += '# a maintainer edit\n'
        self.commit({'README.md': '2'})
        self.assertIn('is open: old-pull. It was edited there', self.submit())
        self.commit({release.FUNCTIONS: CSV.replace('Note.', 'N.')})
        self.assertIn('is open: old-pull. It was edited there', self.submit())
        self.assertEqual(self.writes(), [], 'edits on the open pull request stay')
        self.commit({'sql/a.sql': '3'})
        self.publish()
        self.assertIn('Updated the open pull request, "Update gtfs to 1.1.2": old-pull', self.submit())
        self.assertEqual([method for method, _path, _body in self.api.writes], ['POST', 'POST', 'PATCH', 'PATCH'])
        self.assertEqual(self.api.writes[-1][1], f'repos/{release.UPSTREAM}/pulls/7')
        self.assertEqual(self.api.writes[-1][2]['title'], 'Update gtfs to 1.1.2')
        self.api.writes = []  # the branch was pushed, but renaming the pull request failed
        self.assertIn('Updated the open pull request', self.submit())
        self.assertEqual(self.writes(), ['7'])
        self.api.pulls, self.api.writes = [pull(title='gtfs: new functions')], []
        self.assertIn('is open', self.submit())
        self.assertEqual(self.writes(), [], 'a title someone else chose stays')

    def test_a_closed_pull_request_is_not_opened_again_until_the_next_version(self):
        self.commit({'sql/a.sql': '2'})
        self.publish()
        self.api.pulls = [pull('closed')]
        self.assertIn('::warning::DuckDB closed', self.submit())
        self.api.pulls = [pull('closed', merged='2027-01-01T00:00:00Z')]
        self.assertIn('just merged', self.submit())
        self.assertEqual(self.writes(), [])
        self.commit({'sql/a.sql': '3'})
        self.publish()
        self.assertIn('Submitted "Update gtfs to 1.1.2"', self.submit())

    def test_without_a_token_the_release_fails_to_submit_and_a_rerun_completes_it(self):
        self.assertIn('::warning::NO TOKEN', self.submit('NO TOKEN'))
        self.commit({'sql/a.sql': '2'})
        self.publish()
        with self.assertRaisesRegex(release.ReleaseError, 'not submitted to DuckDB. NO TOKEN'):
            self.submit('NO TOKEN')
        self.assertEqual(self.writes(), [])
        self.assertIn('No release', self.publish())
        self.assertIn('Submitted "Update gtfs to 1.1.1"', self.submit())

    def test_a_rerun_finishes_a_release_that_was_only_tagged(self):
        self.commit({'sql/a.sql': '2'})
        with self.assertRaisesRegex(release.ReleaseError, 'upload failed'):
            self.publish(fail=True)
        self.assertIn('v1.1.1', self.tags_on_origin())
        tagged = release.commit_of('HEAD')
        for files in ({'README.md': '2'}, {'sql/a.sql': '3'}):
            self.commit(files)
            with self.assertRaisesRegex(release.ReleaseError, f'v1.1.1 has no .* of commit {tagged[:10]}'):
                self.publish()
        self.assertEqual(self.created, [])
        self.api.main = release.commit_of('HEAD')
        self.git('checkout', '-q', tagged)
        self.assertIn('Released gtfs 1.1.1', self.publish())
        self.assertEqual(self.created[0][:2], ('v1.1.1', 'v1.1.0'), 'notes start at the previous release')
        self.git('checkout', '-q', '-')
        self.assertIn('Released gtfs 1.1.2', self.publish())

    def test_deleting_an_unfinished_tag_lets_the_next_run_release(self):
        self.commit({'sql/a.sql': '2'})
        with self.assertRaisesRegex(release.ReleaseError, 'upload failed'):
            self.publish(fail=True)
        self.commit({'README.md': '2'})
        with self.assertRaisesRegex(release.ReleaseError, 'git push origin :refs/tags/v1.1.1'):
            self.publish()
        self.git('push', '-q', 'origin', ':refs/tags/v1.1.1')
        self.git('tag', '-d', 'v1.1.1')  # a new checkout does not have it
        self.assertIn('Released gtfs 1.1.1', self.publish())

    def test_binaries_of_another_commit_stop_before_the_tag(self):
        self.commit({'sql/a.sql': '2'})
        for self.built in (release.commit_of('HEAD~1')[:10], '', 'v1.1.0'):
            with self.assertRaisesRegex(release.ReleaseError, 'not from this commit'):
                self.publish()
        self.assertEqual(self.tags_on_origin(), '')
        self.built = 'v1.1.1'
        self.assertIn('Released gtfs 1.1.1', self.publish())

    def test_an_older_run_leaves_the_release_to_the_newer_merge(self):
        self.commit({'sql/a.sql': '2'})
        self.api.main = 'e' * 40
        self.assertIn('::warning::main is at eeeeeeeeee now', self.publish())
        self.assertIn('::warning::main is at eeeeeeeeee now', self.submit())
        self.assertEqual((self.created, self.writes(), self.tags_on_origin()), ([], [], ''))

    def test_a_tag_that_exists_elsewhere_is_not_moved(self):
        self.git('checkout', '-q', '-b', 'other')
        self.commit({'sql/a.sql': '9'})
        self.git('push', '-q', 'origin', 'HEAD:refs/tags/v1.1.1')
        self.git('checkout', '-q', '-')
        self.commit({'sql/a.sql': '2'})
        with self.assertRaisesRegex(release.ReleaseError, 'v1.1.1 already exists'):
            self.publish()
        self.assertEqual(self.created, [])

    def test_a_damaged_binary_stops_before_the_tag(self):
        self.commit({'sql/a.sql': '2'})
        with mock.patch.object(self, 'staged', lambda staged=self.staged: staged(damage=True)):
            with self.assertRaisesRegex(release.ReleaseError, 'does not match'):
                self.publish()
        self.assertEqual(self.tags_on_origin(), '')

    def test_plan_rejects_what_duckdb_could_not_use(self):
        self.api.files[release.UPSTREAM, release.UPSTREAM_DESCRIPTOR] = descriptor(
            '1.1.0', extra='  excluded_platforms: wasm_mvp\n'
        )
        self.commit({'sql/a.sql': '2'})
        with self.assertRaisesRegex(release.ReleaseError, 'excluded_platforms: wasm_mvp'):
            self.plan()
        self.api.files[release.UPSTREAM, release.UPSTREAM_DESCRIPTOR] = descriptor('1.1.0')
        self.commit({release.DESCRIPTOR: descriptor('1.2')})
        with self.assertRaisesRegex(release.ReleaseError, 'not a version'):
            self.plan()

    def test_a_setting_changed_here_is_submitted(self):
        old, new = '  excluded_platforms: wasm_mvp\n', '  excluded_platforms: wasm_eh\n'
        self.commit({release.DESCRIPTOR: descriptor('1.1.0', extra=old)})
        self.publish()
        self.api.files[release.UPSTREAM, release.UPSTREAM_DESCRIPTOR] = descriptor('1.1.1', extra=old)
        self.commit({release.DESCRIPTOR: descriptor('1.1.0', extra=new)})
        self.assertIn('releases gtfs 1.1.2', self.plan())
        self.publish()
        self.assertIn('Submitted "Update gtfs to 1.1.2"', self.submit())
        self.assertIn(new, self.api.files[release.FORK, release.UPSTREAM_DESCRIPTOR])

    def test_a_listed_version_without_a_tag_does_not_stop_a_release(self):
        self.api.files[release.UPSTREAM, release.UPSTREAM_DESCRIPTOR] = descriptor('1.0.9')
        self.commit({'sql/a.sql': '2'})
        self.assertIn('releases gtfs 1.1.1', self.plan())

    def test_duckdb_listing_another_commit_warns_and_a_newer_version_stops(self):
        self.api.files[release.UPSTREAM, release.UPSTREAM_DESCRIPTOR] = descriptor('1.1.0', 'b' * 40)
        self.assertIn('::warning::DuckDB lists gtfs 1.1.0 at another commit', self.submit())
        self.api.files[release.UPSTREAM, release.UPSTREAM_DESCRIPTOR] = descriptor('1.3.0')
        with self.assertRaisesRegex(release.ReleaseError, 'newer than'):
            self.submit()

    def test_a_token_that_could_not_be_checked_is_not_called_expired(self):
        for stderr, message in (
            ('gh: Bad credentials (HTTP 401)', 'expired'),
            ('connection reset', 'could not be checked'),
        ):
            failed = subprocess.CompletedProcess([], 1, '', stderr)
            with mock.patch.dict(os.environ, {release.TOKEN: 'x'}), mock.patch('subprocess.run', return_value=failed):
                self.assertIn(message, release.token_problem())


class RepositoryTests(unittest.TestCase):
    def test_this_repositorys_descriptor_and_functions_can_be_submitted(self):
        listed = (ROOT / release.DESCRIPTOR).read_text()
        with mock.patch.object(release, 'git', self.read):
            files, functions = release.community_files('9.9.9', 'f' * 40, listed)
        submitted = files[release.UPSTREAM_DESCRIPTOR]
        self.assertEqual((release.field(submitted, 'version'), release.field(submitted, 'ref')), ('9.9.9', 'f' * 40))
        self.assertGreater(functions, 300)

    @staticmethod
    def read(command, *arguments):
        return (ROOT / arguments[0].split(':', 1)[1]).read_text() if command == 'show' else 'f' * 40


if __name__ == '__main__':
    unittest.main()
