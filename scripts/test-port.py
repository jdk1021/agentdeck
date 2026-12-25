#!/usr/bin/env python3
"""Credential-free integration checks for the native CLI and macOS adaptation."""
from pathlib import Path
import ast
import hashlib
import importlib.util
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tempfile
import tomllib
import unittest

ROOT = Path(__file__).resolve().parent.parent
CLI = Path(os.environ.get('AGENTDECK_TEST_CLI', ROOT / '.build/debug/agentdeck')).resolve()
PYTHON = ROOT / 'Runtime/python/bin/python3'


class PortTests(unittest.TestCase):
    def setUp(self):
        self.temp = tempfile.TemporaryDirectory(prefix='AgentDeck port tests ')
        self.addCleanup(self.temp.cleanup)
        self.root = Path(self.temp.name)
        self.home = self.root / 'home'; self.home.mkdir()
        self.bin = self.root / 'tools with spaces'; self.bin.mkdir()
        self.env = {'HOME': str(self.home), 'PATH': f'{self.bin}:/usr/bin:/bin:/usr/sbin:/sbin',
                    'AGENTDECK_HOME': str(self.root / 'app'), 'AGENTDECK_RUNTIME': str(ROOT / 'Runtime'),
                    'AGENTDECK_FIXTURE_MODE': '1', 'LANG': 'en_US.UTF-8'}

    def cli(self, *args, ok=True, env=None):
        result = subprocess.run([str(CLI), *args], env=env or self.env, cwd=ROOT, capture_output=True, text=True, timeout=60)
        if ok: self.assertEqual(result.returncode, 0, result.stderr)
        else: self.assertNotEqual(result.returncode, 0)
        return result

    def fake(self, name, text):
        file = self.bin / name; file.write_text(text); file.chmod(0o755); return file

    def add(self, provider='claude'):
        self.cli('account', 'add', provider, 'Fixture Work')
        registry = json.loads(self.cli('account', 'list', provider).stdout)
        return registry['accounts'][-1]

    def fake_claude(self):
        agent = self.fake('actual claude', f'''#!{PYTHON}
import json,os,sys
if sys.argv[1:] == ['auth','login']: sys.exit(0)
print(json.dumps({{'home':os.environ.get('CLAUDE_CONFIG_DIR'), 'secure':os.environ.get('CLAUDE_SECURESTORAGE_CONFIG_DIR'), 'key':bool(os.environ.get('ANTHROPIC_API_KEY')), 'args':sys.argv[1:]}}))
''')
        self.fake('mise', '#!/bin/sh\nif [ "$1 $2" = "which claude" ]; then\n  printf \'%s\\n\' ' + "'" + str(agent).replace("'", "'\"'\"'") + "'\nelse exit 1; fi\n")

    def test_inventory_has_exactly_all_collectors(self):
        inventory = json.loads((ROOT / 'docs/upstream-inventory.json').read_text())
        expected = {p['id'] for p in inventory['collectors']}
        actual = {f.name.removeprefix('agentdeck-collect-') for f in (ROOT / 'Runtime/bin').iterdir()}
        self.assertEqual(expected, actual); self.assertEqual(len(actual), 23)
        self.assertIn('grok', expected)

    def test_provider_and_status_lists_preserve_display_groups(self):
        trailing = {'deepseek', 'kimi', 'minimax', 'qwen', 'zai'}
        catalog = self.cli('providers').stdout.splitlines()
        ids = [line.split('\t')[0] for line in catalog]
        self.assertEqual(len(ids), 23)
        self.assertEqual(set(ids[-len(trailing):]), trailing)
        self.assertLess(ids.index('cursor'), len(ids) - len(trailing))
        self.assertLess(ids.index('grok'), len(ids) - len(trailing))
        usage = Path(self.env['AGENTDECK_HOME']) / 'usage'
        usage.mkdir(parents=True, exist_ok=True)
        for provider in ids:
            (usage / f'{provider}.json').write_text(json.dumps({
                'schemaVersion': 1, 'id': provider, 'name': provider, 'ready': True,
                'limits': [{'label': 'Fixture', 'percent': 1 if provider in trailing else 0.01}]
            }))
        records = json.loads(self.cli('status', '--json').stdout)
        self.assertEqual(len(records), 23)
        self.assertEqual({r['id'] for r in records[-len(trailing):]}, trailing)
        lines = self.cli('status').stdout.splitlines()
        self.assertEqual({line.split('\t')[0] for line in lines[-len(trailing):]}, trailing)

    def test_website_support_table_and_screenshot_examples_match_provider_policy(self):
        trailing = {'deepseek', 'kimi', 'minimax', 'qwen', 'zai'}
        expected = {line.split('\t')[0] for line in self.cli('providers').stdout.splitlines()}
        website = (ROOT / 'site/index.html').read_text()
        listed = json.loads(re.search(r'const providers = (\[.*\]);', website).group(1))
        self.assertEqual({row[0] for row in listed}, expected)
        self.assertEqual({row[0] for row in listed[-len(trailing):]}, trailing)
        rows = re.findall(r'^\| .*? · `([^`]+)` \|', (ROOT / 'docs/support-matrix.md').read_text(), re.M)
        self.assertEqual(set(rows), expected)
        self.assertEqual(set(rows[-len(trailing):]), trailing)
        figures = re.findall(r'<figure><img src="([^"]+)"', website)
        self.assertEqual(figures[2], 'images/grok.png')
        tree = ast.parse((ROOT / 'scripts/capture-screenshots.py').read_text())
        shots = next(ast.literal_eval(node.value) for node in tree.body
                     if isinstance(node, ast.Assign) and any(isinstance(t, ast.Name) and t.id == 'SHOTS' for t in node.targets))
        selections = {name: args[args.index('--demo-select') + 1] for name, args, _ in shots if '--demo-select' in args}
        self.assertEqual(selections['grok'], 'grok')
        self.assertEqual(selections['openrouter-balance'], 'openrouter')
        self.assertNotIn('deepseek', selections.values())

    def test_existing_claude_settings_hooks_and_transcripts_preserved(self):
        primary = self.home / '.claude'; primary.mkdir()
        (primary / 'projects').mkdir(); (primary / 'plugins').mkdir(); (primary / 'hooks').mkdir()
        originals = {
            self.home / '.claude.json': {'mcpServers': {'fixture': {'command': '/fixture/mcp'}}, 'oauthAccount': {'accountUuid': 'fixture-primary'}, 'apiKey': 'fixture-primary-secret'},
            primary / 'settings.json': {'hooks': {'PreToolUse': []}, 'enabledPlugins': {'fixture@market': True}, 'env': {'ANTHROPIC_AUTH_TOKEN': 'fixture-routing-secret'}},
            primary / '.credentials.json': {'claudeAiOauth': {'accessToken': 'fixture-primary-secret'}}
        }
        for path, data in originals.items(): path.write_text(json.dumps(data))
        transcript = primary / 'projects/fixture.jsonl'; transcript.write_text('{"type":"fixture-no-conversation"}\n')
        before = {p: p.read_bytes() for p in [*originals, transcript]}
        account = self.add(); target = Path(account['home'])
        copied = json.loads((target / '.claude.json').read_text())
        self.assertIn('mcpServers', copied); self.assertNotIn('oauthAccount', copied); self.assertNotIn('apiKey', copied)
        self.assertNotIn('env', json.loads((target / 'settings.json').read_text()))
        self.assertFalse((target / '.credentials.json').exists())
        self.assertTrue((target / 'projects').is_symlink()); self.assertTrue((target / 'plugins').is_symlink())
        self.assertTrue((target / 'hooks').is_symlink())
        self.assertEqual(before, {p: p.read_bytes() for p in before})

    def test_codex_projection_keeps_mcp_and_hooks_isolates_auth_and_database(self):
        primary = self.home / '.codex'; primary.mkdir()
        (primary / 'sessions').mkdir(); (primary / 'plugins').mkdir()
        (primary / 'config.toml').write_text('model = "fixture-model"\ncli_auth_credentials_store = "keyring"\nmodel_provider = "fixture"\n[mcp_servers.fixture]\ncommand = "/fixture/mcp"\n[model_providers.fixture]\nbase_url = "https://example.invalid"\nexperimental_bearer_token = "fixture-secret"\n')
        (primary / 'auth.json').write_text('{"access_token":"fixture-primary-secret"}')
        (primary / 'state_5.sqlite').write_bytes(b'fixture-database')
        (primary / 'hooks.json').write_text('{"hooks":{}}')
        before = {p: p.read_bytes() for p in primary.iterdir() if p.is_file()}
        target = Path(self.add('codex')['home']); config = tomllib.loads((target / 'config.toml').read_text())
        self.assertEqual(config['cli_auth_credentials_store'], 'keyring')
        self.assertEqual(config['mcp_servers']['fixture']['command'], '/fixture/mcp')
        self.assertNotIn('model_providers', config); self.assertNotIn('model_provider', config)
        self.assertFalse((target / 'auth.json').exists()); self.assertFalse((target / 'state_5.sqlite').exists())
        self.assertTrue((target / 'sessions').is_symlink()); self.assertTrue((target / 'hooks.json').is_symlink())
        self.assertEqual(before, {p: p.read_bytes() for p in before})

    def test_codex_account_launch_deduplicates_shared_hooks_and_routes_mcp(self):
        primary = self.home / '.codex'; primary.mkdir()
        hooks = primary / 'hooks.json'
        hooks.write_text(json.dumps({'hooks': {
            'SessionStart': [{'hooks': [{'type': 'command', 'command': 'true'}]}],
            'PreToolUse': [{'matcher': 'Bash', 'hooks': [{'type': 'command', 'command': 'true'}]}],
        }}))
        primary_key = f'{hooks}:session_start:0:0'
        original = (
            f'[hooks.state.{json.dumps(primary_key)}]\ntrusted_hash = "primary-trust"\n'
            '[mcp_servers.context-mode]\ncommand = "node"\n'
            f'[mcp_servers.context-mode.env]\nCODEX_HOME = {json.dumps(str(primary))}\n'
            'KEEP = "setting"\n'
            '[mcp_servers.custom]\ncommand = "node"\n'
            '[mcp_servers.custom.env]\nCODEX_HOME = "/explicit/other/home"\n'
        )
        (primary / 'config.toml').write_text(original)
        self.fake('codex', f'''#!{PYTHON}
import json, os, sys
print(json.dumps([os.environ.get('CODEX_HOME'), sys.argv[1:]]))
''')
        account = self.add('codex')
        target = Path(account['home'])
        config_path = target / 'config.toml'
        config = tomllib.loads(config_path.read_text())
        self.assertNotIn('state', config['hooks'])
        self.assertEqual(config['mcp_servers']['context-mode']['env_vars'], ['CODEX_HOME'])
        self.assertEqual(config['mcp_servers']['context-mode']['env'], {'KEEP': 'setting'})
        self.assertEqual(config['mcp_servers']['custom']['env'], {'CODEX_HOME': '/explicit/other/home'})
        self.cli('account', 'login', 'codex', account['id'])

        # A profile created by an older release may still pin the primary home in its config.
        own_key = f'{target / "hooks.json"}:session_start:0:0'
        config_path.write_text(original.replace(primary_key, own_key).replace('primary-trust', 'account-trust'))
        before = config_path.read_bytes()
        profile, argv = json.loads(self.cli('run', 'codex', '--account', account['id'], '--', 'exec', 'fixture').stdout)
        self.assertEqual(profile, str(target))
        self.assertEqual(argv[-2:], ['exec', 'fixture'])
        self.assertEqual(argv[:-2:2], ['-c', '-c'])
        overrides = tomllib.loads('\n'.join(argv[1:-2:2]))
        self.assertEqual(overrides['hooks']['state'], {
            primary_key: {'enabled': False},
            f'{hooks}:pre_tool_use:0:0': {'enabled': False},
        })
        self.assertEqual(overrides['mcp_servers'], {'context-mode': {'env': {'CODEX_HOME': str(target)}}})
        self.assertEqual(config_path.read_bytes(), before)

        self.cli('account', 'sync-settings', 'codex', account['id'])
        updated = tomllib.loads(config_path.read_text())
        self.assertEqual(updated['hooks']['state'], {own_key: {'trusted_hash': 'account-trust'}})
        self.assertEqual(updated['mcp_servers']['context-mode']['env_vars'], ['CODEX_HOME'])
        self.assertEqual((primary / 'config.toml').read_text(), original)

        # An independently maintained secondary hook file never suppresses primary project hooks.
        (target / 'hooks.json').unlink()
        (target / 'hooks.json').write_text(hooks.read_text())
        _, argv = json.loads(self.cli('run', 'codex', '--account', account['id'], '--', 'fixture').stdout)
        self.assertNotIn('hooks', tomllib.loads(argv[1]))

    def test_mise_resolution_account_isolation_explicit_environment_and_arguments(self):
        self.fake_claude(); account = self.add()
        self.cli('account', 'login', 'claude', account['id'])
        self.cli('account', 'use', 'claude', account['id'])
        env = dict(self.env, ANTHROPIC_API_KEY='fixture-primary-key')
        result = json.loads(self.cli('run', 'claude', '--', '--continue', 'path with spaces', env=env).stdout)
        self.assertEqual(result['home'], account['home']); self.assertEqual(result['secure'], account['home'])
        self.assertFalse(result['key']); self.assertEqual(result['args'], ['--continue', 'path with spaces'])
        explicit = dict(env, CLAUDE_CONFIG_DIR=str(self.root / 'explicit user home'))
        result = json.loads(self.cli('run', 'claude', '--', env=explicit).stdout)
        self.assertEqual(result['home'], explicit['CLAUDE_CONFIG_DIR']); self.assertTrue(result['key'])

    def test_login_defaults_to_selected_account_and_refreshes_its_identity(self):
        account = self.add()
        self.fake('claude', f'''#!{PYTHON}
import json,os
from pathlib import Path
home = Path(os.environ.get('CLAUDE_CONFIG_DIR', str(Path.home() / '.claude')))
profile = home / '.claude.json' if 'CLAUDE_CONFIG_DIR' in os.environ else Path.home() / '.claude.json'
profile.parent.mkdir(parents=True, exist_ok=True)
profile.write_text(json.dumps({{'oauthAccount':{{'emailAddress':'signed-in@example.invalid'}}}}))
(Path(os.environ['AGENTDECK_HOME']) / 'login-target.json').write_text(json.dumps({{'home':str(home),'secure':os.environ.get('CLAUDE_SECURESTORAGE_CONFIG_DIR')}}))
''')
        self.cli('account', 'login', 'claude', account['id'])
        self.cli('account', 'use', 'claude', account['id'])
        self.cli('account', 'login', 'claude')
        target = json.loads((self.root / 'app/login-target.json').read_text())
        self.assertEqual(target, {'home': account['home'], 'secure': account['home']})
        registry = json.loads(self.cli('account', 'list', 'claude').stdout)
        selected = next(a for a in registry['accounts'] if a['id'] == registry['active'])
        self.assertEqual(selected['email'], 'signed-in@example.invalid')
        self.assertEqual(selected['label'], 'Fixture Work')
        self.assertTrue((self.root / 'app/usage/claude.json').exists())
        self.cli('account', 'login', 'claude', 'primary')
        target = json.loads((self.root / 'app/login-target.json').read_text())
        self.assertEqual(target, {'home': str(self.home / '.claude'), 'secure': None})

    def test_account_memo_is_optional_and_can_be_cleared(self):
        self.cli('account', 'add', 'claude')
        account = json.loads(self.cli('account', 'list', 'claude').stdout)['accounts'][-1]
        self.assertEqual(account['label'], '')
        self.cli('account', 'rename', 'claude', account['id'], 'Work')
        self.cli('account', 'rename', 'claude', account['id'])
        account = json.loads(self.cli('account', 'list', 'claude').stdout)['accounts'][-1]
        self.assertEqual(account['label'], '')

    def test_interactive_login_reads_the_terminal(self):
        # Under a real terminal the provider's login must stay in the foreground process group;
        # otherwise reading the keyboard stops it (SIGTTIN) and the sign-in hangs forever.
        import pty, select, signal, time
        agent = self.fake('actual claude', f'#!{PYTHON}\nimport sys\nprint("code?", flush=True)\nsys.exit(0 if sys.stdin.readline().strip() == "fixture-code" else 3)\n')
        self.fake('mise', '#!/bin/sh\nif [ "$1 $2" = "which claude" ]; then\n  printf \'%s\\n\' ' + "'" + str(agent).replace("'", "'\"'\"'") + "'\nelse exit 1; fi\n")
        account = self.add()
        pid, fd = pty.fork()
        if pid == 0:
            os.execve(str(CLI), [str(CLI), 'account', 'login', 'claude', account['id']], self.env)
        output, deadline, sent = b'', time.time() + 20, False
        try:
            while time.time() < deadline:
                ready, _, _ = select.select([fd], [], [], 0.2)
                if ready:
                    try: chunk = os.read(fd, 4096)
                    except OSError: break
                    if not chunk: break
                    output += chunk
                if not sent and b'code?' in output:
                    os.write(fd, b'fixture-code\n'); sent = True
                done, status = os.waitpid(pid, os.WNOHANG)
                if done: break
            else:
                os.kill(pid, signal.SIGKILL); os.waitpid(pid, 0)
                self.fail('sign-in hung under a terminal: ' + output.decode(errors='replace'))
            if not done: _, status = os.waitpid(pid, 0)
        finally:
            os.close(fd)
        self.assertTrue(sent, output.decode(errors='replace'))
        self.assertEqual(os.waitstatus_to_exitcode(status), 0, output.decode(errors='replace'))
        registry = json.loads(self.cli('account', 'list', 'claude').stdout)
        self.assertFalse(next(a for a in registry['accounts'] if a['id'] == account['id'])['pendingLogin'])

    def test_cli_started_by_name_through_a_path_link_finds_the_bundled_runtime(self):
        # Homebrew links /opt/homebrew/bin/agentdeck into the app; argv[0] is then just "agentdeck".
        contents = self.root / 'Fake.app/Contents'
        (contents / 'MacOS').mkdir(parents=True); (contents / 'Resources').mkdir()
        cli = contents / 'MacOS/agentdeck'
        cli.write_bytes(CLI.read_bytes()); cli.chmod(0o755)
        (contents / 'Resources/Runtime').symlink_to(ROOT / 'Runtime')
        (self.bin / 'agentdeck').symlink_to(cli)
        elsewhere = self.root / 'elsewhere'; elsewhere.mkdir()
        env = {k: v for k, v in self.env.items() if k != 'AGENTDECK_RUNTIME'}
        result = subprocess.run(['agentdeck', 'diagnostics'], env=env, cwd=elsewhere, capture_output=True, text=True, timeout=60)
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn(str(contents / 'Resources/Runtime'), result.stdout.replace('/private/var/', '/var/'))

    def test_pending_login_and_wrapper_recursion_are_refused(self):
        self.fake_claude(); account = self.add()
        self.cli('account', 'use', 'claude', account['id'], ok=False)
        env = dict(self.env, AGENTDECK_LAUNCH_DEPTH='2')
        self.cli('run', 'claude', '--', ok=False, env=env)

    def test_remove_preserves_home_and_recovers_registry(self):
        account = self.add(); home = Path(account['home']); (home / 'fixture.txt').write_text('keep')
        self.cli('account', 'remove', 'claude', account['id'])
        self.assertEqual((home / 'fixture.txt').read_text(), 'keep')
        self.cli('account', 'recover', 'claude', account['id'])
        ids = [a['id'] for a in json.loads(self.cli('account', 'list', 'claude').stdout)['accounts']]
        self.assertIn(account['id'], ids)

    def test_zsh_merge_backup_uninstall_preserves_existing_file(self):
        rc = self.home / '.zshrc'; original = '# fixture mise and hooks\nexport FIXTURE_SETTING=1\n'; rc.write_text(original)
        self.cli('shell', 'install'); self.cli('shell', 'install')
        self.assertEqual(rc.read_text().count('# >>> AgentDeck'), 1)
        self.cli('shell', 'uninstall'); self.assertEqual(rc.read_text(), original)

    def check_shell_routing(self, shell, binary):
        self.fake_claude()
        account = self.add()
        self.cli('account', 'login', 'claude', account['id'])
        config = self.home / "config with 'quotes' and $dollars \\ slash"
        env = dict(self.env, XDG_CONFIG_HOME=str(config))
        rc = config / 'fish/config.fish' if shell == 'fish' else self.home / ('.bashrc' if shell == 'bash' else '.zshrc')
        rc.parent.mkdir(parents=True, exist_ok=True)
        original = '# existing shell settings\n'
        rc.write_text(original)
        self.cli('shell', 'install', '--shell', shell, env=env)
        self.cli('shell', 'install', '--shell', shell, env=env)
        self.assertTrue(rc.read_text().startswith(original))
        self.assertEqual(rc.read_text().count('# >>> AgentDeck'), 1)
        # A CLI path with shell metacharacters must be treated as a literal path.
        quoted_cli = self.bin / "deck 'quoted' $literal \\ path"
        shutil.copy2(CLI, quoted_cli)
        app = self.root / "app 'quoted' $literal \\ path"
        shutil.copytree(Path(self.env['AGENTDECK_HOME']), app)
        env['AGENTDECK_HOME'] = str(app)
        subprocess.run([str(quoted_cli), 'shell', 'install', '--shell', shell], env=env, cwd=ROOT,
                       check=True, capture_output=True, timeout=30)
        expected = ['two words', '', "quote'and\"double", '$literal', '*']
        quote = (lambda s: "'" + s.replace('\\', '\\\\').replace("'", "\\'") + "'") if shell == 'fish' else shlex.quote
        command = 'source ' + quote(str(rc)) + '; claude ' + ' '.join(map(quote, expected))
        def launch():
            flags = ['--no-config', '-c'] if shell == 'fish' else ['-c']
            result = subprocess.run([binary, *flags, command], env=env, capture_output=True, text=True, timeout=30)
            self.assertEqual(result.returncode, 0, result.stderr)
            value = json.loads(result.stdout)
            self.assertEqual(value['args'], expected)
            return value
        self.assertIsNone(launch()['home'])
        self.cli('account', 'use', 'claude', account['id'], env=env)
        value = launch()
        self.assertEqual(value['home'], account['home'])
        self.assertEqual(value['secure'], account['home'])
        if shell == 'bash':
            # Real login and interactive shells read different startup files.
            for flag in ['-lc', '-ic']:
                result = subprocess.run([binary, flag, 'export PATH=' + shlex.quote(env['PATH']) + '; claude'],
                                        env=env, capture_output=True, text=True, timeout=30)
                self.assertEqual(result.returncode, 0, result.stderr)
                self.assertEqual(json.loads(result.stdout)['home'], account['home'])
        self.cli('shell', 'uninstall', '--shell', shell, env=env)
        self.assertEqual(rc.read_text(), original)

    def test_bash_shell_routes_selected_account(self):
        self.check_shell_routing('bash', '/bin/bash')

    def test_zsh_shell_routes_selected_account(self):
        self.check_shell_routing('zsh', '/bin/zsh')

    def test_fish_shell_routes_selected_account(self):
        binary = shutil.which('fish')
        if not binary: self.skipTest('fish is not installed')
        self.check_shell_routing('fish', binary)

    def test_shell_rejects_invalid_options(self):
        for args in [('install', '--shell', 'invalid'), ('install', '--shell'), ('install', '--typo', 'bash')]:
            self.cli('shell', *args, ok=False)

    def test_uninstall_removes_all_shell_integrations(self):
        for shell in ['zsh', 'bash', 'fish']:
            self.cli('shell', 'install', '--shell', shell)
        self.cli('uninstall')
        for name in ['.zshrc', '.bashrc', '.bash_profile', '.config/fish/config.fish']:
            self.assertNotIn('# >>> AgentDeck', (self.home / name).read_text())

    def test_keychain_namespace_is_directory_scoped(self):
        spec = importlib.util.spec_from_file_location('mac_adapter', ROOT / 'scripts/agentdeck_macos.py')
        module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
        self.assertEqual(module.service_name(), 'Claude Code-credentials')
        self.assertNotEqual(module.service_name('/fixture/a'), module.service_name('/fixture/b'))
        self.assertEqual(module.service_name('/fixture/a').split('-')[-1], hashlib.sha256(b'/fixture/a').hexdigest()[:8])

    def test_keychain_selection_mirrors_claude_cli_rules(self):
        spec = importlib.util.spec_from_file_location('mac_adapter', ROOT / 'scripts/agentdeck_macos.py')
        module = importlib.util.module_from_spec(spec); spec.loader.exec_module(module)
        default = Path.home() / '.claude'
        pick = module.storage_directory
        # Primary home: the same variables a plain `claude` would see decide the item.
        self.assertIsNone(pick(default, environ={}))
        self.assertEqual(pick(default, environ={'CLAUDE_CONFIG_DIR': '/fixture/cfg'}), '/fixture/cfg')
        self.assertEqual(pick(default, environ={'CLAUDE_CONFIG_DIR': '/fixture/cfg', 'CLAUDE_SECURESTORAGE_CONFIG_DIR': '/fixture/sec'}), '/fixture/sec')
        self.assertIsNone(pick(default, environ={'CLAUDE_CONFIG_DIR': '/fixture/cfg', 'CLAUDE_SECURESTORAGE_CONFIG_DIR': ''}))
        # A secondary home hashes the exact launched string, never falls back to the primary item.
        self.assertEqual(pick('/fixture/account', '/fixture/account', environ={}), '/fixture/account')
        self.assertEqual(module.service_name('/fixture/café'), module.service_name('/fixture/café'))
        # agy's Secret Service pair maps to a generic password; go-keyring payload prefixes are decoded.
        import base64, types
        calls = []
        def fake_run(cmd, **kwargs):
            calls.append(cmd); return types.SimpleNamespace(returncode=0, stdout=fake_run.payload)
        original_run, original_env = module.subprocess.run, os.environ.get('AGENTDECK_MACOS')
        module.subprocess.run = fake_run; os.environ['AGENTDECK_MACOS'] = '1'
        try:
            fake_run.payload = b'go-keyring-base64:' + base64.b64encode(b'{"token":{}}') + b'\n'
            self.assertEqual(module.keyring_lookup('gemini', 'antigravity'), '{"token":{}}')
            fake_run.payload = b'go-keyring-encoded:' + b'{}'.hex().encode()
            self.assertEqual(module.keyring_lookup('gemini', 'antigravity'), '{}')
            self.assertEqual(calls[0][1:6], ['find-generic-password', '-s', 'gemini', '-a', 'antigravity'])
        finally:
            module.subprocess.run = original_run
            if original_env is None: os.environ.pop('AGENTDECK_MACOS', None)
            else: os.environ['AGENTDECK_MACOS'] = original_env

    def test_grok_projection_keeps_general_settings_without_credentials(self):
        primary = self.home / '.grok'; (primary / 'sessions').mkdir(parents=True)
        (primary / 'config.toml').write_text('model = "fixture-model"\napi_key = "fixture-secret"\n[ui]\ntheme = "dark"\nauth_token = "fixture-secret"\n')
        (primary / 'settings.json').write_text(json.dumps({'editor': 'fixture', 'accessToken': 'fixture-secret'}))
        (primary / 'lsp.json').write_text('{}'); (primary / 'auth.json').write_text('{"token":"fixture-secret"}')
        before = {p: p.read_bytes() for p in primary.iterdir() if p.is_file()}
        target = Path(self.add('grok')['home'])
        config = tomllib.loads((target / 'config.toml').read_text())
        self.assertEqual(config, {'model': 'fixture-model', 'ui': {'theme': 'dark'}})
        self.assertEqual(json.loads((target / 'settings.json').read_text()), {'editor': 'fixture'})
        self.assertTrue((target / 'lsp.json').is_symlink()); self.assertFalse((target / 'auth.json').exists())
        self.assertTrue((target / 'sessions').is_symlink())
        self.assertNotIn('fixture-secret', ''.join(p.read_text() for p in target.iterdir() if p.is_file() and not p.is_symlink()))
        self.assertEqual(before, {p: p.read_bytes() for p in before})

    def test_inherited_mcp_follows_primary_without_overwriting_local_changes(self):
        self.fake_claude()
        primary = self.home / '.claude'
        primary.mkdir()
        source = self.home / '.claude.json'
        source.write_text(json.dumps({'mcpServers': {k: {'command': 'old'} for k in ['gone', 'keep', 'edit']}}))
        account = self.add()
        self.cli('account', 'login', 'claude', account['id'])
        target = Path(account['home']) / '.claude.json'
        local = json.loads(target.read_text())
        local['mcpServers']['edit'] = {'command': 'custom'}
        local['mcpServers']['extra'] = {'command': 'extra'}
        target.write_text(json.dumps(local))
        source.write_text(json.dumps({'mcpServers': {k: {'command': 'new'} for k in ['keep', 'edit', 'added']}}))
        self.cli('run', 'claude', '--account', account['id'], '--', 'fixture')
        actual = json.loads(target.read_text())['mcpServers']
        self.assertEqual({k: v['command'] for k, v in actual.items()},
                         {'keep': 'new', 'edit': 'custom', 'extra': 'extra', 'added': 'new'})

    def test_codex_inherited_removal_preserves_hook_trust_and_custom_servers(self):
        primary = self.home / '.codex'
        primary.mkdir()
        source = primary / 'config.toml'
        source.write_text('[mcp_servers.old]\ncommand = "old"\n')
        target = Path(self.add('codex')['home'])
        config = target / 'config.toml'
        config.write_text('[mcp_servers.old]\ncommand = "old"\n[mcp_servers.local]\ncommand = "custom"\n'
                          '[hooks.state.local]\ntrusted_hash = "fixture"\n')
        source.write_text('[mcp_servers.new]\ncommand = "new"\n')
        helper = ROOT / 'Runtime/project-settings.py'
        subprocess.run([PYTHON, helper, 'codex', primary, target], env=self.env, check=True)
        synced = tomllib.loads(config.read_text())
        self.assertEqual(set(synced['mcp_servers']), {'new', 'local'})
        self.assertEqual(synced['hooks']['state']['local']['trusted_hash'], 'fixture')
        (target / '.agentdeck-inherit-config.toml').unlink()
        before = config.read_bytes()
        source.write_text('model = "fixture"\n')
        subprocess.run([PYTHON, helper, 'codex', primary, target], env=self.env, check=True)
        self.assertEqual(config.read_bytes(), before)

    def test_settings_resync_updates_shared_keys_and_keeps_account_state(self):
        primary = self.home / '.claude'; primary.mkdir()
        (self.home / '.claude.json').write_text(json.dumps({'mcpServers': {'a': {'command': '/fixture/a'}}, 'oauthAccount': {'accountUuid': 'fixture-primary'}}))
        (primary / 'settings.json').write_text(json.dumps({'model': 'one'}))
        account = self.add(); target = Path(account['home'])
        own = json.loads((target / '.claude.json').read_text()); own['oauthAccount'] = {'accountUuid': 'fixture-secondary'}
        (target / '.claude.json').write_text(json.dumps(own))
        (self.home / '.claude.json').write_text(json.dumps({'mcpServers': {'b': {'command': '/fixture/b'}}, 'oauthAccount': {'accountUuid': 'fixture-primary'}}))
        (primary / 'settings.json').write_text(json.dumps({'model': 'two', 'hooks': {}}))
        self.cli('account', 'sync-settings', 'claude', account['id'])
        synced = json.loads((target / '.claude.json').read_text())
        self.assertEqual(synced['mcpServers'], {'b': {'command': '/fixture/b'}})
        self.assertEqual(synced['oauthAccount'], {'accountUuid': 'fixture-secondary'})
        self.assertEqual(json.loads((target / 'settings.json').read_text()), {'model': 'two', 'hooks': {}})
        self.assertTrue((target / '.claude.json.previous').exists())
        self.cli('account', 'sync-settings', 'claude', 'primary', ok=False)

    def test_shared_instructions_link_primary_and_additional_accounts(self):
        shared = self.home / '.agents/AGENTS.md'
        self.assertEqual(self.cli('instructions').stdout.splitlines(), [str(shared)])
        self.assertEqual(shared.read_text(), '')

        codex = self.home / '.codex/AGENTS.md'
        claude = self.home / '.claude/CLAUDE.md'
        for path, content in [(codex, 'shared rules'), (claude, 'Claude rules')]:
            path.parent.mkdir()
            path.write_text(content)
        old_backup = claude.with_suffix('.md.bak')
        old_backup.write_text('older backup')
        existing = Path(self.add('codex')['home']) / 'AGENTS.md'

        result = self.cli('instructions').stdout.splitlines()
        self.assertEqual(Path(result[0]), shared)
        self.assertEqual(shared.read_text(), 'shared rules')
        self.assertEqual(codex.readlink(), shared)
        self.assertEqual(claude.readlink(), shared)
        self.assertEqual(existing.readlink(), codex)
        self.assertEqual(old_backup.read_text(), 'older backup')
        self.assertEqual(claude.with_suffix('.md.1.bak').read_text(), 'Claude rules')
        self.assertFalse((self.home / '.grok').exists())
        new_account = Path(self.add()['home']) / 'CLAUDE.md'
        self.assertEqual(new_account.readlink(), claude)

        shared.write_text('updated rules')
        for link in (codex, claude, existing, new_account):
            self.assertEqual(link.read_text(), 'updated rules')
        self.assertEqual(self.cli('instructions').stdout.splitlines(), [str(shared)])

    def test_plain_collector_failure_retains_last_measurements(self):
        payload = self.root / 'runtime'; (payload / 'bin').mkdir(parents=True); (payload / 'python/bin').mkdir(parents=True)
        (payload / 'inventory.json').write_text(json.dumps({'collectors':[{'id':'fixture', 'name':'Fixture'}]}))
        (payload / 'python/bin/python3').symlink_to(PYTHON)
        collector = payload / 'bin/agentdeck-collect-fixture'; collector.write_text('raise RuntimeError("fixture failure")\n')
        usage = self.root / 'app/usage'; usage.mkdir(parents=True)
        old = {'schemaVersion':1,'id':'fixture','name':'Fixture','limits':[{'label':'Weekly','percent':0.99,'resetsAt':''}],'limitsFetchedAt':1234}
        (usage / 'fixture.json').write_text(json.dumps(old))
        env = dict(self.env, AGENTDECK_RUNTIME=str(payload))
        self.cli('refresh', ok=False, env=env)
        record = json.loads((usage / 'fixture.json').read_text())
        self.assertEqual(record['limits'], old['limits']); self.assertEqual(record['limitsFetchedAt'],1234)
        self.assertTrue(record['limitsStale']); self.assertTrue(record['collectorFailed'])


if __name__ == '__main__': unittest.main(verbosity=2)
