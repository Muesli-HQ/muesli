#!/usr/bin/env python3
"""Exercise the actual runs-on expressions without installing CI dependencies."""
import ast
from copy import deepcopy
import os
from pathlib import Path
import re
import shutil
import subprocess
import tempfile
import textwrap
import unittest

ROOT = Path(__file__).resolve().parents[1]
WORKFLOWS = {
    'ci.yml': 7,
    'ci-build-cache-experiment.yml': 2,
    'claude-code-review.yml': 2,
    'claude.yml': 1,
    'update-download-link.yml': 1,
    'xcode-cloud-dispatch.yml': 1,
}


def evaluate(expression, context):
    """Evaluate only the boolean/identity subset used by runner selection.

    Read expressions from YAML, not a second implementation of the policy.
    Reject unsupported syntax rather than executing arbitrary Python.
    """
    def resolve(match):
        def walk(value, keys):
            if not keys:
                return True if isinstance(value, dict) else value
            key, *tail = keys
            if key == '*':
                return [walk(item, tail) for item in value] if isinstance(value, list) else []
            return walk(value.get(key) if isinstance(value, dict) else None, tail)
        return repr(walk(context, match.group().split('.')))

    expression = re.sub(r"\b(?:github|needs|inputs|vars|env)(?:\.[\w*-]+)+", resolve, expression)
    expression = expression.replace('&&', ' and ').replace('||', ' or ')
    expression = re.sub(r'!(?!=)', ' not ', expression).strip()
    expression = re.sub(r'\b(true|false|null)\b', lambda m: {'true': 'True', 'false': 'False', 'null': 'None'}[m[0]], expression)

    def visit(node):
        if isinstance(node, ast.Constant):
            return node.value
        if isinstance(node, ast.UnaryOp) and isinstance(node.op, ast.Not):
            return not visit(node.operand)
        if isinstance(node, ast.BoolOp):
            value = visit(node.values[0])
            for operand in node.values[1:]:
                if isinstance(node.op, ast.And):
                    value = visit(operand) if value else value
                elif isinstance(node.op, ast.Or):
                    value = value if value else visit(operand)
                else:
                    raise ValueError('Unsupported boolean operator')
            return value
        if isinstance(node, ast.List):
            return [visit(item) for item in node.elts]
        if isinstance(node, ast.Call) and isinstance(node.func, ast.Name):
            args = [visit(arg) for arg in node.args]
            if node.func.id == 'contains' and len(args) == 2:
                return any(str(value).casefold() == str(args[1]).casefold() for value in args[0])
            if node.func.id == 'startsWith' and len(args) == 2:
                return str(args[0]).casefold().startswith(str(args[1]).casefold())
            if node.func.id == 'always' and not args:
                return True
            if node.func.id == 'cancelled' and not args:
                return bool(context.get('_cancelled', False))
            if node.func.id == 'format':
                return args[0].format(*args[1:])
        if isinstance(node, ast.Compare) and len(node.ops) == 1 and isinstance(node.ops[0], (ast.Eq, ast.NotEq)):
            left, right = visit(node.left), visit(node.comparators[0])
            if isinstance(left, str) and isinstance(right, str):
                left, right = left.casefold(), right.casefold()
            return (left == right) if isinstance(node.ops[0], ast.Eq) else (left != right)
        raise ValueError(f'Unsupported expression: {ast.dump(node)}')

    return visit(ast.parse(expression, mode='eval').body)


def context(event='pull_request', actor='pHequals7', labels=(), ref='refs/pull/698/merge',
            warm=False, action='synchronize', changed_label='ci:blacksmith', author='pHequals7',
            head_repo='Muesli-HQ/muesli', draft=False):
    return {'github': {'repository': 'Muesli-HQ/muesli', 'event_name': event, 'actor': actor,
                       'ref': ref, 'run_id': 123, 'event': {'action': action, 'label': {'name': changed_label},
                       'pull_request': {'draft': draft,
                                        'user': {'login': author},
                                        'head': {'repo': {'full_name': head_repo}},
                                        'labels': [{'name': l} for l in labels]}}},
            'inputs': {'warm_blacksmith_cache': warm}}


class RunnerRoutingTests(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.workflow = (ROOT / '.github/workflows/ci.yml').read_text()

    def expression(self, key):
        match = re.search(r'^      ' + key + r': \$\{\{ (.+) \}\}$', self.workflow, re.M)
        self.assertIsNotNone(match, key)
        return match[1]

    def job(self, name):
        return re.search(r'^  ' + re.escape(name) + r':\n(.*?)(?=^  [\w-]+:|\Z)', self.workflow, re.M | re.S)[1]

    def test_every_job_routes_only_explicit_opt_ins(self):
        scenarios = [
            ('unlabelled maintainer PR', context(), False),
            ('labelled maintainer PR', context(labels=['ci:blacksmith']), True),
            ('adding opt-in', context(labels=['ci:blacksmith'], action='labeled'), True),
            ('removing opt-in', context(action='unlabeled'), False),
            ('other label only', context(labels=['bug']), False),
            ('maintainer selects bot PR', context(labels=['ci:blacksmith'], author='blacksmith-sh[bot]'), True),
            ('maintainer selects community PR', context(labels=['ci:blacksmith'], author='contributor'), True),
            ('community update to opted-in PR', context(labels=['ci:blacksmith'], actor='contributor'), False),
            ('bot update to opted-in PR', context(labels=['ci:blacksmith'], actor='github-actions[bot]'), False),
            ('merge into main', context(event='push', ref='refs/heads/main'), False),
            ('merge_group without toggle', context(event='merge_group', ref='refs/heads/gh-readonly-queue/main/pr-1'), False),
            ('push cannot spoof an opt-in', context(event='push', labels=['ci:blacksmith'], warm=True), False),
            ('ordinary manual main run', context(event='workflow_dispatch', ref='refs/heads/main'), False),
            ('manual main warm-up', context(event='workflow_dispatch', ref='refs/heads/main', warm=True), True),
            ('manual feature warm-up', context(event='workflow_dispatch', ref='refs/heads/feature', warm=True), False),
            ('contributor main warm-up', context(event='workflow_dispatch', ref='refs/heads/main', warm=True, actor='contributor'), False),
            ('missing actor', context(labels=['ci:blacksmith'], actor=None), False),
            ('issue comment', context(event='issue_comment', labels=['ci:blacksmith']), False),
        ]
        for filename, count in WORKFLOWS.items():
            text = (ROOT / '.github/workflows' / filename).read_text()
            if filename != 'ci.yml':
                self.assertNotIn('blacksmith-', text, filename)
                self.assertEqual(len(re.findall(r'^    runs-on: (ubuntu-latest|macos-26)$', text, re.M)), count)
                continue
            expressions = re.findall(r'^    runs-on: >-\n((?:      .+\n)+)', text, re.M)
            self.assertEqual(len(expressions), count)
            for block in expressions:
                expression = ' '.join(block.split()).removeprefix('${{').removesuffix('}}').strip()
                native = 'blacksmith-6vcpu-macos-26' in expression
                paid = 'blacksmith-6vcpu-macos-26' if native else 'blacksmith-4vcpu-ubuntu-2404'
                free = 'macos-26' if native else 'ubuntu-latest'
                for name, ctx, allowed in scenarios:
                    for rerunner in ('pHequals7', 'contributor'):
                        ctx['github']['triggering_actor'] = rerunner
                        with self.subTest(case=name, rerunner=rerunner, runner=paid):
                            self.assertEqual(evaluate(expression, ctx), paid if allowed else free)
                    fork = deepcopy(ctx)
                    fork['github']['repository'] = 'contributor/muesli'
                    self.assertEqual(evaluate(expression, fork), free)

    def test_main_cache_writes_require_push_or_authorized_warm_up(self):
        warm = self.expression('warm_blacksmith_cache')
        write = self.expression('cache_write_allowed')
        cases = [
            (context(event='push', ref='refs/heads/main'), False, True),
            (context(event='push', ref='refs/heads/feature'), False, False),
            (context(labels=['ci:blacksmith']), False, False),
            (context(event='workflow_dispatch', ref='refs/heads/main'), False, False),
            (context(event='workflow_dispatch', ref='refs/heads/main', warm=True), True, True),
            (context(event='workflow_dispatch', ref='refs/heads/feature', warm=True), False, False),
            (context(event='workflow_dispatch', ref='refs/heads/main', warm=True, actor='contributor'), False, False),
        ]
        for ctx, should_warm, should_write in cases:
            with self.subTest(context=ctx):
                self.assertEqual(bool(evaluate(warm, ctx)), should_warm)
                self.assertEqual(bool(evaluate(write, ctx)), should_write)
        validation = self.job('changes').split('      - name: Validate manual cache warm-up')[1].split('      - uses:')[0]
        self.assertIn('WARM_ALLOWED: ${{ ' + warm + ' }}', validation)
        self.assertIn('"$CACHE_DISABLED" == "true"', validation)
        self.assertIn('exit 1', validation)
        for name in ('test_shards', 'update-flow'):
            condition = re.search(r'^    if: (.+)$', self.job(name), re.M)[1]
            for warm_mode in ('true', 'false'):
                ctx = {'needs': {'changes': {'outputs': {'native_or_packaging': 'true', 'full_ci': 'true', 'warm_blacksmith_cache': warm_mode}}}}
                self.assertEqual(bool(evaluate(condition, ctx)), warm_mode == 'false')

    def test_unrelated_labels_neither_replace_gate_nor_cancel_real_ci(self):
        self.assertIn('converted_to_draft, labeled, unlabeled]', self.workflow)
        group = re.search(r'^  group: (.+)$', self.workflow, re.M)[1]
        def render(template, ctx):
            return re.sub(r'\$\{\{ (.*?) \}\}', lambda m: str(evaluate(m[1], ctx)), template)
        normal = render(group, context())
        self.assertEqual(normal, 'ci-refs/pull/698/merge')
        gate_name = re.search(r'^    name: (.+)$', self.job('ci-gate'), re.M)[1]
        for action in ('labeled', 'unlabeled', 'synchronize'):
            for label in ('ci:blacksmith', 'self-host', 'ci:xcode-cloud', 'ci:release-check', 'bug'):
                ctx = context(action=action, changed_label=label)
                relevant = action == 'synchronize' or label in ('ci:blacksmith', 'self-host', 'ci:xcode-cloud', 'ci:release-check')
                for job in ('changes', 'classifier-tests', 'ci-gate'):
                    condition = re.search(r'^    if: >-\n((?:      .+\n)+)', self.job(job), re.M)[1]
                    self.assertEqual(bool(evaluate(' '.join(condition.split()), ctx)), relevant)
                self.assertEqual(render(gate_name, ctx), 'ci-gate' if relevant else 'ignored-label-event')
                self.assertEqual(render(group, ctx) == normal, relevant)
        main = context(event='push', ref='refs/heads/main')
        warming = context(event='workflow_dispatch', ref='refs/heads/main', warm=True)
        self.assertNotEqual(render(group, main), render(group, warming))
        self.assertEqual(render(gate_name, warming), 'blacksmith-cache-warm')
        self.assertEqual(render(gate_name, main), 'ci-gate')

    def test_private_mac_requires_enabled_trusted_same_repo_pr(self):
        ctx = context(labels=['self-host'])
        ctx['vars'] = {'M5_CI_ENABLED': 'true'}
        ctx['github']['triggering_actor'] = 'pHequals7'
        ctx['github']['event']['pull_request']['head'] = {'repo': {'full_name': 'Muesli-HQ/muesli'}}
        expression = self.expression('self_host')
        self.assertTrue(evaluate(expression, ctx))
        for path, value in [
            (('vars', 'M5_CI_ENABLED'), 'false'),
            (('github', 'event_name'), 'push'),
            (('github', 'actor'), 'contributor'),
            (('github', 'triggering_actor'), 'contributor'),
            (('github', 'event', 'pull_request', 'user', 'login'), 'contributor'),
            (('github', 'event', 'pull_request', 'head', 'repo', 'full_name'), 'fork/muesli'),
            (('github', 'event', 'pull_request', 'labels'), []),
            (('github', 'event', 'pull_request', 'labels'), [{'name': 'self-host'}, {'name': 'ci:blacksmith'}]),
        ]:
            case = deepcopy(ctx)
            target = case
            for key in path[:-1]:
                target = target[key]
            target[path[-1]] = value
            self.assertFalse(evaluate(expression, case), path)

    def test_private_mac_merge_queue_requires_enabled_toggle_and_trusted_ref(self):
        ctx = context(event='merge_group', ref='refs/heads/gh-readonly-queue/main/pr-899-abc')
        ctx['vars'] = {'M5_CI_ENABLED': 'true', 'M5_MERGE_QUEUE_ENABLED': 'true'}
        ctx['github']['triggering_actor'] = 'pHequals7'
        expression = self.expression('self_host')
        self.assertTrue(evaluate(expression, ctx))
        for path, value in [
            (('vars', 'M5_MERGE_QUEUE_ENABLED'), 'false'),
            (('vars', 'M5_MERGE_QUEUE_ENABLED'), None),
            (('vars', 'M5_CI_ENABLED'), 'false'),
            (('github', 'event_name'), 'push'),
            (('github', 'ref'), 'refs/heads/gh-readonly-queue/other/pr-1'),
            (('github', 'ref'), 'refs/heads/main'),
            (('github', 'actor'), 'contributor'),
            (('github', 'triggering_actor'), 'contributor'),
            (('github', 'repository'), 'fork/muesli'),
        ]:
            case = deepcopy(ctx)
            target = case
            for key in path[:-1]:
                target = target[key]
            target[path[-1]] = value
            self.assertFalse(evaluate(expression, case), path)

        def parse_if(job_name):
            job = self.job(job_name)
            multiline = re.search(r'^    if: >-\n((?:      .+\n)+)', job, re.M)
            if multiline:
                return ' '.join(multiline[1].split())
            return re.search(r'^    if: (.+)$', job, re.M)[1]

        m5_if = parse_if('m5-tests')
        build_if = parse_if('build_release')
        test_if = parse_if('test_shards')
        native_ctx = {'needs': {'changes': {'outputs': {
            'self_host': 'true', 'native_or_packaging': 'true', 'release_check': 'true', 'warm_blacksmith_cache': 'false',
        }}}}
        docs_ctx = {'needs': {'changes': {'outputs': {
            'self_host': 'true', 'native_or_packaging': 'false', 'release_check': 'true', 'warm_blacksmith_cache': 'false',
        }}}}
        self.assertTrue(evaluate(m5_if, native_ctx))
        self.assertFalse(evaluate(build_if, native_ctx))
        self.assertFalse(evaluate(test_if, native_ctx))
        self.assertFalse(evaluate(m5_if, docs_ctx))
        self.assertFalse(evaluate(build_if, docs_ctx))
        self.assertFalse(evaluate(test_if, docs_ctx))

    def test_xcode_cloud_requires_enabled_trusted_same_repo_pr(self):
        ctx = context(labels=['ci:xcode-cloud'])
        ctx['vars'] = {'XCODE_CLOUD_CI_ENABLED': 'true', 'M5_CI_ENABLED': 'true'}
        ctx['github']['triggering_actor'] = 'pHequals7'
        ctx['github']['event']['pull_request']['head'] = {'repo': {'full_name': 'Muesli-HQ/muesli'}}
        expression = self.expression('xcode_cloud')
        self.assertTrue(evaluate(expression, ctx))
        for path, value in [
            (('vars', 'XCODE_CLOUD_CI_ENABLED'), 'false'),
            (('github', 'event_name'), 'push'),
            (('github', 'actor'), 'contributor'),
            (('github', 'triggering_actor'), 'contributor'),
            (('github', 'event', 'pull_request', 'user', 'login'), 'contributor'),
            (('github', 'event', 'pull_request', 'head', 'repo', 'full_name'), 'fork/muesli'),
            (('github', 'event', 'pull_request', 'labels'), []),
            (('github', 'event', 'pull_request', 'labels'), [{'name': 'ci:xcode-cloud'}, {'name': 'ci:blacksmith'}]),
            (('github', 'event', 'pull_request', 'labels'), [{'name': 'ci:xcode-cloud'}, {'name': 'self-host'}]),
        ]:
            case = deepcopy(ctx)
            target = case
            for key in path[:-1]:
                target = target[key]
            target[path[-1]] = value
            self.assertFalse(evaluate(expression, case), path)

        # When M5 is disabled, self-host + ci:xcode-cloud routes to Xcode Cloud.
        fallback = deepcopy(ctx)
        fallback['vars']['M5_CI_ENABLED'] = 'false'
        fallback['github']['event']['pull_request']['labels'] = [{'name': 'ci:xcode-cloud'}, {'name': 'self-host'}]
        self.assertTrue(evaluate(expression, fallback))
        self.assertFalse(evaluate(self.expression('self_host'), fallback))

    def test_xcode_cloud_merge_queue_requires_enabled_toggle_and_trusted_ref(self):
        ctx = context(event='merge_group', ref='refs/heads/gh-readonly-queue/main/pr-906-abc')
        ctx['vars'] = {
            'XCODE_CLOUD_CI_ENABLED': 'true',
            'XCODE_CLOUD_MERGE_QUEUE_ENABLED': 'true',
            'M5_CI_ENABLED': 'true',
            'M5_MERGE_QUEUE_ENABLED': 'false',
        }
        ctx['github']['triggering_actor'] = 'pHequals7'
        expression = self.expression('xcode_cloud')
        self.assertTrue(evaluate(expression, ctx))
        for path, value in [
            (('vars', 'XCODE_CLOUD_MERGE_QUEUE_ENABLED'), 'false'),
            (('vars', 'XCODE_CLOUD_MERGE_QUEUE_ENABLED'), None),
            (('vars', 'XCODE_CLOUD_CI_ENABLED'), 'false'),
            (('vars', 'M5_MERGE_QUEUE_ENABLED'), 'true'),
            (('github', 'event_name'), 'push'),
            (('github', 'ref'), 'refs/heads/gh-readonly-queue/other/pr-1'),
            (('github', 'ref'), 'refs/heads/main'),
            (('github', 'actor'), 'contributor'),
            (('github', 'triggering_actor'), 'contributor'),
            (('github', 'repository'), 'fork/muesli'),
        ]:
            case = deepcopy(ctx)
            target = case
            for key in path[:-1]:
                target = target[key]
            target[path[-1]] = value
            self.assertFalse(evaluate(expression, case), path)

        def parse_if(job_name):
            job = self.job(job_name)
            multiline = re.search(r'^    if: >-\n((?:      .+\n)+)', job, re.M)
            if multiline:
                return ' '.join(multiline[1].split())
            return re.search(r'^    if: (.+)$', job, re.M)[1]

        xc_if = parse_if('xcode-cloud-tests')
        m5_if = parse_if('m5-tests')
        build_if = parse_if('build_release')
        test_if = parse_if('test_shards')
        native_ctx = {'needs': {'changes': {'outputs': {
            'self_host': 'false', 'xcode_cloud': 'true', 'native_or_packaging': 'true',
            'release_check': 'true', 'warm_blacksmith_cache': 'false',
        }}}}
        docs_ctx = {'needs': {'changes': {'outputs': {
            'self_host': 'false', 'xcode_cloud': 'true', 'native_or_packaging': 'false',
            'release_check': 'true', 'warm_blacksmith_cache': 'false',
        }}}}
        self.assertTrue(evaluate(xc_if, native_ctx))
        self.assertFalse(evaluate(m5_if, native_ctx))
        self.assertFalse(evaluate(build_if, native_ctx))
        self.assertFalse(evaluate(test_if, native_ctx))
        self.assertFalse(evaluate(xc_if, docs_ctx))
        self.assertFalse(evaluate(build_if, docs_ctx))
        self.assertFalse(evaluate(test_if, docs_ctx))

    def test_hosted_prs_consolidate_macos_checks_and_gate_release_builds(self):
        self.assertIn('  merge_group:\n    types: [checks_requested]\n', self.workflow)
        release_check = self.expression('release_check')
        cases = [
            ('ordinary ready PR', context(), False),
            ('ordinary draft PR', context(draft=True), False),
            ('ready PR with ci:release-check', context(labels=['ci:release-check']), True),
            ('draft PR with ci:release-check', context(labels=['ci:release-check'], draft=True), False),
            ('community ready PR with ci:release-check', context(actor='contributor', author='contributor', head_repo='contributor/muesli', labels=['ci:release-check']), True),
            ('push to main', context(event='push', ref='refs/heads/main'), True),
            ('merge_group batch', context(event='merge_group', ref='refs/heads/gh-readonly-queue/main/pr-1'), True),
            ('manual dispatch', context(event='workflow_dispatch', ref='refs/heads/main'), True),
        ]
        for label, ctx, expected in cases:
            with self.subTest(case=label):
                self.assertEqual(bool(evaluate(release_check, ctx)), expected)

        # Standalone ai-elements, cli-smoke, and community_macos_checks jobs
        # are folded into test_shards so hosted PRs request at most one macos-26 VM.
        for removed in ('ai-elements', 'cli-smoke', 'community_macos_checks'):
            self.assertIsNone(re.search(r'^  ' + re.escape(removed) + r':\n', self.workflow, re.M), removed)

        test_job = self.job('test_shards')
        self.assertIn('echo "MUESLI_SWIFTPM_SCRATCH_PATH=${RUNNER_TEMP}/muesli-spm-debug" >> "$GITHUB_ENV"', test_job)
        self.assertIn('MUESLI_SWIFTPM_BUILD_SYSTEM: native', test_job)
        self.assertIn('./scripts/test_packaged_cli.sh', test_job)
        self.assertIn('swift test --package-path native/AIElementsSwift', test_job)
        self.assertLess(
            test_job.index('./scripts/test_packaged_cli.sh'),
            test_job.index('python3 native/AIElementsSwift/Scripts/generate_icons.py'),
        )

        build_if = ' '.join(re.search(r'^    if: >-\n((?:      .+\n)+)', self.job('build_release'), re.M)[1].split())
        for self_host in ('true', 'false'):
            for xcode_cloud in ('true', 'false'):
                for release_flag in ('true', 'false'):
                    ctx = {'needs': {'changes': {'outputs': {
                        'self_host': self_host,
                        'xcode_cloud': xcode_cloud,
                        'native_or_packaging': 'true',
                        'release_check': release_flag,
                    }}}}
                    self.assertEqual(
                        bool(evaluate(build_if, ctx)),
                        self_host == 'false' and xcode_cloud == 'false' and release_flag == 'true',
                    )

        gate = self.job('ci-gate')
        self.assertIn('RELEASE_REQUIRED:', gate)
        self.assertIn('TEST_SHARDS_REQUIRED:', gate)
        self.assertIn('needs.changes.outputs.release_check == \'true\'', gate)
        self.assertIn('needs.test_shards.result', gate)

    def test_merge_group_classifies_base_to_head_and_fails_closed(self):
        changes_job = self.job('changes')
        step_match = re.search(
            r'      - name: Classify changed files\n'
            r'        id: classify\n'
            r'        env:\n((?:          .+\n)+)'
            r'        run: \|\n((?:(?:          .*)?\n)+)',
            changes_job,
        )
        self.assertIsNotNone(step_match, 'Classify changed files step should bind env vars and run script')
        env_block, run_block = step_match[1], step_match[2]
        self.assertIn('MERGE_GROUP_BASE_SHA: ${{ github.event.merge_group.base_sha }}', env_block)
        self.assertIn('MERGE_GROUP_HEAD_SHA: ${{ github.event.merge_group.head_sha }}', env_block)
        script = textwrap.dedent(run_block)
        self.assertIn('./scripts/classify_changed_files.sh', script)

        def parse_if(job_name):
            job = self.job(job_name)
            multiline = re.search(r'^    if: >-\n((?:      .+\n)+)', job, re.M)
            if multiline:
                return ' '.join(multiline[1].split())
            return re.search(r'^    if: (.+)$', job, re.M)[1]

        build_if = parse_if('build_release')
        test_if = parse_if('test_shards')
        update_if = parse_if('update-flow')

        with tempfile.TemporaryDirectory() as tmp:
            repo = Path(tmp)
            scripts_dir = repo / 'scripts'
            scripts_dir.mkdir()
            shutil.copy2(ROOT / 'scripts/classify_changed_files.sh', scripts_dir / 'classify_changed_files.sh')

            def git(*args):
                return subprocess.run(
                    ['git', *args],
                    cwd=repo,
                    check=True,
                    text=True,
                    capture_output=True,
                ).stdout.strip()

            git('init', '-q')
            git('config', 'user.name', 'Test')
            git('config', 'user.email', 'test@example.com')

            def commit(rel_path, content, message):
                target = repo / rel_path
                target.parent.mkdir(parents=True, exist_ok=True)
                target.write_text(content)
                git('add', rel_path)
                git('commit', '-q', '-m', message)
                return git('rev-parse', 'HEAD')

            base_sha = commit('README.md', 'base\n', 'base')
            docs_sha = commit('README.md', 'docs update\n', 'docs only')
            mixed_sha = commit('native/MuesliNative/Sources/App.swift', 'struct App {}\n', 'code change')
            (repo / 'docs').mkdir(exist_ok=True)
            git('mv', 'native/MuesliNative/Sources/App.swift', 'docs/moved-app.txt')
            git('commit', '-q', '-m', 'move source into docs')
            renamed_source_sha = git('rev-parse', 'HEAD')

            git('checkout', '-q', base_sha)
            metadata_sha = commit('docs/appcast.xml', '<rss/>\n', 'metadata only')
            git('mv', 'docs/appcast.xml', 'docs/archived-appcast.txt')
            git('commit', '-q', '-m', 'move appcast to generic docs path')
            renamed_appcast_sha = git('rev-parse', 'HEAD')

            git('checkout', '-q', base_sha)
            model_catalog_sha = commit('docs/models/cleanup-models.json', '{}\n', 'cleanup model catalog')

            def run_classify(event_name, **extra_env):
                output_file = repo / 'github_output.txt'
                output_file.write_text('')
                env = {
                    **os.environ,
                    'GITHUB_OUTPUT': str(output_file),
                    'EVENT_NAME': event_name,
                    'PR_BASE_SHA': '',
                    'PR_HEAD_SHA': '',
                    'MERGE_GROUP_BASE_SHA': '',
                    'MERGE_GROUP_HEAD_SHA': '',
                    'PUSH_BEFORE_SHA': '',
                    'PUSH_HEAD_SHA': '',
                    **extra_env,
                }
                subprocess.run(['bash', '-e', '-c', script], cwd=repo, env=env, check=True, text=True, capture_output=True)
                return dict(line.split('=', 1) for line in output_file.read_text().splitlines() if '=' in line)

            def evaluate_jobs(outputs):
                ctx = {'needs': {'changes': {'outputs': {
                    'self_host': 'false',
                    'release_check': 'true',
                    'warm_blacksmith_cache': 'false',
                    **outputs,
                }}}}
                return (
                    bool(evaluate(build_if, ctx)),
                    bool(evaluate(test_if, ctx)),
                    bool(evaluate(update_if, ctx)),
                )

            docs_out = run_classify('merge_group', MERGE_GROUP_BASE_SHA=base_sha, MERGE_GROUP_HEAD_SHA=docs_sha)
            self.assertEqual(docs_out['docs_only'], 'true')
            self.assertEqual(docs_out['native_or_packaging'], 'false')
            self.assertEqual(docs_out['full_ci'], 'false')
            self.assertEqual(evaluate_jobs(docs_out), (False, False, False))

            metadata_out = run_classify('merge_group', MERGE_GROUP_BASE_SHA=base_sha, MERGE_GROUP_HEAD_SHA=metadata_sha)
            self.assertEqual(metadata_out['native_or_packaging'], 'false')
            self.assertEqual(metadata_out['full_ci'], 'true')
            self.assertEqual(evaluate_jobs(metadata_out), (False, False, True))

            mixed_out = run_classify('merge_group', MERGE_GROUP_BASE_SHA=base_sha, MERGE_GROUP_HEAD_SHA=mixed_sha)
            self.assertEqual(mixed_out['native_or_packaging'], 'true')
            self.assertEqual(mixed_out['full_ci'], 'true')
            self.assertEqual(evaluate_jobs(mixed_out), (True, True, True))

            renamed_source_out = run_classify(
                'merge_group',
                MERGE_GROUP_BASE_SHA=mixed_sha,
                MERGE_GROUP_HEAD_SHA=renamed_source_sha,
            )
            self.assertEqual(renamed_source_out['app_source'], 'true')
            self.assertEqual(renamed_source_out['native_or_packaging'], 'true')
            self.assertEqual(evaluate_jobs(renamed_source_out), (True, True, True))

            renamed_appcast_out = run_classify(
                'merge_group',
                MERGE_GROUP_BASE_SHA=metadata_sha,
                MERGE_GROUP_HEAD_SHA=renamed_appcast_sha,
            )
            self.assertEqual(renamed_appcast_out['release_surface'], 'true')
            self.assertEqual(renamed_appcast_out['full_ci'], 'true')
            self.assertEqual(evaluate_jobs(renamed_appcast_out), (False, False, True))

            catalog_out = run_classify(
                'merge_group',
                MERGE_GROUP_BASE_SHA=base_sha,
                MERGE_GROUP_HEAD_SHA=model_catalog_sha,
            )
            self.assertEqual(catalog_out['native_or_packaging'], 'true')
            self.assertEqual(catalog_out['full_ci'], 'true')
            self.assertEqual(evaluate_jobs(catalog_out), (True, True, True))

            zero_sha = '0' * 40
            fail_closed_cases = [
                ('missing base_sha', {'MERGE_GROUP_HEAD_SHA': docs_sha}),
                ('zero base_sha', {'MERGE_GROUP_BASE_SHA': zero_sha, 'MERGE_GROUP_HEAD_SHA': docs_sha}),
                ('missing head_sha', {'MERGE_GROUP_BASE_SHA': base_sha}),
                ('zero head_sha', {'MERGE_GROUP_BASE_SHA': base_sha, 'MERGE_GROUP_HEAD_SHA': zero_sha}),
                ('flag-like base_sha', {'MERGE_GROUP_BASE_SHA': '--stat', 'MERGE_GROUP_HEAD_SHA': docs_sha}),
                ('ref-like head_sha', {'MERGE_GROUP_BASE_SHA': base_sha, 'MERGE_GROUP_HEAD_SHA': 'HEAD'}),
                ('invalid sha', {'MERGE_GROUP_BASE_SHA': 'deadbeef' * 5, 'MERGE_GROUP_HEAD_SHA': docs_sha}),
                ('empty diff', {'MERGE_GROUP_BASE_SHA': base_sha, 'MERGE_GROUP_HEAD_SHA': base_sha}),
            ]
            for label, extra in fail_closed_cases:
                with self.subTest(case=label):
                    out = run_classify('merge_group', **extra)
                    self.assertEqual(out['unknown'], 'true')
                    self.assertEqual(out['native_or_packaging'], 'true')
                    self.assertEqual(out['full_ci'], 'true')
                    self.assertEqual(evaluate_jobs(out), (True, True, True))

            dispatch_out = run_classify('workflow_dispatch')
            self.assertEqual(dispatch_out['unknown'], 'true')
            self.assertEqual(dispatch_out['native_or_packaging'], 'true')
            self.assertEqual(evaluate_jobs(dispatch_out), (True, True, True))

        self.assertIn('UPDATE_FLOW_REQUIRED:', self.job('ci-gate'))

    def test_blacksmith_merge_queue_requires_enabled_toggle_without_m5_and_trusted_ref(self):
        expressions = re.findall(r'^    runs-on: >-\n((?:      .+\n)+)', self.workflow, re.M)
        self.assertEqual(len(expressions), WORKFLOWS['ci.yml'])
        ctx = context(event='merge_group', ref='refs/heads/gh-readonly-queue/main/pr-906-abc')
        ctx['vars'] = {
            'BLACKSMITH_MERGE_QUEUE_ENABLED': 'true',
            'M5_CI_ENABLED': 'true',
            'M5_MERGE_QUEUE_ENABLED': 'false',
            'XCODE_CLOUD_CI_ENABLED': 'true',
            'XCODE_CLOUD_MERGE_QUEUE_ENABLED': 'false',
        }
        write = self.expression('cache_write_allowed')
        self.assertFalse(bool(evaluate(write, ctx)))
        for block in expressions:
            expression = ' '.join(block.split()).removeprefix('${{').removesuffix('}}').strip()
            native = 'blacksmith-6vcpu-macos-26' in expression
            paid = 'blacksmith-6vcpu-macos-26' if native else 'blacksmith-4vcpu-ubuntu-2404'
            free = 'macos-26' if native else 'ubuntu-latest'
            self.assertEqual(evaluate(expression, ctx), paid)
            xc_disabled = deepcopy(ctx)
            xc_disabled['vars']['XCODE_CLOUD_CI_ENABLED'] = 'false'
            xc_disabled['vars']['XCODE_CLOUD_MERGE_QUEUE_ENABLED'] = 'true'
            self.assertEqual(evaluate(expression, xc_disabled), paid)
            for path, value in [
                (('vars', 'BLACKSMITH_MERGE_QUEUE_ENABLED'), 'false'),
                (('vars', 'BLACKSMITH_MERGE_QUEUE_ENABLED'), None),
                (('vars', 'M5_MERGE_QUEUE_ENABLED'), 'true'),
                (('vars', 'XCODE_CLOUD_MERGE_QUEUE_ENABLED'), 'true'),
                (('github', 'actor'), 'contributor'),
                (('github', 'repository'), 'fork/muesli'),
                (('github', 'ref'), 'refs/heads/gh-readonly-queue/other/pr-1'),
                (('github', 'ref'), 'refs/heads/main'),
                (('github', 'event_name'), 'push'),
            ]:
                case = deepcopy(ctx)
                target = case
                for key in path[:-1]:
                    target = target[key]
                target[path[-1]] = value
                with self.subTest(runner=paid, path=path, value=value):
                    self.assertEqual(evaluate(expression, case), free)

    def test_regression_suite_is_registered(self):
        self.assertIn('run: python3 ./scripts/test_ci_runner_routing.py', self.workflow)


if __name__ == '__main__':
    unittest.main()
